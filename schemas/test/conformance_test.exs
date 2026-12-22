defmodule FeaturevisorSchemas.ConformanceTest do
  # Runs conformance/schemas-validation.json, the cases every schemas package
  # passes, and the JavaScript package's answers on a datafile the CLI built.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{FieldConstraints, Handle, Issue}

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

  # The schema diagnostics received since last asked, sorted.
  defp told(found) do
    receive do
      {:told, %{code: "schema_" <> _ = code, level: level, details: details}} ->
        told([canonical(%{"level" => level, "code" => code, "details" => details}) | found])

      {:told, _other} ->
        told(found)
    after
      0 -> Enum.sort(found)
    end
  end

  defp received_diagnostics(codes) do
    receive do
      {:diagnostic, code} -> received_diagnostics([code | codes])
    after
      0 -> codes
    end
  end

  test "is the version this runner knows" do
    assert @fixture["kind"] == "featurevisor.schemas-validation"
    assert @fixture["schemaVersion"] == 3
    assert @fixture["cases"] != []
  end

  test "the built datafile fixture is the version this runner knows" do
    assert @expected["kind"] == "featurevisor.schemas-datafile"
    assert @expected["schemaVersion"] == 1
  end

  # Issues in the order they came, but for those of an open object's values, which are put in
  # the order of their keys: an Elixir map keeps none, so checks run over its keys in name order.
  defp by_open_key(issues),
    do: issues |> Enum.sort_by(&to_string(&1["params"]["key"])) |> Enum.map(&canonical/1)

  # The checks and option sources a case writes as data, each telling `parent` what it was asked.
  defp check_options(test_case, parent) do
    ask = fn key, value -> send(parent, {:asked, [key, value]}) end

    refine =
      for check <- Map.get(test_case, "refine", []) do
        %FeaturevisorSchemas.Refinement{
          key: check["key"],
          path: check["path"],
          reads: Map.get(check, "reads", []),
          message: check["message"],
          check: fn value, _info ->
            ask.(check["key"], value)

            case check["answer"] do
              %{"params" => params} -> {:invalid, params}
              answer -> answer
            end
          end
        }
      end

    option_sources =
      for source <- Map.get(test_case, "optionSources", []) do
        %FeaturevisorSchemas.OptionSource{
          key: source["key"],
          path: source["path"],
          reads: Map.get(source, "reads", []),
          message: source["message"],
          # One that says nothing of finding only searches.
          search: if(source["finds"] == nil, do: fn _query, _info -> {:ok, []} end),
          lookup:
            if(source["finds"] != nil,
              do: fn value, _info ->
                ask.(source["key"], value)
                if source["finds"], do: {:ok, %{}}, else: :error
              end
            )
        }
      end

    [refine: refine, option_sources: option_sources]
  end

  defp asked(found) do
    receive do
      {:asked, each} -> asked([canonical(each) | found])
    after
      0 -> Enum.sort(found)
    end
  end

  test "checks and lookups are asked as JavaScript asks them" do
    checks = @expected["checks"]

    f =
      Featurevisor.create_featurevisor(
        datafile: Jason.encode!(checks["datafile"]),
        log_level: :fatal
      )

    schemas = FeaturevisorSchemas.create(f)

    for test_case <- checks["cases"] do
      form =
        FeaturevisorSchemas.get(schemas, test_case["schema"], check_options(test_case, self()))

      handle =
        if Map.has_key?(test_case, "input"),
          do: Handle.with_input(form, test_case["input"]),
          else: form

      handle =
        if Map.has_key?(test_case, "field"),
          do: Handle.field(handle, test_case["field"]),
          else: handle

      issues =
        handle
        |> Handle.validate(test_case["value"])
        |> issues_of()
        |> Enum.map(&(&1 |> Jason.encode!() |> Jason.decode!()))

      label = canonical(test_case)
      assert by_open_key(issues) == by_open_key(test_case["issues"]), label
      assert asked([]) == test_case["asked"] |> Enum.map(&canonical/1) |> Enum.sort(), label
      assert Enum.sort(Handle.reads(form)) == Enum.sort(test_case["reads"]), label

      for {path, wanted} <- test_case["dependents"],
          do: assert(Handle.dependents(form, path) == wanted, label)
    end

    Featurevisor.close(f)
  end

  test "every validation case" do
    failures =
      for test_case <- @fixture["cases"],
          reduce: [] do
        failures ->
          try do
            validation_case(test_case)
            failures
          rescue
            error in ExUnit.AssertionError ->
              [{test_case["name"], Exception.message(error) |> String.slice(0, 700)} | failures]
          end
      end

    assert failures == []
  end

  defp validation_case(test_case) do
    (fn ->
       datafile = %{
         "schemaVersion" => "4",
         "revision" => "1",
         "segments" => test_case["segments"] || %{},
         "features" => %{},
         "variables" => test_case["variables"] || %{},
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

       # What a value that passes answers with.
       answer = Map.get(test_case, "validated", Map.get(test_case, "payload", test_case["value"]))
       handle = FeaturevisorSchemas.get(schemas, test_case["schema"])

       # Twice, so a schema read again answers as a fresh one does.
       for _ <- 1..2 do
         result = Handle.validate(handle, test_case["value"])

         actual =
           result
           |> issues_of()
           |> Enum.map(&portable/1)
           |> Enum.sort()

         assert actual == expected, test_case["name"]

         with {:ok, value} <- result do
           assert canonical(value) == canonical(answer), test_case["name"]
           assert canonical(Handle.validate!(handle, test_case["value"])) == canonical(answer)
         end
       end

       if Map.has_key?(test_case, "payload") do
         view = Handle.with_input(handle, test_case["value"])

         assert canonical(Handle.payload(view)) == canonical(test_case["payload"]),
                test_case["name"]
       end

       # The error diagnostics the case reports, each once, when it gives them.
       if Map.has_key?(test_case, "diagnostics") do
         assert Enum.sort(received_diagnostics([])) == Enum.sort(test_case["diagnostics"]),
                test_case["name"]
       else
         received_diagnostics([])
       end

       Featurevisor.close(f)
     end).()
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

      expected = Enum.sort(Enum.map(test_case["issues"], &canonical/1))

      if actual != expected,
        do:
          flunk(
            "#{test_case["schema"]} #{inspect(test_case["value"])}\n" <>
              "missing: #{inspect(expected -- actual, limit: :infinity)}\n" <>
              "unexpected: #{inspect(actual -- expected, limit: :infinity)}"
          )
    end
  end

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

  # What the fixture's generator makes of each handle: a schema, a field of it, or a view with an input.
  defp member_handles do
    schemas = schemas_for()
    get = &FeaturevisorSchemas.get(schemas, &1)
    in_nl = &FeaturevisorSchemas.get(schemas_for(%{"country" => "nl"}), &1)
    sign_up = get.("signUp")
    business = Handle.with_input(sign_up, %{"accountType" => "business"})
    delivery = get.("delivery")
    payment = get.("payment")

    bank =
      Handle.with_input(payment, %{"method" => "bank", "amount" => 5000, "cardToken" => "a"})

    household = get.("household")

    membership_values = %{
      "accountType" => "personal",
      "companyName" => "Acme",
      "nickname" => "",
      "seats" => nil,
      "password" => "",
      "billing" => %{"city" => 5},
      "guests" => [%{"email" => " "}]
    }

    business_values = %{
      "accountType" => "business",
      "companyName" => " Acme ",
      "nickname" => "  ",
      "billing" => %{"country" => "nl"},
      "guests" => [%{"email" => " "}]
    }

    membership = Handle.with_input(get.("membership"), membership_values)
    member_business = Handle.with_input(get.("membership"), business_values)
    booking = get.("booking")

    booking_street =
      Handle.with_input(booking, %{
        "street" => "Markt",
        "guests" => [%{"idType" => "passport"}, %{}]
      })

    order = get.("order")

    dutch_order =
      Handle.with_input(order, %{"country" => "nl", "payment" => "giftCard"},
        context: %{"country" => "nl", "depositLimit" => 500}
      )

    %{
      "signUp" => sign_up,
      "accountType" => Handle.field(sign_up, "accountType"),
      "displayName" => Handle.field(sign_up, "displayName"),
      "taxId" => Handle.field(sign_up, "taxId"),
      "businessTaxId" => Handle.field(business, "taxId"),
      "newsletter" => Handle.field(sign_up, "newsletter"),
      "businessNewsletter" => Handle.field(business, "newsletter"),
      "business" => business,
      "checkout" => get.("checkout"),
      "register" => get.("register"),
      "profile" => get.("profile"),
      "delivery" => delivery,
      "deliveryExpress" => Handle.with_input(delivery, %{"country" => "nl", "express" => true}),
      "payment" => payment,
      "paymentIban" => Handle.field(payment, "iban"),
      "paymentBank" => bank,
      "paymentBankMethod" => Handle.field(bank, "method"),
      "household" => household,
      "householdHoliday" => Handle.field(household, "holiday"),
      "householdMoving" => Handle.with_input(household, %{"moving" => true}),
      "membership" => membership,
      "membershipCompany" => Handle.field(membership, "companyName"),
      "membershipBusiness" => member_business,
      "membershipBusinessCompany" => Handle.field(member_business, "companyName"),
      "membershipGuest" => Handle.field(member_business, "guests.0"),
      "membershipBusinessBilling" =>
        member_business
        |> Handle.field("billing")
        |> Handle.with_input(%{"country" => "nl", "city" => 5}),
      "membershipBilling" =>
        get.("membership") |> Handle.field("billing") |> Handle.with_input(%{"city" => 5}),
      "orderInNl" => in_nl.("order"),
      "booking" => booking,
      "bookingCheckIn" => Handle.field(booking, "checkIn"),
      "bookingStreet" => booking_street,
      "bookingStreetCity" => Handle.field(booking_street, "city"),
      "bookingStreetGuest" => Handle.field(booking_street, "guests.0"),
      "subscription" => get.("subscription"),
      "subscriptionReader" => Handle.field(get.("subscription"), "readers[]"),
      "subscriptionNotify" => Handle.field(get.("subscription"), "notify"),
      "order" => order,
      "dutchOrder" => dutch_order,
      "dutchOrderKind" => Handle.field(dutch_order, "documentKind")
    }
  end

  test "a built datafile describes fields as JavaScript does" do
    handles = member_handles()
    # The fixture describes every handle it lists, and nothing else.
    assert Enum.sort(Map.keys(handles)) == Enum.sort(Map.keys(@expected["members"]))

    # Each member the fixture records, by handle, so a difference names both.
    differences =
      for {name, handle} <- handles,
          {member, actual, wanted} <- described(handle, @expected["members"][name]),
          canonical(actual) != canonical(wanted),
          do:
            "#{name} #{member}\n  actual: #{inspect(actual, limit: :infinity)}\n  wanted: #{inspect(wanted, limit: :infinity)}"

    assert differences == []
  end

  defp described(handle, wanted) do
    {constraints, options} =
      if Handle.render_as(handle) == "object" do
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

    dependents =
      Map.new(Handle.reads(handle), fn read ->
        {read, read |> then(&Handle.dependents(handle, &1)) |> Enum.sort()}
      end)

    progress = Handle.progress(handle)

    [
      {"path", Handle.path(handle), wanted["path"]},
      {"fieldKeys", Enum.map(Handle.fields(handle), &Handle.name/1), wanted["fieldKeys"]},
      {"renderAs", Handle.render_as(handle), wanted["renderAs"]},
      {"reads", Enum.sort(Handle.reads(handle)), Enum.sort(wanted["reads"])},
      {"annotations", Handle.annotations(handle), wanted["annotations"]},
      {"hash", Handle.hash(handle), wanted["hash"]},
      {"constraints", constraints, wanted["constraints"]},
      {"options", options, wanted["options"]},
      {"dependents", dependents,
       Map.new(wanted["dependents"], fn {read, list} -> {read, Enum.sort(list)} end)},
      {"progress.required", progress.required, wanted["progress"]["required"]},
      {"progress.missing", progress.missing, wanted["progress"]["missing"]},
      {"excluded", Handle.excluded?(handle), wanted["excluded"]},
      {"startingValues", Handle.starting_values(handle), wanted["startingValues"]},
      {"payload", Handle.payload(handle), wanted["payload"]}
    ]
  end

  test "a form starts as JavaScript does" do
    for start <- @expected["starts"] do
      handle = FeaturevisorSchemas.get(schemas_for(), start["schema"])
      saved = start["saved"]
      context = start["context"]

      actual = Handle.starting_values(handle, saved, context: context)

      assert canonical(actual) == canonical(start["startingValues"]),
             "#{inspect(start)}\nactual: #{inspect(actual)}"
    end
  end

  test "form data is read as JavaScript reads it, as pairs and as a raw body" do
    for form <- @expected["forms"] do
      handle = FeaturevisorSchemas.get(schemas_for(), form["schema"])
      data = Enum.map(form["data"], fn [name, text] -> {name, text} end)

      actual = Handle.from_form_data(handle, data)

      assert canonical(actual) == canonical(form["value"]),
             "#{inspect(form["data"])}\nactual: #{inspect(actual)}\nwanted: #{inspect(form["value"])}"

      assert canonical(Handle.from_form_data(handle, form["body"])) == canonical(form["value"]),
             inspect(form["body"])
    end
  end

  # The JSON an issue is written as, and what flattening a list of them gives.
  defp json(value), do: value |> Jason.encode!() |> Jason.decode!()

  # Messages by field, each field's in the order the issues came in.
  defp sorted_messages(%{"formErrors" => form, "fieldErrors" => fields}),
    do: {Enum.sort(form), Map.new(fields, fn {field, list} -> {field, Enum.sort(list)} end)}

  test "issues and what flattening them gives are the JSON JavaScript writes" do
    for test_case <- @expected["cases"], test_case["issues"] != [] do
      {:error, issues} =
        schemas_for(test_case["context"])
        |> FeaturevisorSchemas.validate(test_case["schema"], test_case["value"])

      assert issues |> Enum.map(&canonical(json(&1))) |> Enum.sort() ==
               test_case["issues"] |> Enum.map(&canonical/1) |> Enum.sort()

      assert sorted_messages(json(FeaturevisorSchemas.flatten_issues(issues))) ==
               sorted_messages(test_case["flattened"])
    end
  end

  test "a server's own issues are ordered and flattened with the schema's" do
    for merged <- @expected["merged"] do
      schemas = schemas_for()
      handle = FeaturevisorSchemas.get(schemas, merged["schema"])
      {:error, found} = Handle.validate(handle, merged["value"])

      extra =
        for issue <- merged["extra"],
            do: Issue.new(issue["path"], issue["code"], issue["message"])

      # A server's own issue goes first, so at one place it comes before the schema's.
      ordered = FeaturevisorSchemas.order_issues(extra ++ found, handle)

      assert Enum.map(ordered, &[&1.path, &1.code]) == merged["ordered"]

      assert sorted_messages(json(FeaturevisorSchemas.flatten_issues(ordered))) ==
               sorted_messages(merged["flattened"])
    end
  end

  defp same_issues!(actual, test_case) do
    actual = actual |> Enum.map(&canonical(json(&1))) |> Enum.sort()
    expected = test_case["issues"] |> Enum.map(&canonical/1) |> Enum.sort()

    if actual != expected,
      do:
        flunk(
          "#{inspect(test_case)}\nmissing: #{inspect(expected -- actual)}\nunexpected: #{inspect(actual -- expected)}"
        )
  end

  # A field handle's issues, in a view of `input` where the case has one.
  defp field_result(handle, test_case, value) do
    view =
      if Map.has_key?(test_case, "input"),
        do: Handle.with_input(handle, test_case["input"]),
        else: handle

    view |> Handle.field(test_case["field"]) |> Handle.validate(value) |> issues_of()
  end

  test "a view's field runs the issues entries of the objects around it" do
    for test_case <- @expected["viewFields"] do
      handle = FeaturevisorSchemas.get(schemas_for(), test_case["schema"])

      same_issues!(field_result(handle, test_case, test_case["value"]), test_case)
    end
  end

  test "forms are read under the mutations that match, on a datafile of their own" do
    f =
      Featurevisor.create_featurevisor(
        datafile: @expected["formsUnderMutations"]["datafile"],
        log_level: :fatal
      )

    s = FeaturevisorSchemas.create(f)

    for test_case <- @expected["formsUnderMutations"]["cases"] do
      handle = FeaturevisorSchemas.get(s, test_case["schema"])

      assert canonical(
               Handle.from_form_data(handle, test_case["body"], context: test_case["context"])
             ) == canonical(test_case["value"]),
             inspect(test_case)
    end
  end

  test "an open object's keys are worded by their own key, and its values by a star" do
    f =
      Featurevisor.create_featurevisor(
        datafile: @expected["openKeys"]["datafile"],
        log_level: :fatal
      )

    s = FeaturevisorSchemas.create(f)

    for test_case <- @expected["openKeys"]["cases"] do
      handle = FeaturevisorSchemas.get(s, test_case["schema"])

      issues =
        if test_case["field"] do
          field_result(handle, test_case, Map.get(test_case, "value", :undefined))
        else
          handle |> Handle.validate(test_case["value"]) |> issues_of()
        end

      same_issues!(issues, test_case)
    end
  end

  test "a field far past the end of a list is judged alone, and at once" do
    for far <- @expected["farIndexes"] do
      handle = FeaturevisorSchemas.get(schemas_for(), far["schema"])
      field = handle |> Handle.with_input(far["input"]) |> Handle.field(far["field"])

      {microseconds, result} = :timer.tc(fn -> Handle.validate(field, far["value"]) end)

      assert microseconds < 1_000_000, far["field"]

      assert result |> issues_of() |> Enum.map(&canonical(json(&1))) |> Enum.sort() ==
               far["issues"] |> Enum.map(&canonical/1) |> Enum.sort(),
             far["field"]
    end
  end

  test "what a request can make a schema do is bounded" do
    limits = @expected["limits"]

    s =
      FeaturevisorSchemas.create(
        Featurevisor.create_featurevisor(datafile: limits["datafile"], log_level: :fatal)
      )

    for test_case <- limits["values"] do
      value = nested(test_case["value"], test_case["under"], test_case["levels"])
      handle = FeaturevisorSchemas.get(s, test_case["schema"])

      same_issues!(issues_of(Handle.validate(handle, value)), test_case)
    end

    for test_case <- limits["names"] do
      handle = FeaturevisorSchemas.get(s, test_case["schema"])
      name = String.duplicate(test_case["repeat"], test_case["times"]) <> test_case["last"]
      value = Handle.from_form_data(handle, [{name, "x"}])

      assert depth_of(value, test_case["under"]) == test_case["depth"], inspect(test_case)
    end

    for test_case <- limits["fields"] do
      handle = FeaturevisorSchemas.get(s, test_case["schema"])
      view = Handle.with_input(handle, test_case["input"])
      path = String.duplicate(test_case["repeat"], test_case["times"]) <> test_case["last"]
      result = view |> Handle.field(path) |> Handle.validate(test_case["value"])

      same_issues!(issues_of(result), test_case)

      if Map.has_key?(test_case, "dependents"),
        do: assert(Handle.dependents(view, path) == test_case["dependents"])
    end
  end

  defp nested(value, _under, 0), do: value
  defp nested(value, under, levels), do: nested(%{under => value}, under, levels - 1)

  defp depth_of(value, under) do
    case value do
      %{^under => inner} -> 1 + depth_of(inner, under)
      _ -> 0
    end
  end

  test "the last wording step is handed every issue" do
    for translation <- @expected["translations"] do
      translate = fn issue, _info ->
        if issue.code == "required", do: nil, else: "#{issue.code}|#{issue.message}"
      end

      schemas =
        FeaturevisorSchemas.create(
          Featurevisor.create_featurevisor(datafile: @built, log_level: :fatal),
          translate: translate
        )

      handle = FeaturevisorSchemas.get(schemas, translation["schema"])
      {:error, issues} = Handle.validate(handle, translation["value"])

      # Validation promises no order, so the messages are compared without one.
      assert issues |> Enum.map(& &1.message) |> Enum.sort() ==
               Enum.sort(translation["messages"])
    end
  end

  test "a handle kept from the start reads each datafile set with the same revision" do
    first = hd(@expected["updates"])["datafile"]

    f = Featurevisor.create_featurevisor(datafile: first, log_level: :fatal)
    schemas = FeaturevisorSchemas.create(f)

    handle =
      FeaturevisorSchemas.get(schemas, hd(@expected["updates"])["schema"])

    for update <- @expected["updates"] do
      Featurevisor.set_datafile(f, update["datafile"])

      assert handle
             |> Handle.validate(update["value"])
             |> issues_of()
             |> Enum.map(&canonical(json(&1))) ==
               Enum.map(update["issues"], &canonical/1)
    end
  end

  # The instance and handles for a datafile of the fixture's own, in a context.
  defp by_value_schemas(context \\ %{}) do
    FeaturevisorSchemas.create(
      Featurevisor.create_featurevisor(
        datafile: @expected["byValue"]["datafile"],
        context: context,
        log_level: :fatal
      )
    )
  end

  test "form data is read by the value, and what it reads validates as the fixture says" do
    schemas = by_value_schemas()

    for test_case <- @expected["byValue"]["forms"] do
      handle = FeaturevisorSchemas.get(schemas, test_case["schema"])

      handle =
        if Map.has_key?(test_case, "input"),
          do: Handle.with_input(handle, test_case["input"]),
          else: handle

      value = Handle.from_form_data(handle, test_case["body"])

      assert canonical(value) == canonical(test_case["value"]),
             "#{test_case["body"]}\nactual: #{inspect(value)}\nwanted: #{inspect(test_case["value"])}"

      same_issues!(handle |> Handle.validate(value) |> issues_of(), test_case)
    end
  end

  test "handles are described by the value, as JavaScript describes them" do
    differences =
      for test_case <- @expected["byValue"]["fields"],
          schemas = by_value_schemas(test_case["context"]),
          handle = FeaturevisorSchemas.get(schemas, test_case["schema"]),
          handle =
            if(Map.has_key?(test_case, "input"),
              do: Handle.with_input(handle, test_case["input"]),
              else: handle
            ),
          field =
            if(test_case["field"] == "",
              do: handle,
              else: Handle.field(handle, test_case["field"])
            ),
          {member, actual, wanted} <- described_by_value(field, test_case),
          canonical(actual) != canonical(wanted),
          do:
            "#{inspect(test_case["schema"])} #{inspect(test_case["field"])} #{member}\n  actual: #{inspect(actual, limit: :infinity)}\n  wanted: #{inspect(wanted, limit: :infinity)}"

    assert differences == []
  end

  defp described_by_value(field, test_case) do
    {constraints, _options} =
      if Handle.render_as(field) == "object" do
        {Map.new(Handle.field_constraints(field), fn {path, value} ->
           {path, constraints_map(value)}
         end), nil}
      else
        {constraints_map(Handle.constraints(field)), nil}
      end

    dependents =
      Map.new(Handle.reads(field), fn read ->
        {read, field |> Handle.dependents(read) |> Enum.sort()}
      end)

    progress = Handle.progress(field)

    base = [
      {"path", Handle.path(field), test_case["path"]},
      {"renderAs", Handle.render_as(field), test_case["renderAs"]},
      {"constraints", constraints, test_case["constraints"]},
      {"annotations", Handle.annotations(field), test_case["annotations"]},
      {"reads", Enum.sort(Handle.reads(field)), Enum.sort(test_case["reads"])},
      {"dependents", dependents,
       Map.new(test_case["dependents"], fn {read, list} -> {read, Enum.sort(list)} end)},
      {"progress.required", progress.required, test_case["progress"]["required"]},
      {"progress.missing", progress.missing, test_case["progress"]["missing"]}
    ]

    if Map.has_key?(test_case, "value") do
      issues =
        field
        |> Handle.validate(test_case["value"])
        |> issues_of()
        |> Enum.map(&canonical(json(&1)))
        |> Enum.sort()

      base ++ [{"issues", issues, test_case["issues"] |> Enum.map(&canonical/1) |> Enum.sort()}]
    else
      base
    end
  end

  test "a change to a group, a list or a row has the dependents recorded" do
    schemas = by_value_schemas()

    for %{"schema" => schema, "path" => path, "dependents" => dependents} <-
          @expected["byValue"]["dependents"] do
      handle = FeaturevisorSchemas.get(schemas, schema)

      assert {path, Enum.sort(Handle.dependents(handle, path))} ==
               {path, Enum.sort(dependents)}
    end
  end

  # Telemetry counts schema failures by code and details, so every SDK words both alike.
  test "a built datafile tells diagnostics as JavaScript does" do
    %{"cases" => cases, "context" => context, "first" => first, "second" => second} =
      @expected["diagnostics"]

    assert cases != []

    for %{"schema" => schema, "value" => value} = test_case <- cases do
      test_process = self()

      f =
        Featurevisor.create_featurevisor(
          datafile: Jason.encode!(first),
          context: context,
          log_level: :debug,
          on_diagnostic: fn diagnostic -> send(test_process, {:told, diagnostic}) end
        )

      schemas = FeaturevisorSchemas.create(f)

      validate = fn ->
        told([])
        result = FeaturevisorSchemas.validate(schemas, schema, value)
        {result, told([])}
      end

      sorted = fn items -> items |> Enum.map(&canonical/1) |> Enum.sort() end

      {result, told_first} = validate.()
      assert {schema, told_first} == {schema, sorted.(test_case["first"])}

      issues = result |> issues_of() |> Enum.map(&portable(&1, true)) |> Enum.sort()
      assert {schema, issues} == {schema, sorted.(test_case["issues"])}

      {_, told_again} = validate.()
      assert {schema, told_again} == {schema, sorted.(test_case["again"])}

      Featurevisor.set_datafile(f, Jason.encode!(second))
      {_, told_renewed} = validate.()
      assert {schema, told_renewed} == {schema, sorted.(test_case["renewed"])}

      Featurevisor.close(f)
    end
  end

  test "a form starts by the value, and a saved optional object that holds nothing starts as none" do
    schemas = by_value_schemas()

    for test_case <- @expected["byValue"]["starts"] do
      handle = FeaturevisorSchemas.get(schemas, test_case["schema"])
      actual = Handle.starting_values(handle, test_case["saved"])

      assert canonical(actual) == canonical(test_case["startingValues"]),
             "#{inspect(test_case["saved"])}\nactual: #{inspect(actual)}"
    end
  end

  test "a merged datafile that changes a referenced schema reaches a handle kept from before" do
    kept = @expected["keptRevisionMerged"]
    f = Featurevisor.create_featurevisor(datafile: kept["first"], log_level: :fatal)
    handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get(kept["schema"])

    for state <- ["before", "after"] do
      if state == "after", do: Featurevisor.set_datafile(f, kept["merge"])
      expected = kept[state]

      constraints =
        for {path, value} <- Handle.field_constraints(handle), into: %{} do
          {path, constraints_map(value)}
        end

      # A field with no limits is an empty map in the fixture and may be no member here.
      limited = fn all -> Map.reject(all, fn {_, value} -> value == %{} end) end
      assert canonical(limited.(constraints)) == canonical(limited.(expected["constraints"]))

      for {value, case_} <- Enum.zip(kept["values"], expected["results"]) do
        case Handle.validate(handle, value) do
          {:ok, valid} ->
            assert {valid, []} == {case_["value"], case_["issues"]}, state

          {:error, issues} ->
            assert Enum.map(issues, &{&1.code, &1.path}) ==
                     Enum.map(case_["issues"], &{&1["code"], &1["path"]}),
                   state
        end
      end
    end
  end

  test "a datafile that keeps its revision changes what the rules read, and a version follows" do
    kept = @expected["keptRevision"]
    [first | _] = kept["steps"]

    f =
      Featurevisor.create_featurevisor(
        datafile: first["datafile"],
        context: kept["context"],
        log_level: :fatal
      )

    handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get(kept["schema"])

    # The version before the first step is the first datafile's own.
    {_, differences} =
      Enum.reduce(kept["steps"], {Handle.version(handle), []}, fn step, {before, found} ->
        Featurevisor.set_datafile(f, step["datafile"])
        now = Handle.version(handle)

        constraints =
          Map.new(Handle.field_constraints(handle), fn {path, value} ->
            {path, constraints_map(value)}
          end)

        found =
          cond do
            now != before != step["versionChanged"] ->
              [{"version", before, now, step["versionChanged"]} | found]

            canonical(constraints) != canonical(step["constraints"]) ->
              [{"constraints", constraints, step["constraints"]} | found]

            true ->
              found
          end

        issues =
          handle
          |> Handle.validate(kept["value"])
          |> issues_of()
          |> Enum.map(&canonical(json(&1)))
          |> Enum.sort()

        found =
          if issues == step["issues"] |> Enum.map(&canonical/1) |> Enum.sort(),
            do: found,
            else: [{"issues", issues, step["issues"]} | found]

        {now, found}
      end)

    assert differences == []
  end

  test "the constants name exactly the codes and kinds JavaScript has" do
    assert FeaturevisorSchemas.IssueCode.all() == @expected["codes"]["issues"]
    assert FeaturevisorSchemas.RenderAs.all() == @expected["codes"]["renderAs"]
  end

  test "keys come in name order by code point, whatever order the datafile has" do
    f =
      Featurevisor.create_featurevisor(
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "segments" => %{},
          "features" => %{},
          "schemas" => %{
            "zeta" => %{"type" => "string"},
            "Zeta" => %{"type" => "string"},
            "alpha" => %{"type" => "string"},
            "\u00E9clair" => %{"type" => "string"}
          }
        },
        log_level: :fatal
      )

    assert FeaturevisorSchemas.keys(FeaturevisorSchemas.create(f)) ==
             ["Zeta", "alpha", "zeta", "\u00E9clair"]
  end

  test "field paths read as JavaScript reads them" do
    for each <- @expected["paths"] do
      field =
        schemas_for() |> FeaturevisorSchemas.get(each["schema"]) |> Handle.field(each["field"])

      assert Handle.path(field) == each["path"], inspect(each)
      assert Handle.name(field) == each["name"], inspect(each)
    end
  end
end
