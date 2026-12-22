defmodule FeaturevisorSchemas.FormData do
  @moduledoc false

  # Reads the names and texts a browser posts, by a schema's types: names such as address.city
  # or items[0].name nest, a name given several times fills an array field, an empty string is
  # absent, or null for a nullable field, numbers and booleans are read from their text, and
  # names the schema does not describe are left out. So is a name with an index no smaller than
  # the number of entries, and one that would leave the lists more gaps than that number, since
  # no form sends either.
  #
  # While a value is built, an object is a map and a list a {:list, length, map} from index to item, so
  # a list with gaps can be built, and settle closes them.

  alias FeaturevisorSchemas.{Derived, Engine, Paths, Store, Values}

  @number ~r/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/
  @max_safe_integer 9_007_199_254_740_991
  # The most steps a name can have, since a request chooses its names.
  @max_steps 256

  # data is a list of {name, text}, in the order a browser posted them.
  def read(node, data, store) do
    entries = length(data)

    {result, _gaps} =
      Enum.reduce(data, {%{}, entries}, fn {name, raw}, {result, gaps} ->
        steps = Paths.parse(name)

        if steps == [] or length(steps) > @max_steps or
             Enum.any?(steps, &(match?({:index, _}, &1) and elem(&1, 1) >= entries)),
           do: {result, gaps},
           else: entry(node, steps, raw, store, {result, gaps})
      end)

    settle(node, result, store, [], false)
  end

  defp entry(node, steps, raw, store, state) do
    case Store.locate(store, node, steps) do
      nil -> state
      field -> located(node, steps, raw, field, store, state)
    end
  end

  defp located(node, steps, "", field, store, {result, gaps} = state) do
    # Clearing a nullable field is how a form sets it to null.
    if Derived.takes_null?(field.node, store) and field_type(field.node, store) != "array",
      do: set_at(result, steps, nil, gaps, false),
      else: keep_row(node, steps, store, state)
  end

  defp located(node, steps, raw, field, store, {result, gaps}) do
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
      do: set_at(result, steps, read_text(raw, field_type(field.node, store)), gaps, false),
      else: {result, gaps}
  end

  # Keeps the row an empty input sits in, so the rows after it keep their indices.
  defp keep_row(node, steps, store, {result, gaps} = state) do
    steps
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(state, fn
      {{:index, _}, index} ->
        row = Enum.take(steps, index + 1)

        with field when field != nil <- Store.locate(store, node, row),
             true <- Derived.object_node?(Engine.resolve_node(field.node, store)) do
          set_at(result, row, %{}, gaps, true)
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
  defp read_text(raw, type) when type in ["integer", "number"] do
    trimmed = Values.trim(raw)

    with true <- Regex.match?(@number, trimmed),
         {:ok, number} <- number(trimmed),
         true <- held?(type, number) do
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

  # One a number cannot hold stays the text it was, which its rules refuse, rather than another number.
  defp held?(_type, number) when is_integer(number), do: true
  # A whole number beyond what a double counts exactly is not safe, and a fraction is a number.
  defp held?("integer", number), do: not Values.integer?(number)
  defp held?(_type, _number), do: true

  # How many gaps a path leaves in the lists it passes and those it makes, before anything is set.
  defp gaps_of(root, steps) do
    {gaps, _at} =
      Enum.reduce(steps, {0, root}, fn step, {gaps, at} ->
        length = if match?({:list, _, _}, at), do: list_length(at), else: 0

        gaps =
          case step do
            {:index, index} when index > length -> gaps + index - length
            _ -> gaps
          end

        {gaps, own(at, step)}
      end)

    gaps
  end

  defp list_length({:list, length, _items}), do: length

  defp own(_at, :items), do: :undefined
  defp own({:list, _length, items}, {:index, index}), do: Map.get(items, index, :undefined)
  defp own({:list, _length, _items}, _step), do: :undefined
  defp own(at, step) when is_map(at), do: Map.get(at, key_of(step), :undefined)
  defp own(_at, _step), do: :undefined

  defp key_of({:key, key}), do: key
  defp key_of({:index, index}), do: Integer.to_string(index)
  defp key_of(_step), do: "*"

  # Sets a value at a path, making the objects and lists on the way. With keep, an existing
  # value stays. A path that would leave more gaps in the lists on its way than are left sets
  # nothing, so a few names never fill millions of rows.
  defp set_at(root, steps, value, room, keep) do
    gaps = gaps_of(root, steps)

    if gaps > room,
      do: {root, room},
      else: {put_steps(root, steps, value, keep), room - gaps}
  end

  defp make_child([next | _]) when next == :items or (is_tuple(next) and elem(next, 0) == :index),
    do: {:list, 0, %{}}

  defp make_child(_rest), do: %{}

  defp put_steps(container, [step | rest], value, keep) do
    case {container, step} do
      {{:list, length, items}, :items} ->
        item = if rest == [], do: value, else: put_steps(make_child(rest), rest, value, keep)
        {:list, length + 1, Map.put(items, length, item)}

      {{:list, length, items}, {:index, index}} ->
        item = put_child(Map.get(items, index, :undefined), rest, value, keep)
        {:list, max(length, index + 1), Map.put(items, index, item)}

      {{:list, _length, _items}, _step} ->
        container

      {map, :items} when is_map(map) ->
        map

      {map, step} when is_map(map) ->
        key = key_of(step)
        Map.put(map, key, put_child(Map.get(map, key, :undefined), rest, value, keep))
    end
  end

  defp put_child(existing, [], value, keep),
    do: if(keep and existing != :undefined, do: existing, else: value)

  defp put_child(existing, rest, value, keep) do
    child =
      if is_map(existing) or match?({:list, _, _}, existing), do: existing, else: make_child(rest)

    put_steps(child, rest, value, keep)
  end

  # Settles a value read from a form by its schema. A row of objects no input named reads as
  # an empty one, so every row keeps its index, while other lists close their gaps. An
  # unchecked box reads as false, and a required list with nothing chosen as [], since neither
  # sends anything. That holds at every depth, so an object nothing was sent for holds them
  # too, unless it is one of the objects around it, as in a schema that references itself. An
  # optional one is filled only when that is all it requires, so one that needs a text field
  # stays absent. above names those objects: a schema by its hash, which a view's copies keep,
  # and any other object by itself.
  defp settle(node, {:list, length, items} = list, store, above, _absent) do
    resolved = Engine.resolve_node(node, store, list)
    rules = resolved && Derived.non_null_branch(resolved, store)
    list_node = if rules && rules["type"] == "array", do: rules["items"]
    rows = Derived.object_node?(Engine.resolve_node(list_node, store))

    for index <- 0..(length - 1)//1,
        item = Map.get(items, index, :undefined),
        item != :undefined or rows do
      settle(list_node, if(item == :undefined, do: %{}, else: item), store, above, false)
    end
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
