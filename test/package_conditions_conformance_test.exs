defmodule Featurevisor.PackageConditionsConformanceTest do
  # Runs conformance/sdk-package-conditions.json: conditions in a package evaluation, as packages answer them.
  use ExUnit.Case, async: true

  @fixture "conformance/sdk-package-conditions.json" |> File.read!() |> Jason.decode!()

  test "is the version this runner knows" do
    assert @fixture["kind"] == "featurevisor.sdk-package-conditions"
    assert @fixture["schemaVersion"] == 1
    assert @fixture["cases"] != []
  end

  test "every case" do
    parent = self()

    for test_case <- @fixture["cases"] do
      # Any warning or error other than an unknown construct failed the case for another reason.
      f =
        Featurevisor.create_featurevisor(
          datafile: @fixture["datafile"],
          context: @fixture["context"],
          log_level: :warn,
          on_diagnostic: fn diagnostic ->
            if diagnostic.code != "condition_unsupported",
              do: send(parent, {:other, test_case["name"], diagnostic.code})
          end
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
        setup: fn api -> send(parent, {:api, api}) end
      })

      assert_receive {:api, api}

      readers =
        case Map.fetch(test_case, "input") do
          # An absent key reads as nothing, which differs from null.
          {:ok, input} -> %{"input" => fn path -> Map.fetch(input, path) end}
          :error -> %{}
        end

      request = %{type: "schema", key: "subject", context: test_case["context"] || %{}}

      # As written, and as JSON text, which Core writes and the check per text and set
      # of reader names serves. Conditions already written as text, or a segment key,
      # are passed as they are.
      conditions = test_case["conditions"]
      text = if is_binary(conditions), do: conditions, else: Jason.encode!(conditions)

      for {form, conditions} <- [{"as written", conditions}, {"as text", text}],
          # Twice, so a cached answer is the answer, each in a package evaluation as a package makes one.
          _ <- 1..2 do
        matched =
          api.evaluate.(request, fn scope ->
            Featurevisor.PackageEvaluationScope.match_conditions(scope, conditions, readers)
          end)

        assert matched == test_case["expected"], "#{test_case["name"]} #{form}"
      end

      Featurevisor.close(f)
      refute_received {:other, _name, _code}
    end
  end
end
