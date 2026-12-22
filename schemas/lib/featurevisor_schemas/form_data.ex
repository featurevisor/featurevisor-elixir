defmodule FeaturevisorSchemas.FormData do
  @moduledoc false

  # Reads the names and texts a browser posts, by a schema's types: names such as address.city
  # or items[0].name nest, a name given several times fills an array field, an empty string is
  # absent, or null for a nullable field, numbers and booleans are read from their text, and
  # names the schema does not describe are left out, as is any that would reach an object's
  # prototype. A list's rows come in index order, numbered from 0, so a form that removed a row
  # reads the rest in order, and every row posted stays: a row whose inputs were all empty is an
  # empty object, and an empty text named by its index in a list of values is an empty string.
  #
  # While a value is built, an object is a map and a list a {:rows, by_index, added}, with the
  # rows `[]` or a repeated name add, newest first, and `finish` numbers them.

  alias FeaturevisorSchemas.{Derived, Engine, Paths, Store, Values}

  @integer ~r/\A[+-]?\d+\z/
  @number ~r/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/
  @max_safe_integer 9_007_199_254_740_991
  # The most steps a name can have, since a request chooses its names.
  @max_steps 256
  # Keys that lead to an object's prototype, which no name a form posts may reach.
  @unsafe_keys ["__proto__", "prototype", "constructor"]

  # data is a list of {name, text}, in the order a browser posted them.
  def read(node, data, store) do
    result =
      Enum.reduce(data, %{}, fn {name, raw}, result ->
        steps = Paths.parse(name)

        if steps == [] or length(steps) > @max_steps or unsafe?(steps),
          do: result,
          else: entry(node, steps, raw, store, result)
      end)

    settle(node, finish(result), store, [], false)
  end

  defp unsafe?(steps), do: Enum.any?(steps, &match?({:key, key} when key in @unsafe_keys, &1))

  defp entry(node, steps, raw, store, result) do
    case Store.locate(store, node, steps) do
      nil -> result
      field -> located(node, steps, raw, field, store, result)
    end
  end

  defp located(node, steps, "", field, store, result) do
    cond do
      # Clearing a nullable field is how a form sets it to null.
      Derived.takes_null?(field.node, store) and field_type(field.node, store) != "array" ->
        set_at(result, steps, nil, false)

      # A list's item is a value, so an empty one keeps its place.
      match?({:index, _}, List.last(steps)) and
          not Derived.object_node?(Engine.resolve_node(field.node, store)) ->
        set_at(result, steps, "", false)

      true ->
        keep_row(node, steps, store, result)
    end
  end

  defp located(node, steps, raw, field, store, result) do
    resolved = Engine.resolve_node(field.node, store)

    # A name given several times, or written tags[], fills an array field.
    {steps, field} =
      if (resolved && resolved["type"] == "array") and List.last(steps) != :items do
        steps = steps ++ [:items]
        {steps, Store.locate(store, node, steps)}
      else
        {steps, field}
      end

    if field,
      do: set_at(result, steps, read_text(raw, field_type(field.node, store)), false),
      else: result
  end

  # Keeps the row an empty input sits in, so a row whose inputs were all empty is still posted.
  defp keep_row(node, steps, store, result) do
    steps
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(result, fn
      {{:index, _}, index} ->
        row = Enum.take(steps, index + 1)

        with field when field != nil <- Store.locate(store, node, row),
             true <- Derived.object_node?(Engine.resolve_node(field.node, store)) do
          set_at(result, row, %{}, true)
        else
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  # The one kind every listed value has, so enum: [1, 2] reads as a number, or nil.
  defp listed_type(values) do
    kinds = values |> Enum.reject(&is_nil/1) |> Enum.map(&js_type/1)

    case Enum.uniq(kinds) do
      [kind] when kind in ["number", "boolean"] -> kind
      _ -> nil
    end
  end

  defp js_type(value) when is_number(value), do: "number"
  defp js_type(value) when is_boolean(value), do: "boolean"
  defp js_type(value) when is_binary(value), do: "string"
  defp js_type(_value), do: "object"

  # The rules a field's text is read by: a nullable field's are its other branch's.
  defp field_type(node, store) do
    case Engine.resolve_node(node, store) do
      nil ->
        nil

      %{"type" => type} when is_binary(type) ->
        type

      %{"enum" => values} when is_list(values) ->
        listed_type(values)

      %{"const" => const} ->
        listed_type([const])

      %{"oneOf" => branches} = resolved when is_list(branches) ->
        case Derived.non_null_branch(resolved, store) do
          %{"type" => type} when is_binary(type) -> type
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Text from a form, read by the type it fills.
  defp read_text(raw, "integer") do
    trimmed = Values.trim(raw)

    with true <- Regex.match?(@integer, trimmed),
         {number, ""} <- Integer.parse(trimmed),
         true <- abs(number) <= @max_safe_integer do
      number
    else
      _ -> raw
    end
  end

  defp read_text(raw, "number") do
    trimmed = Values.trim(raw)

    with true <- Regex.match?(@number, trimmed),
         {:ok, number} <- number(trimmed) do
      number
    else
      _ -> raw
    end
  end

  defp read_text(raw, "boolean") when raw in ["on", "true"], do: true
  defp read_text(raw, "boolean") when raw == "false", do: false
  defp read_text(raw, _type), do: raw

  # The number JavaScript's Number reads from text written as one, as an integer where it is whole.
  defp number(text) do
    [sign, whole, fraction, exponent] =
      case Regex.run(~r/\A([+-]?)(\d*)\.?(\d*)(?:[eE]([+-]?\d+))?\z/, text) do
        [_, sign, whole, fraction] -> [sign, whole, fraction, ""]
        [_, sign, whole, fraction, exponent] -> [sign, whole, fraction, exponent]
      end

    digits =
      "#{if whole == "", do: "0", else: whole}.#{if fraction == "", do: "0", else: fraction}"

    digits = if exponent == "", do: digits, else: digits <> "e" <> exponent

    case Float.parse(sign <> digits) do
      {float, ""} -> {:ok, whole_number(float)}
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp whole_number(float) do
    if float == Float.round(float) and abs(float) <= @max_safe_integer,
      do: trunc(float),
      else: float
  end

  defp holder?(value), do: is_map(value) or match?({:rows, _, _}, value)

  defp make_child([next | _]) when next == :items or (is_tuple(next) and elem(next, 0) == :index),
    do: {:rows, %{}, []}

  defp make_child(_rest), do: %{}

  # Sets a value at a path, making the objects and lists on the way. With keep, an existing
  # value stays. A path whose steps do not fit what is there, such as an index into an object,
  # sets nothing.
  defp set_at(container, steps, value, keep) do
    put_steps(container, steps, value, keep)
  end

  defp put_steps({:rows, by_index, added}, [:items | rest], value, keep) do
    item = if rest == [], do: value, else: put_steps(make_child(rest), rest, value, keep)
    {:rows, by_index, [item | added]}
  end

  defp put_steps({:rows, by_index, added}, [{:index, index} | rest], value, keep) do
    existing = Map.get(by_index, index, :undefined)

    item =
      if rest == [],
        do: if(keep and existing != :undefined, do: existing, else: value),
        else: put_steps(child_of(existing, rest), rest, value, keep)

    {:rows, Map.put(by_index, index, item), added}
  end

  defp put_steps({:rows, _, _} = rows, _steps, _value, _keep), do: rows

  defp put_steps(map, [{:key, key} | rest], value, keep) when is_map(map) do
    existing = Map.get(map, key, :undefined)

    item =
      if rest == [],
        do: if(keep and existing != :undefined, do: existing, else: value),
        else: put_steps(child_of(existing, rest), rest, value, keep)

    Map.put(map, key, item)
  end

  defp put_steps(map, _steps, _value, _keep), do: map

  defp child_of(existing, rest),
    do: if(holder?(existing), do: existing, else: make_child(rest))

  # A value as it was read, with each list's rows numbered from 0 in index order, then those added.
  defp finish({:rows, by_index, added}) do
    indexed = by_index |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&finish(elem(&1, 1)))
    indexed ++ (added |> Enum.reverse() |> Enum.map(&finish/1))
  end

  defp finish(map) when is_map(map), do: Map.new(map, fn {key, item} -> {key, finish(item)} end)
  defp finish(value), do: value

  # Settles a value read from a form by its schema. An
  # unchecked box reads as false, and a required list with nothing chosen as [], since neither
  # sends anything. That holds at every depth, so an object nothing was sent for holds them
  # too, unless it is one of the objects around it, as in a schema that references itself. An
  # optional one is filled only when that is all it requires, so one that needs a text field
  # stays absent. above names those objects: a schema by its hash, which a view's copies keep,
  # and any other object by itself.
  defp settle(node, list, store, above, _absent) when is_list(list) do
    resolved = Engine.resolve_node(node, store, list)
    rules = resolved && Derived.non_null_branch(resolved, store)
    list_node = if rules && rules["type"] == "array", do: rules["items"]

    Enum.map(list, &settle(list_node, &1, store, above, false))
  end

  defp settle(node, value, store, above, absent) when is_map(value) do
    resolved = Engine.resolve_node(node, store, value)
    rules = resolved && Derived.non_null_branch(resolved, store, value)
    self = rules && (rules["hash"] || rules)

    if not is_map(rules) or (absent and self in above) do
      value
    else
      inside = above ++ [self]
      properties = Values.map(rules, "properties") || %{}
      required = Values.list(rules, "required") || []

      value =
        Map.new(value, fn {key, item} ->
          child =
            if Map.has_key?(properties, key),
              do: properties[key],
              else: rules["additionalProperties"]

          {key, settle(child, item, store, inside, false)}
        end)

      Enum.reduce(Map.keys(properties), value, fn key, value ->
        if Map.has_key?(value, key),
          do: value,
          else: fill(properties[key], key, value, required, store, inside)
      end)
    end
  end

  defp settle(node, value, store, above, _absent) do
    _ = {node, store, above}
    value
  end

  defp fill(property, key, value, required, store, inside) do
    case field_type(property, store) do
      "boolean" ->
        Map.put(value, key, false)

      "array" ->
        if key in required, do: Map.put(value, key, []), else: value

      "object" ->
        filled = settle(property, %{}, store, inside, true)
        # An optional object is filled only when what it fills in is all it needs, so one with a
        # required text field nobody sent stays absent rather than failing.
        node = Engine.resolve_node(property, store)
        needs = node && Values.child(Derived.non_null_branch(node, store), "required")

        if map_size(filled) > 0 and
             (key in required or not is_list(needs) or
                Enum.all?(needs, &Map.has_key?(filled, to_string(&1)))),
           do: Map.put(value, key, filled),
           else: value

      _ ->
        value
    end
  end
end
