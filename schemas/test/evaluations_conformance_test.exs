defmodule FeaturevisorSchemas.EvaluationsConformanceTest do
  # Runs conformance/schemas-evaluations.json: what a schema validation tells observers, as
  # the conformance README's "Schemas evaluations" says.
  use ExUnit.Case, async: true

  @fixture "../conformance/schemas-evaluations.json" |> File.read!() |> Jason.decode!()

  # An unknown kind or version is refused before any case runs.
  unless @fixture["kind"] == "featurevisor.schemas-evaluations" and
           @fixture["schemaVersion"] == 1,
         do: raise("conformance/schemas-evaluations.json is a fixture this runner does not know")

  test "is the fixture this runner reads" do
    assert @fixture["cases"] != []
    names = Enum.map(@fixture["cases"], & &1["name"])
    assert length(Enum.uniq(names)) == length(names)
  end

  for test_case <- @fixture["cases"] do
    @test_case test_case
    test @test_case["name"] do
      {issues, observations, diagnostics} = run(@test_case)

      assert unmatched(@test_case["issues"], issues) == {[], []}
      assert length(observations) == length(@test_case["observations"])

      for {observed, expected} <- Enum.zip(observations, @test_case["observations"]) do
        assert normalized(observed) == normalized(expected)
      end

      assert Enum.sort(diagnostics) == Enum.sort(@test_case["diagnostics"] || [])
    end
  end

  defp run(test_case) do
    parent = self()
    ref = make_ref()

    f =
      Featurevisor.create_featurevisor(
        datafile: @fixture["datafile"],
        context: @fixture["context"],
        log_level: :warn,
        on_diagnostic: &send(parent, {ref, :diagnostic, &1.code})
      )

    # Every module the case describes is read before any is added.
    modules =
      test_case
      |> Map.get("modules", [])
      |> Enum.with_index()
      |> Enum.map(fn {spec, index} -> module_of(spec, index) end)

    Enum.each(modules, &Featurevisor.add_module(f, &1))

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "recorder",
      observe_evaluation: fn evaluation, options ->
        send(parent, {ref, :observed, observed(evaluation, options)})
      end
    })

    schemas = FeaturevisorSchemas.create(f)

    issues =
      case FeaturevisorSchemas.validate(schemas, test_case["schema"], test_case["value"]) do
        {:ok, _value} -> []
        {:error, issues} -> Enum.map(issues, &issue/1)
      end

    Featurevisor.close(f)
    {issues, collect(ref, :observed), collect(ref, :diagnostic)}
  end

  # A module is an afterEvaluation with type and set, and anything else fails the case, since
  # a module the runner would build without it is not the module the case means.
  defp module_of(spec, index) do
    unless Map.keys(spec) == ["afterEvaluation"] and
             Enum.sort(Map.keys(spec["afterEvaluation"])) == ["set", "type"],
           do: flunk("the runner cannot build the module #{inspect(spec)}")

    %{"type" => type, "set" => set} = spec["afterEvaluation"]
    fields = Enum.map(set, fn {field, value} -> {field_of(field), value} end)

    %Featurevisor.Module{
      name: "case-module-#{index}",
      after_evaluation: fn evaluation, _options ->
        if to_string(evaluation.type) == type, do: struct!(evaluation, fields), else: evaluation
      end
    }
  end

  defp field_of("reason"), do: :reason
  defp field_of(field), do: flunk("the runner cannot set #{inspect(field)} on an evaluation")

  defp observed(evaluation, options) do
    value =
      case evaluation.type do
        :flag -> evaluation.enabled
        :variation -> evaluation.variation_value || (evaluation.variation || %{})["value"]
        :variable -> evaluation.variable_value
        _package -> evaluation.details
      end

    record = %{
      "type" => to_string(evaluation.type),
      "key" => evaluation.key,
      "source" => to_string(options.source),
      "reason" => to_string(evaluation.reason)
    }

    if is_nil(value), do: record, else: Map.put(record, "value", json(value))
  end

  # A schema's details.issues compare as an unordered list, and the rest as JSON has them.
  defp normalized(%{"type" => "schema", "value" => %{"issues" => issues} = details} = record),
    do: %{record | "value" => %{details | "issues" => sorted(issues)}}

  defp normalized(record), do: record

  defp issue(issue),
    do: %{"path" => issue.path, "code" => issue.code, "mutation" => issue.mutation}

  # Pairs each expected issue with one found, by path and code, and by mutation only where
  # the expected issue gives it. Gives what is left of each, both empty when they agree.
  defp unmatched(expected, found) do
    Enum.reduce(expected, {[], found}, fn wanted, {missing, left} ->
      index = Enum.find_index(left, &same_issue?(wanted, &1))

      if index,
        do: {missing, List.delete_at(left, index)},
        else: {[wanted | missing], left}
    end)
  end

  defp same_issue?(wanted, found) do
    wanted["path"] == found["path"] and wanted["code"] == found["code"] and
      (not Map.has_key?(wanted, "mutation") or wanted["mutation"] == found["mutation"])
  end

  defp sorted(issues), do: Enum.sort_by(issues, &Jason.encode!/1)

  defp collect(ref, tag) do
    receive do
      {^ref, ^tag, value} -> [value | collect(ref, tag)]
    after
      0 -> []
    end
  end

  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()
end
