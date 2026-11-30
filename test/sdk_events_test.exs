defmodule Featurevisor.SDKEventsTest do
  # Runs conformance/sdk-events.json: the keys of context_set and the segments of datafile_set.
  use ExUnit.Case, async: true

  @fixture "conformance/sdk-events.json" |> File.read!() |> Jason.decode!()

  test "is the version this runner knows" do
    assert @fixture["kind"] == "featurevisor.sdk-events"
    assert @fixture["schemaVersion"] == 1
  end

  # Event details read as JSON, with their lists sorted, since key order differs across platforms.
  defp unordered(details) do
    copy = details |> Jason.encode!() |> Jason.decode!()

    copy =
      Enum.reduce(["keys", "features", "variables", "segments"], copy, fn field, acc ->
        if is_list(acc[field]), do: Map.put(acc, field, Enum.sort(acc[field])), else: acc
      end)

    if is_map(copy["sections"]) do
      Map.put(
        copy,
        "sections",
        Map.new(copy["sections"], fn {key, keys} -> {key, Enum.sort(keys)} end)
      )
    else
      copy
    end
  end

  defp events do
    receive do
      {:event, details} -> [details | events()]
    after
      0 -> []
    end
  end

  test "context_set lists the keys it changed" do
    pid = self()

    for test_case <- @fixture["contextCases"] do
      root = Featurevisor.create_featurevisor(context: test_case["context"], log_level: :fatal)
      child = Featurevisor.spawn(root, test_case["childContext"] || %{})
      Featurevisor.on(root, :context_set, &send(pid, {:event, &1}))
      Featurevisor.Child.on(child, :context_set, &send(pid, {:event, &1}))

      test_case["operations"]
      |> Enum.with_index()
      |> Enum.each(fn {operation, index} ->
        if operation["target"] == "child" do
          Featurevisor.Child.set_context(child, operation["context"], operation["replace"])
        else
          Featurevisor.set_context(root, operation["context"], operation["replace"])
        end

        assert Enum.map(events(), &unordered/1) == [unordered(operation["expect"])],
               "#{test_case["name"]}: operation #{index}"
      end)

      Featurevisor.close(root)
    end
  end

  test "datafile_set lists the segments it changed" do
    pid = self()

    for test_case <- @fixture["datafileCases"] do
      options = [log_level: :fatal]

      options =
        if test_case["initial"],
          do: Keyword.put(options, :datafile, Jason.encode!(test_case["initial"]["datafile"])),
          else: options

      f = Featurevisor.create_featurevisor(options)
      Featurevisor.on(f, :datafile_set, &send(pid, {:event, &1}))

      test_case["operations"]
      |> Enum.with_index()
      |> Enum.each(fn {operation, index} ->
        assert Featurevisor.set_datafile(
                 f,
                 Jason.encode!(operation["datafile"]),
                 operation["replace"]
               )

        assert Enum.map(events(), &unordered/1) == [unordered(operation["expect"])],
               "#{test_case["name"]}: operation #{index}"
      end)

      Featurevisor.close(f)
    end
  end

  test "context_set compares Elixir values as an application reads them" do
    pid = self()

    f =
      Featurevisor.create_featurevisor(context: %{"age" => 30, "beta" => true}, log_level: :fatal)

    Featurevisor.on(f, :context_set, &send(pid, {:event, &1.keys}))

    # An integer and a float holding the same number keep their value, and a boolean is never a number.
    Featurevisor.set_context(f, %{"age" => 30.0, "beta" => 1})
    assert events() == [["beta"]]
    Featurevisor.close(f)
  end

  test "context_set works the keys out only for someone who reads them" do
    pid = self()

    f =
      Featurevisor.create_featurevisor(
        log_level: :debug,
        on_diagnostic: fn diagnostic ->
          if diagnostic.code == "context_set", do: send(pid, {:event, diagnostic.details.keys})
        end
      )

    Featurevisor.set_context(f, %{"country" => "nl"})
    assert events() == [["country"]]
    Featurevisor.close(f)
  end
end
