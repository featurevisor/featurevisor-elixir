defmodule FeaturevisorSchemas.Keywords do
  @moduledoc false

  # Limits and choices a schema reads when it validates, rather than holds: a map in place of a
  # bound, a length, a count or an enum, naming an attribute, a variable, a table's entry or
  # a field beside it. A reader answers {:ok, value} or :error for a source outside the schema,
  # as the schema's package evaluation reads valueFrom. A missing value is :undefined.

  alias FeaturevisorSchemas.Values

  @read_keywords ~w(minimum maximum exclusiveMinimum exclusiveMaximum minLength maxLength minItems maxItems enum)
  # Those that hold a number and cannot read one, or text, in this release.
  @fixed_keywords ~w(multipleOf pattern uniqueItems type)
  @source_keys ~w(attribute variable feature path lookup key ifMissing)
  # What a source outside the schema is named by.
  @source_fields ~w(attribute variable feature path)

  def read_keywords_names, do: @read_keywords

  # The keywords of a node that read their value.
  def read_keywords(node), do: Enum.filter(@read_keywords, &is_map(Map.get(node, &1)))

  # Whether an annotation's default is a read: a map that names one, on a field that is no object.
  def default_read?(node) do
    value = Values.child(Map.get(node, "annotations"), "default")

    is_map(value) and Map.get(node, "type") != "object" and
      Enum.all?(Map.keys(value), &(&1 in @source_keys)) and
      Enum.any?(["attribute", "variable", "lookup"], &Map.has_key?(value, &1))
  end

  # What a lookup's table or key holds that this release does not know, or nil: a source, or the
  # one thing only it can be, a table or an input.
  defp unsupported_part(part, own) when is_map(part) do
    case Enum.find(Map.keys(part), &(&1 != own and &1 not in @source_fields)) do
      nil ->
        if Enum.any?(["attribute", "variable", own], &Map.has_key?(part, &1)), do: nil, else: ""

      unknown ->
        "." <> unknown
    end
  end

  defp unsupported_part(_part, _own), do: ""

  # The part of a node's reads this release does not know, as a keyword's path, such as
  # maximum.sum, or nil. A source, or a way to treat a missing one, from a newer release fails
  # closed, as a newer keyword does.
  def unsupported_read(node) do
    Enum.find_value(@fixed_keywords, fn keyword ->
      if is_map(Map.get(node, keyword)), do: keyword
    end) ||
      Enum.find_value(read_keywords(node), fn keyword ->
        unsupported_source(keyword, Map.fetch!(node, keyword))
      end)
  end

  defp unsupported_source(keyword, source) do
    unknown = Enum.find(Map.keys(source), &(&1 not in @source_keys))

    cond do
      unknown != nil ->
        "#{keyword}.#{unknown}"

      Map.has_key?(source, "lookup") ->
        with nil <- prefixed(keyword, ".lookup", unsupported_part(source["lookup"], "table")),
             nil <- prefixed(keyword, ".key", unsupported_part(source["key"], "input")) do
          if_missing(keyword, source)
        end

      not Map.has_key?(source, "attribute") and not Map.has_key?(source, "variable") ->
        keyword

      true ->
        if_missing(keyword, source)
    end
  end

  defp prefixed(_keyword, _name, nil), do: nil
  defp prefixed(keyword, name, rest), do: keyword <> name <> rest

  defp if_missing(keyword, source) do
    case Map.fetch(source, "ifMissing") do
      {:ok, value} when value in ["fail", "skip"] -> nil
      {:ok, %{"value" => _}} -> nil
      {:ok, _} -> keyword <> ".ifMissing"
      :error -> nil
    end
  end

  # The value at a dot path inside a value, through own keys only, for input leaves and reads:
  # the value, or :undefined.
  def read_input(value, path) do
    path
    |> String.split(".")
    |> Enum.reduce_while(value, fn part, current ->
      case own_part(current, part) do
        :undefined -> {:halt, :undefined}
        found -> {:cont, found}
      end
    end)
  end

  defp own_part(current, part) when is_map(current), do: Map.get(current, part, :undefined)

  # A list's own keys are its indexes and its length, as JavaScript reads items.0.name.
  defp own_part(current, "length") when is_list(current), do: length(current)

  defp own_part(current, part) when is_list(current) do
    if FeaturevisorSchemas.Paths.index?(part) and String.to_integer(part) < length(current),
      do: Enum.at(current, String.to_integer(part)),
      else: :undefined
  end

  defp own_part(_current, _part), do: :undefined

  # What a source gives: an input of the object around the field, an entry of a table by a key
  # of any kind, or what the SDK reads. :undefined without a value.
  def read_source(source, read, around) do
    cond do
      is_binary(source["input"]) ->
        read_input(around, source["input"])

      not is_map(source["lookup"]) ->
        sdk_read(read, source)

      true ->
        lookup = source["lookup"]

        key =
          if is_map(source["key"]), do: read_source(source["key"], read, around), else: :undefined

        if is_binary(key) or is_number(key) or is_boolean(key) do
          table = if is_map(lookup["table"]), do: lookup["table"], else: sdk_read(read, lookup)
          if is_map(table), do: Map.get(table, key_text(key), :undefined), else: :undefined
        else
          :undefined
        end
    end
  end

  defp sdk_read(read, source) do
    case read.(source) do
      {:ok, value} -> value
      _ -> :undefined
    end
  end

  defp key_text(key) when is_binary(key), do: key
  defp key_text(key) when is_number(key), do: Values.number_text(key)
  defp key_text(key), do: to_string(key)

  # The fields of the object around a field that a source reads, through a lookup's key.
  def inputs_of_source(source) when is_map(source) do
    own = if is_binary(source["input"]), do: [source["input"]], else: []
    own ++ inputs_of_source(source["key"])
  end

  def inputs_of_source(_source), do: []

  # A source in words, for a diagnostic.
  def describe_source(source) do
    name = &Values.quote_text/1

    cond do
      is_map(source["lookup"]) ->
        table =
          if is_map(source["lookup"]["table"]),
            do: "a table",
            else: describe_source(source["lookup"])

        key = if is_map(source["key"]), do: describe_source(source["key"]), else: "no key"
        "the entry of #{table} for #{key}"

      Map.has_key?(source, "input") ->
        "input " <> name.(source["input"])

      Map.has_key?(source, "attribute") ->
        "attribute " <> name.(source["attribute"])

      Map.has_key?(source, "feature") ->
        "variable #{name.(source["variable"])} of feature #{name.(source["feature"])}"

      true ->
        "variable " <> name.(source["variable"])
    end
  end

  # Whether a value that was read can be a keyword's: a finite bound, a whole length or count, or a list.
  defp fits?("enum", value), do: is_list(value)

  defp fits?(keyword, value) do
    is_number(value) and
      (String.ends_with?(keyword, "imum") or (Values.integer?(value) and value >= 0))
  end

  # A node's keywords with each read answered. It stops at the first read with no value the
  # keyword can use, unless the read says to skip the keyword or what to use instead. null
  # counts as no value, since no keyword takes it. Answers %{rules, problem, skipped}.
  def resolve_keywords(node, names, read, around) do
    initial = %{rules: node, problem: nil, skipped: []}

    Enum.reduce_while(names, initial, fn keyword, resolved ->
      source = Map.fetch!(node, keyword)
      value = read_source(source, read, around)

      cond do
        # A form not filled in yet has no value for a field a lookup is keyed by, which is no
        # fault of the schema's, so the limit waits for it, as an entry waits, and says nothing.
        # A value `ifMissing` gives is what the author said to use without one.
        value in [:undefined, nil] and not is_map(source["ifMissing"]) and
            waits_for_key?(source, around) ->
          {:cont, %{resolved | rules: Map.delete(resolved.rules, keyword)}}

        value in [:undefined, nil] ->
          missing(keyword, source, resolved)

        fits?(keyword, value) ->
          {:cont, %{resolved | rules: Map.put(resolved.rules, keyword, value)}}

        true ->
          {:halt, %{resolved | problem: problem("schema_read_invalid", keyword, source)}}
      end
    end)
  end

  # Whether a source is a lookup keyed by a field of the object around, which has no value yet.
  defp waits_for_key?(source, around) do
    is_map(source["lookup"]) and is_map(source["key"]) and is_binary(source["key"]["input"]) and
      read_input(around, source["key"]["input"]) in [:undefined, nil]
  end

  defp missing(keyword, %{"ifMissing" => "skip"} = source, resolved) do
    skipped = {keyword, describe_source(source)}

    {:cont,
     %{
       resolved
       | rules: Map.delete(resolved.rules, keyword),
         skipped: [skipped | resolved.skipped]
     }}
  end

  defp missing(keyword, %{"ifMissing" => %{"value" => value}} = source, resolved) do
    if fits?(keyword, value),
      do: {:cont, %{resolved | rules: Map.put(resolved.rules, keyword, value)}},
      else: {:halt, %{resolved | problem: problem("schema_read_invalid", keyword, source)}}
  end

  defp missing(keyword, source, resolved),
    do: {:halt, %{resolved | problem: problem("schema_read_missing", keyword, source)}}

  defp problem(code, keyword, source),
    do: %{code: code, keyword: keyword, read: describe_source(source)}

  # A node as a form reads it: each keyword with its value, and without the ones whose value is
  # missing or does not fit, which validating reports. An annotation's default that is read is
  # answered too, or left out.
  def describe_keywords(node, read, around) do
    described =
      Enum.reduce(read_keywords(node), node, fn keyword, described ->
        %{rules: rules, problem: problem} = resolve_keywords(node, [keyword], read, around)

        if problem || not Map.has_key?(rules, keyword),
          do: Map.delete(described, keyword),
          else: Map.put(described, keyword, rules[keyword])
      end)

    if default_read?(node), do: described_default(described, node, read, around), else: described
  end

  defp described_default(described, node, read, around) do
    annotations = node["annotations"]
    source = annotations["default"]
    value = read_source(source, read, around)

    value =
      if value in [:undefined, nil] and is_map(source["ifMissing"]),
        do: Map.get(source["ifMissing"], "value", :undefined),
        else: value

    annotations =
      if value in [:undefined, nil],
        do: Map.delete(annotations, "default"),
        else: Map.put(annotations, "default", value)

    Map.put(described, "annotations", annotations)
  end
end
