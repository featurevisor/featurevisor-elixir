defmodule FeaturevisorSchemas.Views do
  @moduledoc false

  # What a handle's members describe with an input: rules with every matching mutation applied, at every depth.

  alias FeaturevisorSchemas.{Engine, Store, Values}

  # Applies a node's mutations whose conditions match the value at it, in the schema's package
  # evaluation. A node whose mutations cannot be applied stays as it is, since a view
  # describes a form and validating reports the failure. While validating, fail_closed, a
  # condition that fails is raised on instead, so the walk stops there: the value fails
  # closed, and nothing words issues the caller never gets.
  def adjuster(match, fail_closed \\ false) do
    fn node, value ->
      if Engine.mutations?(node), do: adjust(node, value, match, fail_closed), else: node
    end
  end

  defp adjust(node, value, match, fail_closed) do
    matched =
      try do
        {:ok, Engine.matching_mutations(node, value, match)}
      rescue
        error -> if fail_closed, do: reraise(error, __STACKTRACE__), else: :failed
      end

    case matched do
      {:ok, matched} -> mutated_or_kept(node, matched)
      :failed -> node
    end
  end

  defp mutated_or_kept(node, matched) do
    Engine.mutated_rules(node, matched)
  rescue
    _ -> node
  end

  defp map_children(node, map) do
    node
    |> then(fn node ->
      case Values.map(node, "properties") do
        nil ->
          node

        properties ->
          Map.put(
            node,
            "properties",
            Map.new(properties, fn {key, child} -> {key, map.(child, key, false)} end)
          )
      end
    end)
    |> then(fn node ->
      if is_map(Values.map(node, "items")),
        do: Map.put(node, "items", map.(node["items"], nil, true)),
        else: node
    end)
    |> then(fn node ->
      if is_map(Values.map(node, "additionalProperties")),
        do: Map.put(node, "additionalProperties", map.(node["additionalProperties"], nil, true)),
        else: node
    end)
    |> then(fn node ->
      case Values.list(node, "oneOf") do
        nil -> node
        branches -> Map.put(node, "oneOf", Enum.map(branches, &map.(&1, nil, false)))
      end
    end)
  end

  # A node's subtree for a value, with the matching mutations applied at every
  # node for the value there. References are inlined, so each use of a schema
  # resolves for its own value. Items and an open object's values resolve for
  # no value, since each is its own.
  def resolve_tree(node, value, adjust, store, seen \\ []) do
    current = adjust.(node, value)
    key = Values.string(current, "schema")

    cond do
      not is_map(current) ->
        current

      is_nil(key) ->
        map_children(current, fn child, name, many ->
          child_value =
            cond do
              many -> nil
              name -> Values.child(value, name)
              true -> value
            end

          resolve_tree(child, child_value, adjust, store, seen)
        end)

      key in seen ->
        current

      true ->
        inline(current, key, value, adjust, store, seen)
    end
  end

  defp inline(current, key, value, adjust, store, seen) do
    case Store.entry(store, key) do
      nil ->
        current

      target ->
        inner = resolve_tree(target, value, adjust, store, [key | seen])

        # The reference's own annotations win over the referenced schema's, as they do outside a view.
        annotations =
          Map.merge(
            Values.map(inner, "annotations") || %{},
            Values.map(current, "annotations") || %{}
          )

        Map.put(inner, "annotations", annotations)
    end
  end

  # A copy of values with a value at a path, so the fields around it read as they will.
  def place(_values, [], value), do: value

  def place(values, [{:key, key} | rest], value) do
    copy = if is_map(values), do: values, else: %{}
    Map.put(copy, key, place(copy[key], rest, value))
  end

  def place(values, [{:index, index} | rest], value) do
    list = if is_list(values), do: values, else: []

    list =
      if length(list) <= index,
        do: list ++ List.duplicate(nil, index + 1 - length(list)),
        else: list

    List.replace_at(list, index, place(Enum.at(list, index), rest, value))
  end

  def place(values, _steps, _value), do: values

  # The input paths conditions read, in input and valueFrom, through every group.
  def inputs_of(conditions), do: conditions |> inputs() |> Enum.filter(&is_binary/1)

  defp inputs(conditions) when is_binary(conditions) do
    text = String.trim(conditions)

    with true <- String.starts_with?(text, ["{", "[", "\""]),
         {:ok, parsed} <- Jason.decode(text) do
      inputs(parsed)
    else
      _ -> []
    end
  end

  defp inputs(conditions) when is_list(conditions), do: Enum.flat_map(conditions, &inputs/1)

  defp inputs(conditions) when is_map(conditions) do
    own = [conditions["input"], Values.child(conditions["valueFrom"], "input")]
    own ++ Enum.flat_map(["and", "or", "not"], &inputs(conditions[&1]))
  end

  defp inputs(_conditions), do: []

  defp join("", path), do: path
  defp join(at, path), do: at <> "." <> path

  # The fields, relative to a node, that the conditions of its mutations and
  # issues read, at any depth and through references, as field takes paths.
  def reads_of(node, store), do: node |> visit("", [], store, []) |> Enum.reverse()

  defp visit(current, at, seen, store, reads) when is_map(current) do
    reads =
      for list <- ["mutations", "issues"],
          entry <- Values.list(current, list) || [],
          path <- inputs_of(Values.child(entry, "conditions")),
          reduce: reads do
        reads -> if join(at, path) in reads, do: reads, else: [join(at, path) | reads]
      end

    reads =
      case current["schema"] do
        key when is_binary(key) ->
          if key in seen,
            do: reads,
            else: visit(Store.entry(store, key), at, [key | seen], store, reads)

        _ ->
          reads
      end

    reads =
      Enum.reduce(Values.map(current, "properties") || %{}, reads, fn {name, child}, reads ->
        visit(child, join(at, name), seen, store, reads)
      end)

    reads =
      if Map.has_key?(current, "items"),
        do: visit(current["items"], at <> "[]", seen, store, reads),
        else: reads

    reads =
      if Map.has_key?(current, "additionalProperties"),
        do: visit(current["additionalProperties"], join(at, "*"), seen, store, reads),
        else: reads

    Enum.reduce(Values.list(current, "oneOf") || [], reads, &visit(&1, at, seen, store, &2))
  end

  defp visit(_current, _at, _seen, _store, reads), do: reads
end
