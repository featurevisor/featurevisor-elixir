defmodule Featurevisor.PackageConditionsConformanceTest do
  # Runs conformance/sdk-package-conditions.json: conditions in a package evaluation, as packages answer them.
  use ExUnit.Case, async: true

  @fixture "conformance/sdk-package-conditions.json" |> File.read!() |> Jason.decode!()

  test "is the version this runner knows" do
    assert @fixture["kind"] == "featurevisor.sdk-package-conditions"
    assert @fixture["schemaVersion"] == 3
    assert @fixture["cases"] != []

    names = Enum.map(@fixture["cases"], & &1["name"])
    assert length(Enum.uniq(names)) == length(names)
  end

  for test_case <- @fixture["cases"] do
    @test_case test_case
    test @test_case["name"] do
      conditions = @test_case["conditions"]
      run(@test_case, conditions)

      # Conditions written as objects answer the same as the JSON text Core would write for them,
      # with a fresh instance, so each form reports what it reports on its own. Text and segment
      # keys are passed as they are, and calls change an object, so they run as written alone.
      if is_nil(@test_case["calls"]) and (is_map(conditions) or is_list(conditions)),
        do: run(@test_case, Jason.encode!(conditions))
    end
  end

  for read <- @fixture["reads"] do
    @read read
    test "reads #{@read["name"]}" do
      parent = self()
      ref = make_ref()

      f =
        Featurevisor.create_featurevisor(
          datafile: @fixture["datafile"],
          context: @fixture["context"],
          log_level: :warn,
          on_diagnostic: &send(parent, {ref, &1})
        )

      case @read["module"] do
        %{"context" => added} ->
          Featurevisor.add_module(f, %Featurevisor.Module{
            name: "context",
            before_evaluation: fn options ->
              Map.update!(options, :context, &Map.merge(&1, added))
            end
          })

        nil ->
          :ok
      end

      Featurevisor.add_module(f, %Featurevisor.Module{
        name: "package",
        setup: fn api -> send(parent, {:api, ref, api}) end
      })

      assert_receive {:api, ^ref, api}
      request = %{type: "schema", key: "subject", context: @read["context"] || %{}}

      read = fn ->
        api.read.(request, &Featurevisor.PackageEvaluationScope.read(&1, @read["source"]))
      end

      value = read.()
      codes = for {^ref, diagnostic} <- drain(), do: diagnostic.code
      assert codes == (@read["diagnostics"] || [])

      if @read["missing"],
        do: assert(value == :error),
        else: assert(value == {:ok, @read["expected"]})

      assert read.() == value
      Featurevisor.close(f)
    end
  end

  defp drain do
    receive do
      message -> [message | drain()]
    after
      0 -> []
    end
  end

  defp run(test_case, given) do
    parent = self()
    ref = make_ref()

    # Diagnostics are reported in the calling process, so the mailbox holds every one a call made.
    # Any warning or error other than an unknown construct failed the case for another reason.
    f =
      Featurevisor.create_featurevisor(
        datafile: @fixture["datafile"],
        context: @fixture["context"],
        log_level: :warn,
        on_diagnostic: &send(parent, {ref, &1})
      )

    case test_case["module"] do
      %{"context" => added} ->
        # A module whose before_evaluation merges this context over every evaluation's.
        Featurevisor.add_module(f, %Featurevisor.Module{
          name: "context",
          before_evaluation: fn options ->
            Map.update!(options, :context, &Map.merge(&1, added))
          end
        })

      nil ->
        :ok
    end

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "package",
      setup: fn api -> send(parent, {:api, ref, api}) end
    })

    assert_receive {:api, ^ref, api}
    match = fn conditions, key, names -> match(api, test_case, conditions, key, names) end
    default_names = if Map.has_key?(test_case, "input"), do: ["input"], else: []

    case test_case["calls"] do
      nil ->
        # Twice, so a cached answer is the answer, each in a package evaluation as a package makes one.
        for attempt <- 1..2 do
          assert match.(given, "subject", default_names) == test_case["expected"],
                 "attempt #{attempt} with #{inspect(given)}"
        end

        assert reports(ref) == (test_case["reports"] || [])

      calls ->
        # One conditions value the package keeps and changes. Elixir maps are values, so a
        # package changing its conditions builds the changed map and passes it, as here.
        _last =
          calls
          |> Enum.with_index()
          |> Enum.reduce(test_case["conditions"], fn {call, index}, conditions ->
            conditions = patch(conditions, call["patch"] || [])

            answer =
              match.(conditions, call["key"] || "subject", call["readers"] || default_names)

            assert answer == call["expected"], "call #{index} with #{inspect(conditions)}"
            assert reports(ref) == (call["reports"] || []), "call #{index}"
            conditions
          end)
    end

    Featurevisor.close(f)
  end

  # Readers named in the call, each reading the case's input. An absent key reads as nothing,
  # which differs from null. Readers are a map here, and an Elixir map keeps no order of its
  # own (small maps sort their keys), so the order the fixture lists them in cannot be passed.
  # The SDK keys its check by the names apart from their order.
  defp match(api, test_case, conditions, key, names) do
    input = test_case["input"] || %{}
    read = fn path -> Map.fetch(input, path) end
    readers = Map.new(names, &{&1, read})
    request = %{type: "schema", key: key, context: test_case["context"] || %{}}

    api.read.(request, fn scope ->
      Featurevisor.PackageEvaluationScope.match_conditions(scope, conditions, readers)
    end)
  end

  # What was reported since the last look, as entityType and entityKey, in order. Any other
  # diagnostic at warn or above fails the case.
  defp reports(ref) do
    receive do
      {^ref, %{code: "condition_unsupported"} = diagnostic} ->
        details = diagnostic.details |> Jason.encode!() |> Jason.decode!()
        report = Map.take(details, ["entityType", "entityKey"])
        [report | reports(ref)]

      {^ref, diagnostic} ->
        flunk("unexpected #{diagnostic.code}: #{inspect(diagnostic.details)}")
    after
      0 -> []
    end
  end

  defp patch(conditions, patches) do
    Enum.reduce(patches, conditions, fn %{"path" => path, "value" => value}, acc ->
      put_at(acc, path, value)
    end)
  end

  # Sets a value at a path of map keys and list indexes, building each changed level anew.
  defp put_at(_container, [], value), do: value

  defp put_at(container, [step | rest], value) when is_list(container) and is_integer(step),
    do: List.replace_at(container, step, put_at(Enum.at(container, step), rest, value))

  defp put_at(container, [step | rest], value) when is_map(container),
    do: Map.put(container, step, put_at(Map.get(container, step), rest, value))
end
