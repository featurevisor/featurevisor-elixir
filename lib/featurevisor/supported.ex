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

  # Whether the condition engine compares with an operator, one clause each.
  for operator <- @operators do
    defp operator?(unquote(operator)), do: true
  end

  defp operator?(_operator), do: false

  @doc """
  The first construct in `conditions` this SDK does not know, described for a
  diagnostic, or nil when it knows them all. `readers` are the package reads a
  caller answers, such as `input`, by name.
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

  def find(%{"attribute" => _} = leaf, readers),
    do: leaf_found(leaf, attribute_keys(leaf), &attribute_key?/1, readers)

  def find(%{"variable" => _} = leaf, readers),
    do: leaf_found(leaf, variable_keys(leaf), &variable_key?/1, readers)

  def find(%{"feature" => _} = leaf, _readers) do
    count = 1 + count(leaf, "enabled") + count(leaf, "variation")

    if count == map_size(leaf),
      do: nil,
      else: key_found(leaf, &feature_key?/1)
  end

  def find(record, readers) when is_map(record) and not is_struct(record) do
    case group(record) do
      nil ->
        case reader_key(record, readers) do
          nil ->
            "comparison " <> Enum.map_join(Map.keys(record), ",", &key_text/1)

          own ->
            count = 1 + count(record, "operator") + count(record, "value")
            count = count + count(record, "valueFrom") + count(record, "regexFlags")
            leaf_found(record, count, &(&1 == own or reader_leaf_key?(&1)), readers)
        end

      name when map_size(record) == 1 ->
        find(Map.fetch!(record, name), readers)

      name ->
        key_found(record, &(&1 == name))
    end
  end

  def find(_conditions, _readers), do: nil

  # A leaf of a known kind whose keys are counted: when all it has are counted, it
  # has no other, and only then is a key looked for.
  defp leaf_found(leaf, count, known?, readers) do
    cond do
      count != map_size(leaf) -> key_found(leaf, known?)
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

  defp count(map, key), do: if(Map.has_key?(map, key), do: 1, else: 0)

  defp key_found(record, known?) do
    case Enum.find(Map.keys(record), &(not known?.(&1))) do
      nil -> nil
      key -> "key #{key_text(key)}"
    end
  end

  defp attribute_key?(key),
    do: key in ["attribute", "operator", "value", "valueFrom", "regexFlags"]

  defp variable_key?(key),
    do: key in ["variable", "feature", "path", "operator", "value", "valueFrom", "regexFlags"]

  defp feature_key?(key), do: key in ["feature", "enabled", "variation"]
  defp reader_leaf_key?(key), do: key in ["operator", "value", "valueFrom", "regexFlags"]

  # Only text names an operator. Another value has always compared as nothing.
  defp operator_found(operator) when is_binary(operator),
    do: if(operator?(operator), do: nil, else: "operator " <> operator)

  defp operator_found(_operator), do: nil

  defp group(%{"and" => _}), do: "and"
  defp group(%{"or" => _}), do: "or"
  defp group(%{"not" => _}), do: "not"
  defp group(_record), do: nil

  # The key of a map one of a package's readers answers. A package has few
  # readers, so walking them is cheaper than walking the map, and an iterator
  # walks them without a closure.
  @doc false
  def reader_key(_record, nil), do: nil

  def reader_key(record, readers) when is_map(readers),
    do: reader_key_in(record, :maps.next(:maps.iterator(readers)))

  defp reader_key_in(_record, :none), do: nil

  defp reader_key_in(record, {name, _reader, iterator}) do
    if is_map_key(record, name), do: name, else: reader_key_in(record, :maps.next(iterator))
  end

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

    if fits, do: nil, else: "valueFrom " <> Enum.map_join(Map.keys(read), ",", &key_text/1)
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
