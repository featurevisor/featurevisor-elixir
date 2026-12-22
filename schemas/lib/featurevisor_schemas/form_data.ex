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

  alias FeaturevisorSchemas.{Derived, Engine, Keywords, Paths, Store, Values, Variants}

  @integer ~r/\A[+-]?\d+\z/
  @number ~r/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/
  @max_safe_integer 9_007_199_254_740_991
  # The most steps a name can have, since a request chooses its names.
  @max_steps FeaturevisorSchemas.Paths.max_steps()
  # Keys that lead to an object's prototype, which no name a form posts may reach.
  @unsafe_keys ["__proto__", "prototype", "constructor"]

  # data is a list of {name, text}, in the order a browser posted them. Each name is found as
  # validating walks to it, in the reading before: every row and open value under the mutations
  # its own value brings, and a variant's field by the variant the value chooses. A walk is
  # %{value, adjust, rows, read}: the last reading as the rules read it, or :undefined for the
  # first, what adjusts a node by a value, where the last reading's rows sit, and what keywords
  # read. Answers {value, rows}, the rows for reading again.
  def read(node, data, store, walk) do
    last = %{value: walk.value, from: 0, adjust: walk.adjust, indexed: Store.indexed(walk.value)}

    find = fn steps ->
      case Store.locate(
             store,
             node,
             placed_steps(steps, walk.rows),
             %{mpath: [], scopes: []},
             last
           ) do
        nil -> nil
        found -> %{found | node: described(found.node, walk.read, found.around)}
      end
    end

    result =
      Enum.reduce(data, %{}, fn {name, raw}, result ->
        steps = Paths.parse(name)

        if steps == [] or length(steps) > @max_steps or unsafe?(steps),
          do: result,
          else: entry(find, steps, raw, store, result)
      end)

    {settle(node, finish(result), store, walk.adjust, [], false), places_of(result)}
  end

  # A node as a form reads its text: with what its keywords read answered, such as a list of choices.
  defp described(node, read, around) do
    if read != nil and is_map(node) and Keywords.read_keywords(node) != [],
      do: Keywords.describe_keywords(node, read, around),
      else: node
  end

  # Where each row a reading kept sits once its list is numbered from 0, by the index it was
  # posted under, so the next reading finds each row's value.
  defp places_of({:rows, by_index, _added}) do
    order = by_index |> Map.keys() |> Enum.sort()

    at =
      for index <- order, inner = places_of(by_index[index]), inner != nil, into: %{} do
        {index, inner}
      end

    %{rows: %{positions: order |> Enum.with_index() |> Map.new(), at: at}}
  end

  defp places_of(map) when is_map(map) do
    keys =
      for {key, item} <- map, inner = places_of(item), inner != nil, into: %{}, do: {key, inner}

    if keys == %{}, do: nil, else: %{keys: keys}
  end

  defp places_of(_value), do: nil

  # A name's steps with each index as the place its row has in the last reading, whose rows are
  # numbered from 0, so the row's value is found. A row the last reading did not keep has no
  # value, and reads as any row does.
  defp placed_steps(steps, places) do
    {placed, _at} =
      Enum.map_reduce(steps, places, fn
        {:key, key} = step, at ->
          {step, at && at[:keys] && Map.get(at.keys, key)}

        {:index, index}, at ->
          rows = at && at[:rows]
          position = rows && Map.get(rows.positions, index)
          inner = rows && Map.get(rows.at, index)

          step =
            cond do
              position == nil -> :items
              position == index -> {:index, index}
              true -> {:index, position}
            end

          {step, inner}

        step, _at ->
          {step, nil}
      end)

    placed
  end

  defp unsafe?(steps), do: Enum.any?(steps, &match?({:key, key} when key in @unsafe_keys, &1))

  defp entry(find, steps, raw, store, result) do
    case find.(steps) do
      nil -> result
      field -> located(find, steps, raw, field, store, result)
    end
  end

  defp located(find, steps, "", field, store, result) do
    cond do
      # Clearing a nullable field is how a form sets it to null.
      Derived.takes_null?(field.node, store) and field_type(field.node, store) != "array" ->
        set_at(result, steps, nil, false)

      # A list's item is a value, so an empty one keeps its place.
      match?({:index, _}, List.last(steps)) and
          not Derived.object_node?(Engine.resolve_node(field.node, store)) ->
        set_at(result, steps, "", false)

      true ->
        keep_row(find, steps, store, result)
    end
  end

  defp located(find, steps, raw, field, store, result) do
    type = field_type(field.node, store)

    # A name given several times, or written tags[], fills an array field.
    {steps, field, type} =
      if type == "array" and List.last(steps) != :items do
        steps = steps ++ [:items]
        field = find.(steps)
        {steps, field, field && field_type(field.node, store)}
      else
        {steps, field, type}
      end

    if field,
      do: set_at(result, steps, read_text(raw, type), false),
      else: result
  end

  # Keeps the row an empty input sits in, so a row whose inputs were all empty is still posted.
  defp keep_row(find, steps, store, result) do
    steps
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(result, fn
      {{:index, _}, index} ->
        row = Enum.take(steps, index + 1)

        with field when field != nil <- find.(row),
             rules when rules != nil <- Engine.resolve_node(field.node, store),
             # A row that can be null is the object of its other branch.
             true <- Derived.object_node?(Derived.non_null_branch(rules, store)) do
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

  # The kind several branches' texts are read as: the one kind they all have, or nil where they differ.
  defp agreed_kind([first | _] = kinds) do
    cond do
      Enum.all?(kinds, &(&1 == first)) -> if first in ["object", "array"], do: nil, else: first
      Enum.all?(kinds, &(&1 in ["integer", "number"])) -> "number"
      true -> nil
    end
  end

  # The kind of value a field's text fills. A nullable field's is its other branch's, and that of a
  # oneOf of several, such as choices written as constants, is the kind they all have. Values have
  # no identity here, so `seen` holds the schemas on the way, and one that comes back to itself stops.
  defp field_type(node, store, seen \\ []) do
    key = is_map(node) && Values.string(node, "schema")

    if key && key in seen do
      nil
    else
      field_type_of(
        Engine.resolve_node(node, store),
        store,
        if(key, do: [key | seen], else: seen)
      )
    end
  end

  defp field_type_of(nil, _store, _seen), do: nil
  defp field_type_of(%{"type" => type}, _store, _seen) when is_binary(type), do: type

  defp field_type_of(%{"enum" => values}, _store, _seen) when is_list(values),
    do: listed_type(values)

  defp field_type_of(%{"const" => const}, _store, _seen), do: listed_type([const])

  defp field_type_of(%{"oneOf" => branches}, store, seen) when is_list(branches) do
    kinds =
      branches
      |> Enum.filter(fn branch ->
        case Engine.resolve_node(branch, store) do
          nil -> false
          each -> Map.get(each, "const", :none) != nil
        end
      end)
      |> Enum.map(&field_type(&1, store, seen))

    case kinds do
      [] -> nil
      [kind] -> kind
      _ -> agreed_kind(kinds)
    end
  end

  defp field_type_of(_resolved, _store, _seen), do: nil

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

  # The rules a node has for a value: with the mutations that match it applied, through
  # references, the variant the value chooses and a nullable one's other branch, as validating
  # walks them.
  defp rules_for(node, value, store, adjust, depth \\ 0)

  defp rules_for(node, value, store, adjust, depth) do
    current = adjust.(node, value)

    if is_map(current) and depth <= Values.max_reference_depth() do
      next =
        if is_binary(current["schema"]),
          do: Engine.reference_of(current, store),
          else:
            Variants.variant_for(current, value, store) ||
              Derived.nullable_of(current, store, value)

      if next == nil, do: current, else: rules_for(next, value, store, adjust, depth + 1)
    end
  end

  # Settles a value read from a form by its schema. An unchecked box reads as false, and a
  # required list with nothing chosen as [], since neither sends anything. That holds at every
  # depth, so a required object nothing was sent for holds them too, unless it is one of the
  # objects around it, as in a schema that references itself. An optional object nothing was
  # sent for stays absent, whatever it requires, as a form that never touched it leaves it.
  # above names those objects: a schema by its hash, which a view's copies keep, and any other
  # object by itself.
  defp settle(node, list, store, adjust, above, _absent) when is_list(list) do
    rules = rules_for(node, list, store, adjust)
    items = if rules && rules["type"] == "array", do: rules["items"]
    Enum.map(list, &settle(items, &1, store, adjust, above, false))
  end

  defp settle(node, value, store, adjust, above, absent) when is_map(value) do
    rules = rules_for(node, value, store, adjust)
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

          {key, settle(child, item, store, adjust, inside, false)}
        end)

      Enum.reduce(Map.keys(properties), value, fn key, value ->
        if Map.has_key?(value, key),
          do: value,
          else: fill(properties[key], key, value, required, store, adjust, inside)
      end)
    end
  end

  defp settle(_node, value, _store, _adjust, _above, _absent), do: value

  defp fill(property, key, value, required, store, adjust, inside) do
    type = field_type(property, store)

    cond do
      # Only a box reads unticked as false. A yes or no question nobody answered is missing.
      Derived.render_as(property, store) == "boolean" ->
        Map.put(value, key, false)

      type == "array" and key in required ->
        Map.put(value, key, [])

      type == "object" and key in required ->
        filled = settle(property, %{}, store, adjust, inside, true)
        if map_size(filled) > 0, do: Map.put(value, key, filled), else: value

      true ->
        value
    end
  end
end
