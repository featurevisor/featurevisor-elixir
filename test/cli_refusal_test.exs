defmodule Featurevisor.CLIRefusalTest do
  # A spec lint refuses carries `_test.refusal` in the execution protocol, and the runner fails
  # every one of its cases with one error for each refusal, even where the spec would pass, and
  # runs the others as usual.
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  @moduletag skip: match?({:win32, _}, :os.type())

  defp spec(key, source, extra \\ %{}) do
    %{
      "key" => key,
      "segment" => "all",
      "_test" => Map.merge(%{"source" => source, "entityType" => "segment", "set" => nil}, extra),
      "assertions" => [
        %{
          "description" => "The ${{ row.plan }} plan",
          "expectedToMatch" => true,
          "_case" => %{
            "id" => key,
            "assertionIndex" => 0,
            "matrixIndex" => nil,
            "matrixValues" => %{}
          }
        }
      ]
    }
  end

  test "fails a refused spec's cases with each refusal, and runs the others" do
    directory =
      Path.join(System.tmp_dir!(), "featurevisor-refusal-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    npx = Path.join(directory, "npx")

    File.write!(npx, """
    #!/usr/bin/env python3
    import json, sys
    with open("fixture.json", encoding="utf-8") as source:
        fixture = json.load(source)
    args = sys.argv[2:]
    if args[0] == "config": value = {"sets": False, "environments": False}
    elif "--targets" in args: value = []
    elif "--segments" in args: value = [{"key": "all", "conditions": "*"}]
    elif "--tests" in args:
        value = {"kind": "featurevisor.test-execution", "schemaVersion": 1, "tests": fixture["tests"]}
    elif args[0] == "build": value = fixture["datafile"]
    else: raise SystemExit("unexpected arguments: " + repr(args))
    print(json.dumps(value))
    """)

    File.chmod!(npx, 0o755)
    path = System.fetch_env!("PATH")
    System.put_env("PATH", directory <> ":" <> path)

    on_exit(fn ->
      System.put_env("PATH", path)
      File.rm_rf!(directory)
    end)

    refusal = [
      %{
        "path" => ["assertions", 0, "description"],
        "message" => "Unknown matrix value \"row.plan\""
      },
      %{"path" => [], "message" => "The spec is refused"}
    ]

    # The first case has refusals of its own, and the second none, so it has the spec's.
    refused = spec("refused", "tests/segments/paidMatrix.spec.yml", %{"refusal" => refusal})

    own = [
      %{
        "path" => ["assertions", 0, "description"],
        "message" => "Unknown matrix value \"row.plan\""
      }
    ]

    refused =
      refused
      |> put_in(["assertions", Access.at(0), "_case", "refusal"], own)
      |> update_in(["assertions"], fn [first] ->
        [
          first,
          put_in(first, ["_case", "id"], "second")
          |> update_in(["_case"], &Map.delete(&1, "refusal"))
        ]
      end)

    tests = [
      refused,
      put_in(
        spec("fine", "tests/segments/fine.spec.yml"),
        ["assertions", Access.at(0), "description"],
        "All"
      )
    ]

    datafile = %{"schemaVersion" => "2", "revision" => "1", "segments" => %{}, "features" => %{}}

    File.write!(
      Path.join(directory, "fixture.json"),
      Jason.encode!(%{"tests" => tests, "datafile" => datafile})
    )

    output =
      capture_io(fn ->
        assert {:error, _} =
                 Featurevisor.CLI.execute([
                   "test",
                   "--json",
                   "--projectDirectoryPath=#{directory}"
                 ])
      end)

    report = Jason.decode!(output)
    assert report["passed"] == false
    assert report["summary"]["entityAssertions"] == %{"failed" => 2, "passed" => 1}

    refused =
      Enum.find(report["results"], &(&1["source"] == "tests/segments/paidMatrix.spec.yml"))

    assert refused["passed"] == false

    [first, second] = refused["cases"]

    # A case has the refusals of its own, and the spec's where it has none.
    assert Enum.map(first["errors"], & &1["message"]) == [
             "tests/segments/paidMatrix.spec.yml, assertions.0.description: Unknown matrix value \"row.plan\""
           ]

    assert Enum.map(second["errors"], & &1["message"]) == [
             "tests/segments/paidMatrix.spec.yml, assertions.0.description: Unknown matrix value \"row.plan\"",
             "tests/segments/paidMatrix.spec.yml: The spec is refused"
           ]

    fine = Enum.find(report["results"], &(&1["source"] == "tests/segments/fine.spec.yml"))
    assert fine["passed"] == true
  end
end
