defmodule Featurevisor.DatafileSetDetailsTest do
  # datafile_set details are worked out only when a listener or an info
  # diagnostic receiver reads them, as in JavaScript.
  use ExUnit.Case, async: true

  defp datafile(revision, country \\ "nl", extra \\ %{}) do
    traffic = [%{"key" => "all", "conditions" => "*", "percentage" => 100_000}]

    %{
      "schemaVersion" => "4",
      "revision" => revision,
      "segments" => %{
        "netherlands" => %{
          "conditions" => %{"attribute" => "country", "operator" => "equals", "value" => country}
        },
        "benelux" => %{"conditions" => ["netherlands"]}
      },
      "features" => %{
        "checkout" => %{
          "hash" => "checkout-1",
          "bucketBy" => "userId",
          "conditions" => "benelux",
          "traffic" => traffic
        },
        "payments" => %{
          "hash" => "payments-1",
          "bucketBy" => "userId",
          "conditions" => %{"feature" => "checkout"},
          "traffic" => traffic
        },
        "simple" => %{"hash" => "simple-1", "bucketBy" => "userId", "traffic" => traffic}
      },
      "variables" => %{}
    }
    |> Map.merge(extra)
    |> Jason.encode!()
  end

  # Whether the instance kept a dependency index, the work a skipped update leaves out.
  defp keeps_index(f), do: :sys.get_state(f.pid).dependency_index != nil

  defp messages(tag) do
    receive do
      {^tag, value} -> [value | messages(tag)]
    after
      0 -> []
    end
  end

  test "an update nobody reads still applies, and reports nothing" do
    pid = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: datafile("1"),
        log_level: :warn,
        on_diagnostic: &send(pid, {:diagnostic, &1})
      )

    context = %{"userId" => "user-4", "country" => "be"}
    refute Featurevisor.enabled?(f, "payments", context)
    assert Featurevisor.set_datafile(f, datafile("2", "be"))
    assert Featurevisor.set_datafile(f, datafile("3", "be", %{"features" => %{}}))
    assert Featurevisor.enabled?(f, "payments", context)
    assert Featurevisor.get_revision(f) == "3"
    assert messages(:diagnostic) == []
    refute keeps_index(f)
    Featurevisor.close(f)
  end

  test "a late listener receives what a fresh instance would" do
    pid = self()
    quiet = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: :fatal)
    listening = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: :fatal)
    Featurevisor.on(listening, :datafile_set, &send(pid, {:always, &1}))

    for f <- [quiet, listening] do
      Featurevisor.set_datafile(f, datafile("2", "de"))
      Featurevisor.set_datafile(f, datafile("3", "be"), true)
      Featurevisor.set_datafile(f, datafile("4", "be", %{"segments" => %{}, "features" => %{}}))
    end

    Featurevisor.on(quiet, :datafile_set, &send(pid, {:late, &1}))
    Enum.each([quiet, listening], &Featurevisor.set_datafile(&1, datafile("5", "lu")))
    [late] = messages(:late)
    assert late == List.last(messages(:always))
    assert late.features == ["checkout", "payments"]
    assert late.segments == ["netherlands"]
    Enum.each([quiet, listening], &Featurevisor.close/1)
  end

  test "set_log_level to info brings the diagnostic back" do
    pid = self()

    f =
      Featurevisor.create_featurevisor(
        datafile: datafile("1"),
        log_level: :warn,
        on_diagnostic: &send(pid, {:diagnostic, &1})
      )

    Featurevisor.set_datafile(f, datafile("2", "de"))
    Featurevisor.set_log_level(f, :info)
    Featurevisor.set_datafile(f, datafile("3", "be"))
    [diagnostic] = messages(:diagnostic)
    assert diagnostic.code == "datafile_set"
    assert diagnostic.details.previousRevision == "2"
    Featurevisor.close(f)
  end

  test "a child's listener and module subscriptions at info count" do
    pid = self()
    f = Featurevisor.create_featurevisor(datafile: datafile("1"), log_level: :fatal)
    child = Featurevisor.spawn(f, %{"country" => "be"})
    stop = Featurevisor.Child.on(child, :datafile_set, &send(pid, {:event, &1}))
    Featurevisor.set_datafile(f, datafile("2", "be"))
    assert length(messages(:event)) == 1
    assert keeps_index(f)
    stop.()
    Featurevisor.set_datafile(f, datafile("3", "de"))
    assert messages(:event) == []
    refute keeps_index(f)

    Featurevisor.add_module(f, %Featurevisor.Module{
      name: "details-test",
      setup: fn api -> send(pid, {:api, api}) end
    })

    [api] = messages(:api)
    stop_warn = api.on_diagnostic.(&send(pid, {:warn, &1}), %{log_level: :warn})
    Featurevisor.set_datafile(f, datafile("4", "be"))
    assert messages(:warn) == []
    refute keeps_index(f)
    stop_info = api.on_diagnostic.(&send(pid, {:info, &1}), %{log_level: :info})
    Featurevisor.set_datafile(f, datafile("5", "de"))
    assert Enum.map(messages(:info), & &1.code) == ["datafile_set"]
    assert keeps_index(f)
    stop_info.()
    stop_warn.()
    Featurevisor.set_datafile(f, datafile("6", "be"))
    assert messages(:info) == []
    refute keeps_index(f)
    Featurevisor.close(f)
  end
end
