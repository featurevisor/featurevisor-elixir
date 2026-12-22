defmodule FeaturevisorSchemas.SchemasTest do
  # What is the Elixir package's own: values, results, messages, checks in code, patterns, lifecycle and processes.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{CheckInfo, Error, Handle, Option, OptionSource, Refinement}

  @schemas %{
    "signUp" => %{
      "hash" => "s1",
      "type" => "object",
      "properties" => %{
        "username" => %{
          "type" => "string",
          "minLength" => 3,
          "annotations" => %{"title" => "Username"}
        },
        "password" => %{"type" => "string", "minLength" => 8},
        "confirm" => %{"type" => "string"},
        "city" => %{"type" => "string"},
        "country" => %{"type" => "string", "enum" => ["nl", "de"]},
        "code" => %{"type" => "string", "pattern" => "^[A-Z]{2}$"},
        "tags" => %{"type" => "array", "items" => %{"type" => "string"}}
      },
      "required" => ["username", "password"]
    },
    "spaced" => %{"hash" => "p1", "type" => "string", "pattern" => "^a\\sb$"},
    "braces" => %{"hash" => "b1", "type" => "string", "pattern" => "^a{$"},
    "dots" => %{"hash" => "d1", "type" => "string", "pattern" => "^a.b$"},
    "hexless" => %{"hash" => "h1", "type" => "string", "pattern" => "^\\h$"},
    "broken" => %{"hash" => "x1", "type" => "string", "pattern" => "(?<=a+)b"}
  }

  @valid %{"username" => "ada", "password" => "long enough", "confirm" => "long enough"}

  defmodule Request do
    @moduledoc false
    defstruct [:username, :password]
  end

  test "gives the context a module adds to mutations, issue entries and views, as it gives it to flags" do
    parent = self()
    dutch = [%{"attribute" => "country", "operator" => "equals", "value" => "nl"}]

    sign_up = %{
      "hash" => "s1",
      "type" => "object",
      "properties" => %{"taxId" => %{"type" => "string"}, "name" => %{"type" => "string"}},
      "required" => [],
      "mutations" => [
        %{
          "key" => "dutch",
          "conditions" => dutch,
          "operations" => [%{"op" => "appendUnique", "path" => ["required"], "value" => "taxId"}]
        }
      ],
      "issues" => [
        %{
          "key" => "noAda",
          "conditions" => [
            "dutch",
            %{"input" => "name", "operator" => "equals", "value" => "Ada"}
          ],
          "path" => "name",
          "message" => "Pick another name"
        }
      ]
    }

    f =
      Featurevisor.create_featurevisor(
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "features" => %{},
          "variables" => %{},
          "segments" => %{"dutch" => %{"conditions" => dutch}},
          "schemas" => %{"signUp" => sign_up}
        },
        log_level: :fatal,
        modules: [
          %Featurevisor.Module{
            name: "geo",
            before_evaluation: fn options ->
              send(parent, {:evaluated, options[:type], options[:key]})
              Map.update!(options, :context, &Map.put(&1, "country", "nl"))
            end
          }
        ]
      )

    s = FeaturevisorSchemas.create(f)

    codes = fn
      {:error, issues} -> Enum.map(issues, &{&1.code, Enum.join(&1.path, ".")})
      {:ok, _} -> []
    end

    # The entry about the name reads no field, so a missing VAT number does not hold it back.
    assert codes.(FeaturevisorSchemas.validate(s, "signUp", %{"name" => "Ada"})) == [
             {"required", "taxId"},
             {"refine", "name"}
           ]

    assert codes.(FeaturevisorSchemas.validate(s, "signUp", %{"name" => "Ada", "taxId" => "x"})) ==
             [{"refine", "name"}]

    handle =
      s |> FeaturevisorSchemas.get("signUp") |> Handle.with_input(%{}) |> Handle.field("taxId")

    assert Handle.constraints(handle).required
    # One evaluation per validation and per view, each the schema's own.
    seen = collect_evaluations([])
    assert seen != []
    assert Enum.uniq(seen) == [{"schema", "signUp"}]
    Featurevisor.close(f)
  end

  defp collect_evaluations(seen) do
    receive do
      {:evaluated, type, key} -> collect_evaluations([{type, key} | seen])
    after
      0 -> seen
    end
  end

  defp datafile(revision, schemas),
    do: %{
      "schemaVersion" => "4",
      "revision" => revision,
      "segments" => %{},
      "features" => %{},
      "variables" => %{},
      "schemas" => schemas
    }

  defp instance(schemas \\ @schemas) do
    parent = self()

    Featurevisor.create_featurevisor(
      datafile: datafile("1", schemas),
      log_level: :warn,
      on_diagnostic: fn diagnostic -> send(parent, {:diagnostic, diagnostic.code}) end
    )
  end

  defp codes({:ok, _}), do: []
  defp codes({:error, issues}), do: Enum.map(issues, & &1.code)

  defp count_diagnostics(code, count \\ 0) do
    receive do
      {:diagnostic, ^code} -> count_diagnostics(code, count + 1)
    after
      0 -> count
    end
  end

  test "validates maps with string or atom keys, structs and lists" do
    schemas = FeaturevisorSchemas.create(instance())
    assert {:ok, @valid} = FeaturevisorSchemas.validate(schemas, "signUp", @valid)

    assert FeaturevisorSchemas.valid?(schemas, "signUp", %{
             username: "ada",
             password: "long enough"
           })

    assert codes(
             FeaturevisorSchemas.validate(schemas, "signUp", %Request{
               username: "ad",
               password: "short"
             })
           ) == ["minLength", "minLength"]

    {:error, [issue]} =
      FeaturevisorSchemas.validate(schemas, "signUp", %{
        "username" => 5,
        "password" => "long enough"
      })

    assert issue.params["received"] == "number"
    # An empty map is an object and an empty list an array.
    assert codes(FeaturevisorSchemas.validate(schemas, "signUp", %{})) == ["required", "required"]
    {:error, [issue]} = FeaturevisorSchemas.validate(schemas, "signUp", [])
    assert issue.params["received"] == "array"
  end

  test "raises from validate! with the issues, and flattens and encodes them" do
    schemas = FeaturevisorSchemas.create(instance())
    assert FeaturevisorSchemas.validate!(schemas, "signUp", @valid) == @valid

    error =
      assert_raise Error, fn ->
        FeaturevisorSchemas.validate!(schemas, "signUp", %{"password" => "x"})
      end

    assert error.schema == "signUp"
    assert Exception.message(error) == "signUp: 2 issues. Username is required."

    # The error carries the issues by field, filled when it is raised.
    flattened = error.flattened
    assert flattened == FeaturevisorSchemas.flatten_issues(error.issues)

    assert flattened.field_errors["password"] == [
             ~s|Value at "password" must be at least 8 characters long (got 1).|
           ]

    assert flattened.form_errors == []

    {:error, [issue]} =
      FeaturevisorSchemas.validate(schemas, "signUp", %{"password" => "long enough"})

    assert Jason.decode!(Jason.encode!(issue)) == %{
             "message" => "Username is required.",
             "path" => ["username"],
             "code" => "required",
             "params" => %{"key" => "username", "title" => "Username"},
             "schema" => "signUp"
           }

    assert to_string(issue) == ~s|username: Username is required. (required)|
  end

  test "writes JSON in the shape JavaScript's results have" do
    schemas = FeaturevisorSchemas.create(instance())
    {:error, issues} = FeaturevisorSchemas.validate(schemas, "signUp", %{"password" => "x"})
    taken = FeaturevisorSchemas.Issue.new(["email"], "taken", "That email is registered")
    assert taken.schema == "" and taken.params == %{}

    assert %{
             "formErrors" => [],
             "fieldErrors" => %{
               "username" => ["Username is required."],
               "password" => [_],
               "email" => ["That email is registered"]
             }
           } =
             [taken | issues]
             |> FeaturevisorSchemas.flatten_issues()
             |> Jason.encode!()
             |> Jason.decode!()

    assert [%{"code" => "required"} = first | _] =
             Enum.map(issues, &(&1 |> Jason.encode!() |> Jason.decode!()))

    refute Map.has_key?(first, "mutation")

    password = schemas |> FeaturevisorSchemas.get("signUp") |> Handle.field("password")

    assert password |> Handle.constraints() |> Jason.encode!() |> Jason.decode!() ==
             %{"required" => true, "minLength" => 8}

    assert %{"required" => ["username", "password"], "missing" => _} =
             schemas
             |> FeaturevisorSchemas.get("signUp")
             |> Handle.with_input(%{})
             |> Handle.progress()
             |> Jason.encode!()
             |> Jason.decode!()
  end

  test "keys the datafile does not have leave nothing behind beyond a bounded record" do
    schemas = FeaturevisorSchemas.create(instance())
    table = FeaturevisorSchemas.store(schemas).table

    for n <- 1..3000 do
      assert {:error, [%{code: "schemaNotFound"}]} =
               FeaturevisorSchemas.validate(schemas, "missing-#{n}", %{})

      refute Handle.can_search?(FeaturevisorSchemas.get(schemas, "missing-#{n}"))
    end

    assert :ets.info(table, :size) <= 1024 + 8
  end

  test "reads a schema again once the datafile changes, and keeps nothing for a key it lacks" do
    f = instance()
    schemas = FeaturevisorSchemas.create(f)

    for _ <- 1..70, do: assert({:ok, _} = FeaturevisorSchemas.validate(schemas, "signUp", @valid))

    # A schema that changes under the same revision is read as it is now.
    stricter = put_in(@schemas, ["signUp", "properties", "username", "minLength"], 20)
    Featurevisor.set_datafile(f, datafile("1", stricter))

    assert {:error, [%{code: "minLength"}]} =
             FeaturevisorSchemas.validate(schemas, "signUp", @valid)

    for n <- 1..50, do: FeaturevisorSchemas.validate(schemas, "missing-#{n}", %{})
    table = FeaturevisorSchemas.store(schemas).table

    kept = fn ->
      Enum.count(:persistent_term.get(), fn
        {{FeaturevisorSchemas.Store, ^table, _generation}, _schemas} -> true
        _ -> false
      end)
    end

    # The earlier generation is erased by the owner, a few seconds on, with the next ones.
    for _ <- 1..70, do: FeaturevisorSchemas.validate(schemas, "signUp", @valid)
    assert kept.() in [1, 2]
    FeaturevisorSchemas.close(schemas)
    Process.sleep(50)
    assert kept.() == 0
  end

  test "a process keeps at most 32 descriptions, whatever it describes" do
    schemas = FeaturevisorSchemas.create(instance())
    sign_up = FeaturevisorSchemas.get(schemas, "signUp")

    for n <- 1..100 do
      view = Handle.with_input(sign_up, %{"username" => "user-#{n}"})
      Handle.constraints(Handle.field(view, "username"))
    end

    kept = Process.get({Handle, :described})
    assert length(kept) == 32
  end

  test "a new context rebuilds nothing kept of the datafile, and a datafile does" do
    f = instance()
    schemas = FeaturevisorSchemas.create(f)
    table = FeaturevisorSchemas.store(schemas).table

    kept = fn ->
      :persistent_term.get()
      |> Enum.filter(&match?({{FeaturevisorSchemas.Store, ^table, _generation}, _}, &1))
      |> Enum.map(fn {{_, _, generation}, _} -> generation end)
    end

    for _ <- 1..70, do: FeaturevisorSchemas.validate(schemas, "signUp", @valid)
    [generation] = kept.()

    for n <- 1..5 do
      Featurevisor.set_context(f, %{"round" => n})
      for _ <- 1..70, do: FeaturevisorSchemas.validate(schemas, "signUp", @valid)
    end

    assert kept.() == [generation]

    Featurevisor.set_datafile(f, datafile("2", @schemas))
    for _ <- 1..70, do: FeaturevisorSchemas.validate(schemas, "signUp", @valid)
    assert generation not in kept.() or length(kept.()) == 2
  end

  test "an instance that dies takes its owner, table and kept schemas with it" do
    f = instance()
    schemas = FeaturevisorSchemas.create(f)
    %{owner: owner, table: table} = FeaturevisorSchemas.store(schemas)
    for _ <- 1..70, do: FeaturevisorSchemas.validate(schemas, "signUp", @valid)

    terms = fn ->
      Enum.count(:persistent_term.get(), &match?({{FeaturevisorSchemas.Store, ^table, _}, _}, &1))
    end

    assert terms.() == 1
    reference = Process.monitor(owner)
    Process.exit(Map.fetch!(f, :pid), :kill)
    assert_receive {:DOWN, ^reference, :process, ^owner, _reason}, 2_000
    assert :ets.info(table) == :undefined
    assert terms.() == 0
  end

  test "facts of a schema without a hash follow a datafile set with the same revision" do
    f = instance(%{"loose" => %{"type" => "string", "minLength" => 2}})
    schemas = FeaturevisorSchemas.create(f)

    assert {:ok, "  ab "} = FeaturevisorSchemas.validate(schemas, "loose", "  ab ")

    Featurevisor.set_datafile(
      f,
      datafile("1", %{"loose" => %{"type" => "string", "trim" => true, "minLength" => 2}})
    )

    assert {:ok, "ab"} = FeaturevisorSchemas.validate(schemas, "loose", "  ab ")
  end

  test "a form's messages word a field written out or nested, and an item at any index" do
    schemas =
      FeaturevisorSchemas.create(
        Featurevisor.create_featurevisor(
          datafile:
            datafile("1", %{
              "order" => %{
                "type" => "object",
                "properties" => %{
                  "address" => %{
                    "type" => "object",
                    "properties" => %{"city" => %{"type" => "string", "minLength" => 3}}
                  },
                  "rows" => %{
                    "type" => "array",
                    "items" => %{"type" => "string", "minLength" => 2}
                  }
                }
              }
            }),
          log_level: :fatal
        )
      )

    value = %{"address" => %{"city" => "x"}, "rows" => ["a", "ok", "b"]}

    messages = fn forms ->
      handle = FeaturevisorSchemas.get(schemas, "order", messages: forms)
      {:error, issues} = Handle.validate(handle, value)
      issues |> Enum.map(& &1.message) |> Enum.sort()
    end

    expected = ["Row too short", "Row too short", "City too short"] |> Enum.sort()

    written = %{
      "address.city" => %{"minLength" => "City too short"},
      "rows[]" => %{"minLength" => "Row too short"}
    }

    nested = %{
      address: %{city: %{minLength: "City too short"}},
      rows: %{"[]" => %{minLength: "Row too short"}}
    }

    assert messages.(written) == expected
    assert messages.(nested) == expected
    assert messages.(Map.merge(written, nested)) == expected
  end

  describe "checks in code" do
    @returns %{
      "hash" => "r1",
      "type" => "object",
      "properties" => %{
        "orderId" => %{"type" => "string"},
        "slug" => %{"type" => "string", "annotations" => %{"title" => "Slug"}},
        "items" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "properties" => %{"sku" => %{"type" => "string"}, "role" => %{"type" => "string"}}
          }
        }
      },
      "mutations" => [
        %{
          "key" => "withNote",
          "conditions" => "*",
          "operations" => [
            %{
              "op" => "set",
              "path" => ["properties", "note"],
              "value" => %{"type" => "string", "annotations" => %{"title" => "Note"}}
            }
          ]
        }
      ]
    }

    defp returns_schemas, do: FeaturevisorSchemas.create(instance(%{"returns" => @returns}))

    test "a failed refinement gives params that join its issue's and fill its message" do
      taken = %Refinement{
        key: "slugFree",
        path: "slug",
        message: "{slug} is taken, ask {refine} or {title}",
        check: fn _slug, _info -> {:invalid, %{slug: "ada", refine: "no", title: "no"}} end
      }

      handle = FeaturevisorSchemas.get(returns_schemas(), "returns", refine: [taken])
      {:error, [issue]} = Handle.validate(handle, %{"slug" => "ada"})

      assert issue.code == "refine"
      assert issue.params == %{"slug" => "ada", "refine" => "slugFree", "title" => "Slug"}
      assert issue.message == "ada is taken, ask slugFree or Slug"
    end

    test "the checks that reach one place run in order and stop at the first that fails" do
      parent = self()
      check = fn name, answer -> fn _value, _info -> send(parent, name) && answer end end

      refine = [
        %Refinement{key: "format", path: "slug", check: check.(:format, false)},
        %Refinement{key: "taken", path: "slug", check: check.(:taken, true)},
        %Refinement{key: "other", path: "orderId", check: check.(:other, true)}
      ]

      handle = FeaturevisorSchemas.get(returns_schemas(), "returns", refine: refine)

      {:error, [%{params: %{"refine" => "format"}}]} =
        Handle.validate(handle, %{"slug" => "a", "orderId" => "1"})

      assert_received :format
      assert_received :other
      refute_received :taken
    end

    test "a check's issue on a field only a mutation adds has that field's title" do
      noted = %Refinement{key: "noted", path: "note", check: fn _note, _info -> false end}
      handle = FeaturevisorSchemas.get(returns_schemas(), "returns", refine: [noted])
      {:error, [issue]} = Handle.validate(handle, %{"note" => "x"})

      assert issue.params["title"] == "Note"
    end

    test "reads and dependents include what checks and option sources read" do
      handle =
        FeaturevisorSchemas.get(returns_schemas(), "returns",
          option_sources: [
            %OptionSource{
              key: "orderItems",
              path: "items[].sku",
              reads: ["orderId"],
              lookup: fn _value, _info -> {:ok, %{}} end
            }
          ],
          refine: [
            %Refinement{
              key: "oneAdmin",
              path: "items",
              reads: ["items[].role"],
              check: fn _value, _info -> true end
            }
          ]
        )

      assert Handle.reads(handle) == ["orderId", "items[].role"]
      assert Handle.dependents(handle, "orderId") == ["items[].sku"]
      assert Handle.dependents(handle, "items.2.role") == ["items"]
      plain = FeaturevisorSchemas.get(returns_schemas(), "returns")
      assert Handle.reads(plain) == []
    end

    test "a check runs only for a field the value's rules have now" do
      parent = self()

      schema = %{
        "hash" => "v1",
        "type" => "object",
        "properties" => %{
          "kind" => %{"type" => "string"},
          "vat" => %{"type" => "string"}
        },
        "mutations" => [
          %{
            "key" => "business",
            "conditions" => [%{"input" => "kind", "operator" => "equals", "value" => "business"}],
            "operations" => [
              %{"op" => "set", "path" => ["properties", "vat", "excluded"], "value" => false}
            ]
          }
        ]
      }

      schema = put_in(schema, ["properties", "vat", "excluded"], true)

      handle =
        FeaturevisorSchemas.get(
          FeaturevisorSchemas.create(instance(%{"invoice" => schema})),
          "invoice",
          refine: [
            %Refinement{
              key: "registered",
              path: "vat",
              check: fn _vat, _info ->
                send(parent, :asked)
                true
              end
            }
          ]
        )

      assert {:ok, _} = Handle.validate(handle, %{"kind" => "guest", "vat" => "NL1"})
      refute_received :asked
      assert {:ok, _} = Handle.validate(handle, %{"kind" => "business", "vat" => "NL1"})
      assert_received :asked
    end

    test "a field a check reads across rows has the other rows among its dependents" do
      handle =
        FeaturevisorSchemas.get(returns_schemas(), "returns",
          refine: [
            %Refinement{
              key: "unique",
              path: "items[].sku",
              reads: ["items[].sku"],
              check: fn _sku, _info -> true end
            }
          ]
        )

      assert Handle.dependents(handle, "items.1.sku") == ["items[].sku"]
      assert Handle.dependents(handle, "orderId") == []
    end

    test "a field's handle runs a check that reads only inside the field" do
      ok = fn _value, _info -> true end

      contacts = %{
        "hash" => "con1",
        "type" => "object",
        "properties" => %{
          "contact" => %{"type" => "string"},
          "summary" => %{"type" => "string"},
          "lines" => %{
            "type" => "array",
            "items" => %{"type" => "object", "properties" => %{"qty" => %{"type" => "number"}}}
          },
          "invites" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{"name" => %{"type" => "string"}, "email" => %{"type" => "string"}}
            }
          },
          "emergencyContacts" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "properties" => %{"primary" => %{"type" => "boolean"}}
            }
          }
        }
      }

      handle =
        FeaturevisorSchemas.get(
          FeaturevisorSchemas.create(instance(%{"contacts" => contacts})),
          "contacts",
          refine: [
            %Refinement{
              key: "uniqueEmail",
              path: "invites[].email",
              reads: ["invites[].email"],
              check: ok
            },
            %Refinement{
              key: "summaryFits",
              path: "summary",
              reads: ["invites[].email"],
              check: ok
            },
            %Refinement{key: "totalFits", path: "summary", reads: ["lines"], check: ok},
            %Refinement{
              key: "onePrimary",
              path: "emergencyContacts",
              reads: ["emergencyContacts[].primary"],
              check: fn rows, _info -> Enum.count(rows, & &1["primary"]) == 1 end
            },
            %Refinement{
              key: "rowFits",
              path: "emergencyContacts[]",
              reads: ["emergencyContacts[].primary"],
              check: fn row, _info -> row["primary"] != nil end
            }
          ]
        )

      field = &Handle.field(handle, &1)

      {:error, [issue]} =
        Handle.validate(field.("emergencyContacts"), [%{"primary" => true}, %{"primary" => true}])

      assert issue.code == "refine"
      assert {:ok, _} = Handle.validate(field.("emergencyContacts"), [%{"primary" => true}])

      # A row's handle does not hold the other rows that a read of `[]` names, so it runs none of them.
      assert {:ok, _} = Handle.validate(field.("emergencyContacts.1"), %{})

      # What reads around a field is a dependent, and what reads across rows stays for a row.
      assert Handle.dependents(handle, "lines.0.qty") == ["summary"]
      assert Handle.dependents(handle, "invites.0") == ["invites[].email", "summary"]
      assert Handle.dependents(handle, "invites.1.name") == []
      assert Handle.dependents(handle, "invites") == ["summary"]
    end

    test "params a check gives hold JSON values, or the check fails closed" do
      refine = fn params ->
        %Refinement{key: "bad", path: "slug", check: fn _slug, _info -> {:invalid, params} end}
      end

      s = returns_schemas()

      {:error, [fine]} =
        Handle.validate(
          FeaturevisorSchemas.get(s, "returns", refine: [refine.(%{taken: ["a", 1]})]),
          %{"slug" => "x"}
        )

      assert fine.code == "refine"

      {:error, [broken]} =
        Handle.validate(
          FeaturevisorSchemas.get(s, "returns", refine: [refine.(%{at: {1, 2}})]),
          %{"slug" => "x"}
        )

      assert broken.code == "refineError"
    end

    test "field takes a whole number as a row's index" do
      handle = FeaturevisorSchemas.get(returns_schemas(), "returns")
      assert handle |> Handle.field("items") |> Handle.field(2) |> Handle.path() == "items.2"
    end

    test "options a call does not take are refused, naming the shape" do
      s = returns_schemas()

      assert_raise ArgumentError, ~r/takes the options/, fn ->
        FeaturevisorSchemas.get(s, "returns", context: %{"plan" => "paid"})
      end

      handle = FeaturevisorSchemas.get(s, "returns")

      assert_raise ArgumentError, ~r/context: context/, fn ->
        Handle.validate(handle, %{}, plan: "paid")
      end

      assert_raise ArgumentError, ~r/context: context/, fn ->
        Handle.from_form_data(handle, "slug=a", locale: "nl")
      end
    end
  end

  test "words issues from the form, the application and the translator" do
    f = instance()

    schemas =
      FeaturevisorSchemas.create(f,
        messages: %{
          required: "{title} is needed",
          minLength: fn params, _info -> "At least #{params["minLength"]}" end
        }
      )

    {:error, issues} = FeaturevisorSchemas.validate(schemas, "signUp", %{"password" => "x"})
    assert Enum.sort(Enum.map(issues, & &1.message)) == ["At least 8", "Username is needed"]

    form =
      FeaturevisorSchemas.get(schemas, "signUp",
        messages: %{"password" => %{"minLength" => "Use {minLength} characters or more"}}
      )

    {:error, issues} = Handle.validate(form, %{"password" => "x"})

    assert Enum.sort(Enum.map(issues, & &1.message)) == [
             "Use 8 characters or more",
             "Username is needed"
           ]

    translated =
      FeaturevisorSchemas.create(f,
        translate: fn issue, _info -> if issue.code == "required", do: "Vereist" end
      )

    {:error, [issue]} =
      FeaturevisorSchemas.validate(translated, "signUp", %{"password" => "long enough"})

    assert issue.message == "Vereist"
  end

  test "passes over an application or form message that is neither text nor a function" do
    f = instance()
    schemas = FeaturevisorSchemas.create(f, messages: %{required: nil, minLength: 5})

    {:error, issues} = FeaturevisorSchemas.validate(schemas, "signUp", %{"password" => "x"})

    assert Enum.sort(Enum.map(issues, & &1.message)) == [
             "Username is required.",
             ~s|Value at "password" must be at least 8 characters long (got 1).|
           ]

    form =
      FeaturevisorSchemas.get(schemas, "signUp", messages: %{"password" => %{"minLength" => 7}})

    {:error, issues} = Handle.validate(form, %{"password" => "x", "username" => "ada"})

    assert Enum.map(issues, & &1.message) == [
             ~s|Value at "password" must be at least 8 characters long (got 1).|
           ]
  end

  test "gives a field whose key starts with a digit the handle at gives" do
    schemas =
      FeaturevisorSchemas.create(
        instance(%{
          "account" => %{
            "hash" => "a1",
            "type" => "object",
            "properties" => %{"2fa" => %{"type" => "boolean"}, "2024" => %{"type" => "string"}}
          }
        })
      )

    handle = FeaturevisorSchemas.get(schemas, "account")
    fields = Handle.fields(handle)

    assert Enum.find(fields, &(Handle.name(&1) == "2fa")) == Handle.field(handle, "2fa")
    assert Enum.find(fields, &(Handle.name(&1) == "2024")) != Handle.field(handle, "2024")
  end

  test "selects a oneOf branch by kind, and reports no match for another kind" do
    schemas =
      FeaturevisorSchemas.create(
        instance(%{
          "either" => %{
            "hash" => "e1",
            "oneOf" => [%{"type" => "string", "minLength" => 2}, %{"type" => "number"}]
          }
        })
      )

    assert codes(FeaturevisorSchemas.validate(schemas, "either", "a")) == ["minLength"]
    assert codes(FeaturevisorSchemas.validate(schemas, "either", 3)) == []
    assert codes(FeaturevisorSchemas.validate(schemas, "either", true)) == ["oneOf"]
  end

  test "runs refinements after the rules where they found nothing" do
    sign_up =
      FeaturevisorSchemas.get(FeaturevisorSchemas.create(instance()), "signUp",
        refine: [
          %Refinement{
            key: "passwordsMatch",
            path: "confirm",
            reads: ["password"],
            message: "Passwords must match",
            check: fn value, info -> value == CheckInfo.read(info, "password") end
          },
          %Refinement{
            key: "usernameFree",
            path: "username",
            check: fn value, _info -> value != "taken" end
          },
          %Refinement{
            key: "unreachable",
            path: "city",
            check: fn _value, _info -> {:error, :timeout} end
          },
          %Refinement{key: "broken", path: "country", check: fn _value, _info -> raise "down" end}
        ]
      )

    assert {:ok, _} = Handle.validate(sign_up, @valid)

    {:error, issues} =
      Handle.validate(sign_up, %{
        "username" => "taken",
        "password" => "long enough",
        "confirm" => "other",
        "city" => "Utrecht",
        "country" => "nl"
      })

    assert Enum.map(issues, & &1.code) == ["refine", "refine", "refineError", "refineError"]
    assert Enum.at(issues, 0).message == "Passwords must match"
    assert Enum.at(issues, 1).params == %{"refine" => "usernameFree", "title" => "Username"}
    assert Enum.at(issues, 2).message == ~s(Value at "city" could not be checked.)

    # A rule's issue at the field, or in a field a check reads, holds the check back.
    assert codes(
             Handle.validate(sign_up, %{
               "username" => "ab",
               "password" => "short",
               "confirm" => "other"
             })
           ) == ["minLength", "minLength"]
  end

  test "looks up values and suggests choices from option sources" do
    cities = %{"utrecht" => "Utrecht", "rotterdam" => "Rotterdam", "amsterdam" => "Amsterdam"}

    source = %OptionSource{
      key: "cities",
      path: "city",
      search: fn query, _info ->
        {:ok,
         for(
           {value, title} <- cities,
           String.starts_with?(String.downcase(title), String.downcase(query)),
           do: %{"value" => value, "title" => title}
         )}
      end,
      lookup: fn value, _info ->
        case Map.fetch(cities, value) do
          {:ok, title} -> {:ok, %{"title" => title}}
          :error -> :error
        end
      end
    }

    sign_up =
      FeaturevisorSchemas.get(FeaturevisorSchemas.create(instance()), "signUp",
        option_sources: [source]
      )

    city = Handle.field(sign_up, "city")
    assert Handle.can_search?(city)
    refute Handle.can_search?(Handle.field(sign_up, "username"))
    assert {:ok, [%Option{value: "utrecht", title: "Utrecht"}]} = Handle.search(city, "ut")
    assert {:ok, %Option{title: "Rotterdam"}} = Handle.lookup(city, "rotterdam")
    assert Handle.lookup(city, "amstelveen") == :error
    # The schema's own choices come first.
    assert {:ok, %Option{value: "nl"}} = Handle.lookup(Handle.field(sign_up, "country"), "nl")

    {:error, [issue]} =
      Handle.validate(sign_up, %{
        "username" => "ada",
        "password" => "long enough",
        "city" => "amstelveen"
      })

    assert issue.code == "enum"
    assert issue.params == %{"optionSource" => "cities"}
    assert issue.message == ~s(Value at "city" is not one of its choices.)
  end

  test "reads patterns as JavaScript does" do
    schemas = FeaturevisorSchemas.create(instance())
    code = &Map.put(@valid, "code", &1)
    # Anchors are the start and end of the value, never of a line.
    assert FeaturevisorSchemas.valid?(schemas, "signUp", code.("DE"))
    refute FeaturevisorSchemas.valid?(schemas, "signUp", code.("DE\n"))
    refute FeaturevisorSchemas.valid?(schemas, "signUp", code.("x\nDE"))
    # A whitespace class takes JavaScript's whitespace, such as a no break space and the BOM.
    assert FeaturevisorSchemas.valid?(schemas, "spaced", "a b")
    assert FeaturevisorSchemas.valid?(schemas, "spaced", "a﻿b")
    # A brace that starts no quantifier does not compile with the u flag, so it fails every value,
    # as in JavaScript.
    refute FeaturevisorSchemas.valid?(schemas, "braces", "a{")
    assert FeaturevisorSchemas.valid?(schemas, "dots", "a\u0085b")
    refute FeaturevisorSchemas.valid?(schemas, "dots", "a\rb")
    # The u flag reads code points, so a dot takes an emoji whole.
    assert FeaturevisorSchemas.valid?(schemas, "dots", "a\u{1F600}b")
    # An escape without a meaning, such as \h, PCRE's horizontal space, does not compile with u.
    refute FeaturevisorSchemas.valid?(schemas, "hexless", "h")
    refute FeaturevisorSchemas.valid?(schemas, "hexless", " ")
    # Text that is not UTF-8 matches no pattern.
    refute FeaturevisorSchemas.valid?(schemas, "signUp", code.(<<0xC3>>))

    # A pattern :re cannot compile, here a lookbehind of varying length, fails every value, and says so once.
    assert codes(FeaturevisorSchemas.validate(schemas, "broken", "ab")) == ["pattern"]
    FeaturevisorSchemas.validate(schemas, "broken", "b")
    assert count_diagnostics("schema_pattern_unsupported") == 3
  end

  test "counts lengths in code points, not graphemes" do
    schemas =
      FeaturevisorSchemas.create(instance(%{"short" => %{"type" => "string", "maxLength" => 1}}))

    # é written as e and a combining accent is one grapheme and two code points.
    refute FeaturevisorSchemas.valid?(schemas, "short", "é")
    assert FeaturevisorSchemas.valid?(schemas, "short", "é")
  end

  test "reports a missing schema or field as an issue, once" do
    schemas = FeaturevisorSchemas.create(instance())
    {:error, [missing]} = FeaturevisorSchemas.validate(schemas, "nothing", %{})
    assert missing.code == "schemaNotFound"
    assert missing.message == ~s(Schema "nothing" was not found.)
    FeaturevisorSchemas.validate(schemas, "nothing", %{})
    assert count_diagnostics("schema_not_found") == 1

    {:error, [field]} =
      schemas
      |> FeaturevisorSchemas.get("signUp")
      |> Handle.field("address.city")
      |> Handle.validate("x")

    assert field.params == %{"schema" => "signUp", "field" => "address.city"}

    assert FeaturevisorSchemas.keys(schemas) == [
             "braces",
             "broken",
             "dots",
             "hexless",
             "signUp",
             "spaced"
           ]

    assert FeaturevisorSchemas.has?(schemas, "signUp")
    refute FeaturevisorSchemas.has?(schemas, "nothing")
  end

  test "reads the current datafile and tells when a schema changes" do
    f = instance()
    sign_up = FeaturevisorSchemas.get(FeaturevisorSchemas.create(f), "signUp")
    parent = self()
    stop = Handle.subscribe(sign_up, fn -> send(parent, :changed) end)
    assert Handle.constraints(Handle.field(sign_up, "username")).min_length == 3
    # A datafile that leaves the schema alone changes nothing.
    Featurevisor.set_datafile(f, datafile("2", %{}))
    refute_received :changed

    Featurevisor.set_datafile(
      f,
      datafile("3", %{
        "signUp" => %{
          "hash" => "s2",
          "type" => "object",
          "properties" => %{"username" => %{"type" => "string", "minLength" => 5}}
        }
      })
    )

    assert_received :changed
    assert Handle.constraints(Handle.field(sign_up, "username")).min_length == 5
    assert codes(Handle.validate(sign_up, %{"username" => "ada"})) == ["minLength"]
    stop.()

    Featurevisor.set_datafile(
      f,
      datafile("4", %{"signUp" => %{"hash" => "s3", "type" => "object"}})
    )

    refute_received :changed
  end

  test "rules change with the context and the input" do
    profile = %{
      "hash" => "a1",
      "type" => "object",
      "properties" => %{},
      "required" => [],
      "mutations" => [
        %{
          "key" => "nl",
          "conditions" => [%{"attribute" => "country", "operator" => "equals", "value" => "nl"}],
          "operations" => [
            %{
              "op" => "set",
              "path" => ["properties", "postcode"],
              "value" => %{"type" => "string", "pattern" => "^[0-9]{4}[A-Z]{2}$"}
            },
            %{"op" => "append", "path" => ["required"], "value" => "postcode"}
          ]
        }
      ]
    }

    schemas = FeaturevisorSchemas.create(instance(%{"profile" => profile}))
    assert FeaturevisorSchemas.valid?(schemas, "profile", %{})

    {:error, [issue]} =
      FeaturevisorSchemas.validate(schemas, "profile", %{}, context: %{"country" => "nl"})

    assert {issue.code, issue.path, issue.mutation} == {"required", ["postcode"], "nl"}

    assert FeaturevisorSchemas.valid?(schemas, "profile", %{"postcode" => "1234AB"},
             context: %{"country" => "nl"}
           )

    view =
      schemas
      |> FeaturevisorSchemas.get("profile")
      |> Handle.with_input(%{}, context: %{"country" => "nl"})

    assert Enum.map(Handle.fields(view), &Handle.name/1) == ["postcode"]
  end

  test "a schema that references itself follows the value and fails closed in a loop" do
    schemas =
      FeaturevisorSchemas.create(
        instance(%{
          "list" => %{
            "hash" => "l1",
            "type" => "array",
            "items" => %{"oneOf" => [%{"schema" => "list"}, %{"type" => "string"}]}
          },
          "tree" => %{"hash" => "t1", "oneOf" => [%{"schema" => "tree"}, %{"type" => "string"}]}
        })
      )

    assert FeaturevisorSchemas.valid?(schemas, "list", ["a", ["b", ["c"]]])
    assert codes(FeaturevisorSchemas.validate(schemas, "list", [1])) == ["oneOf"]
    # A branch that leads back to the schema at the same value fails closed at once, so the
    # string is taken by its own branch and by the one that reaches it through the reference.
    assert codes(FeaturevisorSchemas.validate(schemas, "tree", "a")) == ["oneOf"]
    assert codes(FeaturevisorSchemas.validate(schemas, "tree", 1)) == ["oneOf"]
    assert count_diagnostics("schema_reference_depth") == 1
  end

  # An instance whose diagnostics reach the test whole.
  defp watched(schemas) do
    parent = self()

    Featurevisor.create_featurevisor(
      datafile: datafile("1", schemas),
      log_level: :warn,
      on_diagnostic: fn diagnostic -> send(parent, {:reported, diagnostic}) end
    )
  end

  defp reported(code, found \\ []) do
    receive do
      {:reported, %{code: ^code} = diagnostic} -> reported(code, [diagnostic | found])
    after
      0 -> Enum.reverse(found)
    end
  end

  test "reports a check that raises, exits or answers an error once per revision" do
    f = watched(@schemas)
    schemas = FeaturevisorSchemas.create(f)

    sign_up =
      FeaturevisorSchemas.get(schemas, "signUp",
        refine: [
          %Refinement{key: "down", path: "city", check: fn _value, _info -> raise "down" end},
          %Refinement{
            key: "slow",
            path: "country",
            check: fn _value, _info -> {:error, :late} end
          },
          %Refinement{key: "quits", path: "", check: fn _value, _info -> exit(:gone) end}
        ]
      )

    value = Map.merge(@valid, %{"city" => "Utrecht", "country" => "nl"})
    assert codes(Handle.validate(sign_up, value)) == ["refineError", "refineError", "refineError"]
    Handle.validate(sign_up, value)

    found = Enum.sort_by(reported("schema_check_error"), & &1.details.check)
    assert Enum.map(found, & &1.details.check) == ["down", "quits", "slow"]
    assert Enum.map(found, & &1.level) == [:error, :error, :error]

    [down, quits, slow] = found

    assert down.message ==
             ~s(Check "down" of schema "signUp" threw or rejected, so the value it checks fails closed.)

    assert down.details == %{schemaKey: "signUp", check: "down", path: "city"}
    assert %RuntimeError{message: "down"} = down.original_error
    assert quits.details.path == ""
    assert quits.original_error == :gone
    assert slow.original_error == :late

    # A new datafile revision reports again.
    Featurevisor.set_datafile(f, datafile("2", @schemas))
    Handle.validate(sign_up, value)
    assert length(reported("schema_check_error")) == 3
  end

  test "reports a pattern and a missing schema again for a new revision" do
    f = watched(@schemas)
    schemas = FeaturevisorSchemas.create(f)

    for revision <- ["1", "2"] do
      Featurevisor.set_datafile(f, datafile(revision, @schemas))
      FeaturevisorSchemas.validate(schemas, "broken", "ab")
      FeaturevisorSchemas.validate(schemas, "broken", "ab")
      FeaturevisorSchemas.validate(schemas, "nothing", %{})
    end

    assert length(reported("schema_pattern_unsupported")) == 2
    assert length(reported("schema_not_found")) == 2
  end

  test "words the reference depth limit as a nesting limit" do
    schemas =
      FeaturevisorSchemas.create(
        watched(%{
          "nest" => %{"hash" => "n1", "type" => "array", "items" => %{"schema" => "nest"}}
        })
      )

    nested = fn depth -> Enum.reduce(1..depth, [], fn _, inner -> [inner] end) end
    assert FeaturevisorSchemas.valid?(schemas, "nest", nested.(128))
    refute FeaturevisorSchemas.valid?(schemas, "nest", nested.(130))

    assert [%{message: message}] = reported("schema_reference_depth")

    assert message ==
             ~s(Schema "nest" fails the value closed, since its references nest more than 128 deep in the value, or come back to it at the same value.)
  end

  test "the translator runs last, so it sees the mutation that changed a rule" do
    parent = self()

    schemas = %{
      "profile" => %{
        "hash" => "m1",
        "type" => "object",
        "properties" => %{"name" => %{"type" => "string"}},
        "mutations" => [
          %{
            "key" => "strict",
            "conditions" => [%{"attribute" => "strict", "operator" => "equals", "value" => true}],
            "operations" => [
              %{"op" => "set", "path" => ["properties", "name", "minLength"], "value" => 5}
            ]
          }
        ]
      }
    }

    translated =
      FeaturevisorSchemas.create(instance(schemas),
        translate: fn issue, _info ->
          send(parent, {:translated, issue.code, issue.mutation})
          nil
        end
      )

    FeaturevisorSchemas.validate(translated, "profile", %{"name" => "ab"},
      context: %{"strict" => true}
    )

    assert_received {:translated, "minLength", "strict"}
  end

  test "required holds whatever properties holds, and an unknown type fails every value" do
    schemas =
      FeaturevisorSchemas.create(
        instance(%{
          "bare" => %{"hash" => "r1", "type" => "object", "required" => ["a"]},
          "open" => %{
            "hash" => "r2",
            "type" => "object",
            "additionalProperties" => %{"type" => "string"},
            "required" => ["en"]
          },
          "odd" => %{"hash" => "r3", "type" => "null"},
          "address" => %{
            "hash" => "r4",
            "type" => "object",
            "properties" => %{"city" => %{"type" => "string", "minLength" => 2}},
            "required" => ["city"]
          },
          "checkout" => %{
            "hash" => "r5",
            "type" => "object",
            "properties" => %{
              "billing" => %{"schema" => "address"},
              "shipping" => %{"schema" => "address"}
            }
          }
        })
      )

    assert {:error, [%{path: ["a"], params: %{"key" => "a"}}]} =
             FeaturevisorSchemas.validate(schemas, "bare", %{})

    assert {:error, [%{path: ["en"]}]} =
             FeaturevisorSchemas.validate(schemas, "open", %{"nl" => "Hallo"})

    assert {:error, [%{code: "type", params: %{"type" => "null"}}]} =
             FeaturevisorSchemas.validate(schemas, "odd", nil)

    checkout = FeaturevisorSchemas.get(schemas, "checkout")
    constraints = Handle.field_constraints(checkout)
    assert constraints["billing.city"].min_length == 2
    assert constraints["shipping.city"] == constraints["billing.city"]
    assert constraints["shipping.city"].required

    # A key `required` lists is required beside properties as well.
    open = FeaturevisorSchemas.get(schemas, "open")
    assert Handle.constraints(Handle.field(open, "en")).required
  end

  test "a missing field is not a missing schema" do
    schemas = FeaturevisorSchemas.create(watched(@schemas))

    {:error, [issue]} =
      schemas
      |> FeaturevisorSchemas.get("signUp")
      |> Handle.field("nowhere")
      |> Handle.validate("x")

    assert issue.code == "schemaNotFound"
    assert issue.params == %{"schema" => "signUp", "field" => "nowhere"}
    assert reported("schema_not_found") == []

    FeaturevisorSchemas.get(schemas, "absent") |> Handle.field("x") |> Handle.validate("x")
    assert length(reported("schema_not_found")) == 1
  end

  test "caches each pattern once, failures too, and stays within its limit" do
    {:ok, owner} = FeaturevisorSchemas.Owner.start(self())
    table = FeaturevisorSchemas.Owner.table(owner)
    alias FeaturevisorSchemas.Patterns

    assert Patterns.compile("^a$", table) == Patterns.compile("^a$", table)
    assert Patterns.compile("(?<=a+)b", table) == nil
    assert [{_, nil}] = :ets.lookup(table, {:pattern, "(?<=a+)b"})

    for index <- 1..5000, do: Patterns.compile("^a#{index}$", table)
    patterns = :ets.select_count(table, [{{{:pattern, :_}, :_}, [], [true]}])
    assert patterns <= 4096
    FeaturevisorSchemas.Owner.stop(owner)
  end

  test "shares a Featurevisor instance between instances and closes cleanly" do
    f = instance()
    first = FeaturevisorSchemas.create(f)
    second = FeaturevisorSchemas.create(f)

    assert FeaturevisorSchemas.valid?(first, "signUp", @valid) and
             FeaturevisorSchemas.valid?(second, "signUp", @valid)

    assert Featurevisor.has_module?(f, "@featurevisor/schemas")
    FeaturevisorSchemas.close(first)
    refute Featurevisor.has_module?(f, "@featurevisor/schemas")
    assert FeaturevisorSchemas.valid?(second, "signUp", @valid)
    third = FeaturevisorSchemas.create(f)
    assert FeaturevisorSchemas.valid?(third, "signUp", @valid)
    FeaturevisorSchemas.close(third)
    assert count_diagnostics("duplicate_module") == 0
  end

  test "validates from many processes at once" do
    sign_up = FeaturevisorSchemas.get(FeaturevisorSchemas.create(instance()), "signUp")

    results =
      1..200
      |> Task.async_stream(fn step ->
        if rem(step, 2) == 0,
          do: Handle.valid?(sign_up, @valid),
          else: not Handle.valid?(sign_up, %{"username" => "a", "password" => "b"})
      end)
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results)
  end

  defp form(schemas) do
    datafile = %{"schemaVersion" => "4", "revision" => "1", "segments" => %{}, "features" => %{}}

    [datafile: Jason.encode!(Map.put(datafile, "schemas", schemas)), log_level: :fatal]
    |> Featurevisor.create_featurevisor()
    |> FeaturevisorSchemas.create()
  end

  defp object(properties, more \\ %{}),
    do: Map.merge(%{"type" => "object", "properties" => properties}, more)

  defp text, do: %{"type" => "string"}

  defp messages({:error, issues}), do: Enum.map(issues, & &1.message)
  defp messages({:ok, _value}), do: []

  defp noted do
    object(%{"text" => text(), "note" => text()}, %{
      "mutations" => [
        %{
          "key" => "noted",
          "conditions" => [%{"input" => "text", "operator" => "exists"}],
          "operations" => [
            %{"op" => "set", "path" => ["properties", "note", "minLength"], "value" => 2}
          ]
        }
      ]
    })
  end

  test "the dependents of a value of an open object are those of the same key" do
    titles = object(%{"en" => text()}, %{"additionalProperties" => noted()})

    rows = %{
      "type" => "array",
      "items" => %{"type" => "object", "additionalProperties" => noted()}
    }

    page =
      FeaturevisorSchemas.get(
        form(%{"page" => object(%{"titles" => titles, "rows" => rows})}),
        "page"
      )

    assert Handle.dependents(page, "titles.nl.text") == ["titles.nl.note", "titles.en"]

    assert Handle.dependents(page, ~s(titles["nl.be"].text)) ==
             [~s(titles["nl.be"].note), "titles.en"]

    assert Handle.dependents(page, "rows.1.nl.text") == ["rows.1.nl.note"]
    assert Handle.dependents(page, "titles.en.text") == []
  end

  test "dependents follow a new datafile, also where only a referenced schema has changed" do
    schemas = fn reads ->
      %{
        "page" => %{
          "hash" => "p",
          "type" => "object",
          "properties" => %{"home" => %{"schema" => "address"}},
          "required" => ["home"]
        },
        "address" => %{
          "hash" => "a",
          "type" => "object",
          "properties" => Map.new(["country", "city", "zip"], &{&1, %{"type" => "string"}}),
          "mutations" => [
            %{
              "key" => "zip",
              "conditions" => [%{"input" => reads, "operator" => "exists"}],
              "operations" => [
                %{"op" => "set", "path" => ["properties", "zip", "maxLength"], "value" => 4}
              ]
            }
          ]
        }
      }
    end

    f = Featurevisor.create_featurevisor(datafile: datafile("1", schemas.("country")))
    page = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("page")
    home = Handle.field(page, "home")

    assert Handle.dependents(page, "home.country") == ["home.zip"]
    assert Handle.dependents(page, "home.city") == []
    assert Handle.dependents(home, "country") == ["zip"]

    Featurevisor.set_datafile(f, datafile("1", schemas.("city")))

    assert Handle.dependents(page, "home.country") == []
    assert Handle.dependents(page, "home.city") == ["home.zip"]
    assert Handle.dependents(home, "city") == ["zip"]

    Featurevisor.set_datafile(f, datafile("2", %{}), true)
    assert Handle.dependents(page, "home.city") == []
  end

  test "the keys an open object requires without listing are among its dependents" do
    titles =
      object(%{"en" => text()}, %{"additionalProperties" => text(), "required" => ["nl"]})

    page = FeaturevisorSchemas.get(form(%{"page" => object(%{"titles" => titles})}), "page")

    assert Handle.dependents(page, "titles.en") == ["titles.nl"]
    assert Handle.dependents(page, "titles.de") == ["titles.en", "titles.nl"]
  end

  test "progress counts inside the values of an open object, after its fields, by name" do
    label = object(%{"text" => text()}, %{"required" => ["text"]})

    titles =
      object(%{"en" => label}, %{"additionalProperties" => label, "required" => ["en", "fr"]})

    handle = FeaturevisorSchemas.get(form(%{"titles" => titles}), "titles")
    input = %{"nl" => %{"text" => "Thuis"}, "de" => %{}, "en" => %{}}
    progress = Handle.progress(Handle.with_input(handle, input))

    assert progress.required == ["fr", "en.text", "de.text", "nl.text"]
    assert progress.missing == ["fr", "en.text", "de.text"]
  end

  test "progress counts a schema that holds itself at every depth the value reaches" do
    replies = %{"type" => "array", "items" => %{"schema" => "comment"}}
    comment = object(%{"text" => text(), "replies" => replies}, %{"required" => ["text"]})

    chain =
      object(%{"name" => text(), "next" => %{"schema" => "chain"}}, %{
        "required" => ["name", "next"]
      })

    s = form(%{"comment" => comment, "chain" => chain})

    value = %{
      "text" => "Hello",
      "replies" => [%{"replies" => [%{"text" => "Hi", "replies" => [%{}]}]}]
    }

    assert Handle.progress(Handle.with_input(FeaturevisorSchemas.get(s, "comment"), value)).missing ==
             ["replies.0.text", "replies.0.replies.0.replies.0.text"]

    asked = Handle.with_input(FeaturevisorSchemas.get(s, "chain"), %{"next" => %{"name" => "b"}})
    assert Handle.progress(asked).missing == ["name"]
  end

  test "every issue about an item or a value of an open object has its title and key" do
    whole = fn message ->
      conditions = [%{"input" => "by", "operator" => "equals", "value" => "entry"}]
      entry = %{"key" => "entry", "conditions" => conditions, "message" => message}
      object(%{"by" => text()}, %{"issues" => [entry]})
    end

    rows = %{
      "type" => "array",
      "annotations" => %{"title" => "Rows"},
      "items" => whole.("{title}, entry")
    }

    labels = %{"type" => "object", "additionalProperties" => whole.("{key}, entry")}

    refine =
      for {key, path, message} <- [
            {"row", "rows[]", "{title}, check"},
            {"label", "labels.*", "{key}, check"}
          ],
          do: %Refinement{key: key, path: path, message: message, check: fn _, _ -> false end}

    s = form(%{"form" => object(%{"rows" => rows, "labels" => labels})})

    handle =
      FeaturevisorSchemas.get(s, "form",
        refine: refine,
        messages: %{
          "rows[]" => %{"type" => "{title}, rule"},
          "labels.*" => %{"type" => "{key}, rule"}
        }
      )

    given = %{
      "rows" => [1, %{"by" => "entry"}, %{}],
      "labels" => %{"nl" => 1, "a.b" => %{"by" => "entry"}, "de" => %{}}
    }

    assert Enum.sort(messages(Handle.validate(handle, given))) == [
             "Rows, check",
             "Rows, entry",
             "Rows, rule",
             "a.b, entry",
             "de, check",
             "nl, rule"
           ]

    view = Handle.with_input(handle, given)

    for {path, own, message} <- [
          {"rows.0", 1, "Rows, rule"},
          {"rows.1", %{"by" => "entry"}, "Rows, entry"},
          {"rows.2", %{}, "Rows, check"},
          {"labels.nl", 1, "nl, rule"},
          {~s(labels["a.b"]), %{"by" => "entry"}, "a.b, entry"},
          {"labels.de", %{}, "de, check"}
        ] do
      assert messages(Handle.validate(Handle.field(view, path), own)) == [message], path
    end
  end

  test "a group nobody filled in asks for no other, and one that is asked for does" do
    group = fn field -> object(%{field => text()}, %{"required" => [field]}) end

    form =
      object(
        %{
          "code" => %{"type" => "string", "blank" => "absent"},
          "billing" => group.("name"),
          "shipping" => group.("street"),
          "contact" => group.("phone")
        },
        %{
          "dependentRequired" => %{
            "code" => ["shipping"],
            "billing" => ["shipping"],
            "shipping" => ["contact"]
          }
        }
      )

    handle = FeaturevisorSchemas.get(form(%{"f" => form}), "f")
    untouched = %{"billing" => %{}, "shipping" => %{}, "contact" => %{}}

    assert Handle.validate(handle, untouched) == {:ok, %{}}
    assert Handle.validate(handle, Map.put(untouched, "code", " ")) == {:ok, %{}}

    {:error, issues} =
      Handle.validate(handle, %{untouched | "billing" => %{"name" => "Ada"}})

    assert Enum.sort(Enum.map(issues, &FeaturevisorSchemas.Issue.field/1)) ==
             ["contact.phone", "shipping.street"]
  end

  test "a key added to an open object is still there when the form opens again" do
    page = object(%{"title" => %{"type" => "string", "blank" => "absent"}})
    pages = %{"type" => "object", "additionalProperties" => page}
    form = object(%{"cover" => page, "pages" => pages})
    handle = FeaturevisorSchemas.get(form(%{"f" => form}), "f")
    saved = %{"en" => %{"title" => "Hello"}, "nl" => %{"title" => ""}}

    assert Handle.starting_values(handle, %{"cover" => %{"title" => ""}, "pages" => saved}) ==
             %{"pages" => saved}

    assert Handle.starting_values(handle, %{"pages" => %{"nl" => %{}}}) ==
             %{"pages" => %{"nl" => %{}}}
  end

  test "a field alone in an optional object that is empty or absent is not required" do
    at = object(%{"city" => text()}, %{"required" => ["city"]})
    handle = FeaturevisorSchemas.get(form(%{"a" => object(%{"at" => at})}), "a")

    for input <- [%{}, %{"at" => %{}}] do
      field = Handle.field(Handle.with_input(handle, input), "at.city")
      assert Handle.validate(field, :undefined) == {:ok, :undefined}, inspect(input)
    end
  end

  test "a required key of an open object that holds an empty object is not missing" do
    open = %{
      "type" => "object",
      "additionalProperties" => %{"type" => "object"},
      "required" => ["nl"]
    }

    handle = FeaturevisorSchemas.get(form(%{"c" => object(%{"o" => open})}), "c")

    assert Handle.progress(Handle.with_input(handle, %{"o" => %{"nl" => %{}}})).missing == []
  end

  test "variants can be told apart by schemas that hold their constants" do
    branch = fn method, field ->
      object(%{"method" => method, field => text()}, %{"required" => ["method", field]})
    end

    card = %{"schema" => "card", "messages" => %{"enum" => "Pay by card or bank."}}
    pay = %{"oneOf" => [branch.(card, "token"), branch.(%{"schema" => "bank"}, "iban")]}

    order =
      form(%{
        "order" => object(%{"pay" => pay}),
        "card" => %{"type" => "string", "const" => "card"},
        "bank" => %{"type" => "string", "const" => "bank"}
      })
      |> FeaturevisorSchemas.get("order")

    said = fn value -> messages(Handle.validate(order, %{"pay" => value})) end

    assert said.(%{"method" => "card", "token" => "t"}) == []
    assert said.(%{"method" => "bank", "iban" => "i"}) == []
    assert said.(%{"method" => "bank"}) == [~s(Value at "pay.iban" is required.)]
    assert said.(%{"method" => "cash"}) == ["Pay by card or bank."]

    assert Enum.map(Handle.options(Handle.field(order, "pay.method")), & &1.value) ==
             ["card", "bank"]
  end
end
