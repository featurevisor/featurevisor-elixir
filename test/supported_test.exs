defmodule Featurevisor.SupportedTest do
  # Supported.find knows common shapes in a few lookups, since conditions a package
  # gives as maps are checked on every call. Each shortcut must answer as the plain
  # reading of runtime.md, "Conditions an SDK does not know", below does: the same
  # construct, or nil, for the same conditions and readers.
  use ExUnit.Case, async: true

  alias Featurevisor.Supported

  defmodule Reference do
    @moduledoc false

    # Every rule walked in full, with no shortcut.
    @operators ~w(
      equals notEquals exists notExists isNull notNull empty notEmpty
      greaterThan greaterThanOrEquals lessThan lessThanOrEquals
      contains notContains startsWith endsWith
      semverEquals semverNotEquals semverGreaterThan semverGreaterThanOrEquals
      semverLessThan semverLessThanOrEquals
      before after includes notIncludes includesAny notIncludesAny matches notMatches in notIn
    )

    @kinds %{
      "attribute" => ~w(attribute operator value valueFrom regexFlags),
      "variable" => ~w(variable feature path operator value valueFrom regexFlags),
      "feature" => ~w(feature enabled variation)
    }

    def find(conditions, readers) when is_list(conditions),
      do: Enum.find_value(conditions, &find(&1, readers))

    def find(record, readers) when is_map(record) and not is_struct(record) do
      kind = Enum.find(["attribute", "variable", "feature"], &Map.has_key?(record, &1))
      group = Enum.find(["and", "or", "not"], &Map.has_key?(record, &1))
      reader = Enum.find(readers || [], &Map.has_key?(record, &1))

      cond do
        kind -> leaf(record, @kinds[kind], readers)
        group && map_size(record) == 1 -> find(record[group], readers)
        group -> unknown_key(record, [group])
        reader -> leaf(record, [reader | ~w(operator value valueFrom regexFlags)], readers)
        true -> "comparison " <> Enum.map_join(Enum.sort(Map.keys(record)), ",", &text/1)
      end
    end

    def find(_conditions, _readers), do: nil

    defp leaf(record, known, readers) do
      unknown_key(record, known) || operator(record["operator"]) ||
        if(Map.has_key?(record, "valueFrom"), do: source(record["valueFrom"], readers))
    end

    defp unknown_key(record, known) do
      case Enum.find(Enum.sort(Map.keys(record)), &(&1 not in known)) do
        nil -> nil
        key -> "key " <> text(key)
      end
    end

    defp operator(operator) when is_binary(operator),
      do: if(operator in @operators, do: nil, else: "operator " <> operator)

    defp operator(_operator), do: nil

    # The source is the first of feature, attribute and variable, or else a reader's
    # key, named as text with only the keys it takes.
    defp source(read, readers) when is_map(read) and not is_struct(read) do
      reader = Enum.find(readers || [], &Map.has_key?(read, &1))
      path = if Map.has_key?(read, "path"), do: 1, else: 0

      fits =
        cond do
          Map.has_key?(read, "feature") ->
            is_binary(read["feature"]) and is_binary(read["variable"]) and
              map_size(read) == 2 + path

          Map.has_key?(read, "attribute") ->
            is_binary(read["attribute"]) and map_size(read) == 1

          Map.has_key?(read, "variable") ->
            is_binary(read["variable"]) and map_size(read) == 1 + path

          reader ->
            is_binary(read[reader]) and map_size(read) == 1

          true ->
            false
        end

      if fits,
        do: nil,
        else: "valueFrom " <> Enum.map_join(Enum.sort(Map.keys(read)), ",", &text/1)
    end

    defp source(_read, _readers), do: "valueFrom "

    defp text(key) when is_binary(key), do: key
    defp text(key), do: inspect(key)
  end

  @readers [
    nil,
    [],
    ["input"],
    ["input", "other"],
    ["and"],
    ["variable"],
    ["value"],
    ["operator"]
  ]

  defp agree(conditions) do
    for readers <- @readers do
      assert Supported.find(conditions, readers) == Reference.find(conditions, readers),
             "#{inspect(conditions)} with readers #{inspect(readers)}"
    end
  end

  test "common leaves and groups answer as the full walk does" do
    leaves = [
      %{"attribute" => "country", "operator" => "equals", "value" => "nl"},
      %{"attribute" => "country", "operator" => "equalz", "value" => "nl"},
      %{"attribute" => "country", "operator" => 1, "value" => "nl"},
      %{"attribute" => "country", "operator" => nil, "value" => "nl"},
      %{"attribute" => "country", "operator" => :equals, "value" => "nl"},
      %{"attribute" => "country", "operator" => "equals", "extra" => "nl"},
      %{"attribute" => "country", "operator" => "exists"},
      %{"attribute" => "country", "operator" => "equals", "value" => "nl", "extra" => 1},
      %{"attribute" => "a", "operator" => "equals", "valueFrom" => %{"attribute" => "b"}},
      %{"attribute" => "a", "operator" => "equals", "valueFrom" => %{"input" => "b"}},
      %{"attribute" => "a", "operator" => "equals", "valueFrom" => %{"input" => 1}},
      %{"variable" => "v", "operator" => "equals", "value" => 1},
      %{"variable" => "v", "feature" => "f", "path" => "a", "operator" => "in", "value" => []},
      %{"variable" => "v", "operator" => "equals", "value" => 1, "extra" => 1},
      %{"feature" => "f", "enabled" => true},
      %{"feature" => "f", "operator" => "equals", "value" => 1},
      %{"input" => "email", "operator" => "endsWith", "value" => "@example.com"},
      %{"input" => "email", "operator" => "endsWiths", "value" => "@example.com"},
      %{"input" => "email", "operator" => 3, "value" => "@example.com"},
      %{"input" => "email", "operator" => "equals", "valueFrom" => %{"input" => "confirm"}},
      %{"input" => "email", "operator" => "equals", "valueFrom" => %{"input" => "c", "x" => 1}},
      %{"input" => "email", "operator" => "equals", "valueFrom" => "confirm"},
      %{"input" => "email", "operator" => "equals", "value" => 1, "extra" => 1},
      %{"input" => "email", "other" => "x", "operator" => "equals"},
      %{"and" => "x", "operator" => "equals", "value" => 1},
      %{"variable" => "x", "operator" => "equals", "value" => 1, "input" => 1},
      %{"unknown" => "x", "operator" => "equals", "value" => 1},
      %{"and" => [], "or" => []},
      %{"and" => [%{"attribute" => "a", "operator" => "nope", "value" => 1}]},
      %{"or" => ["segment", %{"not" => [%{"input" => "a", "operator" => "exists"}]}]},
      %{"not" => %{"attribute" => "a", "operator" => "nope", "value" => 1}},
      %{},
      # Built in code: atom keys, structs and other terms.
      %{attribute: "country", operator: "equals", value: "nl"},
      %{"attribute" => "country", "operator" => "equals", "value" => {:tuple}},
      %{:input => "email", "operator" => "equals", "value" => 1},
      URI.parse("https://example.com"),
      MapSet.new(["attribute"]),
      {:attribute, "country"},
      "segment",
      "*",
      nil,
      42
    ]

    for leaf <- leaves do
      agree(leaf)
      agree([leaf])
      agree(%{"not" => [leaf]})
      agree(["segment", %{"and" => [%{"or" => [leaf]}]}])
    end
  end

  test "random conditions answer as the full walk does" do
    :rand.seed(:exsss, {12, 8, 2026})

    for _ <- 1..5_000 do
      agree(random_conditions(3))
    end
  end

  @keys ~w(attribute variable feature operator value valueFrom regexFlags path enabled
           variation and or not input other extra) ++ [:attribute, :operator]
  @operators ["equals", "in", "matches", "notIncludes", "equalz", "", 1, nil, :equals]
  @sources [
    %{"attribute" => "b"},
    %{"attribute" => 1},
    %{"variable" => "v"},
    %{"variable" => "v", "path" => "a"},
    %{"feature" => "f", "variable" => "v"},
    %{"feature" => "f", "variable" => "v", "path" => "a"},
    %{"feature" => "f"},
    %{"input" => "b"},
    %{"input" => "b", "path" => "a"},
    %{"other" => "b"},
    %{"unknown" => "b"},
    %{},
    "b",
    nil
  ]

  defp random_conditions(0), do: random_leaf()

  defp random_conditions(depth) do
    case :rand.uniform(6) do
      1 -> Enum.map(1..:rand.uniform(3), fn _ -> random_conditions(depth - 1) end)
      2 -> %{"and" => Enum.map(1..:rand.uniform(3), fn _ -> random_conditions(depth - 1) end)}
      3 -> %{"or" => Enum.map(1..:rand.uniform(3), fn _ -> random_conditions(depth - 1) end)}
      4 -> %{"not" => [random_conditions(depth - 1)]}
      5 -> "segment"
      _ -> random_leaf()
    end
  end

  defp random_leaf do
    kind = Enum.random(["attribute", "variable", "feature", "input", "and", "unknown"])

    base =
      case :rand.uniform(4) do
        1 -> %{kind => "x"}
        2 -> %{kind => "x", "operator" => Enum.random(@operators)}
        _ -> %{kind => "x", "operator" => Enum.random(@operators), "value" => 1}
      end

    base =
      if :rand.uniform(4) == 1,
        do: Map.put(base, "valueFrom", Enum.random(@sources)),
        else: base

    if :rand.uniform(5) == 1, do: Map.put(base, Enum.random(@keys), 1), else: base
  end
end
