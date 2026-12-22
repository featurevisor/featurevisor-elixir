defmodule FeaturevisorSchemas.Reading do
  @moduledoc false

  # Reads a value as a schema's rules see it, which is also what a form sends:
  #
  #   * a field that is `excluded` is not there,
  #   * a field whose node says `blank: absent` is not there when it holds null or text that is
  #     empty or all white space,
  #   * text whose node says `trim: true` has no white space around it,
  #   * a field of a variant that the value does not say it is is not there.
  #
  # Only a field can be absent, so the value itself and a list's items never are. What nothing
  # changes is shared with the value given, which is never changed. Under a oneOf, a value is
  # read as the one branch that takes its kind says, and is left as given where several take it,
  # until judging it says which one did, for settled.
  #
  # A node's mutations match the value as it is read, and can change how it is read, so the two
  # are settled together: each round reads the value given under the mutations that matched the
  # round before, until the same ones match.
  #
  # A reading is a value threaded through its calls: what it read of each value under each
  # reference, and the branch that took a value under a oneOf.

  alias FeaturevisorSchemas.{Derived, Engine, Values, Variants, Views}

  @max_reference_depth Values.max_reference_depth()

  # With keep_excluded, an excluded field's value is read as any other, for judging whether a
  # value holds anything before what does not apply is left out.
  def new(adjust, store, keep_excluded \\ false),
    do: %{
      adjust: adjust,
      store: store,
      known: %{},
      taken: %{},
      differs: false,
      settling: false,
      keep_excluded: keep_excluded
    }

  # The value as a node's rules see it, sharing what it leaves unchanged, with the reading.
  def read(reading, node, value), do: read_at(reading, node, value, 0)

  # Notes the branch that took a value under a oneOf its kind could not choose from, and the
  # value as that branch read it.
  def took(reading, node, value, branch, read) do
    %{
      reading
      | taken: Map.put(reading.taken, {node, value}, %{branch: branch, read: read}),
        differs: reading.differs or read != value
    }
  end

  # What validating answers with: a value already read and judged, with each branch noted
  # reading its part, and the reading.
  def settled(%{differs: false} = reading, _node, value), do: {value, reading}

  def settled(reading, node, value) do
    {found, reading} = read_at(%{reading | known: %{}, settling: true}, node, value, 0)
    {found, %{reading | settling: false, known: %{}}}
  end

  # Whether the field at a path from a node, or one it sits in, is excluded, for a value
  # already read.
  def excludes?(reading, node, path, value) do
    %{adjust: adjust, store: store} = reading

    path
    |> Enum.reduce_while({node, value}, fn part, {current, at} ->
      rules = current |> adjust.(at) |> follow_references(reading, at, 0)
      properties = Values.child(Engine.resolve_node(rules, store, at), "properties")
      field = Values.child(properties, part)

      cond do
        # Neither an excluded field applies, nor one of a variant the value does not say it is.
        excluded?(field) ->
          {:halt, true}

        field == nil and is_map(rules) and Variants.of_variant?(rules, part, store) ->
          {:halt, true}

        true ->
          {:cont, {field, Values.own(at, part)}}
      end
    end)
    |> case do
      true -> true
      _ -> false
    end
  end

  defp follow_references(rules, reading, at, depth)
       when is_map(rules) and depth < @max_reference_depth do
    if is_binary(rules["schema"]),
      do:
        follow_references(
          reading.adjust.(Engine.reference_of(rules, reading.store), at),
          reading,
          at,
          depth + 1
        ),
      else: rules
  end

  defp follow_references(rules, _reading, _at, _depth), do: rules

  # Whether a value says nothing was entered: null, or text that is empty or all white space.
  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: Values.blank?(value)
  defp blank?(_value), do: false

  # Whether a node is left out of its object, whatever its value is.
  defp excluded?(node), do: is_map(node) and node["excluded"] == true

  defp read_at(reading, _node, value, _depth) when value in [:undefined, nil],
    do: {value, reading}

  # Text, a number or a boolean under a node with no reference, no oneOf and no mutations is read
  # as given, or trimmed where the node says so, with nothing more to walk.
  defp read_at(reading, node, value, _depth)
       when is_map(node) and (is_binary(value) or is_number(value) or is_boolean(value)) and
              not is_map_key(node, "schema") and not is_map_key(node, "oneOf") and
              not is_map_key(node, "mutations") do
    if is_binary(value) and :maps.get("trim", node, nil) == true,
      do: {Values.trim(value), reading},
      else: {value, reading}
  end

  # It was read before it was judged, so the mutations that match it now are those that did.
  defp read_at(%{settling: true} = reading, node, value, depth),
    do: under(reading, reading.adjust.(node, value), value, depth)

  defp read_at(reading, node, value, depth) do
    rounds =
      if is_map(node) and is_list(node["mutations"]), do: length(node["mutations"]), else: 0

    rules = reading.adjust.(node, value)
    rounds(reading, node, value, depth, rules, rounds)
  end

  defp rounds(reading, _node, value, depth, rules, 0), do: under(reading, rules, value, depth)

  defp rounds(reading, node, value, depth, rules, left) do
    {found, reading} = under(reading, rules, value, depth)

    if found == value do
      {found, reading}
    else
      next = reading.adjust.(node, found)

      if next == rules,
        do: {found, reading},
        else: rounds(reading, node, value, depth, next, left - 1)
    end
  end

  defp under(reading, node, value, _depth) when not is_map(node), do: {value, reading}

  defp under(reading, node, value, depth) do
    store = reading.store

    cond do
      is_binary(node["schema"]) ->
        follow(reading, node, value, depth)

      variant = Variants.variant_for(node, value, store) ->
        # Fields of a variant the value is not are left over from another choice, as an excluded one is.
        stray = Variants.stray_fields(node, value, store)
        own = if stray == [], do: value, else: Map.drop(value, stray)
        read_at(reading, variant, own, depth)

      is_list(node["oneOf"]) ->
        one_of(reading, node, value, depth)

      is_binary(value) ->
        {if(node["trim"] == true, do: Values.trim(value), else: value), reading}

      is_list(value) ->
        items(reading, node, value, depth)

      is_map(value) ->
        fields(reading, node, value, depth)

      true ->
        {value, reading}
    end
  end

  defp one_of(reading, node, value, depth) do
    case Engine.sole_branch(node, value, reading.store) do
      :undefined ->
        case reading.settling && Map.get(reading.taken, {node, value}) do
          %{branch: branch, read: read} -> read_at(reading, branch, read, depth)
          _ -> {value, reading}
        end

      branch ->
        read_at(reading, branch, value, depth)
    end
  end

  # A value that nests through references is read once for each schema it meets, however many
  # rounds the nodes around it take.
  defp follow(reading, reference, value, depth) do
    target = Engine.reference_of(reference, reading.store)

    cond do
      # Validating fails closed at the same depth, so nothing past it needs reading.
      target == nil or depth >= @max_reference_depth ->
        {value, reading}

      not (is_map(value) or is_list(value)) ->
        read_at(reading, target, value, depth + 1)

      true ->
        key = {reference, value}

        case reading.known do
          %{^key => found} ->
            {found, reading}

          _ ->
            {found, reading} = read_at(reading, target, value, depth + 1)
            {found, %{reading | known: Map.put(reading.known, key, found)}}
        end
    end
  end

  defp items(reading, node, value, depth) do
    if is_map(node["items"]) do
      {read, reading} =
        Enum.map_reduce(value, reading, fn item, reading ->
          read_at(reading, node["items"], item, depth)
        end)

      {if(read == value, do: value, else: read), reading}
    else
      {value, reading}
    end
  end

  defp fields(reading, node, value, depth) do
    properties = Values.map(node, "properties")

    {read, reading} =
      :maps.fold(
        fn key, given, {copy, reading} ->
          field = field_of(properties, node, key)

          if is_map(field),
            do: field(reading, field, key, given, copy, depth),
            else: {copy, reading}
        end,
        {value, reading},
        value
      )

    # An optional object left with no values, as a form's untouched group is, is not there.
    empty =
      for {key, each} <- read,
          each == %{},
          properties != nil and holds_object?(properties[key], reading.store),
          do: key

    if empty == [],
      do: {read, reading},
      else: {Map.drop(read, not_asked_for(node, read, Map.drop(read, empty), empty)), reading}
  end

  # Of the keys whose own object holds nothing, those that nothing asks for, given what is held
  # without them. One that is asked for is there, and so can bring others.
  defp not_asked_for(node, read, held, empty) do
    required = Engine.required_keys(node, held)

    case Enum.split_with(empty, &List.keymember?(required, &1, 0)) do
      {[], left} -> left
      {asked, left} -> not_asked_for(node, read, Map.merge(held, Map.take(read, asked)), left)
    end
  end

  defp field_of(properties, node, key) do
    case properties && :maps.find(key, properties) do
      {:ok, field} -> field
      _ -> Map.get(node, "additionalProperties")
    end
  end

  defp field(reading, field, key, given, copy, depth) do
    absent =
      (excluded?(field) and not reading.keep_excluded) or
        (blank?(given) and
           Values.child(Engine.resolve_node(field, reading.store), "blank") == "absent")

    if absent do
      {Map.delete(copy, key), reading}
    else
      {found, reading} = read_at(reading, field, given, depth)

      {if(found == given, do: copy, else: Map.put(copy, key, found)), reading}
    end
  end

  # Whether a field holds an object: its own, a schema's it references, a nullable one's, or one
  # with variants.
  def holds_object?(field, store) do
    case Engine.resolve_node(field, store) do
      nil ->
        false

      node ->
        Derived.object_node?(node) or
          Derived.object_node?(Derived.non_null_branch(node, store))
    end
  end

  # Whether a node has a field that holds an object, which is absent when it is left with no values.
  defp object_field?(node, store) do
    case Values.map(node, "properties") do
      nil -> false
      properties -> Enum.any?(properties, fn {_key, field} -> holds_object?(field, store) end)
    end
  end

  # Whether a value is read otherwise than as given anywhere under a node, or can be once a
  # mutation matches, so a schema that never does costs nothing more.
  def reads_input?(node, store) do
    Views.some_node?(node, store, fn each ->
      differently?(each) or object_field?(each, store) or Variants.variants_of(each, store) != nil or
        Enum.any?(Views.writes_of(each, store), &holds?(&1.written.part))
    end)
  end

  # Whether a node's own keywords change how a value is read.
  defp differently?(node),
    do: Map.has_key?(node, "excluded") or node["blank"] == "absent" or node["trim"] == true

  defp holds?(value) when is_list(value), do: Enum.any?(value, &holds?/1)

  defp holds?(value) when is_map(value),
    do: differently?(value) or Enum.any?(Map.values(value), &holds?/1)

  defp holds?(_value), do: false
end
