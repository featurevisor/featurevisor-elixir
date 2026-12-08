defmodule Featurevisor.ConditionsValueFromTest do
  # Runs conformance/conditions-value-from.json: comparisons whose other side is read
  # through valueFrom, and conditions this SDK does not know failing closed.
  use ExUnit.Case, async: true

  @fixture "conformance/conditions-value-from.json" |> File.read!() |> Jason.decode!()

  test "is the version this runner knows" do
    assert @fixture["version"] == 3

    # By group rather than by count, so a case added to a group needs no change here.
    assert @fixture["cases"] |> Enum.map(& &1["group"]) |> Enum.uniq() |> Enum.sort() ==
             ["attribute", "feature", "known", "malformed", "unsupported", "update", "variable"]

    names = Enum.map(@fixture["cases"], & &1["name"])
    assert length(Enum.uniq(names)) == length(names)
  end

  for test_case <- @fixture["cases"] do
    @test_case test_case
    test @test_case["name"] do
      run(@test_case)
    end
  end

  defp run(test_case) do
    parent = self()

    # Text, as an application reads a datafile, so the fixture is never changed.
    f =
      Featurevisor.create_featurevisor(
        datafile: Jason.encode!(test_case["datafile"]),
        log_level: :warn,
        on_diagnostic: &send(parent, {:diagnostic, &1})
      )

    # A datafile that fails to load must never pass as an evaluation error.
    assert Featurevisor.get_revision(f) == test_case["datafile"]["revision"]
    check(f, test_case, test_case)

    # Each update is applied in turn, then answers and reports as its own step, its loading
    # included. Diagnostics are reported in the calling process, so the mailbox holds them all.
    for update <- test_case["updates"] || [] do
      assert Featurevisor.set_datafile(
               f,
               Jason.encode!(update["datafile"]),
               update["replace"] == true
             )

      assert Featurevisor.get_revision(f) == update["datafile"]["revision"]
      check(f, test_case, update)
    end

    Featurevisor.close(f)
  end

  # Evaluates subject twice, compares the step's expected fields, then the
  # condition_unsupported diagnostics reported since the step began.
  defp check(f, test_case, step) do
    expected = step["expected"]

    # Twice, so a cached answer is the answer and each diagnostic comes once.
    for _ <- 1..2 do
      evaluation =
        case test_case["type"] do
          "flag" -> Featurevisor.evaluate_flag(f, "subject", test_case["context"])
          "variable" -> Featurevisor.evaluate_global_variable(f, "subject", test_case["context"])
        end

      # Its fields as JSON, leaving out an error, which has no JSON form.
      actual =
        evaluation
        |> Featurevisor.Evaluation.to_map()
        |> Map.delete("error")
        |> Jason.encode!()
        |> Jason.decode!()

      for {field, value} <- expected do
        assert actual[field] == value, "#{field} in #{inspect(actual)}"
      end
    end

    diagnostics = diagnostics()
    {unsupported, others} = Enum.split_with(diagnostics, &(&1.code == "condition_unsupported"))

    assert length(unsupported) == length(step["diagnostics"]),
           "condition_unsupported: #{inspect(Enum.map(unsupported, & &1.details))}"

    for {actual, wanted} <- Enum.zip(unsupported, step["diagnostics"]) do
      assert actual.code == wanted["code"]
      assert Atom.to_string(actual.level) == wanted["level"]
      details = actual.details |> Jason.encode!() |> Jason.decode!()

      for {name, value} <- wanted["details"] do
        assert details[name] == value, name
      end

      # The construct is free text, but always there.
      assert is_binary(details["construct"])
    end

    # No other warning or error, except an error where the evaluation is one, and a
    # warning the case tolerates, which this SDK may report any number of times.
    tolerated = test_case["tolerated"] || []

    assert Enum.reject(others, fn diagnostic ->
             (diagnostic.level == :error and expected["reason"] == "error") or
               (diagnostic.level == :warn and diagnostic.code in tolerated)
           end) == []
  end

  defp diagnostics do
    receive do
      {:diagnostic, diagnostic} -> [diagnostic | diagnostics()]
    after
      0 -> []
    end
  end
end
