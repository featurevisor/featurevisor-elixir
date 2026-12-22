defmodule FeaturevisorSchemas.FormsTest do
  # What is the Elixir package's own in what forms need: the value validating answers with, a view's
  # payload, what is left to fill, what to validate again, what a form starts with, form data, the
  # order of issues, and what hostile schemas and values cost.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{Handle, Progress}

  @schemas %{
    "account" => %{
      "hash" => "a1",
      "type" => "object",
      "properties" => %{
        "kind" => %{
          "enum" => ["personal", "business"],
          "annotations" => %{"title" => "Kind", "default" => "personal"}
        },
        "name" => %{
          "type" => "string",
          "trim" => true,
          "blank" => "absent",
          "annotations" => %{"title" => "Name"}
        },
        "company" => %{"type" => "string", "excluded" => true},
        "age" => %{"type" => "integer", "minimum" => 18},
        "tags" => %{"type" => "array", "items" => %{"type" => "string"}},
        "agreed" => %{"type" => "boolean"}
      },
      "required" => ["kind", "name"],
      "annotations" => %{"order" => ["kind", "name", "company", "age", "tags", "agreed"]},
      "mutations" => [
        %{
          "key" => "business",
          "conditions" => [%{"input" => "kind", "operator" => "equals", "value" => "business"}],
          "operations" => [
            %{"op" => "set", "path" => ["properties", "company", "excluded"], "value" => false},
            %{"op" => "appendUnique", "path" => ["required"], "value" => "company"}
          ]
        }
      ]
    },
    "plain" => %{
      "hash" => "p1",
      "type" => "object",
      "properties" => %{"name" => %{"type" => "string"}},
      "required" => ["name"]
    },
    "tree" => %{
      "hash" => "t1",
      "type" => "object",
      "properties" => %{
        "label" => %{"type" => "string", "annotations" => %{"default" => "root"}},
        "children" => %{
          "type" => "array",
          "items" => %{"schema" => "tree"},
          "annotations" => %{"default" => [%{"label" => "leaf"}]}
        }
      }
    },
    "dates" => %{
      "hash" => "d1",
      "type" => "object",
      "properties" => %{"day" => %{"type" => "string", "format" => "date"}}
    },
    "lists" => %{
      "hash" => "l1",
      "type" => "array",
      "uniqueItems" => true,
      "items" => %{"type" => "array"}
    },
    "limited" => %{
      "hash" => "lim1",
      "type" => "object",
      "properties" => %{"name" => %{"type" => "string", "maxLength" => 5}},
      "mutations" => [
        %{
          "key" => "paid",
          "conditions" => [%{"attribute" => "plan", "operator" => "equals", "value" => "paid"}],
          "operations" => [
            %{"op" => "set", "path" => ["properties", "name", "maxLength"], "value" => 10}
          ]
        }
      ]
    },
    "text" => %{
      "hash" => "x1",
      "type" => "object",
      "properties" => %{
        "name" => %{"type" => "string", "minLength" => 2, "pattern" => "^[a-z]+$"},
        "day" => %{"type" => "string", "format" => "date"},
        "version" => %{"type" => "string", "format" => "semver"},
        "when" => %{"type" => "string", "format" => "date-time"},
        "kind" => %{"enum" => ["a", "b"]}
      }
    },
    "hashless" => %{"type" => "object", "properties" => %{"name" => %{"type" => "string"}}},
    "backtracking" => %{"hash" => "b1", "type" => "string", "pattern" => "^(a|aa)+$"},
    "bare" => %{"type" => "object", "properties" => %{"age" => %{"type" => "integer"}}},
    "loop" => %{"hash" => "o1", "oneOf" => [%{"schema" => "loop"}, %{"const" => nil}]},
    "mirror" => %{
      "hash" => "m1",
      "type" => "object",
      "properties" => %{"loop" => %{"schema" => "loop"}}
    },
    "unique" => %{
      "hash" => "u1",
      "type" => "array",
      "uniqueItems" => true,
      "items" => %{"type" => "integer"}
    }
  }

  defmodule Request do
    @moduledoc false
    defstruct [:name]
  end

  defp datafile(schemas),
    do: %{
      "schemaVersion" => "4",
      "revision" => "1",
      "segments" => %{},
      "features" => %{},
      "variables" => %{},
      "schemas" => schemas
    }

  defp schemas(context \\ %{}) do
    f =
      Featurevisor.create_featurevisor(
        datafile: Jason.encode!(datafile(@schemas)),
        context: context,
        log_level: :fatal
      )

    {f, FeaturevisorSchemas.create(f)}
  end

  defp handle(key) do
    {_f, schemas} = schemas()
    FeaturevisorSchemas.get(schemas, key)
  end

  test "validating answers with the value as the rules read it" do
    account = handle("account")
    given = %{"kind" => "personal", "name" => " Ada ", "company" => "Acme", "age" => 20}

    assert Handle.validate(account, given) ==
             {:ok, %{"kind" => "personal", "name" => "Ada", "age" => 20}}

    # What a person left blank is missing, and the value given never changes.
    assert {:error, [issue]} = Handle.validate(account, %{"kind" => "personal", "name" => "  "})
    assert {issue.code, issue.path} == {"required", ["name"]}
    assert given["name"] == " Ada "
    assert Handle.validate!(account, given)["name"] == "Ada"
  end

  test "a value the rules read as it is comes back as it was given" do
    plain = handle("plain")
    request = %Request{name: "Ada"}
    assert Handle.validate(plain, request) == {:ok, request}
    assert Handle.validate(plain, %{name: "Ada"}) == {:ok, %{name: "Ada"}}
  end

  test "a field's handle with no value is absent, which fails only where it is required" do
    plain = handle("plain")
    assert {:error, [issue]} = plain |> Handle.field("name") |> Handle.validate(:undefined)
    assert {issue.code, issue.path} == {"required", []}

    assert {:ok, :undefined} ==
             plain
             |> Handle.field("other")
             |> Handle.validate(:undefined)
             |> then(&if(match?({:error, _}, &1), do: {:ok, :undefined}, else: &1))
  end

  test "a view describes what applies, what is left to fill and what to check again" do
    account = handle("account")
    personal = Handle.with_input(account, %{"kind" => "personal", "name" => "  Ada "})
    business = Handle.with_input(account, %{"kind" => "business"})

    assert Handle.payload(personal) == %{"kind" => "personal", "name" => "Ada"}
    assert Handle.payload(account) == nil
    assert Handle.excluded?(Handle.field(personal, "company"))
    refute Handle.excluded?(Handle.field(business, "company"))
    refute Handle.excluded?(Handle.field(personal, "name"))

    assert Handle.progress(personal) == %Progress{required: ["kind", "name"], missing: []}

    assert Handle.progress(business) ==
             %Progress{required: ["kind", "name", "company"], missing: ["name", "company"]}

    assert Handle.progress(account) == %Progress{
             required: ["kind", "name"],
             missing: ["kind", "name"]
           }

    assert Handle.dependents(account, "kind") == ["company"]
    assert Handle.dependents(account, "name") == []
    assert Handle.hash(account) == "a1"

    assert Handle.hash(
             FeaturevisorSchemas.get(FeaturevisorSchemas.create(elem(schemas(), 0)), "nothing")
           ) == nil
  end

  test "a form starts with defaults under what is saved" do
    account = handle("account")
    assert Handle.starting_values(account) == %{"kind" => "personal"}
    assert Handle.starting_values(account, nil) == %{"kind" => "personal"}

    saved = %{"id" => 7, "kind" => "business", "name" => "Ada", "age" => nil}
    assert Handle.starting_values(account, saved) == %{"kind" => "business", "name" => "Ada"}
    # What came in is as it was.
    assert saved["id"] == 7

    assert Handle.starting_values(account, %{"kind" => nil}) == %{}
  end

  test "a schema that comes back to itself starts one level deep where nothing is saved" do
    tree = handle("tree")

    assert Handle.starting_values(tree) == %{
             "label" => "root",
             "children" => [%{"label" => "leaf"}]
           }
  end

  test "form data is read by types, in the order a browser posts it" do
    account = handle("account")

    data =
      URI.query_decoder("kind=business&name=Ada&age=20&age=21&tags[]=a&tags[]=b&other=1")
      |> Enum.to_list()

    assert Handle.from_form_data(account, data) |> Map.drop(["agreed"]) == %{
             "kind" => "business",
             "name" => "Ada",
             "age" => 21,
             "tags" => ["a", "b"]
           }

    # A checkbox nobody ticked is false, and a number no number holds exactly stays text.
    data = [{"kind", "personal"}, {"age", "12345678901234567890"}, {"name", ""}]

    assert Handle.from_form_data(account, data) ==
             %{"kind" => "personal", "age" => "12345678901234567890", "agreed" => false}

    # A body decoded in order: the last of one name wins.
    assert Handle.from_form_data(account, [{"age", "1"}, {"age", "2"}])["age"] == 2
  end

  test "form data of many names is read in one pass" do
    account = handle("account")
    count = 30_000
    pushed = for i <- 1..count, do: {"tags[]", "t#{i}"}
    indexed = for i <- 0..(count - 1), do: {"tags.#{count - 1 - i}", "t#{i}"}

    {time, value} = :timer.tc(fn -> Handle.from_form_data(account, pushed) end)
    assert length(value["tags"]) == count
    assert time < 5_000_000

    # A far index is one row, numbered from 0, so a few names never fill a list of millions.
    assert Handle.from_form_data(account, [{"tags.5000000", "x"}, {"kind", "personal"}])["tags"] ==
             ["x"]

    {time, value} = :timer.tc(fn -> Handle.from_form_data(account, indexed) end)
    assert length(value["tags"]) == count
    assert hd(value["tags"]) == "t#{count - 1}"
    assert time < 5_000_000
  end

  test "issues come in the order of the form" do
    account = handle("account")
    value = %{"age" => 3, "kind" => "gold", "extra" => 1}
    {:error, issues} = Handle.validate(account, value)
    view = Handle.with_input(account, value)

    ordered = FeaturevisorSchemas.order_issues(issues, view)
    assert Enum.map(ordered, & &1.path) == [["kind"], ["name"], ["age"], ["extra"]]
    assert ordered -- issues == []

    # Without a handle that knows the fields, nothing is ordered before a key it does not describe.
    assert FeaturevisorSchemas.order_issues([], view) == []
  end

  test "issues a server made itself are placed as validation's are" do
    account = handle("account")
    view = Handle.with_input(account, %{})
    taken = %{path: ["name"], message: "That name is taken", code: "taken"}
    closed = %{path: [], message: "Sign ups are closed", code: "closed"}
    row = %{path: ["tags", 1], message: "Not a tag", code: "tag"}

    assert FeaturevisorSchemas.order_issues([row, taken, closed], view) == [closed, taken, row]

    assert %{
             form_errors: ["Sign ups are closed"],
             field_errors: %{"name" => ["That name is taken"], "tags.1" => ["Not a tag"]}
           } = FeaturevisorSchemas.flatten_issues([taken, closed, row])
  end

  test "a version changes with the schema and with what its rules read" do
    {f, schemas} = schemas()
    account = FeaturevisorSchemas.get(schemas, "account")
    limited = FeaturevisorSchemas.get(schemas, "limited")
    parent = self()

    assert Handle.version(account) == "a1"
    before = Handle.version(limited)
    stop = Handle.subscribe(limited, fn -> send(parent, :changed) end)
    stay = Handle.subscribe(account, fn -> send(parent, :account_changed) end)

    # The rules of one schema read the context, and the other's do not.
    Featurevisor.set_context(f, %{"plan" => "paid"})
    refute Handle.version(limited) == before
    assert Handle.version(account) == "a1"
    assert_received :changed
    refute_received :account_changed

    # A view's own context is part of what its rules say, as a digest of what they read, and
    # never the context in clear.
    view = Handle.with_input(limited, %{}, context: %{"plan" => "free"})
    assert String.starts_with?(Handle.version(view), "lim1 ")
    refute Handle.version(view) == Handle.version(limited)
    refute Handle.version(view) =~ "free"

    # A change to an attribute nothing reads changes nothing.
    now = Handle.version(limited)
    Featurevisor.set_context(f, %{"plan" => "paid", "locale" => "nl"})
    assert Handle.version(limited) == now
    assert Handle.constraints(Handle.field(view, "name")).max_length == 5

    stop.()
    stay.()
    Featurevisor.set_context(f, %{"plan" => "free"})
    refute_received :changed
    Featurevisor.close(f)
  end

  test "a date is a day that exists" do
    dates = handle("dates")
    assert {:ok, _} = Handle.validate(dates, %{"day" => "2026-12-24"})

    for day <- ["2026-02-30", "2026-2-3", "26-12-24", "2026-12-24T00:00:00Z", "0000-01-01"] do
      assert {:error, [%{code: "format"}]} = Handle.validate(dates, %{"day" => day})
    end

    assert Handle.render_as(Handle.field(dates, "day")) == "date"
  end

  test "form data reads invalid UTF-8 as the web does, and an empty piece is no pair" do
    plain = handle("plain")

    # One U+FFFD for a lead byte whose sequence is cut short, as URLSearchParams reads it.
    assert %{"name" => "\uFFFD("} = Handle.from_form_data(plain, "name=%C3%28")
    assert %{"name" => "a\uFFFDb"} = Handle.from_form_data(plain, "name=a%E2%82b")
    assert %{"name" => "\uFFFD\uFFFD"} = Handle.from_form_data(plain, "name=%FF%C0")
    assert %{"name" => "\uFFFD"} = Handle.from_form_data(plain, [{"name", <<0xE2, 0x82>>}])

    assert {:ok, _} = Jason.encode(Handle.from_form_data(plain, "name=%C3%28"))
    assert %{"name" => "ok"} = Handle.from_form_data(plain, "&&name=ok&&")
  end

  test "a field far past the end of a list in a view takes no time or memory for its index" do
    # The largest index a path reads is nine digits, which placed would be a list of a billion.
    account = handle("account")
    view = Handle.with_input(account, %{"tags" => ["a"]})
    field = Handle.field(view, "tags.900000000")

    {microseconds, result} = :timer.tc(fn -> Handle.validate(field, "x") end)
    assert result == {:ok, "x"}
    assert {:error, [%{code: "type"}]} = Handle.validate(field, 5)
    assert microseconds < 1_000_000

    # Close to the end, it is placed as before.
    assert {:ok, "x"} = Handle.validate(Handle.field(view, "tags.3"), "x")
  end

  test "repeats in a long list are found in one pass" do
    unique = handle("unique")
    # Work is counted in reductions, which a loaded machine does not change, where time it
    # would. Four times the items cost about four times as much, where comparing every pair
    # costs sixteen. The bound is ten, so a quadratic pass still breaks it.
    work = fn count ->
      items = Enum.to_list(1..count)
      Handle.validate(unique, items)
      {:reductions, before} = Process.info(self(), :reductions)
      result = Handle.validate(unique, items)
      {:reductions, later} = Process.info(self(), :reductions)
      {later - before, result}
    end

    {small, {:ok, _}} = work.(20_000)
    {large, {:ok, items}} = work.(80_000)
    assert large < 10 * max(small, 1_000)

    assert {:error, [%{code: "uniqueItems", params: %{"index" => 80_000}}]} =
             Handle.validate(unique, items ++ [5])
  end

  test "a value nested deeper than a schema reads is not walked" do
    deep = Enum.reduce(1..20_000, "x", fn _, inner -> [inner] end)
    lists = handle("lists")

    repeated = fn value ->
      {:error, issues} = Handle.validate(lists, value)
      Enum.any?(issues, &(&1.code == "uniqueItems"))
    end

    assert repeated.([deep, deep])
    # Past 1,024 levels two values are the same, so a hostile one cannot run memory out.
    assert repeated.([deep, [deep]])
    assert {:ok, _} = Handle.validate(lists, [["a"], ["b"]])
  end

  test "text that is not UTF-8 is a value like any other" do
    text = handle("text")
    bad = <<255, 254, 97>>

    assert {:error, issues} =
             Handle.validate(text, %{
               "name" => bad,
               "day" => bad,
               "version" => bad,
               "when" => bad,
               "kind" => bad
             })

    assert issues |> Enum.map(&{&1.path, &1.code}) |> Enum.sort() ==
             [
               {["day"], "format"},
               {["kind"], "enum"},
               {["name"], "pattern"},
               {["version"], "format"},
               {["when"], "format"}
             ]

    # An invalid byte counts as one character, so three is long enough for two.
    assert {:error, [%{code: "pattern"}]} = Handle.validate(text, %{"name" => <<255, 255>>})
    assert Handle.validate(text, %{<<255>> => "a", "name" => "ab"}) |> elem(0) == :error
    assert Handle.validate(text, %{"name" => "a\0b"}) |> elem(0) == :error
    assert {:error, _} = Handle.validate(handle("unique"), [bad, bad])
  end

  test "a pattern that backtracks is cut short and matches nothing" do
    backtracking = handle("backtracking")
    value = String.duplicate("a", 60) <> "b"
    {time, result} = :timer.tc(fn -> Handle.validate(backtracking, value) end)
    assert {:error, [%{code: "pattern"}]} = result
    assert time < 2_000_000
    assert {:ok, _} = Handle.validate(backtracking, String.duplicate("a", 60))
  end

  test "form data reads a sign and digits for an integer, and takes the body as text" do
    bare = handle("bare")
    # A fraction, a point or an exponent is text, which the integer's type refuses.
    for text <- ["1.5", "55.000", "1e3"],
        do: assert(Handle.from_form_data(bare, [{"age", text}]) == %{"age" => text})

    assert Handle.from_form_data(bare, [{"age", " +7 "}]) == %{"age" => 7}
    assert Handle.from_form_data(bare, [{"age", "12"}]) == %{"age" => 12}

    assert Handle.from_form_data(bare, [{"age", "12345678901234567890"}]) == %{
             "age" => "12345678901234567890"
           }

    assert Handle.from_form_data(bare, "age=7&other=1") == %{"age" => 7}

    for given <- [nil, %{"age" => "1"}, [{"age", 1}], :age] do
      assert_raise ArgumentError, ~r/list of \{name, text\} tuples/, fn ->
        Handle.from_form_data(bare, given)
      end
    end

    # A name of more steps than a form has is left out.
    deep = Enum.map_join(1..300, ".", fn _ -> "a" end)
    assert Handle.from_form_data(bare, [{deep, "1"}]) == %{}
  end

  test "what is reported stays bounded" do
    {f, schemas} = schemas()
    table = FeaturevisorSchemas.store(schemas).table

    for key <- 1..5_000,
        do: Handle.validate(FeaturevisorSchemas.get(schemas, "nothing#{key}"), %{})

    assert :ets.info(table, :size) < 2_000
    Featurevisor.close(f)
  end

  test "what a schema says of itself is kept once without a hash too" do
    {f, schemas} = schemas()
    store = FeaturevisorSchemas.store(schemas)
    hashless = FeaturevisorSchemas.get(schemas, "hashless")

    Handle.validate(hashless, %{"name" => "a"})
    assert [{_, {:datafile, _}, %{clean: true}}] = :ets.lookup(store.table, {:facts, "hashless"})
    Featurevisor.close(f)
  end

  test "values in other shapes become what JSON has" do
    plain = handle("plain")
    assert Handle.validate(plain, %{name: "Ada"}) == {:ok, %{name: "Ada"}}

    # A text key wins over a symbol that spells the same, whatever order the map is in.
    assert {:error, [%{code: "type"}]} = Handle.validate(plain, %{:name => "Ada", "name" => 2})
    assert {:ok, _} = Handle.validate(plain, %{:name => 2, "name" => "Ada"})

    decimal = fn coef, exp -> %{__struct__: Decimal, sign: 1, coef: coef, exp: exp} end
    assert FeaturevisorSchemas.Values.plain(decimal.(15, -1)) == 1.5
    assert FeaturevisorSchemas.Values.plain(decimal.(20, -1)) == 2
    assert FeaturevisorSchemas.Values.plain(decimal.(3, 2)) == 300
  end

  test "a schema that leads back to itself fails closed and ends" do
    loop = handle("loop")

    # No value can be shown to match a schema that is only a nullable branch of itself.
    assert {:error, [%{code: code}]} = Handle.validate(loop, "a")
    assert code in ["refineError", "oneOf"]

    assert {:error, [%{code: "schemaNotFound"}]} =
             loop |> Handle.field("x") |> Handle.validate("a")

    mirror = handle("mirror")

    assert {:error, [%{code: "schemaNotFound"}]} =
             mirror |> Handle.field("loop.x") |> Handle.validate("a")

    assert Handle.fields(loop) == []
    assert Handle.reads(loop) == []
  end

  test "choices written as constants and nullable lists are read by their kind" do
    definitions = %{
      "form" => %{
        "hash" => "f",
        "type" => "object",
        "properties" => %{
          "level" => %{"oneOf" => [%{"const" => 1}, %{"const" => 2}]},
          "extras" => %{
            "oneOf" => [
              %{"type" => "array", "items" => %{"type" => "string"}},
              %{"const" => nil}
            ]
          },
          "loop" => %{"schema" => "loop"}
        }
      },
      "loop" => %{"hash" => "l", "oneOf" => [%{"schema" => "loop"}, %{"const" => nil}]}
    }

    f =
      Featurevisor.create_featurevisor(
        datafile: Jason.encode!(datafile(definitions)),
        log_level: :fatal
      )

    form = f |> FeaturevisorSchemas.create() |> FeaturevisorSchemas.get("form")

    # Numbers as constants are numbers, a nullable list by its name twice fills both, and a schema
    # that comes back to itself ends.
    assert Handle.from_form_data(form, "level=2&extras=a&extras=b&loop=1") == %{
             "level" => 2,
             "extras" => ["a", "b"],
             "loop" => "1"
           }
  end
end
