defmodule Featurevisor.PackageConditionsConformanceTest do
  # Runs conformance/sdk-package-conditions.json: match_conditions with readers, as packages call it.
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
      f =
        Featurevisor.create_featurevisor(
          datafile: @fixture["datafile"],
          context: @fixture["context"],
          log_level: :fatal
        )

      Featurevisor.add_module(f, %Featurevisor.Module{
        name: "package",
        setup: fn api -> send(parent, {:api, api}) end
      })

      assert_receive {:api, api}

      options =
        case Map.fetch(test_case, "input") do
          # An absent key reads as nothing, which differs from null.
          {:ok, input} -> %{readers: %{"input" => fn path -> Map.fetch(input, path) end}}
          :error -> %{}
        end

      # Twice, so a cached answer is the answer.
      for _ <- 1..2 do
        assert api.match_conditions.(
                 test_case["conditions"],
                 test_case["context"] || %{},
                 options
               ) ==
                 test_case["expected"],
               test_case["name"]
      end

      Featurevisor.close(f)
    end
  end
end
