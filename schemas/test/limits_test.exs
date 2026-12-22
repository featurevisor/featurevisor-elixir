defmodule FeaturevisorSchemas.LimitsTest do
  # What a request can make a validation do, what the fields of a view share, and when a change
  # is seen. The bounds on time are many times what each takes, and a fraction of what it took
  # when the work grew with the square, or worse.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{Handle, Refinement}

  @beta %{
    "key" => "beta",
    "bucketBy" => "userId",
    "traffic" => [%{"key" => "all", "segments" => "*", "percentage" => 0, "allocation" => []}]
  }

  @form %{
    "hash" => "one",
    "type" => "object",
    "properties" => %{"vat" => %{"type" => "string"}, "admin" => %{"type" => "boolean"}},
    "required" => [],
    "mutations" => [
      %{
        "key" => "nl",
        "conditions" => %{"attribute" => "country", "operator" => "equals", "value" => "nl"},
        "operations" => [%{"op" => "append", "path" => ["required"], "value" => "vat"}]
      },
      %{
        "key" => "beta",
        "conditions" => %{"feature" => "beta"},
        "operations" => [
          %{"op" => "set", "path" => ["properties", "admin", "excluded"], "value" => true}
        ]
      }
    ]
  }

  defp datafile(schemas, revision \\ "1"),
    do: %{
      "schemaVersion" => "4",
      "revision" => revision,
      "segments" => %{},
      "features" => %{"beta" => @beta},
      "variables" => %{},
      "schemas" => schemas
    }

  defp instance(schemas, options \\ %{}),
    do:
      Featurevisor.create_featurevisor(
        Map.merge(%{datafile: datafile(schemas), log_level: :fatal}, options)
      )

  defp schemas(schemas, options \\ %{}),
    do: FeaturevisorSchemas.create(instance(schemas, options))

  defp get(schemas, key, options \\ []),
    do: FeaturevisorSchemas.get(schemas(schemas), key, options)

  defp codes(handle, value, options \\ []) do
    case Handle.validate(handle, value, options) do
      {:ok, _} -> []
      {:error, issues} -> Enum.map(issues, & &1.code)
    end
  end

  defp within(milliseconds, fun) do
    {microseconds, result} = :timer.tc(fun)
    assert microseconds < milliseconds * 1000
    result
  end

  defp branch(properties, required \\ []),
    do: %{"type" => "object", "properties" => properties, "required" => required}

  defp text, do: %{"type" => "string"}

  test "branches that lead to the same schema try each value once" do
    rule = %{
      "hash" => "r",
      "oneOf" => [
        branch(%{"not" => %{"schema" => "rule"}, "a" => text()}),
        branch(
          %{"not" => %{"schema" => "rule"}, "b" => %{"type" => "string", "trim" => true}},
          ["b"]
        )
      ]
    }

    s = schemas(%{"rule" => rule})

    nest = fn value ->
      Enum.reduce(1..40, value, fn _, inner -> %{"not" => inner, "a" => "x"} end)
    end

    # Without that, forty levels would take 2 to the 40th tries.
    within(5_000, fn ->
      assert {:ok, _} = FeaturevisorSchemas.validate(s, "rule", nest.(%{"a" => "x"}))
      assert {:ok, value} = FeaturevisorSchemas.validate(s, "rule", nest.(%{"b" => " y "}))
      assert value == nest.(%{"b" => "y"})
      assert codes(FeaturevisorSchemas.get(s, "rule"), nest.(%{"c" => 1})) == ["oneOf"]
    end)
  end

  test "lists that lead to the same schema try each value once" do
    items = %{"type" => "array", "items" => %{"schema" => "list"}}

    list = %{
      "hash" => "l",
      "oneOf" => [
        items,
        Map.put(items, "maxItems", 5),
        %{"type" => "string", "trim" => true}
      ]
    }

    value = Enum.reduce(1..40, " leaf ", fn _, inner -> [inner] end)
    handle = get(%{"list" => list}, "list")

    within(5_000, fn -> assert codes(handle, value) == ["oneOf"] end)
  end

  test "a branch tried again beside another value reads what is beside it there" do
    # The size a list's items look up is trimmed by one branch around it and not by the other,
    # while the list is the same.
    by_size = fn small ->
      %{
        "lookup" => %{"table" => %{"small" => small, "large" => 9}},
        "key" => %{"input" => "size"}
      }
    end

    integers = %{"type" => "array", "items" => %{"type" => "integer"}}
    # Through a reference, as a branch that can lead back to its own schema has one.
    tags = %{
      "oneOf" => [%{"type" => "array", "items" => %{"schema" => "name"}}, integers]
    }

    limited = %{
      "oneOf" => [
        %{"type" => "array", "items" => %{"schema" => "text"}, "maxItems" => by_size.(0)},
        integers
      ]
    }

    for {schema, taken} <- [{tags, ["a"]}, {limited, []}] do
      s =
        schemas(%{
          "text" => Map.put(text(), "hash", "s"),
          "name" => %{"hash" => "n", "type" => "string", "maxLength" => by_size.(1)},
          "tags" => Map.put(schema, "hash", "t"),
          "form" => %{
            "hash" => "f",
            "oneOf" => [
              branch(%{"size" => text(), "tags" => %{"schema" => "tags"}}),
              branch(%{
                "size" => %{"type" => "string", "trim" => true},
                "tags" => %{"schema" => "tags"}
              })
            ]
          }
        })

      # The first branch waits for a size its table lacks, so only the one that trims takes it.
      assert {:ok, _} =
               FeaturevisorSchemas.validate(s, "form", %{"size" => " small ", "tags" => taken})
    end
  end

  test "a check beside many failing rows looks at each issue once" do
    team = %{
      "hash" => "t",
      "type" => "object",
      "properties" => %{
        "rows" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "properties" => %{"email" => %{"type" => "string", "minLength" => 3}}
          }
        }
      }
    }

    free = %Refinement{key: "free", path: "rows[].email", check: fn _, _ -> true end}
    handle = get(%{"team" => team}, "team", refine: [free])
    rows = for at <- 1..16_000, do: %{"email" => if(rem(at, 2) == 0, do: "user", else: "x")}

    # Comparing each row with every issue took many times this.
    within(3_000, fn -> assert length(codes(handle, %{"rows" => rows})) == 8000 end)
  end

  test "rows with mutations cost what they report" do
    row = %{
      "type" => "object",
      "properties" => %{"a" => %{"type" => "string", "minLength" => 3}},
      "mutations" => [
        %{
          "key" => "all",
          "conditions" => "*",
          "operations" => [%{"op" => "set", "path" => ["minProperties"], "value" => 1}]
        }
      ]
    }

    handle = get(%{"rows" => %{"hash" => "r", "type" => "array", "items" => row}}, "rows")
    value = List.duplicate(%{"a" => "x"}, 48_000)

    within(5_000, fn -> assert length(codes(handle, value)) == 48_000 end)
  end

  defp tree,
    do: %{
      "hash" => "t",
      "type" => "object",
      "properties" => %{
        "name" => text(),
        "children" => %{"type" => "array", "items" => %{"schema" => "tree"}}
      }
    }

  test "a path as long as a request likes places nothing" do
    handle = get(%{"tree" => tree()}, "tree")
    name = fn steps -> String.duplicate("children.0.", div(steps - 1, 2)) <> "name" end

    assert %{"children" => _} = Handle.from_form_data(handle, [{name.(255), "leaf"}])
    assert Handle.from_form_data(handle, [{name.(257), "leaf"}]) == %{}

    path = String.duplicate("children.0.", 20_000) <> "name"
    view = Handle.with_input(handle, %{"name" => "root"})

    within(5_000, fn ->
      field = Handle.field(view, path)
      assert codes(field, 1) == ["type"]
      assert Handle.valid?(field, "leaf")
      assert Handle.dependents(view, path) == []
      assert Handle.dependents(handle, path) == []
    end)
  end

  # A form of many fields, one of which is left out, so every field's validation reads the input.
  defp form(names, more) do
    fields = Map.new(names, &{&1, text()})
    fields = Map.put(fields, "code", %{"type" => "string", "excluded" => true})
    Map.merge(%{"hash" => "f", "type" => "object", "properties" => fields}, more)
  end

  defp same_entry,
    do: %{
      "issues" => [
        %{
          "key" => "same",
          "path" => "f1",
          "conditions" => %{
            "input" => "f0",
            "operator" => "equals",
            "valueFrom" => %{"input" => "f1"}
          },
          "message" => "Not the same"
        }
      ]
    }

  test "the view's own values are read once for all of its fields" do
    names = for at <- 0..1999, do: "f#{at}"
    input = names |> Map.new(&{&1, "x"}) |> Map.put("code", "secret")
    view = get(%{"form" => form(names, same_entry())}, "form") |> Handle.with_input(input)

    # Reading the whole input again for each field takes many times this.
    within(1_500, fn ->
      assert Enum.reject(names, &Handle.valid?(Handle.field(view, &1), "x")) == ["f1"]
    end)

    # A field with a value of its own is judged among the others as they are, and the view stays.
    assert Handle.valid?(Handle.field(view, "f1"), "y")
    assert Handle.valid?(Handle.field(view, "f0"), "y")
    refute Handle.valid?(Handle.field(view, "f1"), "x")
  end

  test "starting values read the view's input once for all of its rows" do
    row = %{"type" => "object", "properties" => %{"a" => %{"type" => "string", "trim" => true}}}

    rows = %{
      "hash" => "r",
      "type" => "object",
      "properties" => %{"rows" => %{"type" => "array", "items" => row}}
    }

    handle = get(%{"form" => rows}, "form")

    for size <- [1000, 4000] do
      value = %{"rows" => List.duplicate(%{"a" => " x "}, size)}

      within(5_000, fn ->
        assert length(Handle.starting_values(handle, value)["rows"]) == size
      end)
    end
  end

  test "a module's context is asked for every time" do
    country = :atomics.new(1, [])

    entry = %{
      "issues" => [
        %{
          "key" => "closed",
          "path" => "f1",
          "conditions" => %{"attribute" => "country", "operator" => "equals", "value" => "be"},
          "message" => "Closed"
        }
      ]
    }

    module = %Featurevisor.Module{
      name: "country",
      before_evaluation: fn options ->
        name = if :atomics.get(country, 1) == 0, do: "nl", else: "be"
        Map.put(options, :context, Map.put(options[:context] || %{}, "country", name))
      end
    }

    s = schemas(%{"form" => form(["f0", "f1"], entry)}, %{modules: [module]})

    view =
      s
      |> FeaturevisorSchemas.get("form")
      |> Handle.with_input(%{"f0" => "x", "f1" => "x"})

    for {at, valid} <- [{0, true}, {1, false}, {0, true}] do
      :atomics.put(country, 1, at)
      assert Handle.valid?(Handle.field(view, "f1"), "x") == valid
    end
  end

  # What a listener registered before the schemas instance hears from handles made before the change.
  defp listening(event) do
    f = instance(%{"form" => @form}, %{context: %{"userId" => "user-1"}})
    test = self()

    Featurevisor.on(f, event, fn _ ->
      receive do
        {:say, say} -> send(test, {:heard, say.()})
      after
        0 -> :ok
      end
    end)

    s = FeaturevisorSchemas.create(f)
    handle = FeaturevisorSchemas.get(s, "form")
    view = Handle.with_input(handle, %{})

    read = fn each ->
      [
        Handle.field_constraints(each)["vat"].required,
        Handle.excluded?(Handle.field(each, "admin"))
      ]
    end

    say = fn ->
      %{handle: read.(handle), view: read.(view), issues: codes(handle, %{"admin" => 1})}
    end

    before = say.()
    # Listeners run in the process that makes the change, so what to say reaches it by message.
    send(self(), {:say, say})
    {f, before, handle, Handle.version(handle)}
  end

  test "a listener registered first reads a changed context" do
    {f, before, handle, version} = listening(:context_set)
    assert before == %{handle: [false, false], view: [false, false], issues: ["type"]}

    Featurevisor.set_context(f, %{"country" => "nl"})

    assert_received {:heard,
                     %{handle: [true, false], view: [true, false], issues: ["required", "type"]}}

    assert Handle.version(handle) != version
  end

  test "a listener registered first reads a changed sticky feature" do
    {f, _, _, _} = listening(:sticky_features_set)

    Featurevisor.set_sticky_features(f, %{"beta" => %{"enabled" => true}})

    assert_received {:heard, %{handle: [false, true], view: [false, true], issues: []}}
  end

  test "a listener registered first reads a new datafile" do
    for revision <- ["2", "1"] do
      {f, _, _, _} = listening(:datafile_set)

      next =
        @form |> Map.delete("mutations") |> Map.merge(%{"hash" => "two", "required" => ["vat"]})

      Featurevisor.set_datafile(f, datafile(%{"form" => next}, revision), true)

      assert_received {:heard,
                       %{handle: [true, false], view: [true, false], issues: ["required", "type"]}}
    end
  end

  test "the module API counts every change before a listener hears of it" do
    f = instance(%{"form" => @form})
    test = self()

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "count",
      setup: fn api -> send(test, {:api, api}) end
    })

    api =
      receive do
        {:api, api} -> api
      end

    events = [:datafile_set, :context_set, :sticky_features_set, :sticky_variables_set]

    for event <- events do
      Featurevisor.on(f, event, fn _ -> send(test, {event, api.get_generation.()}) end)
    end

    changes = [
      fn -> Featurevisor.set_datafile(f, datafile(%{"form" => @form}, "2")) end,
      fn -> Featurevisor.set_context(f, %{"country" => "nl"}) end,
      fn -> Featurevisor.set_sticky_features(f, %{"beta" => %{"enabled" => true}}) end,
      fn -> Featurevisor.set_sticky_variables(f, %{"title" => "Hello"}) end
    ]

    last =
      for {event, change} <- Enum.zip(events, changes), reduce: api.get_generation.() do
        last ->
          change.()
          now = api.get_generation.()
          assert_received {^event, ^now}
          assert now > last
          now
      end

    Featurevisor.enabled?(f, "beta")
    Featurevisor.on(f, :error, fn _ -> :ok end)
    assert api.get_generation.() == last

    Featurevisor.add_module(f, %Featurevisor.Module{name: "another"})
    assert api.get_generation.() > last
  end

  test "closing takes the listeners of subscriptions off the instance" do
    for close <- [:close, :remove] do
      f = instance(%{"form" => @form})
      s = FeaturevisorSchemas.create(f)
      test = self()
      handle = FeaturevisorSchemas.get(s, "form")
      stops = for _ <- 1..3, do: Handle.subscribe(handle, fn -> send(test, :changed) end)

      if close == :close,
        do: FeaturevisorSchemas.close(s),
        else: Featurevisor.remove_module(f, "@featurevisor/schemas")

      listeners = Featurevisor.Server.snapshot(f.table).listeners
      assert listeners |> Map.values() |> List.flatten() == []
      # A subscription stopped after that has nothing left to stop.
      Enum.each(stops, & &1.())
    end
  end

  test "the dependents of a large group are found in the order met" do
    names = for at <- 1000..2199, do: "f#{at}"

    group = %{
      "type" => "object",
      "required" => ["f1000"],
      "properties" => Map.new(names, &{&1, text()})
    }

    wide = %{"hash" => "w", "type" => "object", "properties" => %{"group" => group}}
    handle = get(%{"wide" => wide}, "wide")

    within(5_000, fn -> Handle.dependents(handle, "group.f1001") end)

    assert Handle.dependents(handle, "group.f1001") ==
             for(name <- names, name != "f1001", do: "group." <> name)
  end

  test "a merged datafile can change what tells variants apart" do
    branch = fn kind, field ->
      %{
        "type" => "object",
        "properties" => %{"kind" => %{"schema" => kind}, field => %{"type" => "string"}},
        "required" => ["kind", field]
      }
    end

    datafile = fn schemas ->
      %{
        "schemaVersion" => "4",
        "revision" => "1",
        "segments" => %{},
        "features" => %{},
        "schemas" => schemas
      }
    end

    constant = fn hash, value -> %{"hash" => hash, "type" => "string", "const" => value} end

    f =
      Featurevisor.create_featurevisor(
        log_level: :fatal,
        datafile:
          datafile.(%{
            "pet" => %{"hash" => "p", "oneOf" => [branch.("a", "x"), branch.("b", "y")]},
            "a" => constant.("a1", "cat"),
            "b" => constant.("b1", "dog")
          })
      )

    handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("pet")

    paths = fn value ->
      with {:error, issues} <- Handle.validate(handle, value), do: Enum.map(issues, & &1.path)
    end

    assert paths.(%{"kind" => "cat"}) == [["x"]]
    Featurevisor.set_datafile(f, datafile.(%{"a" => constant.("a2", "tiger")}))
    assert paths.(%{"kind" => "tiger"}) == [["x"]]
  end

  test "text behind a reference and beside a choice is trimmed" do
    f =
      Featurevisor.create_featurevisor(
        log_level: :fatal,
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "segments" => %{},
          "features" => %{},
          "schemas" => %{
            "guest" => %{
              "type" => "object",
              "properties" => %{
                "name" => %{"schema" => "name"},
                "nick" => %{"oneOf" => [%{"schema" => "name"}, %{"type" => "null"}]}
              }
            },
            "name" => %{"type" => "string", "trim" => true}
          }
        }
      )

    handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("guest")

    assert Handle.validate(handle, %{"name" => " Ada ", "nick" => " A "}) ==
             {:ok, %{"name" => "Ada", "nick" => "A"}}
  end

  test "what is worked out of an entry read before a new datafile is not kept for the new one" do
    datafile = fn name ->
      %{
        "schemaVersion" => "4",
        "revision" => "1",
        "segments" => %{},
        "features" => %{},
        "schemas" => %{"name" => name}
      }
    end

    f =
      Featurevisor.create_featurevisor(
        log_level: :fatal,
        datafile: datafile.(%{"type" => "string"})
      )

    schemas = FeaturevisorSchemas.create(f)
    store = schemas.store
    old = FeaturevisorSchemas.Store.entry(store, "name")
    Featurevisor.set_datafile(f, datafile.(%{"type" => "string", "trim" => true}))

    assert FeaturevisorSchemas.Store.facts(store, "name", old).input
    assert schemas |> FeaturevisorSchemas.get("name") |> Handle.validate(" Ada ") == {:ok, "Ada"}
  end

  test "a path longer than any form holds takes no title from a list around it" do
    tree = %{
      "type" => "object",
      "properties" => %{
        "rows" => %{
          "type" => "array",
          "annotations" => %{"title" => "Guests"},
          "items" => %{"type" => "string"}
        },
        "next" => %{"schema" => "tree"}
      }
    }

    f =
      Featurevisor.create_featurevisor(
        log_level: :fatal,
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "segments" => %{},
          "features" => %{},
          "schemas" => %{"tree" => tree}
        }
      )

    handle = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("tree")

    message = fn levels ->
      field = Handle.field(handle, String.duplicate("next.", levels) <> "rows.0")
      {:error, [issue]} = Handle.validate(field, 1)
      issue.message
    end

    assert message.(100) =~ "Guests"
    refute message.(300) =~ "Guests"
  end

  test "a long lived process lets go of what it kept of a closed instance" do
    datafile = %{
      "schemaVersion" => "4",
      "revision" => "1",
      "segments" => %{},
      "features" => %{},
      "schemas" => %{
        "form" => %{
          "type" => "object",
          "properties" => %{"name" => %{"type" => "string", "trim" => true}}
        }
      }
    }

    instance = fn ->
      f = Featurevisor.create_featurevisor(log_level: :fatal, datafile: datafile)
      FeaturevisorSchemas.create(f)
    end

    read = fn schemas ->
      view = schemas |> FeaturevisorSchemas.get("form") |> Handle.with_input(%{"name" => " Ada "})
      field = Handle.field(view, "name")
      {Handle.render_as(field), Handle.validate(field, " Ada ")}
    end

    held = fn schemas ->
      Process.get_keys()
      |> Enum.flat_map(&List.wrap(Process.get(&1)))
      |> Enum.count(fn
        {key, _} -> is_tuple(key) and elem(key, 0) == schemas.store.table
        {key, _, _} -> is_tuple(key) and elem(key, 0) == schemas.store.table
        _ -> false
      end)
    end

    # Closed by the process that used it.
    own = instance.()
    read.(own)
    assert held.(own) > 0
    FeaturevisorSchemas.close(own)
    assert held.(own) == 0

    # Closed by another one: gone at this process's next use of any instance.
    other = instance.()
    read.(other)
    Task.await(Task.async(fn -> FeaturevisorSchemas.close(other) end))
    read.(instance.())
    assert held.(other) == 0
  end

  test "an issue with text that is no UTF-8 still encodes" do
    f =
      Featurevisor.create_featurevisor(
        log_level: :fatal,
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "segments" => %{},
          "features" => %{},
          "schemas" => %{
            "open" => %{"type" => "object", "additionalProperties" => %{"type" => "integer"}}
          }
        }
      )

    {:error, issues} =
      f
      |> FeaturevisorSchemas.create()
      |> FeaturevisorSchemas.validate("open", %{<<"a", 255, 254, "b">> => "x"})

    assert [%{"path" => ["a\uFFFD\uFFFDb"]} = issue] =
             issues |> Jason.encode!() |> Jason.decode!()

    assert issue["message"] =~ "a\uFFFD\uFFFDb"

    flattened =
      issues |> FeaturevisorSchemas.flatten_issues() |> Jason.encode!() |> Jason.decode!()

    assert Map.keys(flattened["fieldErrors"]) == ["a\uFFFD\uFFFDb"]
  end

  test "text where a schema expects variants is an issue and never a crash" do
    branch = fn kind ->
      %{
        "type" => "object",
        "properties" => %{"kind" => %{"const" => kind}},
        "required" => ["kind"]
      }
    end

    f =
      Featurevisor.create_featurevisor(
        log_level: :fatal,
        datafile: %{
          "schemaVersion" => "4",
          "revision" => "1",
          "segments" => %{},
          "features" => %{},
          "schemas" => %{
            "order" => %{
              "type" => "object",
              "properties" => %{
                "pet" => %{"oneOf" => [branch.("cat"), branch.("dog")]},
                "name" => %{"type" => "string", "trim" => true}
              }
            }
          }
        }
      )

    schemas = FeaturevisorSchemas.create(f)
    assert {:error, [_ | _]} = FeaturevisorSchemas.validate(schemas, "order", %{"pet" => "cat"})
  end
end
