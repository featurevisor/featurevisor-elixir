defmodule FeaturevisorSchemas.Engine do
  @moduledoc false

  # Validates values against schema nodes, as the datafile holds them: the
  # port of the JavaScript package's engine, as an interpreter. A run is
  # threaded through every step and returned, with its issues newest first.

  alias FeaturevisorSchemas.{
    Issue,
    Keywords,
    Messages,
    Paths,
    Patterns,
    Reading,
    Store,
    Values,
    Variants,
    Views
  }

  # Issues after which an object's issues could not trust the values they compare, format among
  # them, since the operators that read timestamps and versions cannot compare a value that is neither.
  @shape_codes ~w(type required enum const additionalProperties oneOf schemaNotFound format)
  # The most references a validation follows inside one another, which limits how
  # deep a value can nest through them: a tree whose nodes each reference the tree's
  # schema can be 128 levels deep. A loop of references at one value, which lint
  # rejects, reaches the limit too. Past it, the walk fails closed.
  @max_reference_depth 128
  # Where a reference keeps what mutations of the nodes around it change for this use of the
  # schema. A mutated node alone has it, never a datafile.
  @overrides "\u0000overrides"
  # What sits beside a reference and belongs to the use, so a path to it stays there.
  @beside_reference ["schema", "messages", "annotations", "excluded"]

  @list_keywords ~w(required oneOf mutations issues)
  # Keywords that hold a number, text or a flag and cannot read one in this release.
  @fixed ~w(multipleOf pattern uniqueItems type)

  def overrides, do: @overrides

  # The value of an open object that allows any value, `additionalProperties: true`, which no rule judges.
  @any_value %{"\u0000any" => true}
  def any_value, do: @any_value

  # What a node holds, which is a map, read without the wrappers Map and Access put around the
  # call, since validating asks for a handful of keys of every node.
  @compile {:inline, get: 2, number_at: 2, text_at: 2, map_at: 2, list_at: 2}
  defp get(node, key), do: :maps.get(key, node, nil)

  defp number_at(node, key) do
    case get(node, key) do
      value when is_number(value) -> value
      _ -> nil
    end
  end

  defp text_at(node, key) do
    case get(node, key) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp map_at(node, key) do
    case get(node, key) do
      value when is_map(value) -> value
      _ -> nil
    end
  end

  defp list_at(node, key) do
    case get(node, key) do
      value when is_list(value) -> value
      _ -> nil
    end
  end

  # match answers conditions in the schema's package evaluation, with the context its
  # modules leave: fn conditions, input_reader -> boolean. The options are read, which answers
  # what a keyword reads outside the schema, fn source -> {:ok, value} | :error, reading, for a
  # run that reads values as the rules see them, which only a schema that says so needs, facts,
  # and clean. A clean run is of a schema
  # whose every node, through references, holds nothing this release cannot read and no
  # keyword that reads, so the nodes it walks need no look, which any node a mutation, a
  # variant or a reference's overrides made is given.
  def new_run(schema, sources, translate, store, match, options \\ []),
    do: %{
      schema: schema,
      sources: sources,
      translate: translate,
      store: store,
      match: match,
      read: options[:read],
      reading: options[:reading],
      clean: options[:clean] || false,
      facts: options[:facts],
      issues: [],
      entries_above: nil,
      trial: false,
      failed: false,
      # The paths of the issues of shape found so far, newest first, which hold
      # back the issues entries that read them.
      shapes: [],
      depth: 0,
      following: [],
      # What each branch of a oneOf inside a reference said of a value, by the value's path.
      trials: %{}
    }

  # Where validation is in a value, given its path and the lookup of its messages in order. Inside
  # the engine both are kept the other way round, newest step first, with the depth beside the
  # path, so going into a field or an item costs one cell and a value that passes builds no path.
  def position(path, lookup, around \\ :undefined),
    do: %{
      path: Enum.reverse(path),
      depth: length(path),
      lookup: %{lookup | mpath: Enum.reverse(lookup.mpath)},
      around: around
    }

  defp child_position(at, part, mpath_part, around),
    do: %{
      path: [part | at.path],
      depth: at.depth + 1,
      # A value of an open object has its key, which every issue about it carries in its params.
      value_key: if(mpath_part == "*", do: part),
      lookup: %{at.lookup | mpath: [mpath_part | at.lookup.mpath], title: nil, own: nil},
      around: around
    }

  # The position in the order a path is written, for an issue.
  defp written(at), do: Enum.reverse(at.path)

  defp written_lookup(at), do: %{at.lookup | mpath: Enum.reverse(at.lookup.mpath)}

  # Where a key the object has no field for sits, worded by the object's messages, without a
  # title of its own.
  defp untitled(at), do: %{written_lookup(at) | title: nil, own: nil}

  def report(run, %{path: reversed, lookup: found} = at, code, params, own \\ nil) do
    run = %{
      run
      | failed: true,
        shapes: if(code in @shape_codes, do: [reversed | run.shapes], else: run.shapes)
    }

    if run.trial do
      run
    else
      path = Enum.reverse(reversed)
      found = %{found | mpath: Enum.reverse(found.mpath)}
      # The field's title, so a message can say {title} is required.
      params = if found.title, do: Map.put(params, "title", found.title), else: params

      # An open object's value's key, so a message can name which, never over a key of the issue's own.
      params =
        case at do
          %{value_key: key} when is_binary(key) -> Map.put_new(params, "key", key)
          _ -> params
        end

      message = Messages.choose(code, params, path, found, run.sources, own)

      issue = %Issue{message: message, path: path, code: code, params: params, schema: run.schema}

      %{run | issues: [issue | run.issues]}
    end
  end

  # Hands the newest `count` issues, oldest first, to the instance's translate
  # function, the last step of their wording, once mutations have named theirs, so
  # a translator sees `mutation` too.
  def translate(%{translate: nil} = run, _count), do: run

  def translate(run, count) do
    {fresh, earlier} = Enum.split(run.issues, count)

    fresh =
      fresh
      |> Enum.reverse()
      |> Enum.map(fn issue ->
        case run.translate.(issue, run.sources.info) do
          translated when is_binary(translated) -> %{issue | message: translated}
          _ -> issue
        end
      end)
      |> Enum.reverse()

    %{run | issues: fresh ++ earlier}
  end

  # The schema a reference leads to, as this use of it has it: after the schema's own
  # mutations come the changes that mutations around the reference make, so the use has the
  # last word, and every other use stays as it is.
  def reference_of(node, store) do
    target = Store.entry(store, node["schema"])

    case node[@overrides] do
      overrides when is_map(target) and is_list(overrides) ->
        own = if is_list(target["mutations"]), do: target["mutations"], else: []
        Map.put(target, "mutations", own ++ overrides)

      _ ->
        target
    end
  end

  # A node's annotations, over those of the schema it references, so the reference's own win.
  def annotations_of(node, store, seen \\ [])

  def annotations_of(node, store, seen) when is_map(node) do
    own = Values.map(node, "annotations")
    key = Values.string(node, "schema")

    if is_binary(key) and key not in seen do
      referenced = annotations_of(reference_of(node, store), store, [key | seen])
      if referenced && own, do: Map.merge(referenced, own), else: own || referenced
    else
      own
    end
  end

  def annotations_of(_node, _store, _seen), do: nil

  # A node's title annotation, through the schema it references.
  def title_of(node, store), do: Values.title(annotations_of(node, store))

  # What an enum's options annotation says about one value, keyed by the value, or its JSON text.
  def option_entry(node, value) do
    with options when is_map(options) <- get_in(node, ["annotations", "options"]),
         entry when is_map(entry) <-
           options[if(is_binary(value), do: value, else: Values.stringify(value))] do
      entry
    else
      _ -> nil
    end
  end

  defp put_titles(params, entries) do
    titles = Enum.map(entries, &(is_map(&1) && &1["title"]))

    if titles != [] and Enum.all?(titles, &is_binary/1),
      do: Map.put(params, "titles", titles),
      else: params
  end

  # Schema messages around a field: its own node's, and a referenced schema's root's.
  def own_scopes(node, base, store, scopes, seen \\ [])

  def own_scopes(node, base, store, scopes, seen) when is_map(node) do
    scopes =
      case Values.map(node, "messages") do
        nil -> scopes
        messages -> scopes ++ [{messages, base}]
      end

    case Values.string(node, "schema") do
      key when is_binary(key) ->
        if key in seen,
          do: scopes,
          else: own_scopes(reference_of(node, store), base, store, scopes, [key | seen])

      _ ->
        scopes
    end
  end

  def own_scopes(_node, _base, _store, scopes, _seen), do: scopes

  # The node a reference leads to, through any chain of references.
  def follow_node(node, store, seen \\ [])

  def follow_node(node, store, seen) when is_map(node) do
    case Values.string(node, "schema") do
      nil ->
        node

      key ->
        if key in seen, do: nil, else: follow_node(reference_of(node, store), store, [key | seen])
    end
  end

  def follow_node(_node, _store, _seen), do: nil

  # What a node says of a value: the node a reference leads to, and for one with variants, its
  # shared fields with those of the variant the value says it is. Without a value, the shared
  # fields alone.
  def resolve_node(node, store, value \\ :undefined) do
    resolve_variant(follow_node(node, store), store, value, 0)
  end

  # A variant can have variants of its own, though never more than a value can nest.
  defp resolve_variant(resolved, store, value, depth)
       when is_map(resolved) and depth < @max_reference_depth do
    case Variants.variant_for(resolved, value, store) do
      nil -> resolved
      variant -> resolve_variant(variant, store, value, depth + 1)
    end
  end

  defp resolve_variant(resolved, _store, _value, _depth), do: resolved

  # The kinds of value a branch takes, or nil when the branch alone cannot say.
  defp branch_kinds(node, store) do
    resolved = resolve_node(node, store)

    cond do
      is_nil(resolved) ->
        nil

      Values.list(resolved, "oneOf") ->
        nil

      resolved["type"] not in [nil, "", false] ->
        type = resolved["type"]

        [
          if(type == "integer",
            do: "number",
            else: if(is_binary(type), do: type, else: Values.stringify(type))
          )
        ]

      Map.has_key?(resolved, "const") ->
        [Values.kind_of(resolved["const"])]

      options = Values.list(resolved, "enum") ->
        options |> Enum.map(&Values.kind_of/1) |> Enum.uniq()

      true ->
        nil
    end
  end

  # Whether a node is a oneOf whose every branch is a const, a list of choices like an enum.
  def const_list?(node, store) do
    case Values.list(node, "oneOf") do
      [_ | _] = branches -> Enum.all?(branches, &Values.has?(resolve_node(&1, store), "const"))
      _ -> false
    end
  end

  defp validate_const_list(node, value, run, at) do
    branches = node["oneOf"]
    options = Enum.map(branches, &Values.child(resolve_node(&1, run.store), "const"))

    if Enum.any?(options, &Values.same?(value, &1)) do
      run
    else
      params =
        put_titles(%{"options" => options}, Enum.map(branches, &annotations_of(&1, run.store)))

      report(run, at, "enum", params)
    end
  end

  # The branch each kind selects, or nil when a branch's kinds are unknown or two branches share one.
  defp select_branches(branches, store) do
    branches
    |> Enum.with_index()
    |> Enum.reduce_while(%{}, fn {branch, index}, select ->
      kinds = branch_kinds(branch, store)

      cond do
        is_nil(kinds) -> {:halt, nil}
        Enum.any?(kinds, &Map.has_key?(select, &1)) -> {:halt, nil}
        true -> {:cont, Enum.reduce(kinds, select, &Map.put(&2, &1, index))}
      end
    end)
  end

  # The one branch of a oneOf that takes a value's kind, or :undefined when several do, none
  # does, or a branch cannot say what it takes.
  def sole_branch(node, value, store) do
    kind = Values.kind_of(value)

    Enum.reduce_while(node["oneOf"], :undefined, fn branch, sole ->
      case branch_kinds(branch, store) do
        nil ->
          {:halt, :undefined}

        kinds ->
          cond do
            kind not in kinds -> {:cont, sole}
            sole != :undefined -> {:halt, :undefined}
            true -> {:cont, branch}
          end
      end
    end)
  end

  defp validate_one_of(node, value, run, at) do
    cond do
      const_list?(node, run.store) ->
        validate_const_list(node, value, run, at)

      # Objects told apart by a field: the one the value names judges it, with the shared fields.
      variant = Variants.variant_for(node, value, run.store) ->
        # Made of the node's own, so as clean as they are.
        validate_derived(variant, value, run, at, true)

      true ->
        branches = node["oneOf"]

        # One map from each kind to the branch that takes it, read each time, since a branch's
        # reference can resolve to another schema. It proves the branches disjoint when no kind repeats.
        case select_branches(branches, run.store) do
          nil -> count_matches(node, branches, value, run, at)
          select -> validate_selected(select, branches, value, run, at)
        end
    end
  end

  defp validate_selected(select, branches, value, run, at) do
    # The value's type selects a branch, whose own issues are the ones reported.
    case Map.fetch(select, Values.kind_of(value)) do
      :error -> report(run, at, "oneOf", %{"matches" => 0})
      {:ok, selected} -> validate_node(Enum.at(branches, selected), value, run, at)
    end
  end

  defp count_matches(node, branches, value, run, at) do
    {run, matches, taken} =
      Enum.reduce(branches, {run, 0, nil}, fn branch, {run, matches, taken} ->
        {failed, read, run} = try_branch(branch, value, run, at)

        if failed,
          do: {run, matches, taken},
          else: {run, matches + 1, {branch, read}}
      end)

    cond do
      matches != 1 ->
        report(run, at, "oneOf", %{"matches" => matches})

      run.reading != nil ->
        {branch, read} = taken
        %{run | reading: Reading.took(run.reading, node, value, branch, read)}

      true ->
        run
    end
  end

  # Whether a branch fails a value, and the value as it read it. Branches that lead to the same
  # schema again, as a filter's or a tree's do, try what is inside the value once for each branch
  # around it, twice as often with every level, so inside a reference a map or a list is tried once
  # by each branch at a path, and answers the same from then on. A value has no identity, and a
  # branch around this one can read it otherwise, so it is compared, as is what is beside it where
  # the branch can read that.
  defp try_branch(branch, value, %{depth: depth} = run, at)
       when depth > 0 and (is_map(value) or is_list(value)) do
    around = if looks_beside?(branch, run.store, 0), do: at.around
    # A reference followed at this very value is one the branch cannot come back to.
    followed = Enum.take_while(run.following, fn {_reference, level} -> level == at.depth end)
    kept = Map.get(run.trials, at.path, [])

    known =
      Enum.find(kept, fn {tried, held, beside, deep, before, _failed, _read} ->
        tried === branch and held === value and beside === around and deep == depth and
          before === followed
      end)

    case known do
      {_, _, _, _, _, failed, read} ->
        {failed, read, run}

      nil ->
        {failed, read, run} = judge_branch(branch, value, run, at)
        entry = {branch, value, around, depth, followed, failed, read}
        kept = [entry | Map.get(run.trials, at.path, [])]
        {failed, read, %{run | trials: Map.put(run.trials, at.path, kept)}}
    end
  end

  defp try_branch(branch, value, run, at), do: judge_branch(branch, value, run, at)

  defp judge_branch(branch, value, run, at) do
    # Each branch can exclude, trim or leave blank other fields than the next.
    {read, reading} = read_for_branch(run, branch, value)
    trial = %{run | issues: [], trial: true, failed: false, shapes: [], reading: reading}
    trial = validate_node(branch, read, trial, at)
    {trial.failed, read, %{run | reading: trial.reading, trials: trial.trials}}
  end

  # Whether a branch can read what is beside its value, as a limit looked up by a field there
  # does. A list's items sit beside what the list does.
  defp looks_beside?(branch, store, depth) do
    case resolve_node(branch, store) do
      nil ->
        false

      node ->
        Map.has_key?(node, "oneOf") or Map.has_key?(node, "mutations") or
          Keywords.read_keywords(node) != [] or
          (Map.has_key?(node, "items") and
             (depth >= @max_reference_depth or looks_beside?(node["items"], store, depth + 1)))
    end
  end

  defp read_for_branch(%{reading: nil}, _branch, value), do: {value, nil}

  defp read_for_branch(%{reading: reading}, branch, value),
    do: Reading.read(reading, branch, value)

  defp validate_string(node, value, run, at) do
    format = :maps.get("format", node, :undefined)

    run =
      if format != :undefined and not matches_format?(format, value),
        do: report(run, at, "format", %{"format" => format}),
        else: run

    min_length = number_at(node, "minLength")
    max_length = number_at(node, "maxLength")

    # Code points lie between a quarter of the bytes, rounded up, and all of them, so they are
    # counted only when that does not settle both limits.
    bytes = byte_size(value)

    length =
      if (is_number(min_length) and min_length > div(bytes + 3, 4)) or
           (is_number(max_length) and max_length < bytes),
         do: Values.length_of(value)

    run =
      if is_integer(length) and is_number(min_length) and length < min_length,
        do: report(run, at, "minLength", %{"minLength" => min_length, "length" => length}),
        else: run

    run =
      if is_integer(length) and is_number(max_length) and length > max_length,
        do: report(run, at, "maxLength", %{"maxLength" => max_length, "length" => length}),
        else: run

    case text_at(node, "pattern") do
      nil ->
        run

      source ->
        case Patterns.compile(source, run.store.table) do
          # A pattern :re cannot compile fails closed, since no value can be shown to match it.
          nil ->
            Store.unsupported_pattern(run.store, source)
            report(run, at, "pattern", %{"pattern" => source})

          regex ->
            if Patterns.match?(regex, value),
              do: run,
              else: report(run, at, "pattern", %{"pattern" => source})
        end
    end
  end

  # What each format accepts, the text Featurevisor's own operators compare. Any other shape of
  # text is a project's pattern. A format this release does not read is unsupported, so one
  # that gets here is a format.
  defp matches_format?("date-time", text), do: Featurevisor.portable_timestamp(text) != nil

  # A day that exists, in the years timestamps cover.
  defp matches_format?("date", text),
    do: byte_size(text) == 10 and Featurevisor.portable_timestamp(text <> "T00:00:00Z") != nil

  defp matches_format?("semver", text), do: Featurevisor.valid_version?(text)
  defp matches_format?(_format, _text), do: true

  defp validate_number(node, value, run, at) do
    number = Values.binary64(value)

    run
    |> limit(node, "minimum", number, value, at)
    |> limit(node, "maximum", number, value, at)
    |> limit(node, "exclusiveMinimum", number, value, at)
    |> limit(node, "exclusiveMaximum", number, value, at)
    |> multiple_of(node, number, value, at)
  end

  defp limit(run, node, keyword, number, value, at) do
    case :maps.get(keyword, node, nil) do
      bound when is_number(bound) ->
        if beyond?(keyword, number, Values.binary64(bound)),
          do: report(run, at, keyword, %{keyword => bound, "value" => value}),
          else: run

      _ ->
        run
    end
  end

  defp beyond?("minimum", number, bound), do: number < bound
  defp beyond?("maximum", number, bound), do: number > bound
  defp beyond?("exclusiveMinimum", number, bound), do: number <= bound
  defp beyond?("exclusiveMaximum", number, bound), do: number >= bound

  defp multiple_of(run, node, number, value, at) do
    case get(node, "multipleOf") do
      step when is_number(step) ->
        if multiple?(number, Values.binary64(step)),
          do: run,
          else: report(run, at, "multipleOf", %{"multipleOf" => step, "value" => value})

      _ ->
        run
    end
  end

  # Whether dividing leaves no remainder, as two doubles divide, which is exact for integers
  # up to 2^53. A step of 0 divides nothing.
  defp multiple?(_number, step) when step == 0, do: false

  defp multiple?(number, step) do
    :math.fmod(number * 1.0, step * 1.0) == 0
  rescue
    ArithmeticError -> false
  end

  defp validate_array(node, value, run, at) do
    count = length(value)
    min_items = number_at(node, "minItems")
    max_items = number_at(node, "maxItems")

    run =
      if min_items && count < min_items,
        do: report(run, at, "minItems", %{"minItems" => min_items, "count" => count}),
        else: run

    run =
      if max_items && count > max_items,
        do: report(run, at, "maxItems", %{"maxItems" => max_items, "count" => count}),
        else: run

    run =
      if get(node, "uniqueItems") == true do
        case repeated_at(value) do
          nil -> run
          index -> report(run, at, "uniqueItems", %{"index" => index})
        end
      else
        run
      end

    validate_items(value, :maps.find("items", node), 0, run, at)
  end

  defp validate_items([], _items, _index, run, _at), do: run

  defp validate_items([item | rest], items, index, run, at) do
    position = child_position(at, index, "[]", at.around)

    # An item without a title of its own takes its list's, the nearest list's where lists nest.
    position =
      case items do
        {:ok, node} when is_map(node) ->
          if at.lookup.title != nil and title_of(node, run.store) == nil,
            do: %{position | lookup: %{position.lookup | title: at.lookup.title}},
            else: position

        _ ->
          if at.lookup.title != nil,
            do: %{position | lookup: %{position.lookup | title: at.lookup.title}},
            else: position
      end

    run =
      case items do
        {:ok, node} ->
          validate_node(node, item, run, position)

        # An array without items holds strings only.
        :error when not is_binary(item) ->
          report(run, position, "type", %{"type" => "string", "received" => Values.kind_of(item)})

        :error ->
          run
      end

    validate_items(rest, items, index + 1, run, at)
  end

  # The index of the first item that repeats an earlier one, or nil, in one pass over the list
  # by each item's canonical text, since the list's length is the sender's to choose.
  defp repeated_at(list) do
    list
    |> Enum.reduce_while({MapSet.new(), 0}, fn item, {seen, index} ->
      text = Values.text_of(item)

      if MapSet.member?(seen, text),
        do: {:halt, index},
        else: {:cont, {MapSet.put(seen, text), index + 1}}
    end)
    |> case do
      index when is_integer(index) -> index
      _ -> nil
    end
  end

  # A missing key's issue is at the key, worded by the messages for that field, with its title.
  def report_missing(run, path, key, %{mpath: mpath, scopes: scopes}, field, dependent_on \\ nil) do
    scopes = own_scopes(field, length(mpath), run.store, scopes)
    found = Messages.lookup(mpath, scopes, title_of(field, run.store))
    report(run, position(path, found), "required", missing_params(key, dependent_on))
  end

  # The params of a missing key's issue, naming the key that asks for it when another does.
  def missing_params(key, nil), do: %{"key" => key}
  def missing_params(key, dependent_on), do: %{"key" => key, "dependentOn" => dependent_on}

  # The keys an object requires for a value, in order, each with the key that asks for it, or
  # nil for one `required` lists: those, then for each key of dependentRequired the value has,
  # the ones it brings. Each comes once, and a key whose value is undefined is not there.
  def required_keys(node, value) do
    listed =
      case Map.get(node, "required") do
        keys when is_list(keys) ->
          keys
          |> Enum.reduce([], fn key, listed ->
            if is_binary(key) and not List.keymember?(listed, key, 0),
              do: [{key, nil} | listed],
              else: listed
          end)
          |> Enum.reverse()

        _ ->
          []
      end

    case Map.get(node, "dependentRequired") do
      dependent when is_map(dependent) ->
        # In name order, so a key two others bring names the same one in every SDK.
        dependent
        |> Map.keys()
        |> Enum.sort()
        |> Enum.reduce(listed, fn trigger, keys ->
          brings = dependent[trigger]

          if is_list(brings) and Values.own(value, trigger) != :undefined do
            Enum.reduce(brings, keys, fn key, keys ->
              if is_binary(key) and not List.keymember?(keys, key, 0),
                do: keys ++ [{key, trigger}],
                else: keys
            end)
          else
            keys
          end
        end)

      _ ->
        listed
    end
  end

  defp validate_object(node, value, run, at) do
    properties = map_at(node, "properties")
    additional = :maps.get("additionalProperties", node, :absent)

    # Each key the object requires must be there, whatever properties holds. A list of required
    # keys that are all there, which is the usual, needs nothing worked out.
    run =
      if all_present?(node, value),
        do: run,
        else: report_required(node, value, run, at, properties)

    :maps.fold(
      fn key, child, run ->
        validate_field(key, child, run, at, node, value, properties, additional)
      end,
      run,
      value
    )
  end

  defp all_present?(node, value) do
    case node do
      %{"dependentRequired" => _} -> false
      %{"required" => keys} when is_list(keys) -> all_keys?(keys, value)
      %{"required" => _} -> false
      _ -> true
    end
  end

  defp all_keys?([], _value), do: true

  defp all_keys?([key | rest], value),
    do: :erlang.is_map_key(key, value) and all_keys?(rest, value)

  defp report_required(node, value, run, at, properties) do
    node
    |> required_keys(value)
    |> Enum.reduce(run, fn {key, dependent_on}, run ->
      field = Values.child(properties, key)

      # What does not apply is never asked for.
      if Map.has_key?(value, key) or Values.child(field, "excluded") == true do
        run
      else
        found = written_lookup(at)
        found = %{found | mpath: found.mpath ++ [key]}
        report_missing(run, written(at) ++ [key], key, found, field, dependent_on)
      end
    end)
  end

  defp validate_field(key, child, run, at, _node, value, properties, additional) do
    case properties && :maps.find(key, properties) do
      {:ok, field} ->
        validate_node(field, child, run, child_position(at, key, key, value))

      _ ->
        validate_extra(key, child, run, at, value, properties, additional)
    end
  end

  defp validate_extra(key, child, run, at, value, properties, additional) do
    cond do
      additional == true ->
        run

      is_map(additional) ->
        validate_node(additional, child, run, child_position(at, key, "*", value))

      # Anything but true or a schema, false included, takes no key beyond properties.
      properties || additional != :absent ->
        # An extra key has no field of its own, so the object that rejects it words its issue, without a title.
        report(
          run,
          position(written(at) ++ [key], untitled(at)),
          "additionalProperties",
          %{"key" => key}
        )

      not Values.primitive?(child) ->
        # Without properties or additionalProperties, an object is flat.
        params = %{"type" => "primitive", "received" => Values.kind_of(child)}
        report(run, position(written(at) ++ [key], untitled(at)), "type", params)

      true ->
        run
    end
  end

  defp type_matches?("string", value), do: is_binary(value)
  defp type_matches?("integer", value), do: Values.integer?(value)
  defp type_matches?("number", value), do: is_number(value)
  defp type_matches?("boolean", value), do: is_boolean(value)
  defp type_matches?("array", value), do: is_list(value)
  defp type_matches?("object", value), do: is_map(value)
  # A type nobody knows fails every value.
  defp type_matches?(_type, _value), do: false

  defp validate_rules(node, value, run, at, reads) do
    cond do
      is_binary(reference = get(node, "schema")) ->
        validate_reference(node, reference, value, run, at)

      is_list(get(node, "oneOf")) ->
        validate_one_of(node, value, run, at)

      :erlang.is_map_key("const", node) ->
        # A listed timestamp must still be one, so its typed rules run after the value matches.
        cond do
          not Values.same?(value, get(node, "const")) ->
            report(run, at, "const", %{"const" => get(node, "const")})

          :erlang.is_map_key("format", node) ->
            validate_typed(node, value, run, at)

          true ->
            run
        end

      reads != [] ->
        validate_read(node, reads, value, run, at)

      is_list(options = get(node, "enum")) ->
        validate_listed(node, options, value, run, at)

      true ->
        validate_typed(node, value, run, at)
    end
  end

  defp validate_listed(node, options, value, run, at) do
    cond do
      # The exact term is found by a scan in C, and the deep comparison, which also reads 1 as
      # 1.0, runs only for a value that is not found, before an issue is worded.
      not (:lists.member(value, options) or Enum.any?(options, &Values.same?(value, &1))) ->
        params = put_titles(%{"options" => options}, Enum.map(options, &option_entry(node, &1)))
        report(run, at, "enum", params)

      :erlang.is_map_key("format", node) ->
        validate_typed(node, value, run, at)

      true ->
        run
    end
  end

  # A node whose limits or choices read their value: the keywords are answered in the
  # schema's evaluation, and the node judges the value with what they gave. A value no
  # keyword can use, or none a keyword says what to do without, fails the value closed.
  defp validate_read(node, names, value, run, at) do
    %{rules: rules, problem: problem, skipped: skipped} =
      Keywords.resolve_keywords(node, names, run.read, at.around)

    if problem do
      Store.read_failed(run.store, problem.code, run.schema, problem.keyword, problem.read)
      report(run, at, "refineError", %{})
    else
      for {keyword, read} <- Enum.reverse(skipped),
          do: Store.read_skipped(run.store, run.schema, keyword, read)

      case rules["enum"] do
        options when is_list(options) -> validate_listed(node, options, value, run, at)
        _ -> validate_typed(rules, value, run, at)
      end
    end
  end

  # A walk only goes deeper into the value, so a reference to a schema already being followed
  # at the same depth is the same value, and fails at once, rather than after as many steps as
  # its branches multiply to.
  defp validate_reference(node, reference, value, run, at) do
    level = {reference, at.depth}

    if run.depth >= @max_reference_depth or level in run.following do
      Store.reference_too_deep(run.store, run.schema)
      report(run, at, "refineError", %{})
    else
      case reference_of(node, run.store) do
        nil ->
          report(run, at, "schemaNotFound", %{"schema" => reference})

        target ->
          run = %{run | depth: run.depth + 1, following: [level | run.following]}
          run = validate_node(target, value, run, at)
          %{run | depth: run.depth - 1, following: tl(run.following)}
      end
    end
  end

  # A node made at run time, with every node under it, which is as clean as the nodes it was
  # made of unless said otherwise.
  defp validate_derived(node, value, %{clean: true} = run, at, clean) do
    if clean,
      do: validate_node(node, value, run, at),
      else: %{validate_node(node, value, %{run | clean: false}, at) | clean: true}
  end

  defp validate_derived(node, value, run, at, _clean), do: validate_node(node, value, run, at)

  # Whether the mutations that matched change a node only as a delivered node may be: one flag, a
  # limit, a number or a list of required keys, which no one needs to look at again.
  defp safe?(node, matched) do
    Enum.all?(matched, fn index ->
      operations = Values.list(Enum.at(node["mutations"], index), "operations") || []
      Enum.all?(operations, &safe_operation?/1)
    end)
  end

  @numbers ~w(minimum maximum exclusiveMinimum exclusiveMaximum multipleOf minLength maxLength minItems maxItems)

  defp safe_operation?(%{"op" => "remove", "path" => path}) when is_list(path), do: true

  defp safe_operation?(%{"path" => path, "value" => value}) when is_list(path) do
    case List.last(path) do
      "required" -> is_list(value) or is_binary(value)
      keyword when keyword in ["excluded", "trim"] -> is_boolean(value)
      "blank" -> value in ["absent", "value"]
      keyword when keyword in @numbers -> is_number(value)
      _ -> false
    end
  end

  defp safe_operation?(_operation), do: false

  # Whether a delivered node holds nothing this release cannot read, and no keyword that reads.
  def clean_node?(node, store),
    do: inspect_node(node) == {:ok, []} and Store.unsupported_conditions(store, node) == nil

  # A node's rules by its type: the type itself, then the keywords that type takes.
  defp validate_typed(node, value, run, at) do
    type = get(node, "type")

    cond do
      :erlang.is_map_key("type", node) and not type_matches?(type, value) ->
        report(run, at, "type", %{"type" => type, "received" => Values.kind_of(value)})

      # With a type, only its own keywords can apply.
      is_binary(value) and type in [nil, "string"] ->
        validate_string(node, value, run, at)

      is_number(value) and type in [nil, "integer", "number"] ->
        validate_number(node, value, run, at)

      is_list(value) and type in [nil, "array"] ->
        validate_array(node, value, run, at)

      is_map(value) and type in [nil, "object"] ->
        validate_object(node, value, run, at)

      true ->
        run
    end
  end

  # The value at a dot path inside a value, for input leaves: {:ok, value}, or :error when absent.
  def read_input(value, path) do
    case Keywords.read_input(value, path) do
      :undefined -> :error
      found -> {:ok, found}
    end
  end

  def input_reader(value), do: fn path -> read_input(value, path) end

  # Stands for a branch of a oneOf in a rule's path, since a value says which one it is, and a path does not.
  @any_branch :any_branch

  # The first branch of a node's oneOf written in place that passes a test.
  defp branch_with(node, test) do
    case Values.list(node, "oneOf") do
      nil -> nil
      branches -> Enum.find(branches, test)
    end
  end

  # Where the rule an issue reports sits in a node's rules, such as
  # properties.taxId.pattern, and whether the walk reached it, which it does
  # not through a reference.
  defp rule_of(rules, path, code, params, store) do
    # A missing or an extra key is a rule of the object around it.
    steps = if code in ["required", "additionalProperties"], do: Enum.drop(path, -1), else: path

    walked =
      Enum.reduce_while(steps, {[], rules}, fn step, {at, current} ->
        properties = Values.map(current, "properties")

        cond do
          is_binary(step) and is_map(properties) and Map.has_key?(properties, step) ->
            {:cont, {at ++ ["properties", step], properties[step]}}

          is_integer(step) and is_map(Values.map(current, "items")) ->
            {:cont, {at ++ ["items"], current["items"]}}

          is_map(Values.map(current, "additionalProperties")) ->
            {:cont, {at ++ ["additionalProperties"], current["additionalProperties"]}}

          true ->
            case branch_with(current, fn each ->
                   Values.child(Values.map(each, "properties"), to_string(step)) != nil
                 end) do
              nil ->
                {:halt, {:unreached, at}}

              branch ->
                {:cont,
                 {at ++ ["oneOf", @any_branch, "properties", step],
                  branch["properties"][to_string(step)]}}
            end
        end
      end)

    case walked do
      {:unreached, at} ->
        {at, false}

      # A reference's rules are the schema's it leads to, where a change to this use names itself.
      {at, %{"schema" => schema}} when is_binary(schema) ->
        {at, false}

      {at, current} ->
        rule = rule_at(at, current, path, code, params, store)
        {rule, not (code == "required" and List.last(rule) == @any_branch)}
    end
  end

  defp rule_at(at, current, _path, "required", params, store) do
    key = params["key"]

    list =
      case params["dependentOn"] do
        nil -> ["required"]
        trigger -> ["dependentRequired", trigger]
      end

    asks = fn node ->
      keys = Enum.reduce(list, node, &Values.child(&2, &1))
      is_list(keys) and key in keys
    end

    node = if is_map(current), do: current, else: %{}

    cond do
      # Which variant it is, is always asked for, and a variant can ask for its own fields.
      # so only a change to which branches there are is about it, never one inside a branch.
      match?(%{key: ^key}, Variants.variants_of(node, store)) -> at ++ ["oneOf", @any_branch]
      not asks.(node) and branch_with(node, asks) != nil -> at ++ ["oneOf", @any_branch | list]
      true -> at ++ list
    end
  end

  # The rule of a list of consts' enum issue is its oneOf, so a mutation that changes, adds or
  # removes a branch is named.
  defp rule_at(at, %{"oneOf" => branches} = current, _path, "enum", _params, _store)
       when is_list(branches) and not is_map_key(current, "enum"),
       do: at ++ ["oneOf"]

  defp rule_at(at, _current, path, "additionalProperties", _params, _store),
    do: at ++ ["properties", List.last(path)]

  defp rule_at(at, _current, _path, code, _params, _store), do: at ++ [code]

  # Whether an operation that reaches what an object requires has to do with the key an issue
  # is about: one that adds a key to the list, or takes one out, is about that key alone, while
  # one that sets the list is about all of it.
  # A change to which branches there are is about the field that tells them apart, whatever it does.
  defp asks_for?(operation, rule, %{code: "required"} = issue) when is_list(rule) do
    if List.last(rule) == @any_branch, do: true, else: asks_for_own?(operation, rule, issue)
  end

  defp asks_for?(operation, rule, issue), do: asks_for_own?(operation, rule, issue)

  defp asks_for_own?(%{"own" => own}, _rule, %{code: "required", params: params}),
    do: Map.get(params, "dependentOn", params["key"]) in own

  defp asks_for_own?(%{"op" => op, "path" => path} = operation, rule, %{
         code: "required",
         params: params
       }),
       do: length(path) < length(rule) or op == "set" or operation["value"] == params["key"]

  defp asks_for_own?(_operation, _rule, _issue), do: true

  # Whether an operation's path reaches a rule, as a prefix of it or, when the rule was reached, beyond it.
  defp reaches?(operation, rule, whole) do
    # A selector picks an item by its fields, as any item can.
    Enum.zip(operation, rule)
    |> Enum.all?(fn {part, step} -> is_map(part) or step == @any_branch or part == step end) and
      (length(operation) <= length(rule) or whole)
  end

  def mutations?(node), do: match?([_ | _], list_at(node, "mutations"))

  @matched_key {__MODULE__, :matched}
  @max_matched 32

  # Which of a node's mutations match the value at it, as a list of indexes. Reading a value and
  # judging it ask for the same node and value, so what was answered is kept, a few entries, for
  # the evaluation in this process that asked, and forgotten with `forget_matched/0`.
  def matching_mutations(node, value, match) do
    remembered = Process.get(@matched_key, [])

    case Enum.find(remembered, fn {m, n, v, _matched} ->
           m === match and n === node and v === value
         end) do
      {_m, _n, _v, matched} ->
        matched

      nil ->
        matched = match_mutations(node, value, match)

        Process.put(
          @matched_key,
          Enum.take([{match, node, value, matched} | remembered], @max_matched)
        )

        matched
    end
  end

  @doc false
  def forget_matched, do: Process.delete(@matched_key)

  defp match_mutations(node, value, match) do
    # input reads the value at this node, so a mutation in address reads the address's own fields.
    reader = input_reader(value)

    node["mutations"]
    |> Enum.with_index()
    |> Enum.filter(fn {mutation, _index} ->
      match.(Values.child(mutation, "conditions"), reader)
    end)
    |> Enum.map(fn {_mutation, index} -> index end)
  end

  # How much of an operation's path leads to a reference that the rest goes on past, or nil.
  def past_reference(rules, path), do: past_reference(rules, path, 0, path)

  defp past_reference(_node, [], _index, _path), do: nil

  defp past_reference(node, [part | rest], index, path) do
    cond do
      is_map(node) and is_binary(node["schema"]) and part not in @beside_reference ->
        Enum.take(path, index)

      part == "properties" ->
        field = Values.child(Values.child(node, part), key_of(List.first(rest)))
        past_reference(field, Enum.drop(rest, 1), index + 2, path)

      part in ["items", "additionalProperties"] ->
        past_reference(Values.child(node, part), rest, index + 1, path)

      part == "oneOf" ->
        branches = Values.child(node, part)

        branch =
          with [position | _] <- rest, true <- is_list(branches), true <- is_integer(position) do
            Enum.at(branches, position)
          else
            _ -> nil
          end

        past_reference(branch, Enum.drop(rest, 1), index + 2, path)

      true ->
        nil
    end
  end

  defp key_of(part) when is_binary(part), do: part
  defp key_of(part) when is_integer(part), do: Integer.to_string(part)
  defp key_of(_part), do: nil

  # The value a path of keys and indexes leads to in a node's rules, or nil.
  defp value_at(rules, path) do
    Enum.reduce_while(path, rules, fn part, current ->
      cond do
        is_list(current) and is_integer(part) -> {:cont, Enum.at(current, part)}
        is_binary(part) -> {:cont, Values.child(current, part)}
        true -> {:halt, nil}
      end
    end)
  end

  # The operations the SDK knows, whose paths must reach what they change. The SDK refuses any other.
  @operations ~w(set append appendUnique removeValue prepend before after remove)

  # What one part of an operation's path reaches in a node's rules, or :undefined for nothing.
  defp reached_by(current, part) when is_list(current) do
    case part do
      index when is_integer(index) and index >= 0 ->
        Enum.at(current, index, :undefined)

      %{"select" => %{"property" => property, "values" => values}}
      when is_binary(property) and is_list(values) ->
        Enum.find(current, :undefined, fn item ->
          is_map(item) and Map.has_key?(item, property) and item[property] in values
        end)

      _ ->
        :undefined
    end
  end

  defp reached_by(current, part) when is_map(current) and is_binary(part),
    do: Map.get(current, part, :undefined)

  defp reached_by(_current, _part), do: :undefined

  # Whether an operation's path reaches what it changes, as lint requires: every part must be
  # there, but for a `set` that adds a key to an object, or an item at a list's end. The SDK
  # applies variables' operations that reach nothing as if they did, and a schema's mutation
  # that does is from a datafile lint never checked, which fails closed.
  defp operation_reaches?(rules, %{"op" => op, "path" => path}),
    do: reaches_by?(rules, path, op)

  defp reaches_by?(_current, [], _op), do: true

  defp reaches_by?(current, [part | rest], op) do
    case reached_by(current, part) do
      # Nothing is there: only the last part of a `set` can add it, to an object or at a list's end.
      :undefined ->
        rest == [] and op == "set" and
          if(is_list(current),
            do: part == length(current),
            else: is_map(current) and is_binary(part)
          )

      next ->
        reaches_by?(next, rest, op)
    end
  end

  # Applies one mutation's operations in order, as the SDK does, each of which must reach what it
  # changes. A change past a reference stays with the reference instead, since the schema it
  # leads to belongs to every other use too, and can change on its own. There it must reach what
  # it changes too.
  defp apply_mutation(rules, mutation) do
    case mutation["operations"] do
      operations when is_list(operations) ->
        Enum.reduce(operations, rules, &apply_past(&2, &1, mutation))

      other ->
        Featurevisor.apply_variable_operations(rules, other)
    end
  end

  defp apply_past(rules, operation, mutation) do
    owner = if is_map(operation), do: past_reference(rules, operation["path"])
    checked = is_map(operation) and operation["op"] in @operations and is_list(operation["path"])

    if owner == nil and checked and not operation_reaches?(rules, operation),
      do:
        raise(
          ArgumentError,
          "Mutation #{inspect(mutation["key"])} cannot apply #{operation["op"]} at " <>
            "#{inspect(operation["path"])}, which reaches nothing"
        )

    case owner do
      nil ->
        Featurevisor.apply_variable_operations(rules, [operation])

      owner ->
        reference = value_at(rules, owner)
        change = Map.put(operation, "path", Enum.drop(operation["path"], length(owner)))
        before = if is_list(reference[@overrides]), do: reference[@overrides], else: []
        use = %{"key" => mutation["key"], "conditions" => "*", "operations" => [change]}
        value = Map.put(reference, @overrides, before ++ [use])

        if owner == [],
          do: value,
          else:
            Featurevisor.apply_variable_operations(rules, [
              %{"op" => "set", "path" => owner, "value" => value}
            ])
    end
  end

  # A node's rules with the mutations at some indexes applied in order, without mutations.
  def mutated_rules(node, matched) do
    rules =
      Enum.reduce(matched, Map.delete(node, "mutations"), fn index, rules ->
        apply_mutation(rules, Enum.at(node["mutations"], index))
      end)

    if is_map(rules),
      do: rules,
      else: raise(ArgumentError, "Mutations of a schema node must keep it an object")
  end

  # A node whose rules change under conditions: each value is validated
  # against the node with every mutation whose conditions match applied, in
  # order. An issue whose rule a matching mutation set or changed names the last such mutation.
  defp validate_mutations(node, value, run, at) do
    matched = matching_mutations(node, value, run.match)

    case safely_mutate(node, matched) do
      {:error, error} ->
        # Operations the interpreter refuses fail closed: no value can be shown to meet rules nobody can read.
        Store.mutation_failed(run.store, run.schema, error)
        report(run, at, "refineError", %{})

      {:ok, rules} ->
        # What the node reports is gathered on its own, so naming it costs what it reports, not
        # what every node before it did.
        earlier = run.issues
        run = validate_derived(rules, value, %{run | issues: []}, at, safe?(node, matched))

        fresh =
          if matched == [],
            do: run.issues,
            else: Enum.map(run.issues, &attribute(&1, node, rules, matched, at, run.store))

        %{run | issues: fresh ++ earlier}
    end
  end

  defp safely_mutate(node, matched) do
    {:ok, mutated_rules(node, matched)}
  rescue
    error -> {:error, error}
  end

  # A mutation inside the node applies last, so its claim stands.
  defp attribute(%Issue{mutation: mutation} = issue, _node, _rules, _matched, _at, _store)
       when is_binary(mutation), do: issue

  defp attribute(issue, node, rules, matched, at, store) do
    # An issue entry's issue sits at its own path, so the mutation is one that changed issues.
    {rule, whole} =
      if issue.code == "refine",
        do: {nil, false},
        else: rule_of(rules, Enum.drop(issue.path, at.depth), issue.code, issue.params, store)

    claimed =
      matched
      |> Enum.reverse()
      |> Enum.find(fn index ->
        operations = Values.list(Enum.at(node["mutations"], index), "operations") || []

        Enum.any?(operations, fn operation ->
          path = Values.list(operation, "path") || []

          if issue.code == "refine",
            do: "issues" in path,
            else: reaches?(path, rule, whole) and asks_for?(operation, rule, issue)
        end)
      end)

    case claimed && Values.string(Enum.at(node["mutations"], claimed), "key") do
      nil -> issue
      key -> %{issue | mutation: key}
    end
  end

  # What an entry's params say for its message: each literal as written, and each read
  # answered, an input from the value at the entry's node. One with no value is left out, so
  # the message fills it with nothing.
  defp entry_params(params, value, read) do
    params
    |> Map.drop(["refine", "title"])
    |> Enum.reduce(%{}, fn {name, param}, resolved ->
      found = if is_map(param), do: Keywords.read_source(param, read, value), else: param
      if found == :undefined, do: resolved, else: Map.put(resolved, name, found)
    end)
  end

  # An object's issues: after its own rules, each entry whose conditions match
  # reports its issue at its path, with that field's title and the messages
  # around it. An entry waits while an issue of shape sits at or inside its
  # path, or anywhere in the object for an entry without one, as a check in code
  # does, or at or inside a field its conditions read.
  defp validate_issues(node, value, run, at, reads) do
    before = length(run.shapes)
    run = validate_rules(node, value, run, at, reads)

    if is_map(value) and not (run.entries_above != nil and at.depth >= run.entries_above) do
      depth = at.depth

      found =
        run.shapes
        |> Enum.take(length(run.shapes) - before)
        |> Enum.map(
          &(&1
            |> Enum.reverse()
            |> Enum.drop(depth)
            |> Enum.map(fn part -> to_string(part) end))
        )

      reader = input_reader(value)

      Enum.reduce(node["issues"], run, fn entry, run ->
        if is_map(entry) do
          parts = split_path(entry["path"])

          if not waits?(entry, parts, found) and run.match.(entry["conditions"], reader) and
               not excluded?(run, node, parts, value),
             do: report_issue_entry(node, entry, parts, value, run, at),
             else: run
        else
          run
        end
      end)
    else
      run
    end
  end

  defp excluded?(%{reading: nil}, _node, _parts, _value), do: false

  defp excluded?(%{reading: reading}, node, parts, value),
    do: Reading.excludes?(reading, node, parts, value)

  defp split_path(path) when is_binary(path) and path != "", do: String.split(path, ".")
  defp split_path(_path), do: []

  # Whether an issue of shape sits at or inside the entry's path, or anywhere
  # without one, or at or inside a field its conditions read.
  defp waits?(entry, own, found) do
    reads = entry["conditions"] |> Views.inputs_of() |> Enum.map(&String.split(&1, "."))

    Enum.any?(found, fn path -> Enum.any?([own | reads], &Paths.at_or_inside?(path, &1)) end)
  end

  defp report_issue_entry(node, entry, parts, value, run, at) do
    {field, _held, scopes} =
      parts
      |> Enum.with_index()
      |> Enum.reduce({node, value, at.lookup.scopes}, fn {part, index}, {field, held, scopes} ->
        properties = Values.map(resolve_node(field, run.store, held), "properties")
        field = Values.child(properties, part)

        {field, Values.child(held, part),
         own_scopes(field, length(at.lookup.mpath) + index + 1, run.store, scopes)}
      end)

    title = if parts == [], do: at.lookup.title, else: title_of(field, run.store)
    own = if is_binary(entry["message"]), do: entry["message"]
    found = Messages.lookup(Enum.reverse(at.lookup.mpath) ++ parts, scopes, title, own)

    # The entry's own params, read only now that it reports, never over refine or title.
    params =
      case Values.map(entry, "params") do
        nil -> %{}
        params -> entry_params(params, value, run.read)
      end

    report(
      run,
      position(written(at) ++ parts, found),
      "refine",
      Map.put(params, "refine", entry["key"])
    )
  end

  # What a delivered node holds that this release cannot read, in one pass over its keys:
  # {:unsupported, keyword, format} for a key, a shape or a format it does not read, or
  # {:ok, names} with the keywords that read their value.
  defp inspect_node(node) do
    {found, names, format} = :maps.fold(&inspect_key/3, {nil, [], :undefined}, node)

    unsupported = found || (names != [] && Keywords.unsupported_read(node))

    cond do
      unsupported ->
        {:unsupported, unsupported, nil}

      format != :undefined and format not in ["date-time", "date", "semver"] ->
        {:unsupported, "format", format}

      true ->
        {:ok, names}
    end
  end

  # One clause a key, so a node is read in one pass at the cost of a jump. Keys that hold a
  # node or text and say nothing more.
  for key <-
        ~w(schema const items properties additionalProperties messages annotations hash) ++
          [@overrides, "\u0000unchosen"] do
    defp inspect_key(unquote(key), _value, found), do: found
  end

  # Keywords that hold no map.
  for key <- @fixed do
    defp inspect_key(unquote(key), value, {nil, names, format}),
      do: {if(is_map(value), do: unquote(key)), names, format}
  end

  # Keywords that hold a list, so anything else in one is from a newer release, such as a read.
  for key <- @list_keywords do
    defp inspect_key(unquote(key), value, {nil, names, format}),
      do: {if(is_list(value), do: nil, else: unquote(key)), names, format}
  end

  # Keywords that read their value hold a map.
  for key <- Keywords.read_keywords_names() do
    defp inspect_key(unquote(key), value, {nil, names, format}),
      do: {nil, if(is_map(value), do: [unquote(key) | names], else: names), format}
  end

  defp inspect_key("format", value, {nil, names, _format}), do: {nil, names, value}

  # The keywords that say how a field is read hold the values this release names, and
  # dependentRequired a list for each key.
  defp inspect_key("excluded", value, {nil, names, format}),
    do: {if(is_boolean(value), do: nil, else: "excluded"), names, format}

  defp inspect_key("trim", value, {nil, names, format}),
    do: {if(is_boolean(value), do: nil, else: "trim"), names, format}

  defp inspect_key("blank", value, {nil, names, format}),
    do: {if(value in ["absent", "value"], do: nil, else: "blank"), names, format}

  defp inspect_key("dependentRequired", value, {nil, names, format}) do
    ok = is_map(value) and Enum.all?(value, fn {_key, each} -> is_list(each) end)
    {if(ok, do: nil, else: "dependentRequired"), names, format}
  end

  # Any other key is a keyword from a newer release.
  defp inspect_key(key, _value, {nil, names, format}), do: {key, names, format}
  defp inspect_key(_key, _value, found), do: found

  defp fail_closed(keyword, format, run, at) do
    Store.keyword_unsupported(run.store, run.schema, keyword, format)
    report(run, at, "refineError", %{})
  end

  # Validates a value against a node, with its messages and title in scope.
  def validate_node(@any_value, _value, run, _at), do: run

  def validate_node(node, value, run, at) when is_map(node) do
    # A keyword from a newer release fails the node closed, rather than letting through what its rule would refuse.
    case if(run.clean, do: {:ok, []}, else: inspect_node(node)) do
      {:unsupported, keyword, format} ->
        fail_closed(keyword, format, run, at)

      {:ok, reads} ->
        construct = if run.clean, do: nil, else: Store.unsupported_conditions(run.store, node)

        cond do
          construct != nil ->
            Store.conditions_unsupported(run.store, run.schema, construct)
            report(run, at, "refineError", %{})

          mutations?(node) ->
            validate_mutations(node, value, run, at)

          true ->
            validate_scoped(node, value, run, at, reads)
        end
    end
  end

  def validate_node(_node, _value, run, _at), do: run

  defp validate_scoped(node, value, run, at, reads) do
    messages = map_at(node, "messages")
    title = if annotations = map_at(node, "annotations"), do: Values.title(annotations)

    at =
      if messages || title do
        scopes =
          if messages,
            do: at.lookup.scopes ++ [{messages, length(at.lookup.mpath)}],
            else: at.lookup.scopes

        # A reference's own title wins over the title of the schema it references.
        %{at | lookup: %{at.lookup | scopes: scopes, title: at.lookup.title || title}}
      else
        at
      end

    if match?([_ | _], list_at(node, "issues")),
      do: validate_issues(node, value, run, at, reads),
      else: validate_rules(node, value, run, at, reads)
  end
end
