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

  # Issues as the fixture records them, without their schema, in a fixed order.
  defp recorded(issues),
    do: issues |> Enum.map(&canonical(Map.delete(issue(&1), "schema"))) |> Enum.sort()

  defp sorted(list), do: list |> Enum.map(&canonical/1) |> Enum.sort()

  defp issues_of({:error, issues}), do: issues
  defp issues_of({:ok, _value}), do: []

  defp flat(%{"formErrors" => form, "fieldErrors" => fields}),
    do: {sorted(form), Map.new(fields, fn {name, messages} -> {name, sorted(messages)} end)}

  # Each path cut at the first key the handle does not list, repeats dropped. Issues past such a
  # key have no order of their own, so they keep the order validation found them in, which
  # differs from one platform to another.
  defp ranked(handle, paths) do
    paths
    |> Enum.map(fn path ->
      path
      |> Enum.reduce_while({handle, []}, fn
        step, {at, place} when is_integer(step) ->
          {:cont, {Handle.field(at, Integer.to_string(step)), [step | place]}}

        name, {at, place} ->
          case Enum.find(Handle.fields(at), &(Handle.name(&1) == name)) do
            nil -> {:halt, {at, ["past" | place]}}
            field -> {:cont, {field, [name | place]}}
          end
      end)
      |> elem(1)
      |> Enum.reverse()
    end)
    |> Enum.dedup()
  end

  # The value at a field's path, :undefined where the value holds nothing there.
  defp value_at(value, path) do
    path
    |> String.split(".")
    |> Enum.reduce_while(value, fn
      part, held when is_map(held) ->
        case Map.fetch(held, part) do
          {:ok, found} -> {:cont, found}
          :error -> {:halt, :undefined}
        end

      part, held when is_list(held) ->
        case Integer.parse(part) do
          {index, ""} when index < length(held) -> {:cont, Enum.at(held, index)}
          _ -> {:halt, :undefined}
        end

      _part, _held ->
        {:halt, :undefined}
    end)
  end

  defp compare_field(view, handle, value, path, wanted, where) do
    field = Handle.field(view, path)
    render_as = Handle.render_as(field)

    {constraints, options} =
      if render_as == "object" do
        {Map.new(Handle.field_constraints(field), fn {key, each} ->
           {key, constraints_map(each)}
         end),
         Map.new(Handle.field_options(field), fn {key, list} ->
           {key, Enum.map(list, & &1.fields)}
         end)}
      else
        {constraints_map(Handle.constraints(field)), Enum.map(Handle.options(field), & &1.fields)}
      end

    # The fixture leaves out what is empty, false or without an answer.
    actual =
      %{
        "annotations" => Handle.annotations(field),
        "constraints" => constraints,
        "options" => options,
        "renderAs" => render_as,
        "excluded" => Handle.excluded?(field),
        "dependents" => Enum.sort(Handle.dependents(handle, path)),
        "issues" => field |> Handle.validate(value_at(value, path)) |> issues_of() |> recorded()
      }
      |> Map.reject(fn {_name, each} -> each in [nil, false, "", [], %{}] end)

    wanted =
      wanted
      |> Map.replace_lazy("dependents", fn _ -> Enum.sort(wanted["dependents"]) end)
      |> Map.replace_lazy("issues", fn _ -> sorted(wanted["issues"]) end)

    compare(canonical(actual), canonical(wanted), "#{where} field #{path}")
  end

  defp compare_value(handle, expected, where) do
    value = expected["value"]
    result = Handle.validate(handle, value)
    view = Handle.with_input(handle, value)
    issues = issues_of(result)

    compare(recorded(issues), sorted(expected["issues"]), "#{where} issues")

    case result do
      {:ok, validated} ->
        compare(canonical(validated), canonical(expected["validated"]), "#{where} validated")

      {:error, _} ->
        flattened = issues |> FeaturevisorSchemas.flatten_issues() |> Jason.encode!()
        compare(flat(Jason.decode!(flattened)), flat(expected["flat"]), "#{where} flat")

        ordered = issues |> FeaturevisorSchemas.order_issues(view) |> Enum.map(& &1.path)
        compare(ranked(view, ordered), ranked(view, expected["ordered"]), "#{where} ordered")
    end

    compare(canonical(Handle.payload(view)), canonical(expected["payload"]), "#{where} payload")

    # In order: the order is part of what is answered.
    progress = Handle.progress(view)
    compare(progress.required, expected["progress"]["required"], "#{where} progress required")
    compare(progress.missing, expected["progress"]["missing"], "#{where} progress missing")

    compare(
      canonical(Handle.starting_values(handle, value)),
      canonical(expected["startingValues"]),
      "#{where} starting values"
    )

    post = Enum.map(expected["post"], fn [name, text] -> {name, text} end)

    compare(
      canonical(Handle.from_form_data(handle, post)),
      canonical(expected["posted"]),
      "#{where} posted"
    )

    for {path, wanted} <- expected["fields"],
        do: compare_field(view, handle, value, path, wanted, where)
  end

  test "is the fixture this runner reads" do
    fixture = fixture()
    assert fixture["kind"] == "featurevisor.schemas-agreement"
    assert fixture["schemaVersion"] == 2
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
    fixture = fixture()

    for {test_case, index} <- Enum.with_index(fixture["cases"]) do
      datafile = %{
        "schemaVersion" => "4",
        "revision" => "1",
        "segments" => fixture["segments"],
        "features" => %{},
        "variables" => fixture["variables"],
        "schemas" => test_case["schemas"]
      }

      f =
        Featurevisor.create_featurevisor(
          datafile: Jason.encode!(datafile),
          context: test_case["context"],
          log_level: :fatal
        )

      handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("form")

      compare(
        Enum.sort(Handle.reads(handle)),
        Enum.sort(test_case["reads"]),
        "case #{index} reads"
      )

      for {expected, position} <- Enum.with_index(test_case["values"]),
          do: compare_value(handle, expected, "case #{index} value #{position}")

      Featurevisor.close(f)
    end

    differences = Process.get(:differences) |> Enum.reverse()

    assert differences == [],
           "#{length(differences)} differ, the first:\n" <>
             Enum.map_join(Enum.take(differences, 5), "\n", fn {label, actual, wanted} ->
               "#{label}\n  actual: #{inspect(actual, limit: :infinity, printable_limit: 2000)}\n  wanted: #{inspect(wanted, limit: :infinity, printable_limit: 2000)}"
             end)
  end
end
