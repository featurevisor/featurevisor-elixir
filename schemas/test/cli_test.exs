defmodule FeaturevisorSchemas.CLITest do
  # What the featurevisor CLI says of schema specs, which validate their values with this package.
  use ExUnit.Case, async: false

  test "schema specs fail a path that names no field and walk the rows of a list" do
    text = %{"type" => "string"}

    age = %{"type" => "integer", "excluded" => true}
    guest = %{"type" => "object", "properties" => %{"kind" => text, "age" => age}}

    child = %{
      "key" => "child",
      "conditions" => [%{"input" => "kind", "operator" => "equals", "value" => "child"}],
      "operations" => [
        %{"op" => "set", "path" => ["properties", "age", "excluded"], "value" => false}
      ]
    }

    payment = fn method, field ->
      %{"type" => "object", "properties" => %{"method" => %{"const" => method}, field => text}}
    end

    schemas = %{
      "order" => %{
        "hash" => "order-1",
        "type" => "object",
        "properties" => %{
          "name" => text,
          "items" => %{
            "type" => "array",
            "items" => %{"type" => "object", "properties" => %{"note" => text}}
          },
          "labels" => %{"type" => "object", "additionalProperties" => text},
          "extras" => %{"type" => "object", "additionalProperties" => true},
          "payment" => %{
            "type" => "object",
            "oneOf" => [payment.("card", "cardToken"), payment.("bank", "iban")]
          }
        }
      },
      "booking" => %{
        "hash" => "booking-1",
        "type" => "object",
        "properties" => %{
          "code" => %{"type" => "string", "excluded" => true},
          "guests" => %{"type" => "array", "items" => guest}
        }
      },
      "guests" => %{
        "hash" => "guests-1",
        "type" => "array",
        "items" => Map.put(guest, "mutations", [child])
      }
    }

    datafile = %{
      "schemaVersion" => "4",
      "revision" => "schemas",
      "segments" => %{},
      "features" => %{},
      "variables" => %{},
      "schemas" => schemas
    }

    order = %{
      "name" => "Ada",
      "extras" => %{"colour" => "red"},
      "payment" => %{"method" => "card"}
    }

    constraints = fn paths ->
      %{
        "value" => order,
        "expectedConstraints" => Enum.map(paths, &%{"path" => &1, "required" => false})
      }
    end

    named = [
      [],
      ["name"],
      ["items", 7, "note"],
      ["labels", "any"],
      ["extras", "colour"],
      ["payment", "cardToken"],
      ["payment", "iban"]
    ]

    unnamed = [
      ["nmae"],
      ["items", 7, "nte"],
      ["name", 0],
      ["name", "first"],
      ["items", "note"],
      ["extras", "size"],
      ["payment", "nope"]
    ]

    guests = fn value, excluded -> %{"value" => value, "expectedExcluded" => excluded} end

    spec = fn key, schema, assertions ->
      cases =
        Enum.with_index(assertions, fn assertion, at ->
          Map.put(assertion, "_case", %{
            "id" => "#{key}##{at}",
            "assertionIndex" => at,
            "matrixValues" => %{}
          })
        end)

      metadata = %{"source" => key, "entityType" => "schema", "set" => "staging"}
      %{"key" => key, "schema" => schema, "assertions" => cases, "_test" => metadata}
    end

    tests = [
      spec.("schemas/named.spec", "order", [constraints.(named)]),
      spec.("schemas/unnamed.spec", "order", [constraints.(unnamed)]),
      spec.("schemas/guests.spec", "guests", [
        guests.([%{"kind" => "child", "age" => 7}, %{"kind" => "adult"}], [[1, "age"]]),
        guests.([%{"kind" => "adult"}], [])
      ]),
      # An object holding a list, whose rows are walked too.
      spec.("schemas/booking.spec", "booking", [
        guests.(%{"guests" => [%{"kind" => "adult"}]}, [["code"], ["guests", 0, "age"]])
      ])
    ]

    directory =
      Path.join(
        System.tmp_dir!(),
        "featurevisor-elixir-schema-cli-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(directory)
    npx = Path.join(directory, "npx")

    File.write!(
      npx,
      """
      #!/usr/bin/env python3
      import json, os, sys
      args = sys.argv[2:]
      if args == ["config", "--json"]: value = {"environments": False}
      elif args[:2] in (["list", "--targets"], ["list", "--segments"]): value = []
      elif args[:2] == ["list", "--tests"]:
          value = {"kind": "featurevisor.test-execution", "schemaVersion": 1, "tests": json.loads(os.environ["FAKE_TESTS"])}
      elif args and args[0] == "build": value = json.loads(os.environ["FAKE_DATAFILE"])
      else: raise SystemExit("unexpected arguments: " + repr(args))
      print(json.dumps(value))
      """
    )

    File.chmod!(npx, 0o755)

    try do
      # The CLI with the schemas package, as a project that depends on it runs it.
      {output, status} =
        System.cmd(
          "mix",
          [
            "run",
            "--no-compile",
            "--no-deps-check",
            "-e",
            "Featurevisor.CLI.main(System.argv())",
            "--",
            "test",
            "--projectDirectoryPath=#{directory}",
            "--set=staging",
            "--entityType=schema",
            "--onlyFailures"
          ],
          cd: Path.expand("..", __DIR__),
          env: [
            {"MIX_ENV", "test"},
            {"PATH", directory <> ":" <> System.get_env("PATH")},
            {"FAKE_DATAFILE", Jason.encode!(datafile)},
            {"FAKE_TESTS", Jason.encode!(tests)}
          ],
          stderr_to_stdout: true
        )

      assert status == 1, output
      assert output =~ "Total cases: 3 passed, 2 failed"
      for path <- unnamed, do: assert(output =~ Jason.encode!(path) <> " names no field")
      assert length(String.split(output, "names no field")) == length(unnamed) + 1
      assert output =~ ~s(unexpected: [0,"age"])
      refute output =~ ~s(unexpected: [1,"age"])
    after
      File.rm_rf!(directory)
    end
  end
end
