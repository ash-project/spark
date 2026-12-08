defmodule PersistedModuleTest do
  use ExUnit.Case, async: true

  test "get_persisted raises the DSL-module error for non-Spark modules" do
    assert_raise ArgumentError, ~r/is not a Spark DSL module/, fn ->
      Spark.Dsl.Extension.get_persisted(String, {:action_inputs, :create})
    end

    assert_raise ArgumentError, ~r/is not a Spark DSL module/, fn ->
      Spark.Dsl.Extension.fetch_persisted(String, {:action_inputs, :create})
    end
  end
end
