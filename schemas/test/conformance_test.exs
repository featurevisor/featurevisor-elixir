defmodule FeaturevisorSchemas.ConformanceTest do
  # Runs conformance/schemas-validation.json, the cases every schemas package
  # passes, and the JavaScript package's answers on a datafile the CLI built.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{Constraints, Handle, Issue}

  @fixture "../conformance/schemas-validation.json" |> File.read!() |> Jason.decode!()
  # conformance/schemas-datafile.json: a datafile the CLI built, with conditions as JSON text, and
  # what the JavaScript package answers for it, messages and handle members included.
  @expected "../conformance/schemas-datafile.json" |> File.read!() |> Jason.decode!()
  @built Jason.encode!(@expected["datafile"])

  # JSON text with keys sorted and numbers by value, so values compare by what they mean.
  defp canonical(value) when is_map(value),
    do:
      "{" <>
        (value
         |> Enum.sort_by(&to_string(elem(&1, 0)))
         |> Enum.map_join(",", fn {k, v} -> Jason.encode!(to_string(k)) <> ":" <> canonical(v) end)) <>
        "}"

  defp canonical(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical/1) <> "]"

  defp canonical(value) when is_number(value), do: inspect(value / 1)
  defp canonical(value), do: Jason.encode!(value)

  defp portable(%Issue{} = issue, message \\ false) do
    fields = %{"code" => issue.code, "path" => issue.path, "params" => issue.params}
    fields = if issue.mutation, do: Map.put(fields, "mutation", issue.mutation), else: fields

    fields =
      if message,
        do: Map.merge(fields, %{"message" => issue.message, "schema" => issue.schema}),
        else: fields

    canonical(fields)
  end

  defp issues_of({:ok, _value}), do: []
  defp issues_of({:error, issues}), do: issues

  defp received_diagnostics(codes) do
    receive do
      {:diagnostic, code} -> received_diagnostics([code | codes])
    after
      0 -> codes
    end
  end

  test "is the version this runner knows" do
    assert @fixture["kind"] == "featurevisor.schemas-validation"
    assert @fixture["schemaVersion"] == 2
    assert @fixture["cases"] != []
  end

  test "the built datafile fixture is the version this runner knows" do
    assert @expected["kind"] == "featurevisor.schemas-datafile"
    assert @expected["schemaVersion"] == 1
  end

  test "every validation case" do
    for test_case <- @fixture["cases"] do
      datafile = %{
        "schemaVersion" => "4",
        "revision" => "1",
        "segments" => test_case["segments"] || %{},
        "features" => %{},
        "variables" => %{},
        "schemas" => test_case["schemas"]
      }

      test_process = self()

      f =
        Featurevisor.create_featurevisor(
          datafile: Jason.encode!(datafile),
          context: test_case["context"] || %{},
          # Errors reach on_diagnostic only at their own level or below.
          log_level: :error,
          on_diagnostic: fn diagnostic -> send(test_process, {:diagnostic, diagnostic.code}) end
        )

      schemas = FeaturevisorSchemas.create(f)

      expected =
        test_case["issues"]
        |> Enum.map(&canonical(Map.take(&1, ["code", "path", "params", "mutation"])))
        |> Enum.sort()

      # Twice, so a schema read again answers as a fresh one does.
      for _ <- 1..2 do
        actual =
          schemas
          |> FeaturevisorSchemas.validate(test_case["schema"], test_case["value"])
          |> issues_of()
          |> Enum.map(&portable/1)
          |> Enum.sort()

        assert actual == expected, test_case["name"]
      end

      # The error diagnostics the case reports, each once, when it gives them.
      if Map.has_key?(test_case, "diagnostics") do
        assert Enum.sort(received_diagnostics([])) == Enum.sort(test_case["diagnostics"]),
               test_case["name"]
      else
        received_diagnostics([])
      end

      Featurevisor.close(f)
    end
  end

  defp schemas_for(context \\ %{}) do
    FeaturevisorSchemas.create(
      Featurevisor.create_featurevisor(datafile: @built, context: context, log_level: :fatal)
    )
  end

  test "a built datafile validates as JavaScript does" do
    for test_case <- @expected["cases"] do
      actual =
        schemas_for(test_case["context"])
        |> FeaturevisorSchemas.validate(test_case["schema"], test_case["value"])
        |> issues_of()
        |> Enum.map(&portable(&1, true))
        |> Enum.sort()

      assert actual == Enum.sort(Enum.map(test_case["issues"], &canonical/1)),
             "#{test_case["schema"]} #{inspect(test_case["value"])}"
    end
  end

  defp constraints_map(%Constraints{} = value) do
    %{
      "required" => value.required || nil,
      "minLength" => value.min_length,
      "maxLength" => value.max_length,
      "min" => value.min,
      "max" => value.max,
      "step" => value.step,
      "multiple" => value.multiple || nil
    }
    |> Map.reject(fn {_key, item} -> is_nil(item) end)
  end

  test "a built datafile describes fields as JavaScript does" do
    schemas = schemas_for()
    sign_up = FeaturevisorSchemas.get(schemas, "signUp")
    business = Handle.with_input(sign_up, %{"accountType" => "business"})

    handles = %{
      "signUp" => sign_up,
      "accountType" => Handle.at(sign_up, "accountType"),
      "displayName" => Handle.at(sign_up, "displayName"),
      "taxId" => Handle.at(sign_up, "taxId"),
      "businessTaxId" => Handle.at(business, "taxId"),
      "newsletter" => Handle.at(sign_up, "newsletter"),
      "businessNewsletter" => Handle.at(business, "newsletter"),
      "business" => business,
      "checkout" => FeaturevisorSchemas.get(schemas, "checkout"),
      "register" => FeaturevisorSchemas.get(schemas, "register")
    }

    for {name, handle} <- handles do
      wanted = @expected["members"][name]
      assert Handle.path(handle) == wanted["path"], name

      # Maps keep no key order here, so field keys follow an order annotation, then key order.
      if Map.has_key?(Handle.annotations(handle), "order"),
        do: assert(Enum.map(Handle.fields(handle), &Handle.name/1) == wanted["fieldKeys"], name),
        else:
          assert(
            Enum.sort(Enum.map(Handle.fields(handle), &Handle.name/1)) ==
              Enum.sort(wanted["fieldKeys"]),
            name
          )

      assert Handle.kind(handle) == wanted["kind"], name
      assert Enum.sort(Handle.reads(handle)) == Enum.sort(wanted["reads"]), name
      assert canonical(Handle.annotations(handle)) == canonical(wanted["annotations"]), name

      {constraints, options} =
        if Handle.kind(handle) == "object" do
          {Map.new(Handle.field_constraints(handle), fn {path, value} ->
             {path, constraints_map(value)}
           end),
           Map.new(Handle.field_options(handle), fn {path, options} ->
             {path, Enum.map(options, & &1.fields)}
           end)}
        else
          {constraints_map(Handle.constraints(handle)),
           Enum.map(Handle.options(handle), & &1.fields)}
        end

      assert canonical(constraints) == canonical(wanted["constraints"]), name
      assert canonical(options) == canonical(wanted["options"]), name
    end
  end
end
