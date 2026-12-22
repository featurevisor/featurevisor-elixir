defmodule Featurevisor.Supported do
  @moduledoc false

  # Conditions this SDK can read. A comparison of a kind, with an operator, or
  # with a key it does not know was written for a newer release. Matching it
  # anyway would answer without that part, and `not` around such an answer would
  # match everyone, so its whole conditions block does not match instead, as
  # conditions that fail to parse do.
  #
  # Only shapes a newer release could write count. Segment keys, "*", nil and
  # other values that are not maps keep the answers they have always had.

  # Every operator the condition engine compares.
  @operators ~w(
    equals notEquals exists notExists isNull notNull empty notEmpty
    greaterThan greaterThanOrEquals lessThan lessThanOrEquals
    contains notContains startsWith endsWith
    semverEquals semverNotEquals semverGreaterThan semverGreaterThanOrEquals
    semverLessThan semverLessThanOrEquals
    before after includes notIncludes includesAny notIncludesAny matches notMatches in notIn
  )

  # Keys a reader's name can never be, since a group or a leaf's own key comes first.
  @not_reader_keys ~w(and or not operator value valueFrom regexFlags)

  # Whether the condition engine compares with an operator, one clause each.
  for operator <- @operators do
    defp operator?(unquote(operator)), do: true
  end

  defp operator?(_operator), do: false

  @doc """
  The first construct in `conditions` this SDK does not know, described for a
  diagnostic, or nil when it knows them all. `readers` are the names of the
  package reads a caller answers, such as `input`, as a list.

  Conditions a package gives as maps are checked on every call, so the common
  shapes are known in a few lookups, and nothing is built unless a construct is
  found.
  """
  def find(conditions, readers \\ nil)

  def find([item | rest], readers) do
    case find(item, readers) do
      nil -> find(rest, readers)
      found -> found
    end
  end

  def find([], _readers), do: nil

  # The most common leaf, an attribute compared with a value, is known in a few
  # lookups when it has only those keys.
  def find(%{"attribute" => _, "operator" => operator, "value" => _} = leaf, _readers)
      when map_size(leaf) == 3,
      do: operator_found(operator)

  # A group with no other key. Its size is tested first, so a leaf of another size
  # passes these without a lookup.
  def find(group, readers) when map_size(group) == 1 and is_map_key(group, "and"),
    do: find(:erlang.map_get("and", group), readers)

  def find(group, readers) when map_size(group) == 1 and is_map_key(group, "or"),
    do: find(:erlang.map_get("or", group), readers)

  def find(group, readers) when map_size(group) == 1 and is_map_key(group, "not"),
    do: find(:erlang.map_get("not", group), readers)

  def find(%{"attribute" => _} = leaf, readers),
    do: leaf_found(leaf, attribute_keys(leaf), :attribute, readers)

  def find(%{"variable" => _} = leaf, readers),
    do: leaf_found(leaf, variable_keys(leaf), :variable, readers)

  def find(%{"feature" => _} = leaf, _readers) do
    count = 1 + count(leaf, "enabled") + count(leaf, "variation")

    if count == map_size(leaf),
      do: nil,
      else: key_found(leaf, :feature)
  end

  # A package's own leaf, its first reader's key compared with a value or with what
  # its valueFrom reads, and no other key.
  def find(%{"operator" => operator} = leaf, [name | _] = readers)
      when map_size(leaf) == 3 and is_map_key(leaf, name) and name not in @not_reader_keys do
    case leaf do
      %{"value" => _} -> operator_found(operator)
      %{"valueFrom" => from} -> operator_found(operator) || source_found(from, readers)
      _ -> record_found(leaf, group(leaf), readers)
    end
  end

  def find(record, readers) when is_map(record) and not is_struct(record),
    do: record_found(record, group(record), readers)

  def find(_conditions, _readers), do: nil

  # A map that names no kind: a group, a reader's leaf or a comparison of a kind
  # this SDK does not know.
  defp record_found(record, nil, readers) do
    case reader_key(record, readers) do
      nil ->
        "comparison " <> (record |> Map.keys() |> Enum.sort() |> Enum.map_join(",", &key_text/1))

      # A reader named as one of a leaf's own keys, such as value, counts once.
      own ->
        count = 1 + other(record, own, "operator") + other(record, own, "value")
        count = count + other(record, own, "valueFrom") + other(record, own, "regexFlags")
        leaf_found(record, count, own, readers)
    end
  end

  defp record_found(record, name, readers) when map_size(record) == 1,
    do: find(Map.fetch!(record, name), readers)

  defp record_found(record, name, _readers), do: key_found(record, {:group, name})

  # A leaf of a known kind whose keys are counted: when all it has are counted, it
  # has no other, and only then is a key looked for. kind is :attribute,
  # :variable or a reader's name.
  defp leaf_found(leaf, count, kind, readers) do
    cond do
      count != map_size(leaf) -> key_found(leaf, kind)
      found = operator_found(Map.get(leaf, "operator")) -> found
      Map.has_key?(leaf, "valueFrom") -> source_found(Map.fetch!(leaf, "valueFrom"), readers)
      true -> nil
    end
  end

  defp attribute_keys(leaf) do
    1 + count(leaf, "operator") + count(leaf, "value") + count(leaf, "valueFrom") +
      count(leaf, "regexFlags")
  end

  defp variable_keys(leaf) do
    1 + count(leaf, "feature") + count(leaf, "path") + count(leaf, "operator") +
      count(leaf, "value") + count(leaf, "valueFrom") + count(leaf, "regexFlags")
  end

  defp count(map, key), do: if(is_map_key(map, key), do: 1, else: 0)
  defp other(map, own, key), do: if(key != own and is_map_key(map, key), do: 1, else: 0)

  defp key_found(record, kind) do
    # In order of code points, which is the order of the bytes of UTF-8 text, so every SDK names the same key.
    case record |> Map.keys() |> Enum.sort() |> Enum.find(&(not known_key?(kind, &1))) do
      nil -> nil
      key -> "key #{key_text(key)}"
    end
  end

  defp known_key?(:attribute, key),
    do: key in ["attribute", "operator", "value", "valueFrom", "regexFlags"]

  defp known_key?(:variable, key),
    do: key in ["variable", "feature", "path", "operator", "value", "valueFrom", "regexFlags"]

  defp known_key?(:feature, key), do: key in ["feature", "enabled", "variation"]
  defp known_key?({:group, name}, key), do: key == name

  defp known_key?(own, key),
    do: key == own or key in ["operator", "value", "valueFrom", "regexFlags"]

  # Only text names an operator. Another value has always compared as nothing.
  defp operator_found(operator) when is_binary(operator),
    do: if(operator?(operator), do: nil, else: "operator " <> operator)

  defp operator_found(_operator), do: nil

  defp group(%{"and" => _}), do: "and"
  defp group(%{"or" => _}), do: "or"
  defp group(%{"not" => _}), do: "not"
  defp group(_record), do: nil

  # The key of a map one of a package's readers answers, given by name. A package
  # has few readers, so walking them is cheaper than walking the map.
  @doc false
  def reader_key(_record, nil), do: nil
  def reader_key(_record, []), do: nil

  def reader_key(record, [name | names]),
    do: if(is_map_key(record, name), do: name, else: reader_key(record, names))

  # Whether a valueFrom names one source the SDK or a reader reads, as text, with
  # only the keys that source takes. { feature, variable } reads a feature's
  # variable, so feature decides first.
  defp source_found(read, readers) when is_map(read) and not is_struct(read) do
    fits =
      case read do
        %{"feature" => feature, "variable" => variable}
        when is_binary(feature) and is_binary(variable) ->
          map_size(read) == 2 + count(read, "path")

        %{"feature" => _} ->
          false

        %{"attribute" => attribute} when is_binary(attribute) ->
          map_size(read) == 1

        %{"attribute" => _} ->
          false

        %{"variable" => variable} when is_binary(variable) ->
          map_size(read) == 1 + count(read, "path")

        %{"variable" => _} ->
          false

        _ ->
          case reader_key(read, readers) do
            nil -> false
            own -> map_size(read) == 1 and is_binary(Map.fetch!(read, own))
          end
      end

    if fits,
      do: nil,
      else: "valueFrom " <> Enum.map_join(Enum.sort(Map.keys(read)), ",", &key_text/1)
  end

  defp source_found(_read, _readers), do: "valueFrom "

  defp key_text(key) when is_binary(key), do: key
  defp key_text(key), do: inspect(key)

  @doc """
  The warning for conditions with a construct this SDK does not know. The
  entity's key is left out when a package gives none, and the release when the
  datafile has none.
  """
  def diagnostic(entity_type, entity_key, construct, featurevisor_version) do
    details =
      %{entityType: entity_type, construct: construct}
      |> put_present(:entityKey, entity_key)
      |> put_present(:featurevisorVersion, featurevisor_version)

    %{
      level: :warn,
      code: "condition_unsupported",
      message: "Conditions with #{construct} are newer than this SDK, so they do not match",
      details: details
    }
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
