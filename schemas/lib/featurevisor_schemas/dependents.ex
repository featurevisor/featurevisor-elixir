defmodule FeaturevisorSchemas.Dependents do
  @moduledoc false

  # Which fields to validate again when another changes.

  alias FeaturevisorSchemas.{Derived, Engine, Keywords, Paths, Values, Variants, Views}

  # The keywords that list an object's fields, so a change to one changes those fields rather than the object.
  @lists_fields ["required", "dependentRequired"]

  # Which fields, relative to a node, to validate again when another changes: for each field
  # the conditions of a mutation or an issue entry read, at any depth and through references,
  # the fields that mutation changes and the field that entry reports at, whether its
  # conditions match now or not, as reads_of writes paths. An entry's params read too, since
  # its message words what they read. An entry also waits while a field it reads, or its own,
  # is malformed, so what can change the rules there changes the entry's answer, and any rule
  # reads an excluded field as absent. Answers %{index, keys, reaching}: maps from a read to
  # the fields to validate again, all of them in the order they were found and those of them
  # whose rules change inside them too, where the others are only asked for or told of, and the
  # reads of the index in the order they were found.
  def dependents_of(node, store) do
    # decides holds the fields a field excludes or asks for. objects holds the places that hold
    # an object, which is there once it is asked for, each with the fields it then requires.
    # brought holds the names mutations require in an object, by its place. parts holds what
    # mutations write, by its place, and wholes the fields they write whole, which the schema
    # need not list. telling holds the field that tells an object's variants apart, by the
    # object's place.
    state = %{
      keys: [],
      index: %{},
      reaching: %{},
      entries: [],
      decides: [],
      rewritten: [],
      objects: %{},
      brought: %{},
      parts: [],
      wholes: [],
      telling: %{}
    }

    state = visit(node, "", [], nil, store, state)
    parts = Enum.reverse(state.parts)
    wholes = Enum.reverse(state.wholes)

    state =
      Enum.reduce(wholes, state, fn %{at: at, owner: owner, in_branch: in_branch}, state ->
        case state.telling do
          %{^owner => by} when in_branch -> takes_away(state, by, at)
          _ -> state
        end
      end)

    added = Enum.reduce(wholes, ordered(), &note(&2, &1.at))

    added =
      Enum.reduce(parts, added, fn {at, part}, added ->
        paths_inside(part, at, [], store, added)
      end)

    state = optionals(state, node, "", [], added, store)

    state =
      Enum.reduce(parts, state, fn {at, part}, state ->
        {_, set} = added

        state =
          if at in set,
            do: optional(state, part, at, false, [], added, store),
            else: state

        optionals(state, part, at, [], added, store)
      end)

    decides = Enum.reverse(state.decides)

    state =
      for %{by: by, field: field, excludes: false} <- decides,
          required <- Map.get(state.objects, field, []),
          reduce: state,
          do: (state -> add(state, by, required))

    # Entries judge no shape themselves, so one pass over what the rest can change is enough.
    shaped = Enum.reverse(state.keys)
    state = Enum.reduce(Enum.reverse(state.entries), state, &settle_entry(&1, &2, shaped))
    state = close(state, decides)

    %{
      index: Map.new(state.index, fn {read, targets} -> {read, listed(targets)} end),
      keys: Enum.reverse(state.keys),
      reaching: Map.new(state.reaching, fn {read, targets} -> {read, MapSet.to_list(targets)} end)
    }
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
  # What they do not share keeps [] and *. `read` is the steps of what the change was found
  # by, and the answer is steps too, to be compared before they are written.
  def place_dependent(dependent, read, changed),
    do: dependent |> Paths.parse() |> placed_steps(read, changed)

  defp placed_steps([step | rest], [step | read], [given | changed]),
    do: [given | placed_steps(rest, read, changed)]

  defp placed_steps(rest, _read, _changed), do: rest

  defp visit(current, at, seen, owner, store, state) when is_map(current) do
    join = &Views.join_dots(at, &1)

    state =
      if owner == nil,
        do: state,
        else:
          for(
            keyword <- Keywords.read_keywords(current),
            path <- Keywords.inputs_of_source(current[keyword]),
            reduce: state,
            do: (state -> add(state, Views.join_dots(owner, path), at))
          )

    writes = Views.writes_of(current, store)

    listed = fn field, keyword ->
      for %{written: written, operation: operation} <- writes,
          written.at == field and List.first(written.rest) == keyword,
          do: Map.get(operation, "value")
    end

    state = Enum.reduce(writes, state, &visit_write(&1, at, seen, owner, listed, store, &2))
    state = entries_of(current, join, at, state)
    state = choose(state, current, at, store)

    state =
      case Values.map(current, "dependentRequired") do
        nil ->
          state

        dependent ->
          for {trigger, listed} <- dependent,
              name <- names_in(listed, []),
              reduce: state do
            state ->
              {by, field} = {Paths.join_key(at, trigger), Paths.join_key(at, name)}
              state |> add(by, field) |> decides(by, field, false)
          end
      end

    state =
      case current["schema"] do
        key when is_binary(key) ->
          if key in seen,
            do: state,
            else:
              visit(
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

    Enum.reduce(Views.children(current), state, fn {child, name, many}, state ->
      visit(
        child,
        Views.child_at(at, name, many),
        seen,
        Views.child_owner(at, name, many, owner),
        store,
        state
      )
    end)
  end

  defp visit(_current, _at, _seen, _owner, _store, state), do: state

  defp visit_write(write, at, seen, owner, listed, store, state) do
    %{mutation: mutation, operation: operation, written: written} = write
    part = written.part
    place = Views.placed(at, written.at)
    whole = written.rest == []
    keyword = List.first(written.rest)
    fields = changed_fields(operation, written, listed, store)

    # A field written whole, or in another variant, is excluded, or not, as what is written says.
    excludes =
      whole or keyword == "oneOf" or
        (is_map(part) and
           Views.some_node?(part, store, &(Values.own(&1, "excluded") != :undefined)))

    state =
      if whole or keyword == "required",
        do: %{state | rewritten: [place | state.rewritten]},
        else: state

    state = %{state | parts: [{place, part} | state.parts]}

    state =
      if whole and written.owner != nil do
        field = %{at: place, owner: Views.placed(at, written.owner), in_branch: written.in_branch}
        %{state | wholes: [field | state.wholes]}
      else
        state
      end

    names = names_in(Values.own(part, "required"), Map.get(state.brought, place, []))
    state = %{state | brought: Map.put(state.brought, place, names)}
    reaches = keyword not in @lists_fields

    state =
      for path <- Views.inputs_of(mutation["conditions"]),
          field <- fields,
          reduce: state do
        state ->
          by = Views.join_dots(at, path)
          field = Views.placed(at, field)
          state = add(state, by, field, reaches)

          if excludes or keyword == "required",
            do: decides(state, by, field, excludes),
            else: state
      end

    # What it writes reads once the mutation matches, as what the node holds does.
    state = visit(part, place, seen, Views.owner_of(at, written, owner), store, state)

    if keyword == "oneOf" and operation["op"] != "remove",
      do: choose(state, reshaped_by(operation, written, store), place, store),
      else: state
  end

  # A node with the shapes of its oneOf as an operation that writes some leaves them.
  defp reshaped_by(operation, written, store) do
    node = Engine.follow_node(written.before, store) || %{}
    shapes = Values.list(node, "oneOf") || []

    # The whole list, one shape in the place of another, or one beside the others.
    others =
      cond do
        operation["op"] != "set" -> shapes
        match?([_, _ | _], written.rest) -> without(shapes, Enum.at(written.rest, 1))
        true -> []
      end

    value = operation["value"]
    Map.put(node, "oneOf", others ++ if(is_list(value), do: value, else: [value]))
  end

  defp without(shapes, index),
    do: for({shape, at} <- Enum.with_index(shapes), at != index, do: shape)

  defp entries_of(current, join, at, state) do
    for entry <- Values.list(current, "issues") || [], is_map(entry), reduce: state do
      state ->
        target = if is_binary(entry["path"]), do: join.(entry["path"]), else: at
        reads = Enum.map(Views.inputs_of(entry["conditions"]), join)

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

  defp decides(state, by, field, excludes),
    do: %{state | decides: [%{by: by, field: field, excludes: excludes} | state.decides]}

  # Choosing another variant takes away the fields of the one before.
  defp takes_away(state, by, field),
    do: state |> add(by, field, true) |> decides(by, field, true)

  # Items that repeat, and a value that fits no shape or several, are told at the list and the
  # choice.
  defp choose(state, current, at, store) do
    variants = Variants.variants_of(current, store)

    state =
      if current["uniqueItems"] == true or
           (variants == nil and Derived.non_null_branch(current, store) == nil),
         do: add_self(state, at),
         else: state

    case variants do
      nil ->
        state

      variants ->
        by = Paths.join_key(at, variants.key)
        state = %{state | telling: Map.put(state.telling, at, by)}

        for branch <- variants.branches,
            name <- Map.keys(branch.node["properties"]),
            reduce: state,
            do: (state -> takes_away(state, by, Paths.join_key(at, name)))
    end
  end

  # The names a value lists, a string, strings, or the lists of a map, for a change to what is required.
  defp names_in(value, into) when is_binary(value),
    do: if(value in into, do: into, else: into ++ [value])

  defp names_in(value, into) when is_list(value), do: Enum.reduce(value, into, &names_in/2)

  defp names_in(value, into) when is_map(value),
    do: value |> Map.values() |> Enum.reduce(into, &names_in/2)

  defp names_in(_value, into), do: into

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
              %{operation: other, written: other_written} <- Views.writes_of(node, store),
              Views.placed(from, other_written.at) == written.at and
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

  # An optional object left with no values once read is not there, so each field inside one
  # decides whether its own fields are asked for, at every depth, the fields mutations add too.
  # One its parent always requires is there whatever its fields hold, so they decide nothing.
  defp optional(state, child, path, always, seen, added, store) do
    if Views.holds_object?(child, store) do
      required = Enum.reduce(Map.get(state.brought, path, []), ordered(), &note(&2, &1))
      {own, required} = own_fields(child, seen, store, {ordered(), required})
      paths = fn names -> Enum.map(names, &Paths.join_key(path, &1)) end

      # Two variants can each hold a group of one name.
      objects =
        Map.update(
          state.objects,
          path,
          paths.(listed(required)),
          &(&1 ++ paths.(listed(required)))
        )

      state = %{state | objects: objects}

      if always do
        state
      else
        fields = required |> listed() |> Enum.reduce(own, &note(&2, &1)) |> listed() |> paths.()
        found = paths_inside(child, path, seen, store, ordered())

        found =
          added
          |> listed()
          |> Enum.filter(&inside?(&1, path))
          |> Enum.reduce(found, &note(&2, &1))

        for read <- listed(found), field <- fields, reduce: state do
          state -> add(state, read, field)
        end
      end
    else
      state
    end
  end

  defp optionals(state, current, at, seen, added, store) when is_map(current) do
    case current["schema"] do
      key when is_binary(key) ->
        if key in seen,
          do: state,
          else:
            optionals(
              state,
              Engine.reference_of(current, store),
              at,
              [key | seen],
              added,
              store
            )

      _ ->
        Enum.reduce(Views.children(current), state, fn {child, name, many}, state ->
          path = Views.child_at(at, name, many)

          # Items, open values and branches are never left out for being empty, and a mutation
          # can change what the parent requires.
          always =
            name == nil or
              (is_list(current["required"]) and name in current["required"] and
                 at not in state.rewritten and not Derived.takes_null?(child, store))

          state
          |> optional(child, path, always, seen, added, store)
          |> optionals(child, path, seen, added, store)
        end)
    end
  end

  defp optionals(state, _current, _at, _seen, _added, _store), do: state

  # The names of an object's own fields, its variants' too, and of those it requires, since an
  # open object can require a key it does not list.
  defp own_fields(current, seen, store, {own, required} = found) when is_map(current) do
    case current["schema"] do
      key when is_binary(key) ->
        if key in seen,
          do: found,
          else: own_fields(Engine.reference_of(current, store), [key | seen], store, found)

      _ ->
        names = Map.keys(Values.map(current, "properties") || %{})
        own = names |> Enum.sort() |> Enum.reduce(own, &note(&2, &1))

        required =
          (Values.list(current, "required") || [])
          |> Enum.reduce(required, &note(&2, &1))

        Enum.reduce(
          Values.list(current, "oneOf") || [],
          {own, required},
          &own_fields(&1, seen, store, &2)
        )
    end
  end

  defp own_fields(_current, _seen, _store, found), do: found

  # The path of everything inside a node at a place, at every depth.
  defp paths_inside(current, at, seen, store, found) when is_map(current) do
    case current["schema"] do
      key when is_binary(key) ->
        if key in seen,
          do: found,
          else: paths_inside(Engine.reference_of(current, store), at, [key | seen], store, found)

      _ ->
        Enum.reduce(Views.children(current), found, fn {child, name, many}, found ->
          path = Views.child_at(at, name, many)
          found = if name || many, do: note(found, path), else: found
          paths_inside(child, path, seen, store, found)
        end)
    end
  end

  defp paths_inside(_current, _at, _seen, _store, found), do: found

  # What is gathered in the order first met, told apart by a set, so a large group costs what it
  # holds: {newest first, set}.
  defp ordered, do: {[], MapSet.new()}

  defp note({found, set} = ordered, item),
    do: if(item in set, do: ordered, else: {[item | found], MapSet.put(set, item)})

  defp listed({found, _set}), do: Enum.reverse(found)

  defp add(state, read, target, reaches \\ false)
  defp add(state, read, target, _reaches) when target == "" or read == target, do: state

  defp add(state, read, target, false), do: put(state, read, target)

  defp add(state, read, target, true) do
    reaching = Map.update(state.reaching, read, MapSet.new([target]), &MapSet.put(&1, target))
    put(%{state | reaching: reaching}, read, target)
  end

  # A field told of what is inside it is a dependent of itself, so a change inside finds it.
  defp add_self(state, ""), do: state
  defp add_self(state, target), do: put(state, target, target)

  defp put(state, read, target) do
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

  defp reaches_inside?(state, read, target) do
    case state.reaching do
      %{^read => targets} -> target in targets
      _ -> false
    end
  end

  # Whether a path as reads_of writes it leads inside what another does.
  defp inside?(path, around) do
    size = byte_size(around)

    case path do
      <<^around::binary-size(^size), next, _::binary>> when next in ~c".[" -> true
      _ -> false
    end
  end

  defp settle_entry(%{reads: reads, target: target}, state, shaped) do
    state = Enum.reduce(reads, state, &add(&2, &1, target))
    state = add_self(state, target)
    waits_for = reads ++ [target]

    Enum.reduce(shaped, state, fn changed, state ->
      {targets, _} = state.index[changed]

      waited? =
        Enum.any?(targets, fn field ->
          Enum.any?(waits_for, fn each ->
            field == each or inside?(field, each) or
              (inside?(each, field) and reaches_inside?(state, changed, field))
          end)
        end)

      if waited?, do: add(state, changed, target), else: state
    end)
  end

  # Rules read an excluded field as absent, which changes what holds it too, and an empty object
  # as there only once it is asked for. So what decides either decides what they answer too,
  # through as many fields as decide about one another in turn.
  defp close(state, decides) do
    known = Enum.uniq(Enum.reverse(state.keys) ++ Enum.map(decides, & &1.by))

    {bys, leads} =
      Enum.reduce(decides, {ordered(), %{}}, fn %{by: by} = decided, {bys, leads} ->
        case Enum.filter(known, &led?(state, decided, &1)) do
          [] ->
            {bys, leads}

          reads ->
            so_far = Map.get(leads, by, ordered())
            {note(bys, by), Map.put(leads, by, Enum.reduce(reads, so_far, &note(&2, &1)))}
        end
      end)

    leads = Map.new(leads, fn {by, reads} -> {by, listed(reads)} end)

    # What each field names before any of this is added, since a walk reaches every step itself.
    own = Map.new(state.index, fn {read, targets} -> {read, listed(targets)} end)

    Enum.reduce(listed(bys), state, fn by, state ->
      Enum.reduce(followed([by], MapSet.new([by]), leads), state, &carry(&2, by, &1, own))
    end)
  end

  # Whether what decides a field decides what a read's dependents answer.
  defp led?(state, %{field: field, excludes: excludes}, field),
    do: excludes or is_map_key(state.objects, field)

  defp led?(_state, %{field: field, excludes: excludes}, read),
    do: excludes and (inside?(read, field) or inside?(field, read))

  # A read and every one it leads to in turn, each once, in the order met.
  defp followed([], _met, _leads), do: []

  defp followed([read | queue], met, leads) do
    next = Enum.reject(Map.get(leads, read, []), &(&1 in met))
    met = Enum.reduce(next, met, &MapSet.put(&2, &1))
    [read | followed(queue ++ next, met, leads)]
  end

  defp carry(state, by, read, own) do
    Enum.reduce(Map.get(own, read, []), state, fn target, state ->
      add(state, by, target, reaches_inside?(state, read, target))
    end)
  end
end
