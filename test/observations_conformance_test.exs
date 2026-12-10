defmodule Featurevisor.ObservationsConformanceTest do
  # Runs conformance/sdk-observations.json: what observe_evaluation sees, as the
  # conformance README's "Observations" says, with every module built from the case.
  use ExUnit.Case, async: true

  @fixture "conformance/sdk-observations.json" |> File.read!() |> Jason.decode!()

  # An unknown kind or version is refused before any case runs.
  unless @fixture["kind"] == "featurevisor.sdk-observations" and @fixture["schemaVersion"] == 1,
    do: raise("conformance/sdk-observations.json is a fixture this runner does not know")

  test "is the fixture this runner reads" do
    assert @fixture["cases"] != []
    names = Enum.map(@fixture["cases"], & &1["name"])
    assert length(Enum.uniq(names)) == length(names)
  end

  for test_case <- @fixture["cases"] do
    @test_case test_case
    test @test_case["name"] do
      {observations, after_evaluation, diagnostics} = run(@test_case)

      assert observations == @test_case["observations"]

      if expected = @test_case["afterEvaluation"],
        do: assert(after_evaluation == expected)

      assert diagnostics == (@test_case["diagnostics"] || [])
    end
  end

  defp run(test_case) do
    parent = self()
    ref = make_ref()

    f =
      Featurevisor.create_featurevisor(
        datafile: @fixture["datafile"],
        context: @fixture["context"],
        log_level: :error,
        on_diagnostic: fn diagnostic ->
          if diagnostic.level == :error, do: send(parent, {ref, :diagnostic, diagnostic.code})
        end
      )

    # Every module the case describes is read before any is added, so one the runner
    # cannot build fails the case here rather than inside an evaluation.
    modules =
      test_case
      |> Map.get("modules", [])
      |> Enum.with_index()
      |> Enum.map(fn {spec, index} -> module_of(spec, index) end)

    Enum.each(modules, &Featurevisor.add_module(f, &1))

    keys = test_case["observeContext"] || []

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "recorder",
      after_evaluation: fn evaluation, _options ->
        send(parent, {ref, :after, %{"type" => text(evaluation.type), "key" => evaluation.key}})
        evaluation
      end,
      observe_evaluation: fn evaluation, options ->
        send(parent, {ref, :observed, observed(evaluation, options, keys)})
      end
    })

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "package",
      setup: fn api -> send(parent, {ref, :api, api}) end
    })

    assert_received {^ref, :api, api}

    for call <- test_case["calls"] do
      value = call(f, api, call)

      if Map.has_key?(call, "value"),
        do: assert(json(value) == call["value"], "#{call["method"]} #{inspect(call["args"])}")
    end

    Featurevisor.close(f)
    {collect(ref, :observed), collect(ref, :after), collect(ref, :diagnostic)}
  end

  # What a module of the fixture may describe, by hook. Anything else fails the case, since
  # a module the runner would build without it is not the module the case means.
  @known %{
    "beforeEvaluation" => ["context", "throwFor", "featureKey"],
    "afterEvaluation" => ["type", "set", "throwFor"],
    "bucketKey" => ["throws"],
    "observeEvaluation" => ["throws"]
  }

  defp known!(spec) do
    for {hook, fields} <- spec do
      allowed = Map.get(@known, hook) || flunk("the runner cannot build a module with #{hook}")
      unknown = Map.keys(fields) -- allowed
      if unknown != [], do: flunk("the runner cannot build #{hook} with #{inspect(unknown)}")
    end
  end

  # A module that behaves as the fixture describes it.
  defp module_of(spec, index) do
    known!(spec)
    module = %Featurevisor.Module{name: "case-module-#{index}"}

    module =
      case spec["beforeEvaluation"] do
        nil ->
          module

        before ->
          %{
            module
            | before_evaluation: fn options ->
                throw_for = before["throwFor"]
                key = options[:feature_key] || options[:key] || options[:variable_key]

                if throw_for && text(options.type) == throw_for["type"] &&
                     key == throw_for["key"],
                   do: raise("module failed")

                options =
                  case before["context"] do
                    nil -> options
                    added -> Map.update!(options, :context, &Map.merge(&1, added))
                  end

                # The feature to evaluate instead, for a feature key it names.
                case (before["featureKey"] || %{})[options[:feature_key]] do
                  nil -> options
                  redirected -> %{options | feature_key: redirected}
                end
              end
          }
      end

    module =
      case spec["afterEvaluation"] do
        nil ->
          module

        after_spec ->
          set = after_spec["set"]
          throw_for = after_spec["throwFor"]

          fields =
            Enum.map(set || %{}, fn {field, value} -> {field_of(field), value} end)

          %{
            module
            | after_evaluation: fn evaluation, _options ->
                if throw_for && text(evaluation.type) == throw_for["type"] &&
                     evaluation.key == throw_for["key"],
                   do: raise("module failed")

                if set && text(evaluation.type) == after_spec["type"],
                  do: struct!(evaluation, fields),
                  else: evaluation
              end
          }
      end

    module =
      case spec["bucketKey"] do
        nil -> module
        %{"throws" => true} -> %{module | bucket_key: fn _options -> raise "bucketKey failed" end}
        other -> flunk("the runner cannot build bucketKey #{inspect(other)}")
      end

    case spec["observeEvaluation"] do
      %{"throws" => true} ->
        %{module | observe_evaluation: fn _evaluation, _options -> raise "observer failed" end}

      nil ->
        module

      other ->
        flunk("the runner cannot build observeEvaluation #{inspect(other)}")
    end
  end

  # The evaluation's field for a name the fixture sets, as JSON writes it.
  defp field_of("enabled"), do: :enabled
  defp field_of("reason"), do: :reason
  defp field_of(field), do: flunk("the runner cannot set #{inspect(field)} on an evaluation")

  # The envelope, the getter's value or the package's details, and the context values asked for.
  defp observed(evaluation, options, keys) do
    value =
      case evaluation.type do
        :flag -> evaluation.enabled
        :variation -> evaluation.variation_value || (evaluation.variation || %{})["value"]
        :variable -> evaluation.variable_value
        _package -> evaluation.details
      end

    record = %{
      "type" => text(evaluation.type),
      "key" => evaluation.key,
      "source" => text(options.source),
      "reason" => text(evaluation.reason)
    }

    record = if is_nil(value), do: record, else: Map.put(record, "value", json(value))

    if keys == [],
      do: record,
      else: Map.put(record, "context", Map.new(keys, &{&1, options.context[&1]}))
  end

  defp call(f, _api, %{"method" => "setDatafile", "revision" => revision}),
    do: Featurevisor.set_datafile(f, Map.put(@fixture["datafile"], "revision", revision), true)

  defp call(_f, api, %{"method" => "evaluate", "entry" => entry}) do
    request = %{type: entry["type"], key: entry["key"]}

    evaluation =
      api.evaluate.(request, fn scope ->
        match = &Featurevisor.PackageEvaluationScope.match_conditions(scope, &1)

        matched =
          if entry["catch"] do
            # The callback catches, and still cannot answer in part.
            matched = attempt(fn -> match.(entry["conditions"]) end)
            # Every condition after a failure fails too.
            if Map.has_key?(entry, "then"), do: attempt(fn -> match.(entry["then"]) end)
            matched
          else
            match.(entry["conditions"])
          end

        details = %{"matched" => matched}

        details =
          case scope.context["region"] do
            nil -> details
            region -> Map.put(details, "region", region)
          end

        %{reason: "answered", details: details}
      end)

    value = %{
      "type" => evaluation.type,
      "key" => evaluation.key,
      "reason" => text(evaluation.reason)
    }

    if evaluation.reason == :error,
      do: value,
      else: Map.put(value, "details", evaluation.details)
  end

  defp call(_f, api, %{"method" => "read", "entry" => entry}) do
    api.read.(%{type: entry["type"], key: entry["key"]}, fn scope ->
      Featurevisor.PackageEvaluationScope.match_conditions(scope, entry["conditions"])
    end)
  end

  defp call(f, _api, %{"method" => method} = call) do
    args = call["args"] || []
    options = options_of(call["options"])

    case call["child"] do
      nil -> getter(Featurevisor, f, method, args, options)
      context -> getter(Featurevisor.Child, Featurevisor.spawn(f, context), method, args, options)
    end
  end

  # A call's getter options, as the SDK reads them. Only the two defaults appear.
  defp options_of(nil), do: nil

  defp options_of(options) do
    Map.new(options, fn
      {"defaultVariationValue", value} -> {:default_variation_value, value}
      {"defaultVariableValue", value} -> {:default_variable_value, value}
      {name, _} -> flunk("the runner cannot pass the option #{inspect(name)}")
    end)
  end

  # A getter's options come after its keys and its context, an empty one when args give none.
  defp getter(target, f, "isEnabled", [key], nil), do: target.enabled?(f, key)

  defp getter(target, f, "getVariation", [key], nil), do: target.get_variation(f, key)

  defp getter(target, f, "getVariation", [key], options),
    do: target.get_variation(f, key, %{}, options)

  defp getter(target, f, "getVariable", [key], nil), do: target.get_global_variable(f, key)

  defp getter(target, f, "getVariable", [key], options),
    do: target.get_global_variable(f, key, %{}, options)

  defp getter(target, f, "getVariable", [feature, variable], nil),
    do: target.get_variable(f, feature, variable)

  defp getter(target, f, "getVariable", [feature, variable], options),
    do: target.get_variable(f, feature, variable, %{}, options)

  defp getter(target, f, "getFeatureEvaluations", [context, keys], nil),
    do: target.get_feature_evaluations(f, context, keys)

  defp getter(target, f, "getVariableEvaluations", [context, keys], nil),
    do: target.get_global_variable_evaluations(f, context, keys)

  defp attempt(fun) do
    fun.()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp collect(ref, tag) do
    receive do
      {^ref, ^tag, value} -> [value | collect(ref, tag)]
    after
      0 -> []
    end
  end

  defp text(value) when is_atom(value), do: Atom.to_string(value)
  defp text(value), do: value

  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()
end
