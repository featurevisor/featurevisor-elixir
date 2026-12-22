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

  test "every validation case" do
    for test_case <- @fixture["cases"] do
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

  defp constraints_map(%FieldConstraints{} = value) do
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

  # What the fixture's generator makes of each handle: a schema, a field of it, or a view with an input.
  defp member_handles do
    schemas = schemas_for()
    get = &FeaturevisorSchemas.get(schemas, &1)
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

    for {name, handle} <- handles do
      wanted = @expected["members"][name]
      assert Handle.path(handle) == wanted["path"], name

      # Fields an order leaves out come in name order by code point, in every SDK.
      assert Enum.map(Handle.fields(handle), &Handle.name/1) == wanted["fieldKeys"], name

      assert Handle.render_as(handle) == wanted["renderAs"], name
      assert Enum.sort(Handle.reads(handle)) == Enum.sort(wanted["reads"]), name
      assert canonical(Handle.annotations(handle)) == canonical(wanted["annotations"]), name
      assert Handle.hash(handle) == wanted["hash"], name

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

      assert canonical(constraints) == canonical(wanted["constraints"]), name
      assert canonical(options) == canonical(wanted["options"]), name

      dependents =
        Map.new(Handle.reads(handle), fn read -> {read, Handle.dependents(handle, read)} end)

      assert canonical(Map.new(dependents, fn {read, list} -> {read, Enum.sort(list)} end)) ==
               canonical(
                 Map.new(wanted["dependents"], fn {read, list} -> {read, Enum.sort(list)} end)
               ),
             name

      progress = Handle.progress(handle)
      assert progress.required == wanted["progress"]["required"], "#{name} required"
      assert progress.missing == wanted["progress"]["missing"], "#{name} missing"
      assert Handle.excluded?(handle) == wanted["excluded"], name

      assert canonical(Handle.starting_values(handle)) == canonical(wanted["startingValues"]),
             name

      assert canonical(Handle.payload(handle)) == canonical(wanted["payload"]), name
    end
  end

  test "a form starts as JavaScript does" do
    for start <- @expected["starts"] do
      handle = FeaturevisorSchemas.get(schemas_for(), start["schema"])
      saved = start["saved"]
      context = start["context"]

      assert canonical(Handle.starting_values(handle, saved, context: context)) ==
               canonical(start["startingValues"]),
             inspect(start)
    end
  end

  test "form data is read as JavaScript reads it, as pairs and as a raw body" do
    for form <- @expected["forms"] do
      handle = FeaturevisorSchemas.get(schemas_for(), form["schema"])
      data = Enum.map(form["data"], fn [name, text] -> {name, text} end)

      assert canonical(Handle.from_form_data(handle, data)) == canonical(form["value"]),
             inspect(form["data"])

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
