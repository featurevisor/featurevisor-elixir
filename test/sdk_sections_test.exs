defmodule Featurevisor.SDKSectionsTest do
  # Runs conformance/sdk-sections.json: sections change no evaluation, and modules read them by entry.
  use ExUnit.Case, async: true

  @fixture "conformance/sdk-sections.json" |> File.read!() |> Jason.decode!()

  test "is the version this runner knows" do
    assert @fixture["kind"] == "featurevisor.sdk-sections"
    assert @fixture["schemaVersion"] == 1
  end

  defp input(datafile, _json) when is_binary(datafile), do: datafile
  defp input(datafile, true), do: Jason.encode!(datafile)
  defp input(datafile, false), do: datafile

  test "sections change no evaluation" do
    for test_case <- @fixture["evaluationCases"], json <- [true, false] do
      f =
        Featurevisor.create_featurevisor(
          datafile: input(test_case["datafile"], json),
          context: test_case["context"] || %{},
          log_level: :fatal
        )

      for _ <- 1..2, result <- test_case["results"] do
        actual =
          case {result["method"], result["args"]} do
            {"isEnabled", [feature]} ->
              Featurevisor.enabled?(f, feature)

            {"getVariation", [feature]} ->
              Featurevisor.get_variation(f, feature)

            {"getVariable", [variable]} ->
              Featurevisor.get_global_variable(f, variable)

            {"getVariable", [feature, variable]} ->
              Featurevisor.get_variable(f, feature, variable)
          end

        assert actual == result["value"],
               "#{test_case["name"]}: #{result["method"]} #{inspect(result["args"])}"
      end

      Featurevisor.close(f)
    end
  end

  defp setup_api(f) do
    parent = self()

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "sections",
      setup: fn api -> send(parent, {:api, api}) end
    })

    assert_receive {:api, api}
    api
  end

  test "sections are carried through merge and replace" do
    for test_case <- @fixture["carriageCases"], json <- [true, false] do
      label = "#{test_case["name"]} (#{if json, do: "JSON text", else: "maps"})"

      f =
        Featurevisor.create_featurevisor(
          datafile: input(test_case["initial"]["datafile"], json),
          log_level: :fatal
        )

      api = setup_api(f)
      parent = self()
      Featurevisor.on(f, :datafile_set, fn details -> send(parent, {:datafile_set, details}) end)

      check = fn expected, details ->
        if Map.has_key?(expected, "sections") do
          assert Map.new(details.sections, fn {name, keys} -> {name, Enum.sort(keys)} end) ==
                   Map.new(expected["sections"], fn {name, keys} -> {name, Enum.sort(keys)} end),
                 "#{label}: sections"
        end

        for {section, keys} <- expected["entryKeys"] || %{} do
          assert api.get_entry_keys.(section) == Enum.sort(keys),
                 "#{label}: entry keys of #{section}"
        end

        for entry <- expected["entries"] || [] do
          assert api.get_entry.(entry["section"], entry["key"]) == entry["value"],
                 "#{label}: #{inspect(entry)}"
        end
      end

      check.(test_case["expectInitial"], nil)

      for operation <- test_case["operations"] do
        assert operation["action"] == "setDatafile"

        assert Featurevisor.set_datafile(
                 f,
                 input(operation["datafile"], json),
                 operation["replace"]
               )

        assert_receive {:datafile_set, details}
        check.(operation["expect"], details)
      end

      Featurevisor.close(f)
    end
  end

  test "a merge that gives a section a value that is not an object removes its entries" do
    f =
      Featurevisor.create_featurevisor(
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "segments" => %{},
          "features" => %{},
          "schemas" => %{"signUp" => %{"hash" => "s1"}}
        },
        log_level: :fatal
      )

    api = setup_api(f)
    assert api.get_entry_keys.("schemas") == ["signUp"]

    Featurevisor.set_datafile(f, %{
      "schemaVersion" => "4",
      "revision" => "2",
      "segments" => %{},
      "features" => %{},
      "schemas" => "gone"
    })

    assert api.get_entry_keys.("schemas") == []
    assert api.get_entry.("schemas", "signUp") == nil
    # A later merge gives it entries again.
    Featurevisor.set_datafile(f, %{
      "schemaVersion" => "4",
      "revision" => "3",
      "segments" => %{},
      "features" => %{},
      "schemas" => %{"address" => %{"hash" => "a1"}}
    })

    assert api.get_entry_keys.("schemas") == ["address"]
    assert api.get_entry.("features", "anything") == nil
    Featurevisor.close(f)
  end
end
