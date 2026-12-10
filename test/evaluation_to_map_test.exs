defmodule Featurevisor.EvaluationToMapTest do
  # to_map is built at compile time, field by field. It must write every evaluation as the
  # generic version it replaced did, which this test keeps as the reference.
  use ExUnit.Case, async: true

  alias Featurevisor.Evaluation

  defp reference(%Evaluation{} = evaluation) do
    evaluation
    |> Map.from_struct()
    |> Enum.reject(fn {key, value} ->
      key in [:__getter_value_normalized, :__no_value] or
        (is_nil(value) and not (key == :conditions and evaluation.reason == :conditions_unmet))
    end)
    |> Map.new(fn {key, value} ->
      value =
        if key in [:conditions, :traffic, :force, :variation, :variable],
          do: Featurevisor.Normalize.public(value),
          else: value

      {camelize(key), value}
    end)
  end

  defp camelize(key) do
    [first | rest] = key |> Atom.to_string() |> String.split("_")
    Enum.join([first | Enum.map(rest, &String.capitalize/1)])
  end

  defp datafiles do
    v3 = "conformance/sdk-v3.json" |> File.read!() |> Jason.decode!()
    v4 = "conformance/sdk-v4-cases.json" |> File.read!() |> Jason.decode!()
    observations = "conformance/sdk-observations.json" |> File.read!() |> Jason.decode!()

    [
      {Featurevisor.TestFixtures.datafile(), [%{}, %{"country" => "nl", "userId" => "u"}]},
      {observations["datafile"], [observations["context"]]},
      {v3["globalVariables"]["datafile"], [%{}, %{"country" => "nl"}]},
      {v3["requiredFeatures"]["datafile"], [%{}, %{"userId" => "u"}]},
      {v3["requiredVariables"]["datafile"], [%{}]}
    ] ++ Enum.map(v4["cases"], &{&1["datafile"], [&1["context"] || %{}]})
  end

  test "writes every evaluation as the generic version did, with key and details beside" do
    count =
      for {datafile, contexts} <- datafiles(), reduce: 0 do
        count ->
          f = Featurevisor.create_featurevisor(datafile: datafile, log_level: :fatal)

          features =
            for context <- contexts,
                feature <- Map.keys(datafile["features"] || %{}),
                evaluation <- feature_evaluations(f, datafile, feature, context),
                do: evaluation

          globals =
            for context <- contexts,
                variable <- Map.keys(datafile["variables"] || %{}),
                do: Featurevisor.evaluate_global_variable(f, variable, context)

          evaluations = features ++ globals

          extra = [
            %Evaluation{type: "schema", key: "signUp", reason: "valid", details: %{valid: true}},
            %Evaluation{type: :flag, key: "x", feature_key: "x", reason: :conditions_unmet}
          ]

          for evaluation <- evaluations ++ extra do
            assert Evaluation.to_map(evaluation) == reference(evaluation)
          end

          Featurevisor.close(f)
          count + length(evaluations)
      end

    assert count > 500
  end

  defp feature_evaluations(f, datafile, feature, context) do
    variables = Map.keys(get_in(datafile, ["features", feature, "variablesSchema"]) || %{})

    [
      Featurevisor.evaluate_flag(f, feature, context),
      Featurevisor.evaluate_variation(f, feature, context)
    ] ++ Enum.map(variables, &Featurevisor.evaluate_variable(f, feature, &1, context))
  end
end
