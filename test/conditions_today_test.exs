defmodule Featurevisor.ConditionsTodayTest do
  # Runs conformance/conditions-today.json: every operator against a literal value, with the
  # attribute matching, not matching, of another type, missing and null, through the SDK's one
  # condition engine, as sdk-v3.json conditionCases run. Comparisons with a literal keep these
  # answers.
  use ExUnit.Case, async: true

  alias Featurevisor.TestConditions

  @fixture "conformance/conditions-today.json" |> File.read!() |> Jason.decode!()

  test "is the version this runner knows" do
    assert @fixture["version"] == 1
    assert length(@fixture["cases"]) == 168
  end

  test "every case" do
    cache = :ets.new(:conditions_today, [:set, :public])
    report = fn _ -> :ok end

    failures =
      for item <- @fixture["cases"],
          TestConditions.matches?(item["condition"], item["context"], cache, report) !=
            item["expected"],
          do: item["name"]

    assert failures == []
  end
end
