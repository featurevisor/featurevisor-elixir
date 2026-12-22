defmodule FeaturevisorSchemas.Views do
  @moduledoc false

  # What a handle's members describe with an input: rules with every matching mutation applied, at every depth.

  alias FeaturevisorSchemas.{Derived, Engine, Keywords, Paths, Reading, Values, Variants}

  @max_reference_depth Values.max_reference_depth()

  # The schemas a node of a view came through, whose references resolve_tree put it in place of.
  @inlined "\u0000inlined"

  # Applies a node's mutations whose conditions match the value at it, in the schema's package
  # evaluation. A node whose mutations cannot be applied stays as it is, since a view
  # describes a form and validating reports the failure. While validating, fail_closed, a
  # condition that fails is raised on instead, so the walk stops there: the value fails
  # closed, and nothing words issues the caller never gets.
  def adjuster(match, fail_closed \\ false) do
    fn node, value ->
      if is_map(node) and Engine.mutations?(node),
        do: adjust(node, value, match, fail_closed),
        else: node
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

  # Applies the mutations that always apply, for what describes a schema without an input.
  def always, do: adjuster(fn conditions, _reader -> conditions == "*" end)

  # Whether a schema has `issues` entries at any depth, or a mutation that writes them.
  def holds_entries?(node, store) do
    some_node?(node, store, fn each ->
      match?([_ | _], Values.list(each, "issues")) or
        Enum.any?(Values.list(each, "mutations") || [], fn mutation ->
          operations = if is_map(mutation), do: Values.list(mutation, "operations"), else: nil

          Enum.any?(operations || [], fn operation ->
            is_map(operation) and is_list(operation["path"]) and "issues" in operation["path"]
          end)
        end)
    end)
  end

  # Whether conditions read the value at their node, through `input` or a `valueFrom` that reads it.
  def reads_input_condition?(conditions), do: inputs_of(conditions) != []

  # A matcher for what describes a schema without an input: conditions that read the input do
  # not match, and those that read only the context, or nothing, as `*`, are answered.
  def context_only(match) do
    fn conditions, reader ->
      not reads_input_condition?(conditions) and match.(conditions, reader)
    end
  end

  # Whether a schema has mutations, at any depth and through references, whose conditions read
  # the context alone, which a handle outside a view applies.
  def context_mutates?(node, store) do
    some_node?(node, store, fn each ->
      Enum.any?(Values.list(each, "mutations") || [], fn mutation ->
        is_map(mutation) and mutation["conditions"] != "*" and
          not reads_input_condition?(mutation["conditions"])
      end)
    end)
  end

  # Whether a schema has mutations that always apply, at any depth, which the build could not apply itself.
  def always_changes?(node, store) do
    some_node?(node, store, fn each ->
      Enum.any?(Values.list(each, "mutations") || [], &(is_map(&1) and &1["conditions"] == "*"))
    end)
  end

  # Each child of a node: a property with its key, the items and an open object's values with
  # [] and *, and a oneOf branch with none, as {child, name, many}.
  def children(node) do
    properties =
      for {key, child} <- Values.map(node, "properties") || %{}, do: {child, key, nil}

    items = if is_map(node["items"]), do: [{node["items"], nil, "[]"}], else: []

    additional =
      if is_map(node["additionalProperties"]),
        do: [{node["additionalProperties"], nil, "*"}],
        else: []

    branches = for branch <- Values.list(node, "oneOf") || [], do: {branch, nil, nil}
    properties ++ items ++ additional ++ branches
  end

  # A node with each child mapped, which is the node itself when every child maps to itself, so a
  # view copies only what a mutation, a read, a reference or a changed child changes.
  def map_children(node, map) do
    node
    |> map_properties(map)
    |> map_one(map, "items", "[]")
    |> map_one(map, "additionalProperties", "*")
    |> map_branches(map)
  end

  defp map_properties(node, map) do
    case Values.map(node, "properties") do
      nil ->
        node

      properties ->
        mapped = :maps.map(fn key, child -> map.(child, key, nil) end, properties)
        if mapped === properties, do: node, else: Map.put(node, "properties", mapped)
    end
  end

  defp map_one(node, map, keyword, many) do
    child = node[keyword]

    if is_map(child) do
      mapped = map.(child, nil, many)
      if mapped === child, do: node, else: Map.put(node, keyword, mapped)
    else
      node
    end
  end

  defp map_branches(node, map) do
    case Values.list(node, "oneOf") do
      nil ->
        node

      branches ->
        mapped = Enum.map(branches, &map.(&1, nil, nil))
        if mapped === branches, do: node, else: Map.put(node, "oneOf", mapped)
    end
  end

  # The keys of the schemas a node references, one through another and through a nullable
  # one's branch, in a view or outside one.
  def references_of(node, store) when is_map(node) do
    case Values.list(node, "oneOf") do
      nil ->
        chain(node, store, Map.get(node, @inlined, []))

      branches ->
        case Enum.filter(
               branches,
               &(Values.child(&1, "const") != nil or not Values.has?(&1, "const"))
             ) do
          [branch] -> references_of(branch, store)
          _ -> []
        end
    end
  end

  def references_of(_node, _store), do: []

  defp chain(node, store, keys) do
    key = is_map(node) && node["schema"]

    if is_binary(key) and key not in keys,
      do: chain(Engine.reference_of(node, store), store, keys ++ [key]),
      else: keys
  end

  # A node's subtree for a value, with the matching mutations applied at every node for the
  # value there, and what its keywords read in their place. References are inlined, so each
  # use of a schema, such as a billing and a shipping address, resolves for its own value.
  # Items and the values of an open object resolve for no value, since each is its own, and
  # keep every variant to choose from, as a node does outside a view. A reader answers what
  # keywords read, or is nil for a schema that reads nothing, whose nodes hold their values.
  # around is the object the node's value sits in, whose fields a lookup's key can read, and
  # open whether the node stands for no one value.
  def resolve_tree(
        node,
        value,
        adjust,
        store,
        read \\ nil,
        around \\ :undefined,
        open \\ false,
        seen \\ []
      ) do
    adjusted = adjust.(node, value)

    if is_map(adjusted) do
      current =
        if read && (Keywords.read_keywords(adjusted) != [] or Keywords.default_read?(adjusted)),
          do: Keywords.describe_keywords(adjusted, read, around),
          else: adjusted

      key = current["schema"]

      variant =
        if open or is_binary(key), do: nil, else: Variants.variant_for(current, value, store)

      cond do
        variant ->
          resolve_tree(variant, value, adjust, store, read, around, open, seen)

        not is_binary(key) ->
          resolve_children(current, value, adjust, store, read, around, open, seen)

        key in seen or Engine.reference_of(current, store) == nil ->
          current

        true ->
          target = Engine.reference_of(current, store)
          inner = resolve_tree(target, value, adjust, store, read, around, open, [key | seen])

          # The reference's own annotations win over the referenced schema's, as they do outside a view.
          annotations =
            Map.merge(
              Values.map(inner, "annotations") || %{},
              Values.map(current, "annotations") || %{}
            )

          found = Map.put(inner, "annotations", annotations)
          Map.put(found, @inlined, [key | Map.get(inner, @inlined, [])])
      end
    else
      adjusted
    end
  end

  defp resolve_children(current, value, adjust, store, read, around, open, seen) do
    # What the value's own keys bring is required of it as any key is.
    current =
      if is_map(current["dependentRequired"]),
        do:
          Map.put(
            current,
            "required",
            current |> Engine.required_keys(value) |> Enum.map(&elem(&1, 0))
          ),
        else: current

    map_children(current, fn child, name, many ->
      child_value =
        cond do
          many -> :undefined
          name -> Values.own(value, name)
          true -> value
        end

      # A field's and an open value's is this object. An item's is the one around its list.
      child_around = if name != nil or many == "*", do: value, else: around

      resolve_tree(
        child,
        child_value,
        adjust,
        store,
        read,
        child_around,
        open or many != nil,
        seen
      )
    end)
  end

  # A copy of values with a value at a path, so the fields around it read as they will. [] and
  # * name no one place.
  def place(_values, [], value), do: value

  # A field with no value is no key of its object, so nothing reads it as present.
  def place(values, [{:key, key}], :undefined),
    do: Map.delete(if(is_map(values), do: values, else: %{}), key)

  # A value put where the same one is held leaves the values themselves, so what was read of
  # them can be told to still hold.
  def place(values, [{:key, key} | rest], value) do
    copy = if is_map(values), do: values, else: %{}
    held = Map.get(copy, key, :undefined)
    next = place(held, rest, value)

    if next === held and Map.has_key?(copy, key),
      do: values,
      else: Map.put(copy, key, next)
  end

  # Past the end of a list by more than this, nothing is placed, so an index from a request
  # cannot make a validation take time or memory in proportion to it. The field is judged on
  # its own value, as one outside a view is.
  @max_gap 1_024

  def place(values, [{:index, index} | rest], value) do
    list = if is_list(values), do: values, else: []
    size = length(list)

    if index > size + @max_gap do
      values
    else
      held = Enum.at(list, index, :undefined)
      next = place(held, rest, value)

      cond do
        next === held and index < size and is_list(values) ->
          values

        size <= index ->
          list ++ List.duplicate(:undefined, index - size) ++ [next]

        true ->
          List.replace_at(list, index, next)
      end
    end
  end

  def place(values, _steps, _value), do: values

  # Whether a value is put at the steps, which it is not past a list's end by more than the gap,
  # nor deeper than any form holds.
  def placeable?(values, steps), do: length(steps) <= Paths.max_steps() and within?(values, steps)

  defp within?(_values, []), do: true

  defp within?(values, [{:key, key} | rest]),
    do: within?(if(is_map(values), do: Map.get(values, key), else: nil), rest)

  defp within?(values, [{:index, index} | rest]) do
    list = if is_list(values), do: values, else: []
    index <= length(list) + @max_gap and within?(Enum.at(list, index), rest)
  end

  defp within?(_values, _steps), do: true

  # Conditions as a tree, since datafiles can carry them as JSON text, as features' are.
  # As the SDK reads it, white space may come first.
  def condition_tree(conditions) when is_binary(conditions) do
    text = Values.trim_leading(conditions)

    if String.starts_with?(text, ["{", "[", "\""]) do
      case Jason.decode(text) do
        {:ok, parsed} -> parsed
        _ -> :undefined
      end
    else
      conditions
    end
  end

  def condition_tree(conditions), do: conditions

  # The input paths conditions read, in input and valueFrom, through every group.
  def inputs_of(conditions) do
    tree = condition_tree(conditions)

    cond do
      is_list(tree) ->
        Enum.flat_map(tree, &inputs_of/1)

      is_map(tree) ->
        own = [tree["input"], Values.child(tree["valueFrom"], "input")]

        Enum.filter(own, &is_binary/1) ++
          Enum.flat_map(["and", "or", "not"], &inputs_of(tree[&1]))

      true ->
        []
    end
  end

  # Whether conditions read anything but the value validated: a segment, an attribute, a
  # variable or a feature.
  def reads_outside?(conditions) do
    tree = condition_tree(conditions)

    cond do
      is_list(tree) ->
        Enum.any?(tree, &reads_outside?/1)

      not is_map(tree) ->
        is_binary(tree) and tree != "*"

      true ->
        case Enum.filter(["and", "or", "not"], &Map.has_key?(tree, &1)) do
          [] ->
            not Map.has_key?(tree, "input") or
              (is_map(tree["valueFrom"]) and not Map.has_key?(tree["valueFrom"], "input"))

          groups ->
            Enum.any?(groups, &reads_outside?(tree[&1]))
        end
    end
  end

  # Whether a test holds for a node or any under it, at any depth and through references.
  def some_node?(node, store, test) do
    elem(some(node, store, test, []), 0)
  end

  defp some(node, store, test, seen) when is_map(node) do
    if test.(node) do
      {true, seen}
    else
      {found, seen} = some_reference(node, store, test, seen)

      if found do
        {true, seen}
      else
        Enum.reduce_while(children(node), {false, seen}, fn {child, _name, _many}, {_, seen} ->
          case some(child, store, test, seen) do
            {true, seen} -> {:halt, {true, seen}}
            result -> {:cont, result}
          end
        end)
      end
    end
  end

  defp some(_node, _store, _test, seen), do: {false, seen}

  defp some_reference(node, store, test, seen) do
    key = node["schema"]

    if is_binary(key) and key not in seen,
      do: some(Engine.reference_of(node, store), store, test, [key | seen]),
      else: {false, seen}
  end

  # Whether a value a mutation writes holds a keyword that reads, at any depth.
  defp writes_reads?(value) when is_list(value), do: Enum.any?(value, &writes_reads?/1)

  defp writes_reads?(value) when is_map(value) do
    Keywords.read_keywords(value) != [] or Keywords.default_read?(value) or
      Enum.any?(Map.values(value), &writes_reads?/1)
  end

  defp writes_reads?(_value), do: false

  # Whether a mutation's operation can leave a keyword that reads: one it writes, or one in a
  # node it writes.
  defp operation_reads?(%{"path" => path} = operation) do
    last = if is_list(path), do: List.last(path)
    value = operation["value"]

    writes_reads?(value) or
      (is_map(value) and (last in Keywords.read_keywords_names() or last == "default")) or
      (last == "annotations" and Keywords.default_read?(%{"annotations" => value}))
  end

  defp operation_reads?(_operation), do: false

  # Whether a node's own keywords or default are read, or can be once one of its mutations matches.
  defp holds_reads?(node) do
    Keywords.read_keywords(node) != [] or Keywords.default_read?(node) or
      Enum.any?(Values.list(node, "mutations") || [], fn mutation ->
        operations = Values.child(mutation, "operations")
        is_list(operations) and Enum.any?(operations, &operation_reads?/1)
      end)
  end

  # Whether any keyword of a node, at any depth and through references, or any default beside
  # them, is read rather than written, or can be once a mutation matches, so what describes the
  # node depends on the context.
  def reads_values?(node, store), do: some_node?(node, store, &holds_reads?/1)

  # Whether a node's answers follow the context, at any depth and through references: through
  # what its keywords read, or through a condition of its mutations or issues that reads more
  # than the value validated.
  def follows_context?(node, store) do
    some_node?(node, store, fn each ->
      holds_reads?(each) or
        Enum.any?([each["mutations"], each["issues"]], fn list ->
          is_list(list) and Enum.any?(list, &(is_map(&1) and reads_outside?(&1["conditions"])))
        end)
    end)
  end

  # What a schema reads from outside its value, at any depth, through references and what its
  # mutations write: the leaves of its mutations' and issue entries' conditions, each alone, and
  # every attribute, variable or table its keywords, defaults and entries' params read. Answering
  # them tells whether the same value could validate otherwise, without the context itself.
  # %{conditions: [...], sources: [...]}.
  @outside_key {__MODULE__, :outside}

  def outside_reads_of(node, store) do
    Process.put(@outside_key, %{conditions: [], sources: [], seen: []})

    try do
      collect = fn each ->
        outside_node(each)

        for %{written: %{part: part}} <- writes_of(each, store), is_map(part) do
          some_node?(part, store, fn inner ->
            outside_node(inner)
            false
          end)
        end

        false
      end

      some_node?(node, store, collect)
      reads = Process.get(@outside_key)
      %{conditions: Enum.reverse(reads.conditions), sources: Enum.reverse(reads.sources)}
    after
      Process.delete(@outside_key)
    end
  end

  defp outside_node(each) do
    reads = Process.get(@outside_key)

    unless each in reads.seen do
      Process.put(@outside_key, %{reads | seen: [each | reads.seen]})

      for keyword <- Keywords.read_keywords(each), do: outside_source(each[keyword])

      if Keywords.default_read?(each),
        do: outside_source(Values.child(each["annotations"], "default"))

      for list <- [each["mutations"], each["issues"]],
          is_list(list),
          entry <- list,
          is_map(entry) do
        outside_leaves(entry["conditions"])

        if is_map(entry["params"]),
          do: for({_name, param} <- entry["params"], do: outside_source(param))
      end
    end

    :done
  end

  # The parts of a source that read outside the value: an attribute or a variable, and a lookup's
  # table and key.
  defp outside_source(source) when is_map(source) do
    cond do
      is_binary(source["input"]) ->
        :ok

      is_map(source["lookup"]) ->
        if not is_map(source["lookup"]["table"]), do: outside_source(source["lookup"])
        outside_source(source["key"])

      true ->
        push_outside(:sources, source)
    end
  end

  defp outside_source(_source), do: :ok

  defp push_outside(kind, value) do
    reads = Process.get(@outside_key)
    Process.put(@outside_key, Map.put(reads, kind, [value | Map.fetch!(reads, kind)]))
  end

  # The leaves of conditions that read outside the value, each alone, and the sources compared with it.
  defp outside_leaves(conditions) do
    case condition_tree(conditions) do
      tree when is_list(tree) ->
        Enum.each(tree, &outside_leaves/1)

      "*" ->
        :ok

      tree when is_binary(tree) ->
        push_outside(:conditions, tree)

      tree when is_map(tree) ->
        groups = Enum.filter(["and", "or", "not"], &Map.has_key?(tree, &1))
        from = tree["valueFrom"]

        cond do
          groups != [] ->
            Enum.each(groups, &outside_leaves(tree[&1]))

          # The value's own side is the input, so only the other side reads outside.
          is_binary(tree["input"]) ->
            outside_source(from)

          # Compared with a field, so what the leaf's own side reads is what can change.
          is_map(from) and is_binary(from["input"]) ->
            cond do
              is_binary(tree["attribute"]) ->
                push_outside(:sources, %{"attribute" => tree["attribute"]})

              is_binary(tree["variable"]) ->
                push_outside(
                  :sources,
                  if(Map.has_key?(tree, "feature"),
                    do: Map.take(tree, ["feature", "variable", "path"]),
                    else: Map.take(tree, ["variable", "path"])
                  )
                )

              true ->
                :ok
            end

          true ->
            push_outside(:conditions, tree)
        end

      _ ->
        :ok
    end
  end

  defp join_read("", path), do: path
  defp join_read(at, path), do: at <> "." <> path

  # A dot path, as conditions and entries write the fields they read, from a node's path, written
  # as `field` takes paths, a key quoted where a path would read it otherwise.
  defp join_dots(at, ""), do: at

  defp join_dots(at, path),
    do: path |> String.split(".") |> Enum.reduce(at, &Paths.join_key(&2, &1))

  # A path relative to a node, which may be the node's own or start at its items, joined to the node's.
  defp placed(at, ""), do: at
  defp placed(at, "[" <> _ = path), do: at <> path
  defp placed(at, path), do: join_read(at, path)

  # The part of a node that a mutation's operation writes, as %{at, owner, before, rest, part,
  # past}: the field it writes into relative to the mutation's node, the object that field
  # sits in, what the field's node holds where nothing matches, the path left inside it, the
  # node as the operation writes it, and the schemas its path goes past, each with the field
  # that references it.
  defp written_by(operation, node, store) do
    path = operation["path"]
    state = walk_written(path, %{at: "", owner: nil, before: node, past: [], index: 0}, store)
    rest = Enum.drop(path, state.index)
    part = Enum.reduce(Enum.reverse(rest), Map.get(operation, "value", :undefined), &wrap_part/2)
    %{state | past: Enum.reverse(state.past)} |> Map.merge(%{rest: rest, part: part})
  end

  defp wrap_part(key, inside) when is_binary(key), do: %{key => inside}
  defp wrap_part(_key, inside), do: [inside]

  defp walk_written(path, %{index: index} = state, store) when index < length(path) do
    state = past_references(state, store)
    state = %{state | before: Engine.follow_node(state.before, store)}
    part = Enum.at(path, index)
    next = Enum.at(path, index + 1)

    cond do
      part == "properties" and is_binary(next) ->
        before = Values.child(Values.child(state.before, "properties"), next)

        walk_written(
          path,
          %{
            state
            | owner: state.at,
              at: Paths.join_key(state.at, next),
              before: before,
              index: index + 2
          },
          store
        )

      part == "items" ->
        before = Values.child(state.before, "items")

        walk_written(
          path,
          %{state | at: state.at <> "[]", before: before, index: index + 1},
          store
        )

      part == "oneOf" and is_integer(next) ->
        # A branch's fields sit where the node's do.
        branches = Values.child(state.before, "oneOf")
        before = if is_list(branches), do: Enum.at(branches, next)
        walk_written(path, %{state | before: before, index: index + 2}, store)

      true ->
        state
    end
  end

  defp walk_written(_path, state, _store), do: state

  # The schemas the node at a step references, each with the field that references it.
  defp past_references(state, store), do: past_references(state, state.before, store, [])

  defp past_references(state, each, store, passed) do
    if is_map(each) and is_binary(each["schema"]) do
      target = Engine.reference_of(each, store)

      if is_map(target) and each["schema"] not in passed,
        do:
          past_references(
            %{state | past: [%{at: state.at, node: target} | state.past]},
            target,
            store,
            [each["schema"] | passed]
          ),
        else: state
    else
      state
    end
  end

  # Every operation of a node's mutations, with its mutation and what it writes.
  def writes_of(node, store) do
    for mutation <- Values.list(node, "mutations") || [],
        is_map(mutation),
        operations = mutation["operations"],
        is_list(operations),
        operation <- operations,
        is_map(operation) and is_list(operation["path"]) do
      %{mutation: mutation, operation: operation, written: written_by(operation, node, store)}
    end
  end

  # The object around the field an operation writes into, whose fields a lookup there reads.
  defp owner_of(_at, %{owner: nil}, owner), do: owner
  defp owner_of(at, %{owner: written}, _owner), do: placed(at, written)

  # The fields, relative to a node, that its rules read beside the one they judge: those the
  # conditions of its mutations and issues name, those that bring others through
  # dependentRequired, and those a keyword looks up its value by, at any depth and through
  # references, as field takes paths: accountType, address.country or items[].room.
  def reads_of(node, store), do: node |> visit_reads("", [], nil, store, []) |> Enum.reverse()

  defp add_read(reads, read), do: if(read in reads, do: reads, else: [read | reads])

  defp visit_reads(current, at, seen, owner, store, reads) when is_map(current) do
    join = &join_dots(at, &1)

    # A lookup's key is a field beside this one, which nothing names from the field itself.
    reads =
      if owner == nil,
        do: reads,
        else:
          for(
            keyword <- Keywords.read_keywords(current),
            path <- Keywords.inputs_of_source(current[keyword]),
            reduce: reads,
            do: (reads -> add_read(reads, join_dots(owner, path)))
          )

    reads =
      for list <- [current["mutations"], current["issues"]],
          is_list(list),
          entry <- list,
          path <- if(is_map(entry), do: inputs_of(entry["conditions"]), else: []),
          reduce: reads,
          do: (reads -> add_read(reads, join.(path)))

    # What a mutation writes reads once it matches, as what the node holds does.
    reads =
      Enum.reduce(writes_of(current, store), reads, fn %{written: written}, reads ->
        visit_reads(
          written.part,
          placed(at, written.at),
          seen,
          owner_of(at, written, owner),
          store,
          reads
        )
      end)

    # What tells variants apart is read, to know which fields there are.
    reads =
      case Variants.variants_of(current, store) do
        nil -> reads
        variants -> add_read(reads, Paths.join_key(at, variants.key))
      end

    # A key that brings others is read, to know whether they are required.
    reads =
      case Values.map(current, "dependentRequired") do
        nil ->
          reads

        dependent ->
          dependent |> Map.keys() |> Enum.reduce(reads, &add_read(&2, Paths.join_key(at, &1)))
      end

    reads =
      case current["schema"] do
        key when is_binary(key) ->
          if key in seen,
            do: reads,
            else:
              visit_reads(
                Engine.reference_of(current, store),
                at,
                [key | seen],
                owner,
                store,
                reads
              )

        _ ->
          reads
      end

    Enum.reduce(children(current), reads, fn {child, name, many}, reads ->
      visit_reads(
        child,
        child_at(at, name, many),
        seen,
        child_owner(at, name, many, owner),
        store,
        reads
      )
    end)
  end

  defp visit_reads(_current, _at, _seen, _owner, _store, reads), do: reads

  defp child_at(at, nil, "[]"), do: at <> "[]"
  defp child_at(at, nil, "*"), do: join_read(at, "*")
  defp child_at(at, nil, nil), do: at
  defp child_at(at, name, _many), do: Paths.join_key(at, name)

  defp child_owner(at, name, many, owner), do: if(name != nil or many == "*", do: at, else: owner)

  # The names a value lists, a string, strings, or the lists of a map, for a change to what is required.
  defp names_in(value, into) when is_binary(value),
    do: if(value in into, do: into, else: into ++ [value])

  defp names_in(value, into) when is_list(value), do: Enum.reduce(value, into, &names_in/2)

  defp names_in(value, into) when is_map(value),
    do: value |> Map.values() |> Enum.reduce(into, &names_in/2)

  defp names_in(_value, into), do: into

  # The keywords that list an object's fields, so a change to one changes those fields rather than the object.
  @lists_fields ["required", "dependentRequired"]

  # The fields, relative to a node, that one of its mutation's operations changes: the field it
  # writes into, or for a change to what that object requires, every field it names. One that
  # sets or removes a whole list changes every field the list can hold too, whether the node,
  # another mutation or a schema it reaches into put it there.
  defp changed_fields(operation, written, listed, store) do
    keyword = List.first(written.rest)

    if keyword in @lists_fields do
      names = names_in(Map.get(operation, "value"), [])

      names =
        if operation["op"] in ["set", "remove"] do
          names = names_in(Values.child(written.before, keyword), names)
          names = Enum.reduce(listed.(written.at, keyword), names, &names_in/2)

          # A change to one use of a schema comes after the schema's own, so it undoes those too.
          for %{at: from, node: node} <- written.past,
              %{operation: other, written: other_written} <- writes_of(node, store),
              placed(from, other_written.at) == written.at and
                List.first(other_written.rest) == keyword,
              reduce: names,
              do: (names -> names_in(Map.get(other, "value"), names))
        else
          names
        end

      Enum.map(names, &Paths.join_key(written.at, &1))
    else
      if written.at == "", do: [], else: [written.at]
    end
  end

  # Which fields, relative to a node, to validate again when another changes: for each field
  # the conditions of a mutation or an issue entry read, at any depth and through references,
  # the fields that mutation changes and the field that entry reports at, whether its
  # conditions match now or not, as reads_of writes paths. An entry's params read too, since
  # its message words what they read. An entry also waits while a field it reads is malformed,
  # so what can change that field's rules changes the entry's answer, and any rule reads an
  # excluded field as absent. Answers a map from a read to the fields to validate again, in
  # the order they were found.
  def dependents_of(node, store) do
    state = %{keys: [], index: %{}, entries: [], hides: [], rewritten: []}
    state = visit_dependents(node, "", [], nil, store, state)
    state = optionals(state, node, "", [], store)
    # Entries judge no shape themselves, so one pass over what the rest can change is enough.
    shaped = Enum.reverse(state.keys)
    state = Enum.reduce(Enum.reverse(state.entries), state, &settle_entry(&1, &2, shaped))
    close_hides(state, -1)
  end

  # An optional object left with no values once read is not there, so each field inside one
  # decides whether its own fields are asked for, at every depth.
  defp optionals(state, current, at, seen, store) when is_map(current) do
    case current["schema"] do
      key when is_binary(key) ->
        if key in seen,
          do: state,
          else: optionals(state, Engine.reference_of(current, store), at, [key | seen], store)

      _ ->
        Enum.reduce(children(current), state, fn {child, name, many}, state ->
          path = child_read(at, name, many)

          # An object the parent always requires is there whatever its fields hold, so they decide
          # nothing about it, unless a mutation can change what the parent requires.
          always =
            is_list(current["required"]) and name in current["required"] and
              at not in state.rewritten and not Derived.takes_null?(child, store)

          state =
            if name && not always && holds_object?(child, store) do
              fields =
                child
                |> own_fields(seen, store, ordered())
                |> listed()
                |> Enum.map(&Paths.join_key(path, &1))

              reads = child |> inside(path, seen, store, ordered()) |> listed()

              Enum.reduce(for(read <- reads, field <- fields, do: {read, field}), state, fn
                {read, field}, state -> add(state, read, field)
              end)
            else
              state
            end

          optionals(state, child, path, seen, store)
        end)
    end
  end

  defp optionals(state, _current, _at, _seen, _store), do: state

  defp child_read(at, name, many) do
    cond do
      name -> Paths.join_key(at, name)
      many == "[]" -> at <> "[]"
      many -> join_read(at, many)
      true -> at
    end
  end

  defp holds_object?(field, store) do
    target =
      if is_map(field) and is_binary(field["schema"]),
        do: Engine.reference_of(field, store),
        else: field

    is_map(target) and
      (target["type"] == "object" or is_map(target["properties"]) or is_list(target["oneOf"]))
  end

  defp own_fields(current, seen, store, found) when is_map(current) do
    case current["schema"] do
      key when is_binary(key) ->
        if key in seen,
          do: found,
          else: own_fields(Engine.reference_of(current, store), [key | seen], store, found)

      _ ->
        # A key `required` lists alone decides whether the object is there, as a property does.
        names =
          Map.keys(Values.map(current, "properties") || %{}) ++
            if(is_list(current["required"]), do: current["required"], else: [])

        found = names |> Enum.sort() |> Enum.reduce(found, &note(&2, &1))

        if is_list(current["oneOf"]),
          do: Enum.reduce(current["oneOf"], found, &own_fields(&1, seen, store, &2)),
          else: found
    end
  end

  defp own_fields(_current, _seen, _store, found), do: found

  defp inside(current, at, seen, store, found) when is_map(current) do
    case current["schema"] do
      key when is_binary(key) ->
        if key in seen,
          do: found,
          else: inside(Engine.reference_of(current, store), at, [key | seen], store, found)

      _ ->
        Enum.reduce(children(current), found, fn {child, name, many}, found ->
          path = child_read(at, name, many)
          found = if name || many, do: note(found, path), else: found
          inside(child, path, seen, store, found)
        end)
    end
  end

  defp inside(_current, _at, _seen, _store, found), do: found

  # What is gathered in the order first met, told apart by a set, so a large group costs what it
  # holds: {newest first, set}.
  defp ordered, do: {[], MapSet.new()}

  defp note({found, set} = ordered, item),
    do: if(item in set, do: ordered, else: {[item | found], MapSet.put(set, item)})

  defp listed({found, _set}), do: Enum.reverse(found)

  defp add(state, read, target) when target == "" or read == target, do: state

  defp add(state, read, target) do
    case state.index do
      %{^read => targets} ->
        %{state | index: %{state.index | read => note(targets, target)}}

      _ ->
        %{
          state
          | keys: [read | state.keys],
            index: Map.put(state.index, read, note(ordered(), target))
        }
    end
  end

  defp settle_entry(%{reads: reads, target: target}, state, shaped) do
    state = Enum.reduce(reads, state, &add(&2, &1, target))

    Enum.reduce(shaped, state, fn changed, state ->
      {_, targets} = state.index[changed]

      if Enum.any?(reads, &(&1 in targets)),
        do: add(state, changed, target),
        else: state
    end)
  end

  # Rules read an excluded field as absent, so what decides that decides what they answer too,
  # through as many fields as exclude one another in turn.
  defp close_hides(%{hides: []} = state, _before), do: index_of(state)

  defp close_hides(state, before) do
    size =
      state.index |> Map.values() |> Enum.map(fn {_, set} -> MapSet.size(set) end) |> Enum.sum()

    if size == before do
      index_of(state)
    else
      state =
        Enum.reduce(Enum.reverse(state.hides), state, fn %{by: by, field: field}, state ->
          Enum.reduce(Enum.reverse(state.keys), state, fn read, state ->
            if read == field or String.starts_with?(read, field <> ".") or
                 String.starts_with?(read, field <> "[]"),
               do: Enum.reduce(listed(state.index[read]), state, &add(&2, by, &1)),
               else: state
          end)
        end)

      close_hides(state, size)
    end
  end

  defp index_of(state),
    do: Map.new(state.index, fn {read, targets} -> {read, listed(targets)} end)

  defp visit_dependents(current, at, seen, owner, store, state) when is_map(current) do
    join = &join_dots(at, &1)

    state =
      if owner == nil,
        do: state,
        else:
          for(
            keyword <- Keywords.read_keywords(current),
            path <- Keywords.inputs_of_source(current[keyword]),
            reduce: state,
            do: (state -> add(state, join_dots(owner, path), at))
          )

    writes = writes_of(current, store)

    listed = fn field, keyword ->
      for %{written: written, operation: operation} <- writes,
          written.at == field and List.first(written.rest) == keyword,
          do: Map.get(operation, "value")
    end

    state =
      Enum.reduce(writes, state, fn %{mutation: mutation, operation: operation, written: written},
                                    state ->
        fields = changed_fields(operation, written, listed, store)
        # A field written whole is excluded, or not, as what is written says.
        excludes = written.rest == [] or Values.own(written.part, "excluded") != :undefined

        # The places whose `required` a mutation writes, and those it writes whole, which can
        # change what an object always requires.
        state =
          if written.rest == [] or List.first(written.rest) == "required",
            do: %{state | rewritten: [placed(at, written.at) | state.rewritten]},
            else: state

        state =
          for path <- inputs_of(mutation["conditions"]),
              field <- fields,
              reduce: state do
            state ->
              state = add(state, join.(path), placed(at, field))

              if excludes,
                do: %{state | hides: [%{by: join.(path), field: placed(at, field)} | state.hides]},
                else: state
          end

        # What it writes reads once the mutation matches, as what the node holds does.
        visit_dependents(
          written.part,
          placed(at, written.at),
          seen,
          owner_of(at, written, owner),
          store,
          state
        )
      end)

    state = entries_of(current, join, at, state)
    state = variant_dependents(current, at, store, state)

    state =
      case Values.map(current, "dependentRequired") do
        nil ->
          state

        dependent ->
          for {trigger, listed} <- dependent,
              name <- names_in(listed, []),
              reduce: state,
              do: (state -> add(state, Paths.join_key(at, trigger), Paths.join_key(at, name)))
      end

    state =
      case current["schema"] do
        key when is_binary(key) ->
          if key in seen,
            do: state,
            else:
              visit_dependents(
                Engine.reference_of(current, store),
                at,
                [key | seen],
                owner,
                store,
                state
              )

        _ ->
          state
      end

    Enum.reduce(children(current), state, fn {child, name, many}, state ->
      visit_dependents(
        child,
        child_at(at, name, many),
        seen,
        child_owner(at, name, many, owner),
        store,
        state
      )
    end)
  end

  defp visit_dependents(_current, _at, _seen, _owner, _store, state), do: state

  defp entries_of(current, join, at, state) do
    for entry <- Values.list(current, "issues") || [], is_map(entry), reduce: state do
      state ->
        target = if is_binary(entry["path"]), do: join.(entry["path"]), else: at
        reads = Enum.map(inputs_of(entry["conditions"]), join)

        reads =
          reads ++
            for(
              {_name, param} <- Values.map(entry, "params") || %{},
              path <- Keywords.inputs_of_source(param),
              do: join.(path)
            )

        %{state | entries: [%{reads: reads, target: target} | state.entries]}
    end
  end

  # Choosing another variant takes away the fields of the one before.
  defp variant_dependents(current, at, store, state) do
    case Variants.variants_of(current, store) do
      nil ->
        state

      variants ->
        by = Paths.join_key(at, variants.key)

        for branch <- variants.branches,
            name <- Map.keys(branch.node["properties"]),
            reduce: state do
          state ->
            state = add(state, by, Paths.join_key(at, name))

            if name == variants.key,
              do: state,
              else: %{state | hides: [%{by: by, field: Paths.join_key(at, name)} | state.hides]}
        end
    end
  end

  # A path as reads_of writes it, with [] for every index.
  def canonical_read(steps) do
    steps
    |> Enum.map(fn
      {:index, _index} -> :items
      step -> step
    end)
    |> Paths.format()
  end

  # A dependent's path for a form library, by the row and the key of the field that changed where
  # the two share a list or an open object, so a row's dependents are that row's: items[].price
  # for items.2.room is items.2.price, and labels.*.note for labels.nl.text is labels.nl.note.
  # What they do not share keeps [] and *. `read` is what the change was found by.
  def place_dependent(dependent, read, changed),
    do: dependent |> Paths.parse() |> placed(Paths.parse(read), changed) |> Paths.format()

  defp placed([step | rest], [step | read], [given | changed]),
    do: [given | placed(rest, read, changed)]

  defp placed(rest, _read, _changed), do: rest

  # The fields required now in a value, by dots with each row's index, with each node's
  # matching mutations applied for the value at it, inside the objects, open keys and rows the
  # value holds, and those of them without a value: %{required, missing}.
  def progress_of(node, value, adjust, store, read \\ nil) do
    Process.put({__MODULE__, :progress_read}, read)

    try do
      {required, missing} = progress(node, "", value, {0, []}, adjust, store, {[], []})
      %{required: Enum.reverse(required), missing: Enum.reverse(missing)}
    after
      Process.delete({__MODULE__, :progress_read})
    end
  end

  # `depth` counts the steps into the value, and `seen` the schemas followed at this place in it,
  # which going deeper starts again, so a schema that holds itself counts at every depth, as far
  # as validating follows one.
  defp progress(_current, _at, _value, {depth, _seen}, _adjust, _store, found)
       when depth > @max_reference_depth,
       do: found

  defp progress(current, at, value, {depth, seen}, adjust, store, found) do
    resolved = adjust.(current, value)

    case follow_progress(resolved, value, seen, adjust, store) do
      :loop ->
        found

      {resolved, followed} ->
        case inner_branch(resolved, value, store) do
          nil ->
            progress_of_node(resolved, at, value, {depth, followed}, adjust, store, found)

          branch ->
            progress(branch, at, value, {depth, followed}, adjust, store, found)
        end
    end
  end

  # The choices it has now, such as those a lookup by another field gives.
  defp choices_now(field, around) do
    read = Process.get({__MODULE__, :progress_read})

    if read != nil and is_map(field) and Keywords.read_keywords(field) != [],
      do: Keywords.describe_keywords(field, read, around),
      else: field
  end

  # Whether a value is one of a field's choices now, or the field has none. A list of choices
  # is, while one of its items still is.
  defp choice?(field, value, store) do
    case Derived.options(field, store) do
      [] ->
        true

      options ->
        offered = fn item -> Enum.any?(options, &Values.same?(&1.value, item)) end
        if is_list(value), do: Enum.any?(value, offered), else: offered.(value)
    end
  end

  defp follow_progress(resolved, value, followed, adjust, store) do
    if is_map(resolved) and is_binary(resolved["schema"]) do
      key = resolved["schema"]

      if key in followed,
        do: :loop,
        else:
          follow_progress(
            adjust.(Engine.reference_of(resolved, store), value),
            value,
            followed ++ [key],
            adjust,
            store
          )
    else
      {resolved, followed}
    end
  end

  # The variant the value says it is, or the branch that takes it, such as a nullable object's.
  defp inner_branch(resolved, value, store) when is_map(resolved) do
    case Variants.variant_for(resolved, value, store) do
      nil ->
        with true <- is_list(resolved["oneOf"]),
             branch when branch != :undefined <- Engine.sole_branch(resolved, value, store) do
          branch
        else
          _ -> nil
        end

      variant ->
        variant
    end
  end

  defp inner_branch(_resolved, _value, _store), do: nil

  defp progress_of_node(resolved, _at, _value, _spot, _adjust, _store, found)
       when not is_map(resolved),
       do: found

  defp progress_of_node(resolved, at, value, {depth, followed}, adjust, store, found) do
    deeper = {depth + 1, []}

    cond do
      is_list(value) ->
        if Map.has_key?(resolved, "items"),
          do:
            value
            |> Enum.with_index()
            |> Enum.reduce(found, fn {item, index}, found ->
              path = join_read(at, Integer.to_string(index))
              progress(resolved["items"], path, item, deeper, adjust, store, found)
            end),
          else: found

      is_map(value) ->
        properties = Values.map(resolved, "properties") || %{}
        keys = Engine.required_keys(resolved, value)
        found = required_fields(properties, keys, at, value, store, found)

        # In name order, which every SDK can follow whatever its maps keep. A required object
        # nothing was entered for counts what it asks for, and asks a schema that holds itself
        # no second time.
        found =
          properties
          |> Map.keys()
          |> Enum.sort()
          |> Enum.reduce(found, fn name, found ->
            field = properties[name]
            path = Paths.join_key(at, name)

            case Map.get(value, name, :undefined) do
              :undefined ->
                if List.keymember?(keys, name, 0) and Values.child(field, "excluded") != true and
                     Reading.holds_object?(field, store),
                   do: progress(field, path, %{}, {depth + 1, followed}, adjust, store, found),
                   else: found

              child ->
                progress(field, path, child, deeper, adjust, store, found)
            end
          end)

        field = resolved["additionalProperties"]

        if is_map(field) do
          value
          |> Map.keys()
          |> Enum.reject(&Map.has_key?(properties, &1))
          |> Enum.sort()
          |> Enum.reduce(found, fn name, found ->
            path = Paths.join_key(at, name)
            progress(field, path, Map.fetch!(value, name), deeper, adjust, store, found)
          end)
        else
          found
        end

      true ->
        found
    end
  end

  defp required_fields(properties, keys, at, value, store, found) do
    Enum.reduce(keys, found, fn {name, _trigger}, {required, missing} = found ->
      field = Values.child(properties, name)

      # An object is no field to fill: its own required fields are, below.
      if Values.child(field, "excluded") == true or Reading.holds_object?(field, store) do
        found
      else
        path = Paths.join_key(at, name)
        given = Map.get(value, name, :undefined)

        {[path | required],
         if(
           given == :undefined or given == [] or
             not choice?(choices_now(field, value), given, store),
           do: [path | missing],
           else: missing
         )}
      end
    end)
  end
end
