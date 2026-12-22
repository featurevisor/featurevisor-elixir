defmodule Featurevisor.PackageReadsTest do
  use ExUnit.Case, async: true

  alias Featurevisor.PackageEvaluationScope

  @datafile %{
    "schemaVersion" => "4",
    "revision" => "1",
    "segments" => %{},
    "features" => %{
      "checkout" => %{
        "bucketBy" => "userId",
        "traffic" => [%{"key" => "everyone", "conditions" => "*", "percentage" => 100_000}],
        "variablesSchema" => %{
          "limits" => %{"type" => "object", "defaultValue" => %{"rows" => 5}}
        }
      }
    },
    "variables" => %{
      "limit" => %{
        "type" => "integer",
        "defaultValue" => 10,
        "overrides" => [
          %{
            "key" => "nl",
            "conditions" => [%{"attribute" => "country", "operator" => "equals", "value" => "nl"}],
            "value" => 20
          }
        ]
      },
      "list" => %{"type" => "object", "defaultValue" => %{"items" => ["a", "b"]}},
      "loop" => %{
        "type" => "integer",
        "defaultValue" => 1,
        "overrides" => [
          %{
            "key" => "self",
            "conditions" => [%{"variable" => "loop", "operator" => "equals", "value" => 1}],
            "value" => 2
          }
        ]
      }
    }
  }

  defp setup_instance do
    parent = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: @datafile,
        context: %{"userId" => "user-1", "country" => "nl", "account" => %{"plan" => "paid"}},
        log_level: :error,
        on_diagnostic: &send(parent, {:diagnostic, &1.code, &1.details})
      )

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "package",
      setup: fn api -> send(parent, {:api, api}) end
    })

    assert_receive {:api, api}
    {f, api}
  end

  defp read(api, source, context \\ %{}),
    do:
      api.read.(
        %{type: "schema", key: "signUp", context: context},
        &PackageEvaluationScope.read(&1, source)
      )

  test "reads attributes, global variables and features' variables as valueFrom does" do
    {_f, api} = setup_instance()

    assert read(api, %{"attribute" => "country"}) == {:ok, "nl"}
    assert read(api, %{"attribute" => "account.plan"}) == {:ok, "paid"}
    assert read(api, %{"attribute" => "missing"}) == :error
    assert read(api, %{"variable" => "limit"}) == {:ok, 20}
    assert read(api, %{"variable" => "limit"}, %{"country" => "de"}) == {:ok, 10}
    assert read(api, %{"variable" => "list", "path" => ["items", 1]}) == {:ok, "b"}

    assert read(api, %{"feature" => "checkout", "variable" => "limits", "path" => ["rows"]}) ==
             {:ok, 5}

    assert read(api, %{"variable" => "missing"}) == :error
  end

  test "reads sticky values, and what it reads depends on the entry" do
    parent = self()
    {f, api} = setup_instance()

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "observer",
      before_evaluation: fn options ->
        send(parent, {:seen, options.type, options[:dependency_of]})
        options
      end
    })

    assert read(api, %{"variable" => "limit"}) == {:ok, 20}
    assert_received {:seen, :variable, %{type: "schema", key: "signUp"}}

    Featurevisor.set_sticky_variables(f, %{"limit" => 7})
    assert read(api, %{"variable" => "limit"}) == {:ok, 7}
  end

  test "a read that fails answers nothing in read, and fails the whole of evaluate" do
    {_f, api} = setup_instance()

    assert read(api, %{"variable" => "loop"}) == :error
    assert_received {:diagnostic, "evaluation_error", %{type: "schema", key: "signUp"}}
    refute_received {:diagnostic, _, _}

    evaluation =
      api.evaluate.(%{type: "schema", key: "signUp", context: %{}}, fn scope ->
        # What the callback does with the failure changes nothing.
        try do
          PackageEvaluationScope.read(scope, %{"variable" => "loop"})
        catch
          _, _ -> :ok
        end

        %{reason: "valid", details: %{}}
      end)

    assert evaluation.reason == :error
  end
end
