defmodule FeaturevisorSchemas.EvaluationTest do
  # A schema's evaluation beyond conformance/schemas-evaluations.json: what modules see of a
  # validation, what a read leaves unobserved, and errors of the application's own.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{Handle, Refinement}

  @sign_up %{
    "hash" => "s1",
    "type" => "object",
    "properties" => %{
      "email" => %{"type" => "string", "minLength" => 3},
      "country" => %{"type" => "string"},
      "state" => %{"type" => "string"}
    },
    "required" => ["email"],
    "messages" => %{"email" => %{"minLength" => "At least {minLength} characters"}},
    "mutations" => [
      %{
        "key" => "unitedStates",
        "conditions" => [%{"input" => "country", "operator" => "equals", "value" => "US"}],
        "operations" => [%{"op" => "set", "path" => ["required"], "value" => ["email", "state"]}]
      }
    ]
  }

  @loops %{
    "key" => "loops",
    "conditions" => [%{"feature" => "loop"}],
    "operations" => [%{"op" => "set", "path" => ["required"], "value" => ["email", "country"]}]
  }

  defp datafile(cyclic) do
    sign_up = if cyclic, do: Map.update!(@sign_up, "mutations", &(&1 ++ [@loops])), else: @sign_up

    %{
      "schemaVersion" => "4",
      "revision" => "1",
      "segments" => %{},
      "features" => %{
        "loop" => %{
          "hash" => "f1",
          "bucketBy" => "userId",
          "traffic" => [
            %{"key" => "self", "conditions" => [%{"feature" => "loop"}], "percentage" => 100_000}
          ]
        }
      },
      "variables" => %{},
      "schemas" => %{"signUp" => sign_up}
    }
  end

  # An instance with an observing module, which sends every evaluation it sees to the test.
  defp setup_schemas(options \\ []) do
    parent = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: datafile(Keyword.get(options, :cyclic, false)),
        log_level: :error,
        context: %{"userId" => "user-1"},
        on_diagnostic: &send(parent, {:diagnostic, &1.code})
      )

    module = %Featurevisor.Module{
      name: "audit",
      observe_evaluation: fn evaluation, _options -> send(parent, {:observed, evaluation}) end,
      after_evaluation: Keyword.get(options, :after_evaluation)
    }

    Featurevisor.add_module(f, module)
    FeaturevisorSchemas.create(f, Keyword.get(options, :schemas, []))
  end

  defp observed do
    receive do
      {:observed, evaluation} -> [evaluation | observed()]
    after
      0 -> []
    end
  end

  defp diagnostics(code) do
    receive do
      {:diagnostic, ^code} -> [code | diagnostics(code)]
    after
      0 -> []
    end
  end

  test "modules observe validations with their reason and details, never values or messages" do
    s = setup_schemas()

    assert FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"}) ==
             {:ok, %{"email" => "ada@example.com"}}

    assert {:error, _} = FeaturevisorSchemas.validate(s, "signUp", %{email: "a", country: "US"})
    assert {:error, _} = FeaturevisorSchemas.validate(s, "missing", %{})

    seen = observed()

    assert Enum.map(seen, &{&1.type, &1.key, &1.reason, &1.details}) == [
             {"schema", "signUp", "valid", %{valid: true, hash: "s1", issues: []}},
             {"schema", "signUp", "invalid",
              %{
                valid: false,
                hash: "s1",
                issues: [
                  %{path: ["state"], code: "required", mutation: "unitedStates"},
                  %{path: ["email"], code: "minLength"}
                ]
              }},
             {"schema", "missing", "schema_not_found",
              %{valid: false, issues: [%{path: [], code: "schemaNotFound"}]}}
           ]

    refute inspect(seen) =~ "ada@example.com"
    refute inspect(seen) =~ "At least"
  end

  test "describing a field is a read, not an answer, so nothing is observed" do
    s = setup_schemas()

    handle =
      s |> FeaturevisorSchemas.get("signUp") |> Handle.with_input(%{"country" => "US"})

    assert Handle.constraints(Handle.field(handle, "state")).required
    assert observed() == []
  end

  test "a field in a root view with a check is observed once" do
    check = %Refinement{
      key: "sameCountry",
      path: "country",
      reads: ["email"],
      check: fn value, _info -> value != "XX" end
    }

    s = setup_schemas()

    field =
      s
      |> FeaturevisorSchemas.get("signUp", refine: [check])
      |> Handle.with_input(%{"email" => "ada@example.com"})
      |> Handle.field("country")

    assert {:error, [%{code: "refine"}]} = Handle.validate(field, "XX")
    assert [%{type: "schema", key: "signUp", reason: "valid"}] = observed()
  end

  test "answers from what after_evaluation returns: valid drops the issues, invalid with none fails closed" do
    s =
      setup_schemas(
        after_evaluation: fn evaluation, _options ->
          case {evaluation.type, Process.get(:turn)} do
            {"schema", turn} when is_binary(turn) -> %{evaluation | reason: turn}
            _ -> evaluation
          end
        end
      )

    Process.put(:turn, "valid")

    assert FeaturevisorSchemas.validate(s, "signUp", %{"email" => "a"}) ==
             {:ok, %{"email" => "a"}}

    Process.put(:turn, "invalid")

    assert {:error, [%{path: [], code: "refineError"}]} =
             FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"})
  end

  test "a module that returns a new evaluation keeps the validation's reason and details" do
    # A module changes an evaluation by returning a new one, copied whole, reason text included.
    s =
      setup_schemas(
        after_evaluation: fn evaluation, _options ->
          struct!(Featurevisor.Evaluation, Map.from_struct(evaluation))
        end
      )

    assert FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"}) ==
             {:ok, %{"email" => "ada@example.com"}}

    assert {:error, [%{path: ["email"], code: "minLength"}]} =
             FeaturevisorSchemas.validate(s, "signUp", %{"email" => "a"})

    assert [
             %{reason: "valid", details: %{valid: true, hash: "s1"}},
             %{reason: "invalid", details: %{issues: [%{path: ["email"], code: "minLength"}]}}
           ] = observed()
  end

  test "an after_evaluation that answers no evaluation fails the value closed" do
    s = setup_schemas(after_evaluation: fn _evaluation, _options -> nil end)

    assert {:error, [%{path: [], code: "refineError"}]} =
             FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"})

    assert [%{reason: :error, error: %ArgumentError{}}] = observed()
  end

  test "a mutation whose condition fails, such as a dependency cycle, fails the value closed, reported once" do
    s = setup_schemas(cyclic: true)

    assert {:error, [%{path: [], code: "refineError"}]} =
             FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"})

    assert diagnostics("evaluation_error") == ["evaluation_error"]
    assert [%{reason: :error, key: "signUp"}] = observed()
  end

  test "words the issue of a value failed closed through the application's translator, as every other" do
    s =
      setup_schemas(
        cyclic: true,
        schemas: [translate: fn issue, _ -> "translated #{issue.code}" end]
      )

    assert {:error, [%{code: "refineError", message: "translated refineError"}]} =
             FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"})
  end

  test "an error of the application's own reaches the caller, once modules saw the evaluation fail" do
    s = setup_schemas(schemas: [translate: fn _, _ -> raise "translator broke" end])

    # required on email has no message of the schema's own, so the translator words it.
    assert_raise RuntimeError, "translator broke", fn ->
      FeaturevisorSchemas.validate(s, "signUp", %{})
    end

    assert [%{reason: :error, error: %RuntimeError{message: "translator broke"}}] = observed()
  end

  test "a throw or an exit of the application's own reaches the caller as it was" do
    for {kind, translate} <- [
          throw: fn _, _ -> throw(:broke) end,
          exit: fn _, _ -> exit(:broke) end
        ] do
      s = setup_schemas(schemas: [translate: translate])
      assert catch_kind(kind, fn -> FeaturevisorSchemas.validate(s, "signUp", %{}) end) == :broke
      assert [%{reason: :error}] = observed()
    end
  end

  test "an error of the application's own after a condition failed never reaches the caller" do
    # The translator breaks on every issue but the one a value failed closed has.
    translate = fn issue, _ ->
      if issue.code == "refineError", do: "failed closed", else: raise("translator broke")
    end

    s = setup_schemas(cyclic: true, schemas: [translate: translate])

    # A field of a view: the view's walk meets the mutation whose condition fails and stops
    # there, and the store would not raise a translator's error from after it either.
    field =
      s
      |> FeaturevisorSchemas.get("signUp")
      |> Handle.with_input(%{})
      |> Handle.field("country")

    assert {:error, [%{code: "refineError", message: "failed closed"}]} =
             Handle.validate(field, 5)

    assert [%{reason: :error}] = observed()
  end

  test "words nothing the caller never gets once a condition failed, in a view too" do
    parent = self()

    translate = fn issue, _ ->
      send(parent, {:worded, issue.code})
      if issue.code != "refineError", do: raise("translator broke")
    end

    s = setup_schemas(cyclic: true, schemas: [translate: translate])

    # In a view, a mutation's condition is matched while the field is located. Once the
    # cycle fails the evaluation, the field's own issue is never worded.
    field =
      s
      |> FeaturevisorSchemas.get("signUp")
      |> Handle.with_input(%{"country" => "NL"})
      |> Handle.field("email")

    assert {:error, [%{path: [], code: "refineError"}]} = Handle.validate(field, "a")
    assert_received {:worded, "refineError"}
    refute_received {:worded, _}

    # A description keeps the node a failed condition could not adjust.
    assert Handle.constraints(field).min_length == 3
  end

  test "validations from many processes are each observed with their own answer" do
    s = setup_schemas()

    1..8
    |> Enum.map(fn index ->
      Task.async(fn ->
        value = if rem(index, 2) == 0, do: %{"email" => "ada@example.com"}, else: %{}
        FeaturevisorSchemas.valid?(s, "signUp", value)
      end)
    end)
    |> Enum.each(&Task.await/1)

    reasons = observed() |> Enum.map(& &1.reason) |> Enum.frequencies()
    assert reasons == %{"valid" => 4, "invalid" => 4}
  end

  # Keys of the test process's dictionary a validation could leave behind.
  defp own_keys do
    Process.get_keys()
    |> Enum.reject(fn key ->
      (is_atom(key) and String.starts_with?(Atom.to_string(key), "$")) or
        key in [:rand_seed, :elixir_checker_info] or match?({ExUnit, _}, key)
    end)
  end

  test "a validation leaves no key in the process dictionary, whatever its translator does" do
    for translate <- [
          nil,
          fn _, _ -> raise "translator broke" end,
          fn _, _ -> throw(:broke) end,
          fn _, _ -> exit(:broke) end
        ] do
      for cyclic <- [false, true] do
        s =
          setup_schemas(
            cyclic: cyclic,
            schemas: if(translate, do: [translate: translate], else: [])
          )

        before = own_keys()

        for {key, value} <- [
              {"signUp", %{"email" => "ada@example.com"}},
              {"signUp", %{}},
              {"missing", %{}}
            ] do
          try do
            FeaturevisorSchemas.validate(s, key, value)
          catch
            _kind, _reason -> :ok
          end
        end

        assert own_keys() -- before == []
        observed()
      end
    end
  end

  test "the root refineError of a value failed closed is worded by the translator, whose error reaches the caller" do
    s = setup_schemas(cyclic: true, schemas: [translate: fn _, _ -> raise "translator broke" end])

    # The caller gets this issue, so the application's translator words it, and its error
    # reaches the caller. No issue the caller will not get reaches the translator.
    assert_raise RuntimeError, "translator broke", fn ->
      FeaturevisorSchemas.validate(s, "signUp", %{"email" => "ada@example.com"})
    end
  end

  defp catch_kind(:throw, fun), do: catch_throw(fun.())
  defp catch_kind(:exit, fun), do: catch_exit(fun.())
end
