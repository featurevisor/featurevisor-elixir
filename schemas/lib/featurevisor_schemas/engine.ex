defmodule FeaturevisorSchemas.Engine do
  @moduledoc false

  # Validates values against schema nodes, as the datafile holds them: the
  # port of the JavaScript package's engine, as an interpreter. A run is
  # threaded through every step and returned, with its issues newest first.

  alias FeaturevisorSchemas.{Issue, Messages, Paths, Patterns, Store, Values, Views}

  # Issues after which an object's issues could not trust the values they compare, format among
  # them, since the operators that read timestamps and versions cannot compare a value that is neither.
  @shape_codes ~w(type required enum const additionalProperties oneOf schemaNotFound format)
  # The most references a validation follows inside one another, which limits how
  # deep a value can nest through them: a tree whose nodes each reference the tree's
  # schema can be 128 levels deep. A loop of references at one value, which lint
  # rejects, reaches the limit too. Past it, the walk fails closed.
  @max_reference_depth 128

  # match answers conditions in the schema's package evaluation, with the context its
  # modules leave: fn conditions, input_reader -> boolean.
  def new_run(schema, sources, translate, store, match),
    do: %{
      schema: schema,
      sources: sources,
      translate: translate,
      store: store,
      match: match,
      issues: [],
      trial: false,
      failed: false,
      # The paths of the issues of shape found so far, newest first, which hold
      # back the issues entries that read them.
      shapes: [],
      depth: 0
    }

  def position(path, lookup), do: %{path: path, lookup: lookup}

  defp child_position(at, part, mpath_part),
    do:
      position(
        at.path ++ [part],
        Messages.lookup(at.lookup.mpath ++ [mpath_part], at.lookup.scopes)
      )

  def report(run, %{path: path, lookup: found}, code, params, own \\ nil) do
    run = %{
      run
      | failed: true,
        shapes: if(code in @shape_codes, do: [path | run.shapes], else: run.shapes)
    }

    if run.trial do
      run
    else
      # The field's title, so a message can say {title} is required.
      params = if found.title, do: Map.put(params, "title", found.title), else: params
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

  # A node's annotations, over those of the schema it references, so the reference's own win.
  def annotations_of(node, store, seen \\ [])

  def annotations_of(node, store, seen) when is_map(node) do
    own = Values.map(node, "annotations")
    key = Values.string(node, "schema")

    if is_binary(key) and key not in seen do
      referenced = annotations_of(Store.entry(store, key), store, [key | seen])
      if referenced && own, do: Map.merge(referenced, own), else: own || referenced
    else
      own
    end
  end

  def annotations_of(_node, _store, _seen), do: nil

  def title_of(node, store) do
    case annotations_of(node, store) do
      %{"title" => title} when is_binary(title) -> title
      _ -> nil
    end
  end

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
          else: own_scopes(Store.entry(store, key), base, store, scopes, [key | seen])

      _ ->
        scopes
    end
  end

  def own_scopes(_node, _base, _store, scopes, _seen), do: scopes

  # The node a reference resolves to, through any chain of references.
  def resolve_node(node, store, seen \\ [])

  def resolve_node(node, store, seen) when is_map(node) do
    case Values.string(node, "schema") do
      nil ->
        node

      key ->
        if key in seen, do: nil, else: resolve_node(Store.entry(store, key), store, [key | seen])
    end
  end

  def resolve_node(_node, _store, _seen), do: nil

  defp branch_kinds(resolved) do
    cond do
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
      kinds =
        with resolved when resolved != nil <- resolve_node(branch, store),
             do: branch_kinds(resolved)

      cond do
        is_nil(kinds) -> {:halt, nil}
        Enum.any?(kinds, &Map.has_key?(select, &1)) -> {:halt, nil}
        true -> {:cont, Enum.reduce(kinds, select, &Map.put(&2, &1, index))}
      end
    end)
  end

  defp validate_one_of(node, value, run, at) do
    if const_list?(node, run.store) do
      validate_const_list(node, value, run, at)
    else
      branches = node["oneOf"]

      # One map from each kind to the branch that takes it, read each time, since a branch's
      # reference can resolve to another schema. It proves the branches disjoint when no kind repeats.
      select = select_branches(branches, run.store)

      if select do
        # The value's type selects a branch, whose own issues are the ones reported.
        case Map.fetch(select, Values.kind_of(value)) do
          :error -> report(run, at, "oneOf", %{"matches" => 0})
          {:ok, selected} -> validate_node(Enum.at(branches, selected), value, run, at)
        end
      else
        matches =
          Enum.count(branches, fn branch ->
            trial =
              validate_node(
                branch,
                value,
                %{run | issues: [], trial: true, failed: false, shapes: []},
                at
              )

            not trial.failed
          end)

        if matches == 1, do: run, else: report(run, at, "oneOf", %{"matches" => matches})
      end
    end
  end

  defp validate_string(node, value, run, at) do
    format = node["format"]

    run =
      cond do
        format == "date-time" and is_nil(Featurevisor.portable_timestamp(value)) ->
          report(run, at, "format", %{"format" => format})

        format == "semver" and not Featurevisor.valid_version?(value) ->
          report(run, at, "format", %{"format" => format})

        true ->
          run
      end

    min_length = Values.number(node, "minLength")
    max_length = Values.number(node, "maxLength")
    length = if min_length || max_length, do: Values.length_of(value)

    run =
      if min_length && length < min_length,
        do: report(run, at, "minLength", %{"minLength" => min_length, "length" => length}),
        else: run

    run =
      if max_length && length > max_length,
        do: report(run, at, "maxLength", %{"maxLength" => max_length, "length" => length}),
        else: run

    case Values.string(node, "pattern") do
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

  defp validate_number(node, value, run, at) do
    minimum = Values.number(node, "minimum")
    maximum = Values.number(node, "maximum")

    run =
      if minimum && Values.binary64(value) < Values.binary64(minimum),
        do: report(run, at, "minimum", %{"minimum" => minimum, "value" => value}),
        else: run

    if maximum && Values.binary64(value) > Values.binary64(maximum),
      do: report(run, at, "maximum", %{"maximum" => maximum, "value" => value}),
      else: run
  end

  defp validate_array(node, value, run, at) do
    count = length(value)
    min_items = Values.number(node, "minItems")
    max_items = Values.number(node, "maxItems")

    run =
      if min_items && count < min_items,
        do: report(run, at, "minItems", %{"minItems" => min_items, "count" => count}),
        else: run

    run =
      if max_items && count > max_items,
        do: report(run, at, "maxItems", %{"maxItems" => max_items, "count" => count}),
        else: run

    run =
      if node["uniqueItems"] == true do
        indexed = Enum.with_index(value)

        repeated =
          Enum.find_value(indexed, fn {item, index} ->
            if index > 0 and Enum.any?(Enum.take(value, index), &Values.same?(&1, item)),
              do: index
          end)

        if repeated, do: report(run, at, "uniqueItems", %{"index" => repeated}), else: run
      else
        run
      end

    value
    |> Enum.with_index()
    |> Enum.reduce(run, fn {item, index}, run ->
      position = child_position(at, index, "[]")

      cond do
        Map.has_key?(node, "items") ->
          validate_node(node["items"], item, run, position)

        # An array without items holds strings only.
        not is_binary(item) ->
          report(run, position, "type", %{"type" => "string", "received" => Values.kind_of(item)})

        true ->
          run
      end
    end)
  end

  # A missing key's issue is at the key, worded by the messages for that field, with its title.
  def report_missing(run, path, key, %{mpath: mpath, scopes: scopes}, field) do
    scopes = own_scopes(field, length(mpath), run.store, scopes)
    found = Messages.lookup(mpath, scopes, title_of(field, run.store))
    report(run, position(path, found), "required", %{"key" => key})
  end

  defp validate_object(node, value, run, at) do
    properties = Values.map(node, "properties")
    required = Enum.filter(Values.list(node, "required") || [], &is_binary/1)
    additional = Map.get(node, "additionalProperties", :absent)

    # Each key `required` lists must be there, whatever `properties` holds.
    run =
      Enum.reduce(required, run, fn key, run ->
        if Map.has_key?(value, key) do
          run
        else
          found = %{at.lookup | mpath: at.lookup.mpath ++ [key]}
          report_missing(run, at.path ++ [key], key, found, properties[key])
        end
      end)

    Enum.reduce(value, run, fn {key, child}, run ->
      cond do
        properties && Map.has_key?(properties, key) ->
          validate_node(properties[key], child, run, child_position(at, key, key))

        additional == true ->
          run

        is_map(additional) ->
          validate_node(additional, child, run, child_position(at, key, "*"))

        # Anything but true or a schema, false included, takes no key beyond properties.
        properties || additional != :absent ->
          # An extra key has no field of its own, so the object that rejects it words its issue, without a title.
          found = Messages.lookup(at.lookup.mpath, at.lookup.scopes)
          report(run, position(at.path ++ [key], found), "additionalProperties", %{"key" => key})

        not Values.primitive?(child) ->
          # Without properties or additionalProperties, an object is flat.
          found = Messages.lookup(at.lookup.mpath, at.lookup.scopes)
          params = %{"type" => "primitive", "received" => Values.kind_of(child)}
          report(run, position(at.path ++ [key], found), "type", params)

        true ->
          run
      end
    end)
  end

  defp type_matches?("string", value), do: is_binary(value)
  defp type_matches?("integer", value), do: Values.integer?(value)
  defp type_matches?("number", value), do: is_number(value)
  defp type_matches?("boolean", value), do: is_boolean(value)
  defp type_matches?("array", value), do: is_list(value)
  defp type_matches?("object", value), do: is_map(value)
  # A type nobody knows fails every value.
  defp type_matches?(_type, _value), do: false

  defp validate_rules(node, value, run, at) do
    cond do
      is_binary(reference = node["schema"]) ->
        validate_reference(reference, value, run, at)

      is_list(node["oneOf"]) ->
        validate_one_of(node, value, run, at)

      Map.has_key?(node, "const") ->
        # A listed timestamp must still be one, so its typed rules run after the value matches.
        cond do
          not Values.same?(value, node["const"]) ->
            report(run, at, "const", %{"const" => node["const"]})

          node["format"] == "date-time" ->
            validate_typed(node, value, run, at)

          true ->
            run
        end

      is_list(options = node["enum"]) ->
        cond do
          not Enum.any?(options, &Values.same?(value, &1)) ->
            params =
              put_titles(%{"options" => options}, Enum.map(options, &option_entry(node, &1)))

            report(run, at, "enum", params)

          node["format"] == "date-time" ->
            validate_typed(node, value, run, at)

          true ->
            run
        end

      true ->
        validate_typed(node, value, run, at)
    end
  end

  defp validate_reference(_reference, _value, %{depth: depth} = run, at)
       when depth >= @max_reference_depth do
    Store.reference_too_deep(run.store, run.schema)
    report(run, at, "refineError", %{})
  end

  defp validate_reference(reference, value, run, at) do
    case Store.entry(run.store, reference) do
      nil ->
        report(run, at, "schemaNotFound", %{"schema" => reference})

      target ->
        run = validate_node(target, value, %{run | depth: run.depth + 1}, at)
        %{run | depth: run.depth - 1}
    end
  end

  # A node's rules by its type: the type itself, then the keywords that type takes.
  defp validate_typed(node, value, run, at) do
    type = node["type"]

    cond do
      Map.has_key?(node, "type") and not type_matches?(type, value) ->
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
    path
    |> String.split(".")
    |> Enum.reduce_while({:ok, value}, fn part, {:ok, current} ->
      cond do
        is_map(current) and Map.has_key?(current, part) ->
          {:cont, {:ok, current[part]}}

        # A list's own keys are its indexes and its length, as JavaScript reads items.0.name.
        is_list(current) and part == "length" ->
          {:cont, {:ok, length(current)}}

        is_list(current) and FeaturevisorSchemas.Paths.index?(part) and
            String.to_integer(part) < length(current) ->
          {:cont, {:ok, Enum.at(current, String.to_integer(part))}}

        true ->
          {:halt, :error}
      end
    end)
  end

  def input_reader(value), do: fn path -> read_input(value, path) end

  # Where the rule an issue reports sits in a node's rules, such as
  # properties.taxId.pattern, and whether the walk reached it, which it does
  # not through a reference or a oneOf.
  defp rule_of(rules, path, code) do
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
            {:halt, {:unreached, at}}
        end
      end)

    case walked do
      {:unreached, at} ->
        {at, false}

      {at, _node} ->
        rule =
          case code do
            "required" -> at ++ ["required"]
            "additionalProperties" -> at ++ ["properties", to_string(List.last(path))]
            _ -> at ++ [code]
          end

        {rule, true}
    end
  end

  # Whether an operation's path reaches a rule, as a prefix of it or, when the rule was reached, beyond it.
  defp reaches?(operation, rule, whole) do
    # A selector picks an item by its fields, as any item can.
    Enum.zip(operation, rule) |> Enum.all?(fn {part, step} -> is_map(part) or part == step end) and
      (length(operation) <= length(rule) or whole)
  end

  def mutations?(node), do: match?([_ | _], Values.list(node, "mutations"))

  # Which of a node's mutations match the value at it, as a list of indexes.
  def matching_mutations(node, value, match) do
    # input reads the value at this node, so a mutation in address reads the address's own fields.
    reader = input_reader(value)

    node["mutations"]
    |> Enum.with_index()
    |> Enum.filter(fn {mutation, _index} ->
      match.(Values.child(mutation, "conditions"), reader)
    end)
    |> Enum.map(fn {_mutation, index} -> index end)
  end

  # A node's rules with the mutations at some indexes applied in order, without mutations.
  def mutated_rules(node, matched) do
    rules =
      Enum.reduce(matched, Map.delete(node, "mutations"), fn index, rules ->
        operations = Values.child(Enum.at(node["mutations"], index), "operations")

        Featurevisor.apply_variable_operations(
          rules,
          if(is_list(operations), do: operations, else: :invalid)
        )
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
        before = length(run.issues)
        run = validate_node(rules, value, run, at)
        {fresh, earlier} = Enum.split(run.issues, length(run.issues) - before)

        if matched == [] do
          run
        else
          %{run | issues: Enum.map(fresh, &attribute(&1, node, rules, matched, at)) ++ earlier}
        end
    end
  end

  defp safely_mutate(node, matched) do
    {:ok, mutated_rules(node, matched)}
  rescue
    error -> {:error, error}
  end

  # A mutation inside the node applies last, so its claim stands.
  defp attribute(%Issue{mutation: mutation} = issue, _node, _rules, _matched, _at)
       when is_binary(mutation), do: issue

  defp attribute(issue, node, rules, matched, at) do
    # A check in code claims by its issues operations, so only the other codes have a rule.
    {rule, whole} =
      if issue.code == "refine",
        do: {nil, false},
        else: rule_of(rules, Enum.drop(issue.path, length(at.path)), issue.code)

    claimed =
      matched
      |> Enum.reverse()
      |> Enum.find(fn index ->
        mutation = Enum.at(node["mutations"], index)

        paths =
          Enum.map(Values.list(mutation, "operations") || [], fn operation ->
            Values.list(operation, "path") || []
          end)

        if issue.code == "refine",
          do: Enum.any?(paths, &("issues" in &1)),
          else: Enum.any?(paths, &reaches?(&1, rule, whole))
      end)

    case claimed && Values.string(Enum.at(node["mutations"], claimed), "key") do
      nil -> issue
      key -> %{issue | mutation: key}
    end
  end

  # An object's issues: after its own rules, each entry whose conditions match
  # reports its issue at its path, with that field's title and the messages
  # around it. An entry waits while an issue of shape sits at or inside its
  # path, or anywhere in the object for an entry without one, as a check in code
  # does, or at or inside a field its conditions read.
  defp validate_issues(node, value, run, at) do
    before = length(run.shapes)
    run = validate_rules(node, value, run, at)

    if is_map(value) do
      depth = length(at.path)

      found =
        run.shapes
        |> Enum.take(length(run.shapes) - before)
        |> Enum.map(&(&1 |> Enum.drop(depth) |> Enum.map(fn part -> to_string(part) end)))

      reader = input_reader(value)

      Enum.reduce(node["issues"], run, fn entry, run ->
        if is_map(entry) do
          parts = split_path(entry["path"])

          if not waits?(entry, parts, found) and run.match.(entry["conditions"], reader),
            do: report_issue_entry(node, entry, parts, run, at),
            else: run
        else
          run
        end
      end)
    else
      run
    end
  end

  defp split_path(path) when is_binary(path) and path != "", do: String.split(path, ".")
  defp split_path(_path), do: []

  # Whether an issue of shape sits at or inside the entry's path, or anywhere
  # without one, or at or inside a field its conditions read.
  defp waits?(entry, own, found) do
    reads = entry["conditions"] |> Views.inputs_of() |> Enum.map(&String.split(&1, "."))

    Enum.any?(found, fn path -> Enum.any?([own | reads], &Paths.at_or_inside?(path, &1)) end)
  end

  defp report_issue_entry(node, entry, parts, run, at) do
    {field, scopes} =
      parts
      |> Enum.with_index()
      |> Enum.reduce({node, at.lookup.scopes}, fn {part, index}, {field, scopes} ->
        field = Values.child(Values.map(resolve_node(field, run.store), "properties"), part)
        {field, own_scopes(field, length(at.lookup.mpath) + index + 1, run.store, scopes)}
      end)

    title = if parts == [], do: at.lookup.title, else: title_of(field, run.store)
    own = if is_binary(entry["message"]), do: entry["message"]
    found = Messages.lookup(at.lookup.mpath ++ parts, scopes, title, own)
    report(run, position(at.path ++ parts, found), "refine", %{"refine" => entry["key"]})
  end

  # Validates a value against a node, with its messages and title in scope.
  def validate_node(node, value, run, at) when is_map(node) do
    if mutations?(node) do
      validate_mutations(node, value, run, at)
    else
      messages = Values.map(node, "messages")
      title = Values.string(Values.map(node, "annotations"), "title")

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

      if match?([_ | _], Values.list(node, "issues")),
        do: validate_issues(node, value, run, at),
        else: validate_rules(node, value, run, at)
    end
  end

  def validate_node(_node, _value, run, _at), do: run
end
