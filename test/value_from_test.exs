defmodule Featurevisor.ValueFromTest do
  # What the conformance fixtures leave to each SDK: the dependency memo keeping a
  # variable with no value, reports once per definition and per package entry,
  # bounded caches, schema 2, the CLI's segment preflight and concurrent callers.
  use ExUnit.Case, async: true

  alias Featurevisor.CLI.Segments

  defp collect do
    receive do
      {:diagnostic, diagnostic} -> [diagnostic | collect()]
    after
      0 -> []
    end
  end

  defp instance(datafile, options \\ []) do
    parent = self()

    Featurevisor.create_featurevisor(
      Keyword.merge(
        [
          datafile: datafile,
          log_level: :warn,
          on_diagnostic: &send(parent, {:diagnostic, &1})
        ],
        options
      )
    )
  end

  defp package_api(f) do
    parent = self()

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "package",
      setup: &send(parent, {:api, &1})
    })

    assert_receive {:api, api}
    api
  end

  defp flag(conditions, extra \\ %{}) do
    Map.merge(
      %{
        "schemaVersion" => "4",
        "revision" => "1",
        "featurevisorVersion" => "4.99.0",
        "segments" => %{},
        "features" => %{
          "subject" => %{
            "bucketBy" => "userId",
            "traffic" => [
              %{"key" => "subject", "conditions" => conditions, "percentage" => 100_000}
            ]
          }
        },
        "variables" => %{}
      },
      extra,
      fn _key, left, right -> Map.merge(left, right) end
    )
  end

  test "two comparisons reading a variable with no value evaluate it once, as the memo keeps no value" do
    parent = self()

    datafile =
      flag(
        [
          %{"attribute" => "a", "operator" => "notEquals", "valueFrom" => %{"variable" => "off"}},
          # A null attribute equals no value only if the memo forgot there was none.
          %{
            "not" => [
              %{"attribute" => "b", "operator" => "equals", "valueFrom" => %{"variable" => "off"}}
            ]
          }
        ],
        %{
          "variables" => %{
            "off" => %{
              "type" => "string",
              "conditions" => [%{"attribute" => "never", "operator" => "exists"}]
            }
          }
        }
      )

    f =
      instance(datafile,
        modules: [
          %Featurevisor.Module{
            before_evaluation: fn options ->
              if options[:variable_key] == "off", do: send(parent, :read_off)
              options
            end
          }
        ]
      )

    # A disabled global variable without a disabledValue has no value, so both reads miss,
    # from one evaluation of the variable.
    assert Featurevisor.enabled?(f, "subject", %{"userId" => "1", "a" => "x", "b" => nil})
    assert_received :read_off
    refute_received :read_off
    assert collect() == []
    Featurevisor.close(f)
  end

  test "the getter memo tells no value from null after a memo hit" do
    datafile =
      flag(
        [
          %{"attribute" => "a", "operator" => "equals", "valueFrom" => %{"variable" => "empty"}},
          %{"attribute" => "a", "operator" => "equals", "valueFrom" => %{"variable" => "empty"}}
        ],
        %{"variables" => %{"empty" => %{"type" => "string", "defaultValue" => nil}}}
      )

    f = instance(datafile)
    # A default of null is a value, which equals a null attribute both times.
    assert Featurevisor.enabled?(f, "subject", %{"userId" => "1", "a" => nil})
    refute Featurevisor.enabled?(f, "subject", %{"userId" => "1"})
    Featurevisor.close(f)
  end

  test "an empty object fails closed, written in place or as JSON text, even under not" do
    for conditions <- [%{"not" => [%{}]}, ~s({"not": [{}]}), ~s(  [{"not": [{}]}])] do
      f = instance(flag(conditions))
      refute Featurevisor.enabled?(f, "subject", %{"userId" => "1"}), inspect(conditions)
      assert [%{code: "condition_unsupported", level: :warn}] = collect()
      Featurevisor.close(f)
    end
  end

  test "malformed comparisons the fixture leaves out match nothing and never fail, even under not" do
    variables = %{
      "variables" => %{
        "limit" => %{"type" => "integer", "defaultValue" => 3},
        "list" => %{"type" => "array", "defaultValue" => ["x"]}
      }
    }

    for leaf <- [
          %{"variable" => "limit", "value" => 3},
          %{"attribute" => "a", "valueFrom" => %{"attribute" => "b"}},
          %{"variable" => "list", "path" => [nil], "operator" => "equals", "value" => "x"},
          %{"variable" => "list", "path" => [%{}], "operator" => "equals", "value" => "x"}
        ],
        {conditions, expected} <- [{leaf, false}, {%{"not" => [leaf]}, true}] do
      f = instance(flag(conditions, variables))
      context = %{"userId" => "1", "a" => "x", "b" => "x"}
      evaluation = Featurevisor.evaluate_flag(f, "subject", context)
      assert evaluation.enabled == expected, inspect(conditions)
      refute evaluation.reason == :error
      assert collect() == []
      Featurevisor.close(f)
    end
  end

  test "an unknown construct is reported once per definition and datafile, without featurevisorVersion when absent" do
    datafile =
      flag(%{"attribute" => "country", "operator" => "equalsIgnoringCase", "value" => "NL"})
      |> Map.delete("featurevisorVersion")
      |> put_in(["segments", "future"], %{
        "conditions" =>
          ~s([{"attribute": "country", "operator": "equals", "value": "nl", "locale": "nl"}])
      })
      |> put_in(["features", "other"], %{
        "bucketBy" => "userId",
        "traffic" => [%{"key" => "future", "conditions" => "future", "percentage" => 100_000}]
      })

    f = instance(datafile)

    for _ <- 1..3 do
      refute Featurevisor.enabled?(f, "subject", %{"userId" => "1", "country" => "nl"})
      refute Featurevisor.enabled?(f, "other", %{"userId" => "1", "country" => "nl"})
    end

    reports = collect()
    assert length(reports) == 2

    assert Enum.sort(Enum.map(reports, &{&1.details.entityType, &1.details.entityKey})) == [
             {"feature", "subject"},
             {"segment", "future"}
           ]

    refute Enum.any?(reports, &Map.has_key?(&1.details, :featurevisorVersion))
    assert Enum.all?(reports, &is_binary(&1.details.construct))

    # A new datafile may check and report again.
    Featurevisor.set_datafile(f, Map.put(datafile, "revision", "2"), true)
    refute Featurevisor.enabled?(f, "subject", %{"userId" => "1", "country" => "nl"})

    assert [%{code: "condition_unsupported"}] =
             Enum.filter(collect(), &(&1.code != "datafile_set"))

    Featurevisor.close(f)
  end

  test "a segment reading a variable through valueFrom is read in the session, and keeps its flag to itself" do
    datafile =
      flag("underLimit", %{
        "segments" => %{
          "underLimit" => %{
            "conditions" => [
              %{
                "attribute" => "guests",
                "operator" => "lessThan",
                "valueFrom" => %{"variable" => "limit"}
              }
            ]
          },
          "dutch" => %{
            "conditions" => [%{"attribute" => "country", "operator" => "equals", "value" => "nl"}]
          }
        },
        "variables" => %{"limit" => %{"type" => "integer", "defaultValue" => 3}}
      })

    f = instance(datafile)

    for _ <- 1..2 do
      assert Featurevisor.enabled?(f, "subject", %{"userId" => "1", "guests" => 2})
      refute Featurevisor.enabled?(f, "subject", %{"userId" => "1", "guests" => 3})
    end

    # Whether a segment reads attributes alone is kept for evaluations, never shown.
    for key <- ["underLimit", "dutch"] do
      assert [_ | _] = Featurevisor.get_segment(f, key)["conditions"]
      refute Map.has_key?(Featurevisor.get_segment(f, key), :attribute_only)
    end

    assert collect() == []
    Featurevisor.close(f)
  end

  test "a schema 2 datafile reads valueFrom and fails unknown constructs closed on loading" do
    datafile = %{
      "schemaVersion" => "2",
      "revision" => "v3",
      "featurevisorVersion" => "4.99.0",
      "segments" => %{
        "sameCountry" => %{
          "key" => "sameCountry",
          "conditions" =>
            ~s([{"attribute":"country","operator":"equals","valueFrom":{"attribute":"billingCountry"}}])
        },
        "future" => %{
          "key" => "future",
          "conditions" => [
            %{"attribute" => "country", "operator" => "equalsIgnoringCase", "value" => "NL"}
          ]
        }
      },
      "features" => %{
        "same" => %{
          "key" => "same",
          "bucketBy" => "userId",
          "traffic" => [%{"key" => "same", "segments" => "sameCountry", "percentage" => 100_000}]
        },
        "future" => %{
          "key" => "future",
          "bucketBy" => "userId",
          "traffic" => [
            %{"key" => "future", "segments" => %{"not" => ["future"]}, "percentage" => 100_000}
          ]
        }
      }
    }

    f = instance(datafile)

    assert [
             %{
               code: "condition_unsupported",
               details: %{entityType: "segment", entityKey: "future"}
             }
           ] =
             collect()

    context = %{"userId" => "1", "country" => "nl", "billingCountry" => "nl"}
    assert Featurevisor.enabled?(f, "same", context)
    refute Featurevisor.enabled?(f, "same", Map.put(context, "billingCountry", "de"))
    refute Featurevisor.enabled?(f, "future", context)
    assert collect() == []
    Featurevisor.close(f)
  end

  describe "package conditions" do
    setup do
      datafile =
        flag("*", %{"variables" => %{"limit" => %{"type" => "integer", "defaultValue" => 3}}})

      f = instance(datafile)
      on_exit(fn -> Featurevisor.close(f) end)
      %{f: f, api: package_api(f)}
    end

    defp input(values), do: %{"input" => fn path -> Map.fetch(values, path) end}

    # The rows of the datafile's cache matching a pattern.
    defp rows(f, pattern) do
      table = Featurevisor.Server.snapshot(f.table).regex_cache
      :ets.select_count(table, [{pattern, [], [true]}])
    end

    test "an unknown construct is reported once per entry and set of readers, whatever their order",
         %{api: api} do
      text = ~s({"input": "a", "operator": "equalsIgnoringCase", "value": "x"})
      readers = Map.put(input(%{"a" => "x"}), "other", fn _ -> :error end)

      for _ <- 1..3,
          key <- ["one", "two"],
          conditions <- [text, Jason.decode!(text)] do
        refute api.match_conditions.(conditions, %{}, type: "schema", key: key, readers: readers)
      end

      # The same readers given again, in another order, are the same set.
      reordered = Map.new(Enum.reverse(Map.to_list(readers)))
      refute api.match_conditions.(text, %{}, type: "schema", key: "one", readers: reordered)

      reports = collect()
      assert Enum.map(reports, & &1.details.entityKey) |> Enum.sort() == ["one", "two"]
      assert Enum.all?(reports, &(&1.details.entityType == "schema"))
    end

    test "readers named by atoms or in a keyword list answer leaves named as text",
         %{api: api} do
      text = ~s({"input": "a", "operator": "equals", "value": "x"})
      read = fn path -> Map.fetch(%{"a" => "x"}, path) end

      for readers <- [%{input: read}, [input: read], %{"input" => read}],
          conditions <- [text, Jason.decode!(text)] do
        assert api.match_conditions.(conditions, %{}, type: "schema", key: "k", readers: readers)

        assert api.evaluate.(%{type: "schema", key: "k"}, fn scope ->
                 Featurevisor.PackageEvaluationScope.match_conditions(scope, conditions, readers)
               end)
      end

      assert collect() == []
    end

    test "no entity key is given when the package gives none", %{api: api} do
      refute api.match_conditions.(%{"unknown" => "x"}, %{}, type: "schema", readers: %{})
      assert [%{details: details}] = collect()
      refute Map.has_key?(details, :entityKey)
      assert details.featurevisorVersion == "4.99.0"
    end

    test "a leaf only a reader answers is unknown without that reader, and known with it",
         %{api: api} do
      text = ~s({"input": "a", "operator": "equals", "value": "x"})
      refute api.match_conditions.(text, %{}, type: "schema", key: "k", readers: %{})

      assert api.match_conditions.(text, %{},
               type: "schema",
               key: "k",
               readers: input(%{"a" => "x"})
             )

      assert [%{code: "condition_unsupported"}] = collect()
    end

    test "texts past the bound start over, and nothing is reported twice", %{f: f, api: api} do
      for index <- 1..1_100 do
        text = ~s({"or": [{"input": "a", "operator": "equals", "value": #{index}}, {"x": 1}]})
        refute api.match_conditions.(text, %{}, type: "schema", key: "k", readers: input(%{}))

        # Never more than the bound, even for the call that reaches it.
        assert rows(f, {{:package, :_, :_}, :_}) <= 1_000
      end

      # The 1,001st text started the cache over, before it was kept.
      assert rows(f, {{:package, :_, :_}, :_}) == 100

      # One construct for one entry and set of readers, however many texts held it.
      assert [%{code: "condition_unsupported"}] = collect()

      # A construct not seen before still reports past the bound, once.
      for index <- 1..3 do
        text = ~s({"or": [{"input": "a", "operator": "equals", "value": #{index}}, {"y": 1}]})
        refute api.match_conditions.(text, %{}, type: "schema", key: "k", readers: input(%{}))
      end

      assert [%{details: %{construct: "comparison y"}}] = collect()

      for index <- 1..1_100 do
        text = ~s({"input": "a", "operator": "equals", "value": #{index}})

        assert api.match_conditions.(text, %{},
                 type: "schema",
                 key: "k",
                 readers: input(%{"a" => index})
               )
      end

      assert collect() == []
    end

    test "reports start over at their bound, never reporting on every call", %{f: f, api: api} do
      report = fn key ->
        refute api.match_conditions.(%{"unknown" => 1}, %{}, type: "schema", key: "k#{key}")
      end

      # Each entry reports once, new ones past the bound too. The 1,001st starts the
      # kept reports over, and they never hold more than the bound.
      Enum.each(1..1_100, fn key ->
        report.(key)
        assert rows(f, {{:package_report, :_, :_, :_, :_}}) <= 1_000
      end)

      assert length(collect()) == 1_100
      assert rows(f, {{:package_report, :_, :_, :_, :_}}) == 100

      # Those kept since say nothing again.
      Enum.each(1_001..1_100, report)
      assert collect() == []

      # One dropped when they started over reports once more, then is kept.
      Enum.each(1..3, fn _ -> report.(1) end)
      assert length(collect()) == 1
      assert rows(f, {{:package_report, :_, :_, :_, :_}}) == 101
    end

    test "a global variable and an attribute on either side of an input", %{api: api} do
      readers = input(%{"guests" => 5, "country" => "nl"})

      assert api.match_conditions.(
               %{
                 "variable" => "limit",
                 "operator" => "lessThan",
                 "valueFrom" => %{"input" => "guests"}
               },
               %{},
               readers: readers
             )

      assert api.match_conditions.(
               %{
                 "input" => "guests",
                 "operator" => "greaterThan",
                 "valueFrom" => %{"variable" => "limit"}
               },
               %{},
               readers: readers
             )

      assert api.match_conditions.(
               %{
                 "attribute" => "country",
                 "operator" => "equals",
                 "valueFrom" => %{"input" => "country"}
               },
               %{"country" => "nl"},
               readers: readers
             )

      refute api.match_conditions.(
               %{
                 "attribute" => "country",
                 "operator" => "equals",
                 "valueFrom" => %{"input" => "country"}
               },
               %{},
               readers: readers
             )

      assert collect() == []
    end

    test "concurrent callers each read with their own readers and conditions", %{api: api} do
      results =
        1..64
        |> Task.async_stream(
          fn worker ->
            Enum.all?(1..50, fn round ->
              # A literal of its own per leaf and caller, so shared state would show.
              value = worker * 1_000 + round

              conditions = [
                %{"input" => "a", "operator" => "equals", "value" => value},
                %{"input" => "b", "operator" => "equals", "valueFrom" => %{"input" => "a"}}
              ]

              text = Jason.encode!(conditions)
              readers = input(%{"a" => value, "b" => value})
              other = input(%{"a" => value + 1, "b" => value})

              api.match_conditions.(conditions, %{}, readers: readers) and
                api.match_conditions.(text, %{}, readers: readers) and
                not api.match_conditions.(text, %{}, readers: other)
            end)
          end,
          max_concurrency: 16
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results)
      assert collect() == []
    end
  end

  test "the CLI's segment preflight follows what valueFrom reads" do
    definitions = %{
      "underLimit" => %{
        "conditions" => [
          %{
            "attribute" => "guests",
            "operator" => "lessThan",
            "valueFrom" => %{"variable" => "limit"}
          }
        ]
      },
      "underFeatureLimit" => %{
        "conditions" => [
          %{
            "attribute" => "guests",
            "operator" => "lessThan",
            "valueFrom" => %{"feature" => "gate", "variable" => "limit"}
          }
        ]
      }
    }

    assert Segments.dependent?("underLimit", definitions)
    assert Segments.dependent?("underFeatureLimit", definitions)

    assert {:error, message} = Segments.preflight("underLimit", Segments.empty(), definitions)
    assert message =~ "limit"

    datafile =
      Segments.empty()
      |> put_in(["variables", "limit"], %{"type" => "integer", "defaultValue" => 3})
      |> put_in(["features", "gate"], %{
        "bucketBy" => "id",
        "variablesSchema" => %{"other" => %{"type" => "integer", "defaultValue" => 1}},
        "traffic" => []
      })

    assert Segments.preflight("underLimit", datafile, definitions) == :ok
    assert {:error, message} = Segments.preflight("underFeatureLimit", datafile, definitions)
    assert message =~ "gate.limit"
  end
end
