defmodule Featurevisor.PackageConditions do
  @moduledoc false

  # A package's conditions, such as a schema mutation's, as Core writes them.
  # Groups, JSON text and leaves only the package knows, such as input, are
  # answered here, and every other leaf by the instance's engine.

  alias Featurevisor.Conditions

  @own_leaves ~w(attribute variable feature)

  def match("*", _dependencies, _readers), do: true

  def match(conditions, dependencies, readers) when is_binary(conditions) do
    text = String.trim_leading(conditions)

    # Conditions written as JSON text, as Core writes them by default, decoded once
    # per datafile. A bare segment key stays a key.
    if String.starts_with?(text, ["{", "[", "\""]) do
      case Conditions.decode_cached(text, Map.get(dependencies, :regex_cache)) do
        {:ok, parsed} ->
          match(parsed, dependencies, readers)

        {:error, error} ->
          # Reported on every call, as JavaScript does, and never kept.
          if report = Map.get(dependencies, :report) do
            report.(%{
              level: :error,
              code: "conditions_parse_error",
              message: "Error parsing conditions",
              originalError: error,
              details: %{conditions: conditions}
            })
          end

          false
      end
    else
      Conditions.matches?(conditions, dependencies)
    end
  end

  def match([], _dependencies, _readers), do: false

  def match(conditions, dependencies, readers) when is_list(conditions),
    do: Enum.all?(conditions, &match(&1, dependencies, readers))

  def match(leaf, dependencies, readers) when is_map(leaf) do
    cond do
      Enum.any?(@own_leaves, &Map.has_key?(leaf, &1)) ->
        Conditions.matches?(leaf, dependencies)

      # A leaf only a package knows, such as input, is read through the package's reader.
      kind = Enum.find(Map.keys(leaf), &Map.has_key?(readers, &1)) ->
        reader_leaf(leaf, kind, dependencies, readers)

      true ->
        group(leaf, dependencies, readers)
    end
  end

  def match(_conditions, _dependencies, _readers), do: false

  defp group(leaf, dependencies, readers) do
    case Enum.find(["and", "or", "not"], &Map.has_key?(leaf, &1)) do
      nil ->
        false

      name ->
        case leaf[name] do
          [_ | _] = children when name == "or" ->
            Enum.any?(children, &match(&1, dependencies, readers))

          [_ | _] = children when name == "not" ->
            not Enum.all?(children, &match(&1, dependencies, readers))

          [_ | _] = children ->
            Enum.all?(children, &match(&1, dependencies, readers))

          _ ->
            false
        end
    end
  end

  defp reader_leaf(%{"operator" => operator} = leaf, kind, dependencies, readers)
       when is_binary(operator) do
    read = read(readers, kind, leaf[kind])

    # value is always a value. valueFrom reads the other side, such as another input.
    compared =
      case leaf do
        %{"valueFrom" => source} -> value_from(source, operator, readers)
        %{"value" => value} -> {:ok, value}
        _ -> :error
      end

    case compared do
      :never ->
        false

      # Without a value to compare, JavaScript compares with undefined, which only an absent read equals.
      :error when operator == "equals" ->
        read == :error

      :error when operator == "notEquals" ->
        read != :error

      _ ->
        condition =
          leaf
          |> Map.take(["regexFlags"])
          |> Map.put("operator", operator)
          |> then(fn condition ->
            case compared do
              {:ok, value} -> Map.put(condition, "value", value)
              :error -> condition
            end
          end)

        case read do
          {:ok, value} ->
            Conditions.value_matches?(value, condition, dependencies.regex_cache, true)

          :error ->
            Conditions.value_matches?(nil, condition, dependencies.regex_cache, false)
        end
    end
  end

  defp reader_leaf(_leaf, _kind, _dependencies, _readers), do: false

  # A source no reader answers matches nothing, and a pattern read from a value
  # is one nobody reviewed, so it never runs.
  defp value_from(source, operator, readers) when is_map(source) do
    case Enum.find(Map.keys(source), &Map.has_key?(readers, &1)) do
      nil ->
        :never

      other ->
        if String.ends_with?(operator, "atches"),
          do: :never,
          else: read(readers, other, source[other])
    end
  end

  defp value_from(_source, _operator, _readers), do: :never

  defp read(readers, kind, path) do
    case readers[kind].(path_of(path)) do
      {:ok, value} -> {:ok, value}
      _ -> :error
    end
  end

  defp path_of(path) when is_binary(path), do: path
  defp path_of(path) when is_number(path) or is_boolean(path), do: to_string(path)
  defp path_of(_path), do: ""
end
