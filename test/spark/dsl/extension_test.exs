# SPDX-FileCopyrightText: 2026 spark contributors <https://github.com/ash-project/spark/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Spark.Dsl.ExtensionTest do
  use ExUnit.Case, async: true

  alias Spark.Dsl.Extension

  defmodule Thing do
    @moduledoc false
    defstruct [:name, :__identifier__, :__spark_metadata__]
  end

  defmodule Things do
    @moduledoc false
    @thing %Spark.Dsl.Entity{
      name: :thing,
      target: Thing,
      args: [:name],
      schema: [name: [type: :atom, required: true]]
    }

    use Spark.Dsl.Extension,
      sections: [
        %Spark.Dsl.Section{
          name: :things,
          schema: [label: [type: :string], color: [type: :atom]],
          entities: [@thing]
        }
      ]
  end

  defmodule Lookups do
    @moduledoc false

    # Every lookup by module, with and without a value to find.
    def all(module) do
      %{
        entities: Extension.get_entities(module, [:things]),
        entities_of_unknown_section: Extension.get_entities(module, [:unknown]),
        fetch_opt: Extension.fetch_opt(module, [:things], :label),
        fetch_unset_opt: Extension.fetch_opt(module, [:things], :color),
        get_opt: Extension.get_opt(module, [:things], :label, :default),
        get_unset_opt: Extension.get_opt(module, [:things], :color, :default),
        section_anno: Extension.get_section_anno(module, [:things]),
        opt_anno: Extension.get_opt_anno(module, [:things], :label),
        unset_opt_anno: Extension.get_opt_anno(module, [:things], :color),
        get_persisted: Extension.get_persisted(module, :extensions),
        get_persisted_module: Extension.get_persisted(module, :module),
        get_unknown_persisted: Extension.get_persisted(module, :unknown),
        fetch_persisted: Extension.fetch_persisted(module, :extensions),
        fetch_unknown_persisted: Extension.fetch_persisted(module, :unknown)
      }
    end

    # What `all/1` returned in the `handle_before_compile` of `module`.
    def while_compiling(module), do: module.lookups_while_compiling()
  end

  defmodule RecordingErrorHandler do
    @moduledoc false

    def undefined_function(module, function, args) do
      if target = Process.get(:recording_undefined_for) do
        send(target, {:undefined_function, module, function, length(args)})
      end

      Process.get(:previous_error_handler, :error_handler).undefined_function(
        module,
        function,
        args
      )
    end

    def undefined_lambda(module, fun, args) do
      Process.get(:previous_error_handler, :error_handler).undefined_lambda(module, fun, args)
    end
  end

  defmodule Dsl do
    @moduledoc false
    use Spark.Dsl, default_extensions: [extensions: [Things]]

    def handle_before_compile(_opts) do
      quote do
        @lookups_while_compiling Lookups.all(__MODULE__)
        def lookups_while_compiling, do: @lookups_while_compiling
      end
    end
  end

  defmodule FastPathDsl do
    @moduledoc false
    use Spark.Dsl, default_extensions: [extensions: [Things]]

    def handle_before_compile(_opts) do
      quote do
        prev = :erlang.process_flag(:error_handler, RecordingErrorHandler)
        Process.put(:previous_error_handler, prev)
        Process.put(:recording_undefined_for, self())

        try do
          @lookups_while_compiling Lookups.all(__MODULE__)
        after
          :erlang.process_flag(:error_handler, prev)
          Process.delete(:previous_error_handler)
          Process.delete(:recording_undefined_for)
        end

        def lookups_while_compiling, do: @lookups_while_compiling
      end
    end
  end

  defmodule NestingDsl do
    @moduledoc false
    use Spark.Dsl, default_extensions: [extensions: [Things]]

    # Compiles another DSL module while the module using this DSL is still open.
    def handle_before_compile(_opts) do
      quote do
        defmodule Nested do
          @moduledoc false
          use Dsl

          things do
            label("nested")
            thing(:nested)
          end
        end

        @lookups_while_compiling Lookups.all(__MODULE__)
        def lookups_while_compiling, do: @lookups_while_compiling
      end
    end
  end

  defmodule Pause do
    @moduledoc false

    # Keeps a module open, after its DSL state has been stored, until the test lets go.
    defmacro __before_compile__(_env) do
      send(Spark.Dsl.ExtensionTest, {:open, self()})

      receive do
        :finish -> :ok
      end
    end
  end

  defmodule Fail do
    @moduledoc false

    defmacro __before_compile__(_env) do
      raise "raised after the DSL state was stored"
    end
  end

  describe "lookups by module while that module is being compiled" do
    # A loaded module is called instead of read: unload what a test defined, so that a
    # repeated run (`mix test --repeat-until-failure`) compiles it from scratch again.
    setup do
      on_exit(fn ->
        for name <- [:Compiled, :FastPath, :Empty, :Nesting, :"Nesting.Nested", :Body] do
          module = Module.concat(__MODULE__, name)
          :code.purge(module)
          :code.delete(module)
        end
      end)
    end

    test "return in handle_before_compile what they return at runtime" do
      defmodule Compiled do
        @moduledoc false
        use Dsl

        things do
          label("labelled")
          thing(:first)
          thing(:second)
        end
      end

      seen = Lookups.while_compiling(Compiled)

      assert [%Thing{name: :first}, %Thing{name: :second}] = seen.entities
      assert seen.entities_of_unknown_section == []
      assert seen.fetch_opt == {:ok, "labelled"}
      assert seen.fetch_unset_opt == :error
      assert seen.get_opt == "labelled"
      assert seen.get_unset_opt == :default
      assert :erl_anno.line(seen.section_anno) > 0
      assert :erl_anno.line(seen.opt_anno) > :erl_anno.line(seen.section_anno)
      assert seen.unset_opt_anno == nil
      assert seen.get_persisted == [Things]
      assert seen.get_persisted_module == Compiled
      assert seen.get_unknown_persisted == nil
      assert seen.fetch_persisted == {:ok, [Things]}
      assert seen.fetch_unknown_persisted == :error

      # This process compiled the module: the lookups now have to call its functions.
      assert seen == Lookups.all(Compiled)
    end

    test "skip the undefined-function handler for same-process lookups in handle_before_compile" do
      defmodule FastPath do
        @moduledoc false
        use FastPathDsl

        things do
          label("fast")
          thing(:only)
        end
      end

      refute_received {:undefined_function, FastPath, _, _}
      assert Lookups.while_compiling(FastPath) == Lookups.all(FastPath)
    end

    test "return the same for a module without any DSL" do
      defmodule Empty do
        @moduledoc false
        use Dsl
      end

      seen = Lookups.while_compiling(Empty)

      assert seen.entities == []
      assert seen.fetch_opt == :error
      assert seen.section_anno == nil
      assert seen.get_persisted == [Things]
      assert seen == Lookups.all(Empty)
    end

    test "return the same after another DSL module was compiled in between" do
      defmodule Nesting do
        @moduledoc false
        use NestingDsl

        things do
          label("nesting")
          thing(:nesting)
        end
      end

      nesting = Lookups.while_compiling(Nesting)
      nested = Lookups.while_compiling(Nesting.Nested)

      assert [%Thing{name: :nesting}] = nesting.entities
      assert nesting.get_opt == "nesting"
      assert nesting == Lookups.all(Nesting)

      assert [%Thing{name: :nested}] = nested.entities
      assert nested.get_opt == "nested"
      assert nested == Lookups.all(Nesting.Nested)
    end

    test "see the sections declared so far in the module body" do
      defmodule Body do
        @moduledoc false
        use Dsl

        things do
          label("body")
          thing(:first)
        end

        @lookups_in_body Lookups.all(__MODULE__)
        def lookups_in_body, do: @lookups_in_body
      end

      seen = Body.lookups_in_body()

      assert [%Thing{name: :first}] = seen.entities
      assert :erl_anno.line(seen.section_anno) > 0
      assert seen.get_persisted == nil
      assert seen.fetch_persisted == :error
    end

    @tag :tmp_dir
    test "wait for a module that another process is compiling", %{tmp_dir: tmp_dir} do
      Process.register(self(), __MODULE__)
      slow_module = __MODULE__.Slow
      slow = Path.join(tmp_dir, "slow.ex")
      reader = Path.join(tmp_dir, "reader.ex")

      File.write!(slow, """
      defmodule Spark.Dsl.ExtensionTest.Slow do
        @moduledoc false
        use Spark.Dsl.ExtensionTest.Dsl

        things do
          label "slow"
          thing :slow
        end

        @before_compile Spark.Dsl.ExtensionTest.Pause
      end
      """)

      File.write!(reader, """
      send(Spark.Dsl.ExtensionTest, {:ready, self()})

      receive do
        :lookup -> :ok
      end

      lookups = Spark.Dsl.ExtensionTest.Lookups.all(Spark.Dsl.ExtensionTest.Slow)
      send(Spark.Dsl.ExtensionTest, {:looked_up, lookups})
      """)

      compilation =
        Task.async(fn ->
          Kernel.ParallelCompiler.compile([slow, reader], return_diagnostics: true)
        end)

      on_exit(fn ->
        :code.purge(slow_module)
        :code.delete(slow_module)
      end)

      # `Slow` has its DSL state and is still open in its compiler process
      assert_receive {:open, slow_compiler}, 30_000
      assert_receive {:ready, reader_compiler}, 30_000
      assert Module.open?(slow_module)

      send(reader_compiler, :lookup)
      refute_receive {:looked_up, _}, 300

      send(slow_compiler, :finish)
      assert_receive {:looked_up, lookups}, 30_000
      assert {:ok, [^slow_module], _} = Task.await(compilation, 30_000)

      assert [%Thing{name: :slow}] = lookups.entities
      assert lookups.get_opt == "slow"
      assert lookups == Lookups.all(slow_module)
      assert lookups == Lookups.while_compiling(slow_module)
    end

    @tag :tmp_dir
    test "still wait after a stale marker from a failed compile of the same module", %{
      tmp_dir: tmp_dir
    } do
      Process.register(self(), __MODULE__)
      retry_module = __MODULE__.RetrySlow
      slow = Path.join(tmp_dir, "retry_slow.ex")
      reader = Path.join(tmp_dir, "retry_reader.ex")

      File.write!(slow, """
      send(Spark.Dsl.ExtensionTest, {:slow_ready, self()})

      receive do
        :start -> :ok
      end

      defmodule Spark.Dsl.ExtensionTest.RetrySlow do
        @moduledoc false
        use Spark.Dsl.ExtensionTest.Dsl

        things do
          label "retried"
          thing :retried
        end

        @before_compile Spark.Dsl.ExtensionTest.Pause
      end
      """)

      File.write!(reader, """
      try do
        defmodule Spark.Dsl.ExtensionTest.RetrySlow do
          @moduledoc false
          use Spark.Dsl.ExtensionTest.Dsl

          @before_compile Spark.Dsl.ExtensionTest.Fail
        end
      rescue
        RuntimeError -> :ok
      end

      send(Spark.Dsl.ExtensionTest, {:ready, self()})

      receive do
        :lookup -> :ok
      end

      lookups = Spark.Dsl.ExtensionTest.Lookups.all(Spark.Dsl.ExtensionTest.RetrySlow)
      send(Spark.Dsl.ExtensionTest, {:looked_up, lookups})
      """)

      compilation =
        Task.async(fn ->
          Kernel.ParallelCompiler.compile([reader, slow], return_diagnostics: true)
        end)

      on_exit(fn ->
        :code.purge(retry_module)
        :code.delete(retry_module)
      end)

      assert_receive {:ready, reader_compiler}, 30_000
      assert_receive {:slow_ready, slow_compiler}, 30_000
      send(slow_compiler, :start)
      assert_receive {:open, ^slow_compiler}, 30_000
      assert Module.open?(retry_module)

      send(reader_compiler, :lookup)
      refute_receive {:looked_up, _}, 300

      send(slow_compiler, :finish)
      assert_receive {:looked_up, lookups}, 30_000
      assert {:ok, [^retry_module], _} = Task.await(compilation, 30_000)

      assert [%Thing{name: :retried}] = lookups.entities
      assert lookups.get_opt == "retried"
      assert lookups == Lookups.all(retry_module)
    end
  end

  describe "lookups on a module that is not a Spark DSL module" do
    defp lookups do
      [
        &Extension.get_entities(&1, [:things]),
        &Extension.fetch_opt(&1, [:things], :label),
        &Extension.get_opt(&1, [:things], :label),
        &Extension.get_section_anno(&1, [:things]),
        &Extension.get_opt_anno(&1, [:things], :label),
        &Extension.get_persisted(&1, :extensions),
        &Extension.fetch_persisted(&1, :extensions)
      ]
    end

    test "raise" do
      for lookup <- lookups() do
        assert_raise ArgumentError, "`String` is not a Spark DSL module.\n", fn ->
          lookup.(String)
        end
      end
    end

    test "raise when the module failed to compile after its DSL state was stored" do
      assert_raise RuntimeError, "raised after the DSL state was stored", fn ->
        defmodule Failed do
          @moduledoc false
          use Dsl

          things do
            thing(:first)
          end

          @before_compile Fail
        end
      end

      for lookup <- lookups() do
        assert_raise ArgumentError, ~r/Failed` is not a Spark DSL module\.\n\z/, fn ->
          lookup.(__MODULE__.Failed)
        end
      end
    end
  end
end
