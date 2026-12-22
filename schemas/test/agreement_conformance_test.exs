defmodule FeaturevisorSchemas.AgreementConformanceTest do
  # Runs conformance/schemas-agreement.json: random schemas and values with the answers of the
  # JavaScript package. Point FEATUREVISOR_SCHEMAS_AGREEMENT at a longer file, from
  # scripts/generate-schemas-agreement-conformance.mjs, to run it instead.
  use ExUnit.Case, async: true

  # A longer file takes minutes.
  @moduletag timeout: :infinity

  alias FeaturevisorSchemas.{FieldConstraints, Handle}

  @committed Path.expand("../../conformance/schemas-agreement.json", __DIR__)
  @external_resource @committed

  defp fixture do
    (System.get_env("FEATUREVISOR_SCHEMAS_AGREEMENT") || @committed)
    |> File.read!()
    |> Jason.decode!()
  end

  # JSON text with keys sorted and numbers by value, so values compare by what they mean.
  defp canonical(value) when is_map(value),
    do:
      "{" <>
        (value
         |> Enum.sort_by(&elem(&1, 0))
         |> Enum.map_join(",", fn {k, v} -> Jason.encode!(k) <> ":" <> canonical(v) end)) <> "}"

  defp canonical(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical/1) <> "]"

  defp canonical(value) when is_number(value), do: inspect(value / 1)
  defp canonical(value), do: Jason.encode!(value)

  defp constraints_map(%FieldConstraints{} = value) do
    %{
      "required" => value.required || nil,
      "minLength" => value.min_length,
      "maxLength" => value.max_length,
      "min" => value.min,
      "max" => value.max,
      "step" => value.step,
      "multiple" => value.multiple || nil,
      "minItems" => value.min_items,
      "maxItems" => value.max_items
    }
    |> Map.reject(fn {_key, item} -> is_nil(item) end)
  end

  defp issue(issue) do
    base = %{
      "code" => issue.code,
      "path" => issue.path,
      "params" => issue.params,
      "message" => issue.message,
      "schema" => issue.schema
    }

    if issue.mutation, do: Map.put(base, "mutation", issue.mutation), else: base
  end

  test "is the fixture this runner reads" do
    fixture = fixture()
    assert fixture["kind"] == "featurevisor.schemas-agreement"
    assert fixture["schemaVersion"] == 1
    assert fixture["cases"] != []
  end

  # Notes a difference, so a run says every case that differs, not the first.
  defp compare(actual, wanted, label) do
    if actual != wanted do
      Process.put(
        :differences,
        [{label, actual, wanted} | Process.get(:differences, [])]
      )
    end
  end

  test "random schemas and values answer as JavaScript does" do
    Process.put(:differences, [])

    for {test_case, index} <- Enum.with_index(fixture()["cases"]) do
      datafile = %{
        "schemaVersion" => "4",
        "revision" => "1",
        "segments" => %{},
        "features" => %{},
        "variables" => %{},
        "schemas" => test_case["schemas"]
      }

      f =
        Featurevisor.create_featurevisor(datafile: Jason.encode!(datafile), log_level: :fatal)

      handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("form")

      compare(
        Enum.sort(Handle.reads(handle)),
        Enum.sort(test_case["reads"]),
        "case #{index} reads"
      )

      for {expected, position} <- Enum.with_index(test_case["values"]) do
        where = "case #{index} value #{position}"
        result = Handle.validate(handle, expected["value"])

        issues =
          case result,
            do: (
              {:error, issues} -> issues
              _ -> []
            )

        actual = issues |> Enum.map(&canonical(issue(&1))) |> Enum.sort()

        wanted =
          expected["issues"]
          |> Enum.map(&canonical(Map.put(&1, "schema", "form")))
          |> Enum.sort()

        compare(actual, wanted, "#{where} issues")

        with {:ok, value} <- result do
          compare(canonical(value), canonical(expected["validated"]), "#{where} validated")
        end

        view = Handle.with_input(handle, expected["value"])

        compare(
          canonical(Handle.payload(view)),
          canonical(expected["payload"]),
          "#{where} payload"
        )

        progress = Handle.progress(view)

        # In order: the order is part of what is answered.
        compare(progress.required, expected["progress"]["required"], "#{where} progress required")
        compare(progress.missing, expected["progress"]["missing"], "#{where} progress missing")

        compare(
          canonical(Handle.starting_values(handle, expected["value"])),
          canonical(expected["startingValues"]),
          "#{where} starting values"
        )

        for {path, wanted} <- expected["fields"] do
          field = Handle.field(view, path)

          {constraints, options} =
            if Handle.render_as(field) == "object" do
              {Map.new(Handle.field_constraints(field), fn {key, value} ->
                 {key, constraints_map(value)}
               end),
               Map.new(Handle.field_options(field), fn {key, list} ->
                 {key, Enum.map(list, & &1.fields)}
               end)}
            else
              {constraints_map(Handle.constraints(field)),
               Enum.map(Handle.options(field), & &1.fields)}
            end

          compare(
            canonical(constraints),
            canonical(wanted["constraints"]),
            "#{where} #{path} constraints"
          )

          compare(canonical(options), canonical(wanted["options"]), "#{where} #{path} options")
          compare(Handle.render_as(field), wanted["renderAs"], "#{where} #{path} renderAs")
          compare(Handle.excluded?(field), wanted["excluded"], "#{where} #{path} excluded")

          compare(
            Enum.sort(Handle.dependents(view, path)),
            Enum.sort(wanted["dependents"]),
            "#{where} #{path} dependents"
          )
        end
      end

      Featurevisor.close(f)
    end

    differences = Process.get(:differences) |> Enum.reverse()

    assert differences == [],
           "#{length(differences)} differ, the first:\n" <>
             Enum.map_join(Enum.take(differences, 5), "\n", fn {label, actual, wanted} ->
               "#{label}\n  actual: #{inspect(actual, limit: 40)}\n  wanted: #{inspect(wanted, limit: 40)}"
             end)
  end
end
