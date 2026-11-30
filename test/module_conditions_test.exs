defmodule Featurevisor.ModuleConditionsTest do
  # match_conditions on the module API, as the JavaScript SDK's moduleConditions.spec.ts pins it.
  use ExUnit.Case, async: true

  @datafile %{
    "schemaVersion" => "4",
    "revision" => "1",
    "segments" => %{
      "dutch" => %{
        "hash" => "d1",
        "conditions" => [%{"attribute" => "country", "operator" => "equals", "value" => "nl"}]
      },
      "payingDutch" => %{
        "hash" => "p1",
        "conditions" => %{"and" => ["dutch", %{"feature" => "paid"}]}
      }
    },
    "features" => %{
      "paid" => %{
        "hash" => "f1",
        "bucketBy" => "userId",
        "traffic" => [%{"key" => "everyone", "conditions" => "*", "percentage" => 100_000}]
      }
    },
    "variables" => %{}
  }

  defp setup_api(modules \\ []) do
    parent = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: @datafile,
        log_level: :error,
        context: %{"country" => "nl"},
        on_diagnostic: fn diagnostic -> send(parent, {:diagnostic, diagnostic.code}) end
      )

    Enum.each(modules, &Featurevisor.add_module(f, &1))

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "@featurevisor/schemas",
      setup: fn api -> send(parent, {:api, api}) end
    })

    assert_receive {:api, api}
    api
  end

  defp readers(agent) do
    %{readers: %{"input" => fn path -> Map.fetch(Agent.get(agent, & &1), path) end}}
  end

  test "answers attributes, segments and feature leaves with the instance's engine" do
    match = setup_api().match_conditions
    assert match.("*", %{}, %{})

    assert match.(
             [%{"attribute" => "country", "operator" => "equals", "value" => "nl"}],
             %{},
             %{}
           )

    refute match.("dutch", %{"country" => "de"}, %{})
    assert match.("payingDutch", %{}, %{})
    refute match.(%{"not" => [%{"feature" => "paid"}]}, %{}, %{})
    # Conditions as JSON text, as Core writes them by default.
    assert match.(~s(["dutch"]), %{}, %{})
    refute_received {:diagnostic, _}
  end

  test "reads leaves only the package knows through its readers, and compares two reads" do
    match = setup_api().match_conditions

    {:ok, agent} =
      Agent.start_link(fn ->
        %{"accountType" => "business", "password" => "a", "confirm" => "a", "nothing" => nil}
      end)

    options = readers(agent)

    assert match.(
             %{
               "and" => [
                 "dutch",
                 %{"input" => "accountType", "operator" => "equals", "value" => "business"}
               ]
             },
             %{},
             options
           )

    same = %{
      "input" => "confirm",
      "operator" => "equals",
      "valueFrom" => %{"input" => "password"}
    }

    assert match.(same, %{}, options)
    Agent.update(agent, &Map.put(&1, "confirm", "b"))
    refute match.(same, %{}, options)
    # value is always a value, even an object naming a reader.
    Agent.update(agent, &Map.put(&1, "confirm", "a"))

    refute match.(
             %{"input" => "confirm", "operator" => "equals", "value" => %{"input" => "password"}},
             %{},
             options
           )

    # A pattern read from a value never runs, nor a source no reader answers.
    refute match.(
             %{
               "input" => "confirm",
               "operator" => "matches",
               "valueFrom" => %{"input" => "password"}
             },
             %{},
             options
           )

    refute match.(
             %{
               "input" => "confirm",
               "operator" => "equals",
               "valueFrom" => %{"attribute" => "country"}
             },
             %{},
             options
           )

    # Without a reader for its kind, a leaf does not match.
    refute match.(
             %{"input" => "accountType", "operator" => "equals", "value" => "business"},
             %{},
             %{}
           )

    # Absent differs from null.
    assert match.(%{"input" => "missing", "operator" => "notExists"}, %{}, options)
    refute match.(%{"input" => "missing", "operator" => "isNull"}, %{}, options)
    assert match.(%{"input" => "nothing", "operator" => "isNull"}, %{}, options)
    # An absent source compares as JavaScript's undefined: only an absent read equals it.
    refute match.(
             %{
               "input" => "nothing",
               "operator" => "equals",
               "valueFrom" => %{"input" => "missing"}
             },
             %{},
             options
           )

    assert match.(
             %{
               "input" => "missing",
               "operator" => "equals",
               "valueFrom" => %{"input" => "absent"}
             },
             %{},
             options
           )
  end

  test "gives feature leaves to modules as dependencies of the package's entry" do
    parent = self()

    observer = %Featurevisor.Module{
      name: "observer",
      after_evaluation: fn evaluation, options ->
        send(parent, {:seen, evaluation.feature_key, options[:dependency_of]})
        evaluation
      end
    }

    api = setup_api([observer])
    assert api.match_conditions.([%{"feature" => "paid"}], %{}, %{type: "schema", key: "signUp"})
    assert_received {:seen, "paid", %{type: "schema", key: "signUp"}}
    refute_received {:seen, _, _}
  end

  test "evaluates the entry with the modules a getter runs, and answers in one session" do
    parent = self()

    geo = %Featurevisor.Module{
      name: "geo",
      before_evaluation: fn options ->
        if options[:key],
          do: send(parent, {:before, options.type, options.key, options.context["country"]})

        # A module that adds context, as one reading a request's country would.
        Map.update!(options, :context, &Map.put(&1, "country", "nl"))
      end,
      after_evaluation: fn evaluation, options ->
        send(parent, {:after, evaluation.feature_key, options[:dependency_of]})
        evaluation
      end
    }

    api = setup_api([geo])
    request = %{type: "schema", key: "signUp", context: %{"country" => "de"}}

    result =
      api.evaluate.(request, fn scope ->
        match = &Featurevisor.PackageEvaluationScope.match_conditions(scope, &1)

        %{
          country: scope.context["country"],
          dutch: match.("dutch"),
          paid: match.([%{"feature" => "paid"}]),
          paying_dutch: match.("payingDutch")
        }
      end)

    assert result == %{country: "nl", dutch: true, paid: true, paying_dutch: true}
    assert_received {:before, "schema", "signUp", "de"}
    refute_received {:before, _, _, _}
    # The feature is read once in the evaluation's session, for the entry.
    assert_received {:after, "paid", %{type: "schema", key: "signUp"}}
    refute_received {:after, _, _}
  end

  test "reports evaluation_error for a condition that cannot be answered" do
    api = setup_api()
    broken = %{readers: %{"input" => fn _path -> raise "broken reader" end}}

    refute api.match_conditions.(
             %{"input" => "x", "operator" => "equals", "value" => 1},
             %{},
             broken
           )

    assert_received {:diagnostic, "evaluation_error"}
    refute_received {:diagnostic, _}
  end

  test "reports JSON text that does not parse on every call, and does not match" do
    api = setup_api()

    refute api.match_conditions.(~s({"attribute":), %{}, %{})
    refute api.match_conditions.(~s({"attribute":), %{}, %{})

    assert_received {:diagnostic, "conditions_parse_error"}
    assert_received {:diagnostic, "conditions_parse_error"}
    refute_received {:diagnostic, _}
  end

  test "a module without evaluation hooks leaves getters as they are" do
    parent = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: @datafile,
        log_level: :error,
        context: %{"country" => "nl"}
      )

    before = Featurevisor.enabled?(f, "paid")

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "package",
      setup: fn _api -> send(parent, :setup) end
    })

    assert_received :setup
    assert Featurevisor.enabled?(f, "paid") == before
  end
end
