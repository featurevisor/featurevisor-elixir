defmodule Featurevisor.EvaluationContractTest do
  # The evaluation contract beyond what conformance/sdk-observations.json holds: observers
  # that read, raise, throw or exit, other processes, membership, key, and the module API's
  # answering evaluate beside read.
  use ExUnit.Case, async: true

  alias Featurevisor.{Evaluation, Module, PackageEvaluationScope}

  @everyone %{"key" => "everyone", "conditions" => "*", "percentage" => 100_000}

  defp datafile(revision \\ "1") do
    %{
      "schemaVersion" => "4",
      "revision" => revision,
      "segments" => %{},
      "features" => %{
        "paid" => %{"hash" => "f1", "bucketBy" => "userId", "traffic" => [@everyone]},
        "plain" => %{
          "hash" => "f2",
          "bucketBy" => "userId",
          "variations" => [%{"value" => "control"}, %{"value" => "treatment"}],
          "variablesSchema" => %{"limit" => %{"type" => "integer", "defaultValue" => 5}},
          "traffic" => [
            Map.put(@everyone, "allocation", [
              %{"variation" => "treatment", "range" => [0, 100_000]}
            ])
          ]
        },
        "checkout" => %{
          "hash" => "f3",
          "bucketBy" => "userId",
          "traffic" => [
            %{
              "key" => "paying",
              "conditions" => [%{"feature" => "paid"}],
              "percentage" => 100_000
            }
          ]
        },
        "beta" => %{
          "hash" => "f4",
          "bucketBy" => "userId",
          "traffic" => [
            %{
              "key" => "light",
              "conditions" => [
                %{"variable" => "theme", "operator" => "equals", "value" => "light"}
              ],
              "percentage" => 100_000
            }
          ]
        },
        "loop" => %{
          "hash" => "f5",
          "bucketBy" => "userId",
          "traffic" => [
            %{"key" => "self", "conditions" => [%{"feature" => "loop"}], "percentage" => 100_000}
          ]
        }
      },
      "variables" => %{
        "theme" => %{"type" => "string", "defaultValue" => "light"},
        "legacy" => %{"type" => "string", "defaultValue" => "old", "deprecated" => true}
      },
      "tests" => %{"first" => %{"value" => revision}}
    }
  end

  # An instance with the modules, then one that reaches the module API. Diagnostics
  # reach the test process, which reports them, so the mailbox holds them in order.
  defp setup_instance(modules \\ [], options \\ []) do
    parent = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: Keyword.get_lazy(options, :datafile, &datafile/0),
        log_level: Keyword.get(options, :log_level, :error),
        context: %{"userId" => "user-1", "user" => %{"country" => "nl"}},
        on_diagnostic: &send(parent, {:diagnostic, &1})
      )

    Enum.each(modules, &Featurevisor.add_module(f, &1))
    Featurevisor.add_module(f, %Module{name: "package", setup: &send(parent, {:api, &1})})
    assert_received {:api, api}
    {f, api}
  end

  # A module that sends each observation to the test process as {type, key, reason, source}.
  defp observer(name \\ "audit", extra \\ %{}) do
    parent = self()

    struct!(
      %Module{
        name: name,
        observe_evaluation: fn evaluation, options ->
          send(parent, {:observed, name, seen(evaluation, options)})
        end
      },
      extra
    )
  end

  defp seen(evaluation, options),
    do: {to_string(evaluation.type), evaluation.key, to_string(evaluation.reason), options.source}

  defp observed(name \\ "audit") do
    receive do
      {:observed, ^name, seen} -> [seen | observed(name)]
    after
      0 -> []
    end
  end

  defp diagnostics(code) do
    receive do
      {:diagnostic, %{code: ^code} = diagnostic} -> [diagnostic | diagnostics(code)]
    after
      0 -> []
    end
  end

  describe "observe_evaluation" do
    test "sees every application read once, with its key, type, reason and context" do
      parent = self()

      {f, _api} =
        setup_instance([
          %Module{
            name: "audit",
            before_evaluation: fn options ->
              Map.update!(options, :context, &Map.put(&1, "region", "eu"))
            end,
            observe_evaluation: fn evaluation, options ->
              send(parent, {:observed, "audit", seen(evaluation, options)})
              send(parent, {:region, options.context["region"]})
            end
          }
        ])

      assert Featurevisor.enabled?(f, "paid")
      assert Featurevisor.get_variation(f, "plain") == "treatment"
      assert Featurevisor.get_variable(f, "plain", "limit") == 5
      assert Featurevisor.get_global_variable(f, "theme") == "light"

      assert [
               {"flag", "paid", "rule", :application},
               {"variation", "plain", "allocated", :application},
               {"variable", "plain", "variable_default", :application},
               {"variable", "theme", "variable_default", :application}
             ] = observed()

      # The context after every before_evaluation.
      for _ <- 1..4, do: assert_received({:region, "eu"})
    end

    test "sees dependencies as their own evaluations, before the one that asked for them" do
      {f, _api} = setup_instance([observer()])

      assert Featurevisor.enabled?(f, "checkout")
      assert Featurevisor.enabled?(f, "beta")

      assert observed() == [
               {"flag", "paid", "rule", :dependency},
               {"flag", "checkout", "rule", :application},
               {"variable", "theme", "variable_default", :dependency},
               {"flag", "beta", "rule", :application}
             ]
    end

    test "sees the bulk getters' reads as bulk, a child's included, and a child's other reads as application" do
      {f, _api} = setup_instance([observer()])
      child = Featurevisor.spawn(f, %{"userId" => "user-2"})

      Featurevisor.get_feature_evaluations(f, %{}, ["paid"])
      Featurevisor.get_global_variable_evaluations(f, %{}, ["theme"])
      Featurevisor.Child.enabled?(child, "paid")
      Featurevisor.Child.get_feature_evaluations(child, %{}, ["paid"])
      Featurevisor.Child.get_global_variable_evaluations(child, %{}, ["theme"])

      assert observed() == [
               {"flag", "paid", "rule", :bulk},
               {"variable", "theme", "variable_default", :bulk},
               {"flag", "paid", "rule", :application},
               {"flag", "paid", "rule", :bulk},
               {"variable", "theme", "variable_default", :bulk}
             ]
    end

    test "sees what an observer reads during a bulk read as application, since the bulk getter did not ask for it" do
      parent = self()

      reader = %Module{
        name: "reader",
        observe_evaluation: fn evaluation, options ->
          send(parent, {:observed, "reader", seen(evaluation, options)})

          # A guard against reading again from the observation of its own read.
          unless Process.get(:reading) do
            Process.put(:reading, true)
            Featurevisor.enabled?(Process.get(:instance), "paid")
            Process.delete(:reading)
          end
        end
      }

      {f, _api} = setup_instance([reader])
      Process.put(:instance, f)

      Featurevisor.get_feature_evaluations(f, %{}, ["paid"])

      assert observed("reader") == [
               {"flag", "paid", "rule", :bulk},
               {"flag", "paid", "rule", :application}
             ]
    end

    test "sees another process's read during a bulk read as that process's application read" do
      parent = self()

      before = %Module{
        name: "elsewhere",
        before_evaluation: fn options ->
          # While the bulk read is under way, another process reads the same flag.
          if self() == parent and not Process.get(:read_elsewhere, false) do
            Process.put(:read_elsewhere, true)
            f = Process.get(:instance)
            Task.await(Task.async(fn -> Featurevisor.enabled?(f, "paid") end))
          end

          options
        end
      }

      {f, _api} = setup_instance([before, observer()])
      Process.put(:instance, f)

      Featurevisor.get_feature_evaluations(f, %{}, ["paid"])

      assert observed() == [
               {"flag", "paid", "rule", :application},
               {"flag", "paid", "rule", :bulk}
             ]
    end

    test "sees what after_evaluation returned, and errors, which after_evaluation never gets" do
      parent = self()

      {f, _api} =
        setup_instance([
          %Module{
            name: "kill switch",
            before_evaluation: fn options ->
              if options.type == :flag and options.feature_key == "plain", do: raise("boom")
              options
            end,
            after_evaluation: fn evaluation, _options ->
              send(parent, {:after, evaluation.type, evaluation.key})

              if evaluation.type == :flag,
                do: %{evaluation | enabled: false},
                else: evaluation
            end,
            observe_evaluation: fn evaluation, options ->
              send(parent, {:observed, "audit", {seen(evaluation, options), evaluation.enabled}})
            end
          }
        ])

      refute Featurevisor.enabled?(f, "paid")
      refute Featurevisor.enabled?(f, "plain")

      assert_received {:after, :flag, "paid"}
      refute_received {:after, _, _}

      assert observed() == [
               {{"flag", "paid", "rule", :application}, false},
               {{"flag", "plain", "error", :application}, nil}
             ]
    end

    test "ignores what an observer returns, and reports one that raises, throws or exits once per module and revision" do
      for failure <- [:raise, :throw, :exit] do
        broken = %Module{
          name: "broken",
          observe_evaluation: fn evaluation, _options ->
            if evaluation.key == "paid" do
              case failure do
                :raise -> raise "observer failed"
                :throw -> throw(:observer_failed)
                :exit -> exit(:observer_failed)
              end
            end

            %{evaluation | enabled: false}
          end
        }

        {f, _api} = setup_instance([broken, observer()])

        assert Featurevisor.enabled?(f, "paid")
        assert Featurevisor.enabled?(f, "paid")
        assert Featurevisor.get_global_variable(f, "theme") == "light"

        # The observers after it still see every evaluation.
        assert Enum.map(observed(), &elem(&1, 1)) == ["paid", "paid", "theme"]

        assert [diagnostic] = diagnostics("module_observer_error")
        assert diagnostic.level == :error
        assert diagnostic.module_name == "broken"
        assert diagnostic.details == %{type: :flag, key: "paid"}

        assert Featurevisor.set_datafile(f, datafile("2"), true)
        assert Featurevisor.enabled?(f, "paid")
        assert [_] = diagnostics("module_observer_error")
        assert observed() == [{"flag", "paid", "rule", :application}]
        Featurevisor.close(f)
      end
    end

    test "reports an observer that fails in many processes at once only once per revision" do
      broken = %Module{name: "broken", observe_evaluation: fn _, _ -> raise "observer failed" end}
      {f, _api} = setup_instance([broken])

      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Featurevisor.enabled?(f, "paid") end) end)
      |> Enum.each(&assert(Task.await(&1)))

      assert [_] = diagnostics("module_observer_error")
    end

    test "reads the observers when observing begins, so one removed during after_evaluation does not observe" do
      parent = self()

      remover = %Module{
        name: "remover",
        after_evaluation: fn evaluation, _options ->
          Featurevisor.remove_module(Process.get(:instance), "removed")
          evaluation
        end
      }

      removed = %Module{
        name: "removed",
        close: fn -> send(parent, :closed) end,
        observe_evaluation: fn _evaluation, _options -> send(parent, :observed) end
      }

      {f, _api} = setup_instance([remover, removed])
      Process.put(:instance, f)

      assert Featurevisor.enabled?(f, "paid")
      assert_received :closed
      refute_received :observed
    end

    test "costs a getter nothing when no module observes, and a module without the hook is no observer" do
      {f, _api} = setup_instance([%Module{name: "plain", after_evaluation: fn e, _ -> e end}])
      assert Featurevisor.enabled?(f, "paid")
      assert :sys.get_state(f.pid).snapshot.observers == []
    end

    test "sets key on every evaluation: the feature read, a redirected one included, and a global variable's own" do
      {f, _api} =
        setup_instance([
          %Module{
            name: "redirect",
            before_evaluation: fn options ->
              if options.type == :flag and options.feature_key == "old",
                do: %{options | feature_key: "paid"},
                else: options
            end
          }
        ])

      assert Featurevisor.evaluate_flag(f, "paid").key == "paid"
      assert Featurevisor.evaluate_flag(f, "old").key == "paid"
      assert Featurevisor.evaluate_variation(f, "plain").key == "plain"
      assert Featurevisor.evaluate_variable(f, "plain", "limit").key == "plain"
      assert Featurevisor.evaluate_global_variable(f, "theme").key == "theme"

      assert %Evaluation{key: "missing", reason: :feature_not_found} =
               Featurevisor.evaluate_flag(f, "missing")

      assert %Evaluation{key: "loop", reason: :error} = Featurevisor.evaluate_flag(f, "loop")
      assert Evaluation.to_map(Featurevisor.evaluate_flag(f, "paid"))["key"] == "paid"
    end

    test "builds the debug diagnostic of an evaluation for whatever receives that level, and only then" do
      {f, api} = setup_instance()
      parent = self()

      # Nothing receives :debug: the instance reports at :error and no module listens.
      assert Featurevisor.enabled?(f, "paid")
      assert Featurevisor.get_global_variable(f, "theme") == "light"
      assert diagnostics("rule") == []

      stop = api.on_diagnostic.(&send(parent, {:module, &1.code}), %{log_level: :debug})
      assert Featurevisor.enabled?(f, "paid")
      assert Featurevisor.get_global_variable(f, "theme") == "light"
      assert_received {:module, "rule"}
      assert_received {:module, "variable_default"}

      stop.()
      Featurevisor.set_log_level(f, :debug)
      assert Featurevisor.enabled?(f, "paid")
      assert [_] = diagnostics("rule")
    end

    test "names the entry in every diagnostic's evaluation, a value getter's deprecated_variable included" do
      {f, _api} = setup_instance([], log_level: :debug)

      assert Featurevisor.get_global_variable(f, "legacy") == "old"
      assert [deprecated] = diagnostics("deprecated_variable")
      assert deprecated.details.evaluation["key"] == "legacy"

      assert Featurevisor.enabled?(f, "paid")
      assert [debug] = diagnostics("rule")
      assert debug.details.evaluation["key"] == "paid"
    end
  end

  describe "evaluate and read" do
    test "evaluate answers through every phase, with an evaluation built from the callback's answer" do
      parent = self()

      {_f, api} =
        setup_instance([
          %Module{
            name: "phases",
            before_evaluation: fn options ->
              send(parent, {:call, "before #{options.type}"})
              Map.update!(options, :context, &Map.put(&1, "region", "eu"))
            end,
            after_evaluation: fn evaluation, options ->
              send(parent, {:call, "after #{evaluation.type} #{options.key}"})
              evaluation
            end,
            observe_evaluation: fn evaluation, options ->
              send(parent, {:call, "observe #{evaluation.type}"})
              send(parent, {:observe_options, options})
            end
          }
        ])

      evaluation =
        api.evaluate.(%{type: "test", key: "first", context: %{"plan" => "pro"}}, fn scope ->
          send(parent, {:call, "callback"})

          %{
            reason: "answered",
            details: %{
              value: [
                scope.context["region"],
                scope.context["plan"],
                PackageEvaluationScope.match_conditions(scope, "*")
              ]
            }
          }
        end)

      assert evaluation == %Evaluation{
               type: "test",
               key: "first",
               reason: "answered",
               details: %{value: ["eu", "pro", true]}
             }

      for call <- ["before test", "callback", "after test first", "observe test"],
          do: assert_received({:call, ^call})

      assert_received {:observe_options, %{source: :application, context: context}}
      assert %{"region" => "eu", "plan" => "pro", "userId" => "user-1"} = context
    end

    test "a failed dependency fails the answer once, even when the callback catches it" do
      {_f, api} = setup_instance([observer()])

      evaluation =
        api.evaluate.(%{type: "test", key: "first"}, fn scope ->
          # A package that catches broadly cannot answer in part.
          try do
            PackageEvaluationScope.match_conditions(scope, [%{"feature" => "loop"}])
          rescue
            _ -> nil
          end

          later =
            try do
              PackageEvaluationScope.match_conditions(scope, "*")
            rescue
              error -> error
            end

          send(self(), {:later, later})
          %{reason: "answered"}
        end)

      assert %Evaluation{type: "test", key: "first", reason: :error} = evaluation
      assert Exception.message(evaluation.error) =~ "Circular dependency"
      assert_received {:later, later}
      assert later == evaluation.error
      assert [_] = diagnostics("evaluation_error")
      assert observed() == [{"test", "first", "error", :application}]
    end

    test "a raise, throw or exit in the callback, before_evaluation or after_evaluation answers error, observed" do
      {_f, api} =
        setup_instance([
          observer("audit", %{
            before_evaluation: fn options ->
              if Process.get(:fail_in) == "before", do: raise("before failed")
              options
            end,
            after_evaluation: fn evaluation, _options ->
              if Process.get(:fail_in) == "after", do: exit(:after_failed)
              evaluation
            end
          })
        ])

      answers =
        for phase <- ["raise", "throw", "exit", "before", "after"] do
          Process.put(:fail_in, phase)

          api.evaluate.(%{type: "test", key: "first"}, fn _scope ->
            case phase do
              "raise" -> raise "callback failed"
              "throw" -> throw(:callback_failed)
              "exit" -> exit(:callback_failed)
              _ -> %{reason: "answered"}
            end
          end)
        end

      assert Enum.map(answers, & &1.reason) == List.duplicate(:error, 5)

      # Every error is an exception, a thrown or exited term wrapped in a CallbackError.
      assert Enum.map(answers, & &1.error) == [
               %RuntimeError{message: "callback failed"},
               %Featurevisor.CallbackError{kind: :throw, reason: :callback_failed},
               %Featurevisor.CallbackError{kind: :exit, reason: :callback_failed},
               %RuntimeError{message: "before failed"},
               %Featurevisor.CallbackError{kind: :exit, reason: :after_failed}
             ]

      assert length(diagnostics("evaluation_error")) == 5
      assert Enum.map(observed(), &elem(&1, 2)) == List.duplicate("error", 5)
    end

    test "evaluate answers error when the callback answers no reason as text, as one written for read would" do
      {_f, api} = setup_instance([observer()])

      for answer <- [true, %{reason: :valid}, %{details: %{}}, nil] do
        evaluation = api.evaluate.(%{type: "test", key: "first"}, fn _scope -> answer end)

        assert %Evaluation{type: "test", key: "first", reason: :error} = evaluation
        assert %ArgumentError{} = evaluation.error
        assert Exception.message(evaluation.error) =~ "use read"
      end

      assert length(diagnostics("evaluation_error")) == 4
      assert length(observed()) == 4
    end

    test "evaluate treats an answered error as a raised one, so it has an error and after_evaluation never gets it" do
      parent = self()

      {_f, api} =
        setup_instance([
          observer("audit", %{
            after_evaluation: fn evaluation, _options ->
              send(parent, {:after, evaluation.reason})
              evaluation
            end
          })
        ])

      evaluation =
        api.evaluate.(%{type: "test", key: "first"}, fn _scope ->
          %{reason: "error", details: %{}}
        end)

      assert %Evaluation{type: "test", key: "first", reason: :error} = evaluation
      assert Exception.message(evaluation.error) =~ "Raise the error instead"
      assert [_] = diagnostics("evaluation_error")
      refute_received {:after, _}
      assert observed() == [{"test", "first", "error", :application}]
    end

    test "read returns the callback's result as released: no after_evaluation, and nothing observed" do
      parent = self()

      {_f, api} =
        setup_instance([
          observer("audit", %{
            after_evaluation: fn evaluation, _options ->
              send(parent, :after)
              evaluation
            end
          })
        ])

      result =
        api.read.(%{type: "schema", key: "signUp", context: %{"region" => "eu"}}, fn scope ->
          %{
            matched: PackageEvaluationScope.match_conditions(scope, "*"),
            region: scope.context["region"]
          }
        end)

      assert result == %{matched: true, region: "eu"}
      refute_received :after
      assert observed() == []
    end

    test "read fails only the condition that failed, with one evaluation_error" do
      {_f, api} = setup_instance()

      result =
        api.read.(%{type: "test", key: "first"}, fn scope ->
          [
            PackageEvaluationScope.match_conditions(scope, [%{"feature" => "loop"}]),
            PackageEvaluationScope.match_conditions(scope, "*")
          ]
        end)

      assert result == [false, true]
      assert [_] = diagnostics("evaluation_error")
    end

    test "read's failures reach every diagnostic subscriber, the reading module's own included" do
      parent = self()

      {_f, api} =
        setup_instance([
          %Module{
            name: "refusing",
            before_evaluation: fn options ->
              if Process.get(:refuse), do: raise("refused"), else: options
            end
          }
        ])

      api.on_diagnostic.(&send(parent, {:own, &1.message}), %{log_level: :error})

      refute api.read.(%{type: "test", key: "first"}, fn scope ->
               PackageEvaluationScope.match_conditions(scope, [%{"feature" => "loop"}])
             end)

      Process.put(:refuse, true)
      assert api.read.(%{type: "test", key: "first"}, fn _scope -> :read end) == :read
      Process.delete(:refuse)
      refute api.match_conditions.([%{"feature" => "loop"}], %{}, %{type: "test", key: "first"})

      assert_received {:own, "matchConditions failed"}
      assert_received {:own, "beforeEvaluation failed"}
      assert_received {:own, "matchConditions failed"}

      # Reported by the instance, not as the module's own diagnostic.
      failures = diagnostics("evaluation_error")
      assert length(failures) == 3

      assert Enum.all?(
               failures,
               &(is_nil(&1.module) and &1.details == %{type: "test", key: "first"})
             )
    end

    test "holds a module's name while its setup runs, so nothing added meanwhile can take it" do
      parent = self()

      only = fn name ->
        %Module{name: "only", setup: fn _api -> send(parent, {:setup, name}) end}
      end

      f =
        Featurevisor.create_featurevisor(
          datafile: datafile(),
          log_level: :error,
          on_diagnostic: fn diagnostic ->
            send(parent, {:diagnostic, diagnostic.code})

            # A handler that adds a module of the name while its setup runs. It runs in the
            # process that reported, this one.
            if diagnostic.code == "custom",
              do: Featurevisor.add_module(Process.get(:instance), only.("handler"))
          end
        )

      Process.put(:instance, f)

      remove =
        Featurevisor.add_module(f, %Module{
          name: "only",
          setup: fn api ->
            send(parent, {:setup, "first"})
            Featurevisor.add_module(f, only.("second"))
            api.report_diagnostic.(%{level: :error, code: "custom", message: "custom"})
          end
        })

      assert_received {:setup, "first"}
      refute_received {:setup, _}

      assert_received {:diagnostic, "duplicate_module"}
      assert_received {:diagnostic, "custom"}
      assert_received {:diagnostic, "duplicate_module"}
      refute_received {:diagnostic, _}
      assert is_function(remove, 0)
    end

    test "gives a module's name back when its setup throws or exits, as when it raises" do
      parent = self()

      f =
        Featurevisor.create_featurevisor(
          datafile: datafile(),
          log_level: :error,
          on_diagnostic: &send(parent, {:diagnostic, &1})
        )

      failures = [
        {"raising", fn -> raise "broken" end},
        {"throwing", fn -> throw(:broken) end},
        {"exiting", fn -> exit(:broken) end}
      ]

      for {name, failure} <- failures do
        failing = %Module{
          name: name,
          setup: fn _api -> failure.() end,
          close: fn -> send(parent, {:closed, name}) end
        }

        assert Featurevisor.add_module(f, failing) == nil
        assert_received {:diagnostic, %{code: "module_setup_error", module_name: ^name}}
        assert_received {:closed, ^name}
        assert is_function(Featurevisor.add_module(f, %Module{name: name}), 0)
      end

      refute_received {:diagnostic, _}
    end

    test "an evaluation a module returns new, without a key, keeps the key before anything observes it" do
      parent = self()

      # A module that builds a fresh evaluation from the fields it keeps, leaving key out.
      rebuilder = %Module{
        name: "rebuilder",
        after_evaluation: fn evaluation, _options ->
          struct!(Evaluation, evaluation |> Map.from_struct() |> Map.delete(:key))
        end,
        observe_evaluation: fn evaluation, _options -> send(parent, {:key, evaluation.key}) end
      }

      {f, api} = setup_instance([rebuilder])

      assert Featurevisor.evaluate_flag(f, "paid").key == "paid"
      assert Featurevisor.evaluate_variable(f, "plain", "limit").key == "plain"
      # A global variable's own key.
      assert Featurevisor.evaluate_global_variable(f, "theme").key == "theme"

      assert api.evaluate.(%{type: "test", key: "first"}, fn _ -> %{reason: "answered"} end).key ==
               "first"

      for key <- ["paid", "plain", "theme", "first"], do: assert_received({:key, ^key})
      refute_received {:key, _}
    end

    test "an evaluation that fails in after_evaluation is named by the request" do
      {_f, api} =
        setup_instance([
          %Module{name: "renaming", after_evaluation: fn e, _ -> %{e | key: "renamed"} end},
          observer("audit", %{
            after_evaluation: fn evaluation, _options ->
              if evaluation.key == "renamed", do: raise("after failed"), else: evaluation
            end
          })
        ])

      evaluation = api.evaluate.(%{type: "test", key: "first"}, fn _ -> %{reason: "answered"} end)
      assert %Evaluation{type: "test", key: "first", reason: :error} = evaluation
      assert observed() == [{"test", "first", "error", :application}]
    end

    test "a package's evaluations from many processes answer each in its own session" do
      {_f, api} = setup_instance([observer()])

      answers =
        1..8
        |> Enum.map(fn index ->
          Task.async(fn ->
            api.evaluate.(%{type: "test", key: "entry-#{index}"}, fn scope ->
              if rem(index, 2) == 0,
                do: PackageEvaluationScope.match_conditions(scope, [%{"feature" => "loop"}])

              %{reason: "answered", details: PackageEvaluationScope.match_conditions(scope, "*")}
            end)
          end)
        end)
        |> Enum.map(&Task.await/1)

      for {evaluation, index} <- Enum.with_index(answers, 1) do
        assert evaluation.key == "entry-#{index}"
        expected = if rem(index, 2) == 0, do: :error, else: "answered"
        assert evaluation.reason == expected
      end
    end
  end

  describe "defaults on failure" do
    test "a failed variation or variable gives the call's default, whatever failed, in the detailed getters too" do
      {f, _api} =
        setup_instance([
          %Module{
            name: "failing",
            before_evaluation: fn options ->
              if options.type == :variable and is_nil(options[:feature_key]),
                do: raise("before failed"),
                else: options
            end,
            after_evaluation: fn evaluation, _options ->
              if evaluation.type == :variation or evaluation.key == "plain",
                do: raise("after failed"),
                else: evaluation
            end
          }
        ])

      # after_evaluation fails a feature's variation and variable, before_evaluation a global one.
      variation =
        Featurevisor.evaluate_variation(f, "plain", %{}, %{default_variation_value: "fallback"})

      assert variation.reason == :error
      assert variation.variation_value == "fallback"

      assert Featurevisor.get_variation(f, "plain", %{}, %{default_variation_value: "fallback"}) ==
               "fallback"

      assert Featurevisor.get_variation(f, "plain") == nil

      theme =
        Featurevisor.evaluate_global_variable(f, "theme", %{}, %{default_variable_value: "dark"})

      assert theme.reason == :error
      assert theme.variable_value == "dark"

      assert Featurevisor.get_global_variable(f, "theme", %{}, %{default_variable_value: "dark"}) ==
               "dark"

      assert Featurevisor.get_global_variable(f, "theme") == nil

      limit =
        Featurevisor.evaluate_variable(f, "plain", "limit", %{}, %{default_variable_value: 3})

      assert limit.reason == :error
      assert limit.variable_value == 3

      assert Featurevisor.get_variable(f, "plain", "limit", %{}, %{default_variable_value: 3}) ==
               3

      assert Featurevisor.get_variable(f, "plain", "limit") == nil

      assert Featurevisor.get_variation(f, "loop", %{}, %{default_variation_value: "control"}) ==
               "control"

      assert length(diagnostics("evaluation_error")) == 10
    end
  end

  describe "failed evaluations" do
    test "a failed evaluation is named and observed as a successful one would be" do
      parent = self()

      {f, _api} =
        setup_instance([
          %Module{
            name: "regional",
            before_evaluation: fn options ->
              options = Map.update!(options, :context, &Map.put(&1, "region", "eu"))

              cond do
                options.type == :variable and options.variable_key == "theme" and
                    is_nil(options[:feature_key]) ->
                  %{options | variable_key: "legacy"}

                options[:feature_key] == "old" ->
                  %{options | feature_key: "loop"}

                true ->
                  options
              end
            end,
            after_evaluation: fn evaluation, _options ->
              if Process.get(:fail_after), do: raise("after failed")
              evaluation
            end,
            observe_evaluation: fn evaluation, options ->
              send(parent, {:observed, "audit", seen(evaluation, options)})
              send(parent, {:region, options.context["region"]})
            end
          }
        ])

      # A dependency cycle, the same through a feature a module redirected to, an
      # after_evaluation that raises, and a redirected global variable whose
      # after_evaluation raises.
      refute Featurevisor.enabled?(f, "loop")

      assert %Evaluation{key: "loop", feature_key: "loop", reason: :error} =
               Featurevisor.evaluate_flag(f, "old")

      Process.put(:fail_after, true)
      refute Featurevisor.enabled?(f, "paid")

      assert %Evaluation{key: "legacy", variable_key: "legacy", reason: :error} =
               Featurevisor.evaluate_global_variable(f, "theme")

      assert observed() == [
               {"flag", "loop", "error", :application},
               {"flag", "loop", "error", :application},
               {"flag", "paid", "error", :application},
               {"variable", "legacy", "error", :application}
             ]

      for _ <- 1..4, do: assert_received({:region, "eu"})
    end

    test "a before_evaluation that fails leaves none of its phase's changes" do
      parent = self()

      redirect = %Module{
        name: "redirect",
        before_evaluation: fn options ->
          options = Map.update!(options, :context, &Map.put(&1, "region", "eu"))

          cond do
            options[:feature_key] == "paid" -> %{options | feature_key: "plain"}
            is_nil(options[:feature_key]) -> %{options | variable_key: "legacy"}
            true -> options
          end
        end
      }

      failing = %Module{
        name: "failing",
        before_evaluation: fn options ->
          if options[:feature_key] == "plain" or options.variable_key == "legacy",
            do: throw(:refused),
            else: options
        end,
        observe_evaluation: fn evaluation, options ->
          send(parent, {:observed, "audit", seen(evaluation, options)})
          send(parent, {:region, options.context["region"]})
        end
      }

      {f, _api} = setup_instance([redirect, failing])

      # Named as asked, and observed with the context the evaluation began with.
      assert %Evaluation{key: "paid", feature_key: "paid", reason: :error} =
               Featurevisor.evaluate_flag(f, "paid")

      assert %Evaluation{key: "theme", variable_key: "theme", reason: :error} =
               Featurevisor.evaluate_global_variable(f, "theme")

      assert observed() == [
               {"flag", "paid", "error", :application},
               {"variable", "theme", "error", :application}
             ]

      assert_received {:region, nil}
      assert_received {:region, nil}
    end

    test "an after_evaluation that answers no evaluation fails it as a raise does" do
      {f, api} =
        setup_instance([
          observer("empty", %{after_evaluation: fn _evaluation, _options -> nil end})
        ])

      evaluations = [
        Featurevisor.evaluate_flag(f, "paid"),
        Featurevisor.evaluate_global_variable(f, "theme"),
        api.evaluate.(%{type: "test", key: "first"}, fn _scope -> %{reason: "answered"} end)
      ]

      for evaluation <- evaluations do
        assert evaluation.reason == :error

        assert %ArgumentError{message: "after_evaluation of empty returned no evaluation"} =
                 evaluation.error
      end

      assert length(diagnostics("evaluation_error")) == 3

      assert observed("empty") == [
               {"flag", "paid", "error", :application},
               {"variable", "theme", "error", :application},
               {"test", "first", "error", :application}
             ]

      refute Featurevisor.enabled?(f, "paid")
    end

    test "a dependency whose module raises is observed as an error, before the one that asked" do
      {f, _api} =
        setup_instance([
          observer("audit", %{
            before_evaluation: fn options ->
              if options.type == :flag and options.feature_key == "paid" and
                   options[:dependency_of],
                 do: raise("boom"),
                 else: options
            end
          })
        ])

      refute Featurevisor.enabled?(f, "checkout")

      assert observed() == [
               {"flag", "paid", "error", :dependency},
               {"flag", "checkout", "no_match", :application}
             ]

      assert [_] = diagnostics("evaluation_error")
    end

    test "a module's hook that throws or exits fails the getter, observed, as one that raises" do
      for {phase, failure} <- [before: :throw, before: :exit, after: :throw, bucket: :exit] do
        fail = fn ->
          if failure == :throw, do: throw(:nope), else: exit(:nope)
        end

        hooks =
          case phase do
            :before -> %{before_evaluation: fn _options -> fail.() end}
            :after -> %{after_evaluation: fn _evaluation, _options -> fail.() end}
            :bucket -> %{bucket_value: fn _options -> fail.() end}
          end

        {f, _api} = setup_instance([observer("audit", hooks)])

        evaluation = Featurevisor.evaluate_flag(f, "paid")
        assert evaluation.reason == :error
        assert %Featurevisor.CallbackError{kind: ^failure, reason: :nope} = evaluation.error
        assert observed() == [{"flag", "paid", "error", :application}]
        assert [_] = diagnostics("evaluation_error")

        global = Featurevisor.evaluate_global_variable(f, "theme")

        if phase in [:before, :after],
          do: assert(%Featurevisor.CallbackError{kind: ^failure} = global.error),
          else: assert(global.reason == :variable_default)

        Featurevisor.close(f)
        observed()
        diagnostics("evaluation_error")
      end
    end

    test "one that fails while evaluating never reaches after_evaluation, keeps the call's default and reports once" do
      parent = self()

      for failure <- [:raise, :throw, :exit] do
        {f, _api} =
          setup_instance([
            observer("audit", %{
              bucket_key: fn _options ->
                case failure do
                  :raise -> raise "bucket key failed"
                  :throw -> throw(:bucket_key_failed)
                  :exit -> exit(:bucket_key_failed)
                end
              end,
              after_evaluation: fn evaluation, _options ->
                send(parent, {:after, evaluation.type, evaluation.reason})
                evaluation
              end
            })
          ])

        refute Featurevisor.enabled?(f, "paid")

        assert Featurevisor.get_variation(f, "plain", %{}, %{default_variation_value: "fallback"}) ==
                 "fallback"

        assert Featurevisor.get_variable(f, "plain", "limit", %{}, %{default_variable_value: 7}) ==
                 7

        variation = Featurevisor.evaluate_variation(f, "plain")
        assert %Evaluation{type: :variation, key: "plain", reason: :error} = variation

        # The variation fails with its flag's error, reported once for the read.
        assert variation.error ==
                 Featurevisor.evaluate_flag(f, "plain").error

        refute_received {:after, _, _}

        assert observed() == [
                 {"flag", "paid", "error", :application},
                 {"variation", "plain", "error", :application},
                 {"variable", "plain", "error", :application},
                 {"variation", "plain", "error", :application},
                 {"flag", "plain", "error", :application}
               ]

        assert length(diagnostics("evaluation_error")) == 5

        # A global variable buckets nothing, so its after_evaluation still runs.
        assert Featurevisor.get_global_variable(f, "theme") == "light"
        assert_received {:after, :variable, :variable_default}
        assert observed() == [{"variable", "theme", "variable_default", :application}]
        Featurevisor.close(f)
      end
    end

    test "a before_evaluation that answers no options fails the evaluation on every path, naming the module" do
      {f, api} =
        setup_instance([
          observer("audit", %{
            before_evaluation: fn options ->
              if Process.get(:answer_nothing), do: :ok, else: options
            end
          })
        ])

      Process.put(:answer_nothing, true)

      evaluations = [
        Featurevisor.evaluate_flag(f, "paid"),
        Featurevisor.evaluate_variation(f, "plain"),
        Featurevisor.evaluate_variable(f, "plain", "limit"),
        Featurevisor.evaluate_global_variable(f, "theme"),
        api.evaluate.(%{type: "test", key: "first"}, fn _scope -> %{reason: "answered"} end)
      ]

      for evaluation <- evaluations do
        assert evaluation.reason == :error

        assert %ArgumentError{message: "before_evaluation of audit returned no options"} =
                 evaluation.error
      end

      assert Enum.map(observed(), &elem(&1, 1)) == ["paid", "plain", "plain", "theme", "first"]

      # A read reports it and reads with the options it began with.
      assert api.read.(%{type: "test", key: "first", context: %{"region" => "eu"}}, fn scope ->
               scope.context["region"]
             end) == "eu"

      assert length(diagnostics("evaluation_error")) == 6
    end

    test "a dependency that cannot be evaluated fails the call once, and is seen through it" do
      datafile =
        datafile()
        |> put_in(["features", "unsafe"], %{
          "hash" => "f7",
          "bucketBy" => "userId",
          "traffic" => [
            %{
              "key" => "proto",
              "conditions" => [
                %{
                  "variable" => "settings",
                  "path" => ["__proto__"],
                  "operator" => "equals",
                  "value" => 1
                }
              ],
              "percentage" => 100_000
            }
          ]
        })
        |> put_in(["features", "top"], %{
          "hash" => "f8",
          "bucketBy" => "userId",
          "traffic" => [
            %{"key" => "x", "conditions" => [%{"feature" => "unsafe"}], "percentage" => 100_000}
          ]
        })
        |> put_in(["variables", "settings"], %{"type" => "object", "defaultValue" => %{"a" => 1}})
        |> put_in(["variables", "inner"], %{
          "type" => "object",
          "compose" => [%{"key" => "__proto__", "variable" => "theme"}]
        })
        |> put_in(["variables", "outer"], %{
          "type" => "object",
          "compose" => [%{"key" => "a", "variable" => "inner"}]
        })

      {f, _api} = setup_instance([observer()], datafile: datafile)

      # A comparison at an unsafe path, in a feature another reads.
      refute Featurevisor.enabled?(f, "top")

      assert observed() == [
               {"variable", "settings", "variable_default", :dependency},
               {"flag", "top", "error", :application}
             ]

      assert [_] = diagnostics("evaluation_error")

      # A composition that cannot be read, in a variable another composes.
      outer = Featurevisor.evaluate_global_variable(f, "outer")
      assert outer.reason == :error
      assert Exception.message(outer.error) == "Invalid composition property"
      assert observed() == [{"variable", "outer", "error", :application}]
      assert [failure] = diagnostics("evaluation_error")
      assert failure.details["variableKey"] == "outer"
    end

    test "a reason a module gives as text reaches diagnostics as it is" do
      {f, _api} =
        setup_instance(
          [
            %Module{name: "relabel", after_evaluation: fn e, _ -> %{e | reason: "relabelled"} end}
          ],
          log_level: :debug
        )

      assert Featurevisor.evaluate_global_variable(f, "theme").reason == "relabelled"
      assert [_] = diagnostics("relabelled")
      assert diagnostics("evaluation_error") == []
    end

    test "a hook that throws or exits with nothing fails the evaluation as any other" do
      {f, api} =
        setup_instance([
          observer("audit", %{
            before_evaluation: fn options ->
              if options.type == :flag, do: throw(nil), else: options
            end,
            after_evaluation: fn evaluation, _options ->
              if evaluation.type == "test", do: exit(nil), else: evaluation
            end
          })
        ])

      assert %Evaluation{reason: :error, error: %Featurevisor.CallbackError{kind: :throw}} =
               Featurevisor.evaluate_flag(f, "paid")

      assert %Evaluation{reason: :error, error: %Featurevisor.CallbackError{kind: :exit}} =
               api.evaluate.(%{type: "test", key: "first"}, fn _ -> %{reason: "answered"} end)

      assert Enum.map(observed(), &elem(&1, 2)) == ["error", "error"]
      assert length(diagnostics("evaluation_error")) == 2
    end

    test "a read keeps going past a before_evaluation that throws, as past one that raises" do
      {_f, api} =
        setup_instance([%Module{name: "thrower", before_evaluation: fn _ -> throw(:no) end}])

      assert api.read.(%{type: "test", key: "first"}, fn scope ->
               PackageEvaluationScope.match_conditions(scope, "*")
             end)

      assert [_] = diagnostics("evaluation_error")
    end
  end

  describe "the session's memo" do
    test "a dependency read twice is observed once, whatever terms or numbers the context holds" do
      # BEAM floats are never NaN or infinite, so the extremes are the largest and the
      # smallest doubles, beside -0.0, a naive date and a date.
      for context <- [
            %{},
            %{"now" => ~U[2026-12-09 10:00:00Z]},
            %{"tags" => {:a, :b}},
            %{
              "zero" => -0.0,
              "max" => 1.797_693_134_862_315_7e308,
              "tiny" => 5.0e-324,
              "local" => ~N[2026-12-09 10:00:00],
              "day" => ~D[2026-12-09]
            },
            # Large values, compared rather than walked into a key.
            %{
              "seen" => MapSet.new(1..4_000),
              "scores" => Map.new(1..4_000, &{"item-#{&1}", &1}),
              "history" => Enum.to_list(1..100_000)
            }
          ] do
        parent = self()

        datafile =
          put_in(datafile(), ["features", "twice"], %{
            "hash" => "f6",
            "bucketBy" => "userId",
            "traffic" => [
              %{
                "key" => "dutch",
                "conditions" => [
                  %{"feature" => "paid"},
                  %{"attribute" => "country", "operator" => "equals", "value" => "nl"}
                ],
                "percentage" => 100_000
              },
              %{
                "key" => "paying",
                "conditions" => [%{"feature" => "paid"}],
                "percentage" => 100_000
              }
            ]
          })

        f =
          Featurevisor.create_featurevisor(
            datafile: datafile,
            log_level: :fatal,
            context: %{"userId" => "u"}
          )

        Featurevisor.add_module(f, %Module{
          name: "recorder",
          after_evaluation: fn evaluation, _options ->
            send(parent, {:after, evaluation.key})
            evaluation
          end,
          observe_evaluation: fn evaluation, options ->
            send(parent, {:observed, "audit", seen(evaluation, options)})
          end
        })

        assert Featurevisor.enabled?(f, "twice", context)

        assert observed() == [
                 {"flag", "paid", "rule", :dependency},
                 {"flag", "twice", "rule", :application}
               ]

        assert_received {:after, "paid"}
        assert_received {:after, "twice"}
        refute_received {:after, _}
        Featurevisor.close(f)
      end
    end
  end

  describe "a dependency two evaluations read" do
    test "is evaluated and observed once for each of them" do
      parent = self()

      reads_paid = fn hash ->
        %{
          "hash" => hash,
          "bucketBy" => "userId",
          "traffic" => [
            %{"key" => "x", "conditions" => [%{"feature" => "paid"}], "percentage" => 100_000}
          ]
        }
      end

      datafile =
        datafile()
        |> put_in(["features", "left"], reads_paid.("f9"))
        |> put_in(["features", "right"], reads_paid.("f10"))
        |> put_in(["features", "both"], %{
          "hash" => "f11",
          "bucketBy" => "userId",
          "traffic" => [
            %{
              "key" => "x",
              "conditions" => [%{"feature" => "left"}, %{"feature" => "right"}],
              "percentage" => 100_000
            }
          ]
        })

      {f, _api} =
        setup_instance(
          [
            observer("audit", %{
              after_evaluation: fn evaluation, _options ->
                send(parent, {:after, evaluation.key})
                evaluation
              end
            })
          ],
          datafile: datafile
        )

      assert Featurevisor.enabled?(f, "both")

      # A module may answer a shared dependency differently for each evaluation that reads it.
      assert observed() == [
               {"flag", "paid", "rule", :dependency},
               {"flag", "left", "rule", :dependency},
               {"flag", "paid", "rule", :dependency},
               {"flag", "right", "rule", :dependency},
               {"flag", "both", "rule", :application}
             ]

      for key <- ["paid", "left", "paid", "right", "both"], do: assert_received({:after, ^key})
      refute_received {:after, _}
    end
  end

  describe "everything at once" do
    # Observations land in the process that evaluated, so each call checks its own.
    defp seen_here do
      seen = Process.get(:seen, [])
      Process.put(:seen, [])
      Enum.reverse(seen)
    end

    test "getters, bulk reads, children, packages, modules, datafiles and contexts from many processes" do
      recorder = %Module{
        name: "recorder",
        observe_evaluation: fn evaluation, options ->
          Process.put(:seen, [{options.source, evaluation.key} | Process.get(:seen, [])])
        end
      }

      {f, api} = setup_instance([recorder], log_level: :fatal)

      worker = fn index ->
        Task.async(fn ->
          for round <- 1..60 do
            case rem(round + index, 7) do
              0 ->
                assert Featurevisor.enabled?(f, "checkout")
                assert seen_here() == [{:dependency, "paid"}, {:application, "checkout"}]

              1 ->
                evaluations = Featurevisor.get_feature_evaluations(f, %{}, ["paid", "plain"])
                assert evaluations["paid"].enabled
                assert Enum.all?(seen_here(), &(elem(&1, 0) == :bulk))

              2 ->
                child = Featurevisor.spawn(f, %{"userId" => "user-#{index}"})

                assert Featurevisor.Child.get_feature_evaluations(child, %{}, ["paid"])["paid"].enabled

                assert Featurevisor.Child.enabled?(child, "paid")
                assert seen_here() == [{:bulk, "paid"}, {:application, "paid"}]
                Featurevisor.Child.close(child)

              3 ->
                evaluation =
                  api.evaluate.(%{type: "test", key: "entry-#{index}"}, fn scope ->
                    %{
                      reason: "answered",
                      details:
                        PackageEvaluationScope.match_conditions(scope, [%{"feature" => "paid"}])
                    }
                  end)

                assert %Evaluation{reason: "answered", details: true} = evaluation

                assert seen_here() == [
                         {:dependency, "paid"},
                         {:application, "entry-#{index}"}
                       ]

              4 ->
                remove =
                  Featurevisor.add_module(f, %Module{
                    name: "thrower-#{index}-#{round}",
                    observe_evaluation: fn _evaluation, _options -> throw(:observer) end
                  })

                assert Featurevisor.get_global_variable(f, "theme") == "light"
                if remove, do: remove.()
                assert {:application, "theme"} in seen_here()

              5 ->
                assert Featurevisor.set_datafile(f, datafile("#{index}-#{round}"), true)
                Featurevisor.set_context(f, %{"round" => round})
                assert Featurevisor.get_variation(f, "plain") == "treatment"
                assert seen_here() == [{:application, "plain"}]

              6 ->
                assert Featurevisor.get_global_variable_evaluations(f, %{}, ["theme"]) == %{
                         "theme" => "light"
                       }

                assert seen_here() == [{:bulk, "theme"}]
            end
          end

          :done
        end)
      end

      assert 1..8 |> Enum.map(worker) |> Enum.map(&Task.await(&1, 60_000)) ==
               List.duplicate(:done, 8)

      assert Featurevisor.enabled?(f, "paid")
    end
  end

  describe "module_observer_error records" do
    test "a datafile change forgets only the records of earlier datafiles" do
      table = :ets.new(:records, [:set, :public])
      current = make_ref()

      :ets.insert(table, [{{:observer_failed, :a, make_ref()}}, {{:observer_failed, :b, current}}])

      :ets.insert(table, {:snapshot, :kept})

      Featurevisor.Server.forget_observer_failures(table, current)

      assert Enum.sort(:ets.tab2list(table)) ==
               Enum.sort([{{:observer_failed, :b, current}}, {:snapshot, :kept}])
    end
  end

  describe "package evaluations' options" do
    test "carry the datafile and sticky values as the snapshot's views, never copies" do
      parent = self()

      inspect = fn phase ->
        fn options ->
          if is_binary(options.type) do
            send(parent, {
              phase,
              options.datafile["features"],
              options.datafile["features"]["paid"]["hash"],
              options.datafile["tests"]["first"]
            })
          end
        end
      end

      for modules <- [
            [
              %Module{
                name: "after",
                after_evaluation: fn e, o ->
                  inspect.(:after).(o)
                  e
                end
              }
            ],
            [
              %Module{
                name: "before",
                before_evaluation: fn o ->
                  inspect.(:before).(o)
                  o
                end
              },
              %Module{
                name: "after",
                after_evaluation: fn e, o ->
                  inspect.(:after).(o)
                  e
                end
              }
            ]
          ] do
        {_f, api} = setup_instance(modules)

        assert %Evaluation{reason: "answered"} =
                 api.evaluate.(%{type: "test", key: "first"}, fn _ -> %{reason: "answered"} end)

        for phase <- Enum.map(modules, &String.to_atom(&1.name)) do
          assert_received {^phase, %Featurevisor.EntityCollection{}, "f1", %{"value" => "1"}}
        end
      end
    end
  end

  describe "nested package evaluations" do
    # Keys of the test process's dictionary an evaluation could leave behind.
    defp own_keys do
      Process.get_keys()
      |> Enum.reject(fn key ->
        (is_atom(key) and String.starts_with?(Atom.to_string(key), "$")) or
          key in [:rand_seed, :elixir_checker_info] or match?({ExUnit, _}, key)
      end)
    end

    test "keep their failures apart and leave no key in the process dictionary" do
      parent = self()

      nested = %Module{
        name: "nested",
        observe_evaluation: fn evaluation, _options ->
          # An observer that evaluates a package of its own, once.
          if evaluation.type == "outer" and not Process.get(:nested) do
            Process.put(:nested, true)

            Process.get(:api).evaluate.(%{type: "inner", key: "from-observer"}, fn scope ->
              PackageEvaluationScope.match_conditions(scope, [%{"feature" => "loop"}])
              %{reason: "answered"}
            end)

            Process.delete(:nested)
          end
        end
      }

      {_f, api} = setup_instance([nested])
      before = own_keys()
      Process.put(:api, api)

      outer =
        api.evaluate.(%{type: "outer", key: "a"}, fn scope ->
          try do
            PackageEvaluationScope.match_conditions(scope, [%{"feature" => "loop"}])
          rescue
            _ -> nil
          end

          # The outer failure does not reach an inner evaluation.
          inner =
            api.evaluate.(%{type: "inner", key: "b"}, fn inner_scope ->
              %{
                reason: "answered",
                details:
                  PackageEvaluationScope.match_conditions(inner_scope, [%{"feature" => "paid"}])
              }
            end)

          send(parent, {:inner, inner.reason, inner.details})

          # An inner failure does not clear the outer's.
          failed =
            api.evaluate.(%{type: "inner", key: "c"}, fn inner_scope ->
              PackageEvaluationScope.match_conditions(inner_scope, [%{"feature" => "loop"}])
              %{reason: "answered"}
            end)

          send(parent, {:failed, failed.reason})

          later =
            try do
              PackageEvaluationScope.match_conditions(scope, "*")
            rescue
              error -> error.__struct__
            end

          send(parent, {:later, later})
          %{reason: "answered"}
        end)

      assert outer.reason == :error
      assert_received {:inner, "answered", true}
      assert_received {:failed, :error}
      assert_received {:later, Featurevisor.RequirementCycleError}

      for failure <- [:throw, :exit, :raise] do
        api.evaluate.(%{type: "test", key: "first"}, fn _ ->
          case failure do
            :throw -> throw(:x)
            :exit -> exit(:x)
            :raise -> raise "x"
          end
        end)
      end

      Process.delete(:api)
      assert own_keys() -- before == []
      assert before -- own_keys() == []
    end
  end
end
