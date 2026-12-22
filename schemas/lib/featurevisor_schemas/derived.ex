defmodule FeaturevisorSchemas.Derived do
  @moduledoc false

  # What a handle derives from its node: constraints, choices, what a field renders as, field order and annotations.

  alias FeaturevisorSchemas.{Engine, FieldConstraints, Option, Paths, Values}

  @max_depth 64

  # The branch a nullable field's rules come from: a oneOf whose other branches only allow null.
  def non_null_branch(node, store, value \\ :undefined) do
    case Values.list(node, "oneOf") do
      nil ->
        node

      branches ->
        branches
        |> Enum.map(&Engine.resolve_node(&1, store, value))
        |> Enum.reject(&(is_nil(&1) or (Map.has_key?(&1, "const") and is_nil(&1["const"]))))
        |> case do
          [branch] -> branch
          _ -> nil
        end
    end
  end

  # The branch that holds the rules of a nullable node, or nil for a node that is not one.
  def nullable_of(node, store, value \\ :undefined),
    do: if(is_list(node["oneOf"]), do: non_null_branch(node, store, value))

  # The node a field's rules are read from: what it references, and a nullable one's other branch.
  def rules_of(node, store) do
    resolved = Engine.resolve_node(node, store)
    resolved && non_null_branch(resolved, store)
  end

  def object_node?(node),
    do:
      is_map(node) and
        (node["type"] == "object" or
           (node["type"] in [nil, ""] and is_map(Values.map(node, "properties"))))

  def takes_null?(node, store, depth \\ 0) do
    resolved = Engine.resolve_node(node, store)

    cond do
      is_nil(resolved) or depth > @max_depth ->
        false

      Map.has_key?(resolved, "const") ->
        is_nil(resolved["const"])

      is_list(resolved["enum"]) ->
        nil in resolved["enum"]

      is_list(resolved["oneOf"]) ->
        Enum.any?(resolved["oneOf"], &takes_null?(&1, store, depth + 1))

      true ->
        false
    end
  end

  defp boolean_choice?(nil), do: false

  # Whether choices are a box to tick: booleans, null aside, with one answer, such as `const: true`
  # for accepting terms. Two answers, true and false, are a yes or no question, which no unticked
  # box can answer.
  defp boolean_choice?(values) do
    Enum.any?(values, &is_boolean/1) and Enum.all?(values, &(is_boolean(&1) or is_nil(&1))) and
      not (true in values and false in values)
  end

  defp empty_fails?(rules, store) do
    if rules["type"] == "array" do
      is_number(rules["minItems"]) and rules["minItems"] > 0
    else
      case values_of(rules, store) do
        nil -> rules["type"] != "boolean"
        values -> not boolean_choice?(values) or false not in values
      end
    end
  end

  def constraints(node, required, store) do
    resolved = Engine.resolve_node(node, store)
    rules = resolved && non_null_branch(resolved, store)

    required =
      required and not takes_null?(resolved, store) and
        (is_nil(rules) or empty_fails?(rules, store))

    case rules && rules["type"] do
      "string" ->
        %FieldConstraints{
          required: required,
          min_length: Values.number(rules, "minLength"),
          max_length: Values.number(rules, "maxLength")
        }

      type when type in ["integer", "number"] ->
        %FieldConstraints{required: required} |> struct(range_of(rules))

      type ->
        %FieldConstraints{
          required: required,
          multiple: type == "array",
          min_items: if(type == "array", do: Values.number(rules, "minItems")),
          max_items: if(type == "array", do: Values.number(rules, "maxItems"))
        }
    end
  end

  # A number's min, max and step. An integer above an exclusive bound starts at the next one,
  # and a multiple at the next multiple, since a browser counts steps from min. A decimal has
  # no next value, so its exclusive bound stays.
  defp range_of(rules) do
    number = fn keyword -> Values.number(rules, keyword) end
    {minimum, maximum} = {number.("minimum"), number.("maximum")}

    {exclusive_minimum, exclusive_maximum} =
      {number.("exclusiveMinimum"), number.("exclusiveMaximum")}

    multiple_of = number.("multipleOf")
    integer = rules["type"] == "integer"

    if exclusive_minimum == nil and exclusive_maximum == nil and multiple_of in [nil, 0] and
         not integer do
      [min: minimum, max: maximum]
    else
      step = if integer, do: if(multiple_of in [nil, 0], do: 1, else: multiple_of)

      [
        min: limit(minimum, exclusive_minimum, &Float.ceil/1, 1, integer, step),
        max: limit(maximum, exclusive_maximum, &Float.floor/1, -1, integer, step),
        step: step
      ]
    end
  end

  defp limit(bound, exclusive, round, towards, integer, step) do
    limits =
      Enum.reject(
        [
          bound,
          exclusive &&
            if(integer and Values.integer?(exclusive), do: exclusive + towards, else: exclusive)
        ],
        &is_nil/1
      )

    cond do
      limits == [] ->
        nil

      step == nil ->
        if towards == 1, do: Enum.max(limits), else: Enum.min(limits)

      true ->
        whole(
          round.(if(towards == 1, do: Enum.max(limits), else: Enum.min(limits)) / step) * step
        )
    end
  end

  # A whole number as an integer, as JavaScript writes one.
  defp whole(number) when is_float(number),
    do: if(number == Float.round(number), do: trunc(number), else: number)

  defp whole(number), do: number

  defp collect(node, store, visit) do
    resolved = rules_of(node, store)

    if object_node?(resolved),
      do: collect_object(resolved, "", 0, store, visit, %{}, []),
      else: %{}
  end

  # Walks an object's fields, stopping at an object that comes back to itself along
  # the way, while one two fields use, such as an address, is walked for each.
  defp collect_object(current, prefix, depth, store, visit, result, chain) do
    case if(current in chain, do: nil, else: Values.map(current, "properties")) do
      properties when is_map(properties) and depth <= @max_depth ->
        required = Values.list(current, "required") || []

        Enum.reduce(properties, result, fn {key, child}, result ->
          path = Paths.join_key(prefix, key)
          result = visit.(result, path, child, key in required)
          resolved = rules_of(child, store)

          if object_node?(resolved),
            do:
              collect_object(resolved, path, depth + 1, store, visit, result, [
                current | chain
              ]),
            else: result
        end)

      _ ->
        result
    end
  end

  def field_constraints(node, store),
    do:
      collect(node, store, fn result, path, child, required ->
        Map.put(result, path, constraints(child, required, store))
      end)

  # The nodes on the way are kept, so a loop stops while two branches naming one schema both count.
  defp choices(node, store, branch \\ false, depth \\ 0, chain \\ []) do
    resolved = Engine.resolve_node(node, store)

    cond do
      is_nil(resolved) or depth > @max_depth or resolved in chain ->
        nil

      is_list(resolved["enum"]) ->
        Enum.map(resolved["enum"], &Option.build(&1, Engine.option_entry(resolved, &1)))

      Map.has_key?(resolved, "const") ->
        [Option.build(resolved["const"], if(branch, do: Engine.annotations_of(node, store)))]

      is_list(resolved["oneOf"]) ->
        # Only a list of choices gives its branches' annotations to the choices. Any other branch's are a field's.
        listed = Engine.const_list?(resolved, store)

        Enum.reduce_while(resolved["oneOf"], [], fn each, result ->
          case choices(each, store, listed, depth + 1, [resolved | chain]) do
            nil ->
              {:halt, nil}

            found ->
              {:cont,
               Enum.reduce(found, result, fn option, result ->
                 if Enum.any?(result, &Values.same?(&1.value, option.value)),
                   do: result,
                   else: result ++ [option]
               end)}
          end
        end)

      resolved["type"] == "array" and Map.has_key?(resolved, "items") ->
        choices(resolved["items"], store, false, depth + 1, [resolved | chain])

      true ->
        nil
    end
  end

  defp values_of(node, store) do
    case choices(node, store) do
      nil -> nil
      options -> Enum.map(options, & &1.value)
    end
  end

  def options(node, store), do: choices(node, store) || []

  def field_options(node, store),
    do:
      collect(node, store, fn result, path, child, _required ->
        case choices(child, store) do
          nil -> result
          found -> Map.put(result, path, found)
        end
      end)

  # The keys of an object's fields: those its order annotation lists, then the rest in key order.
  def field_keys(node, store) do
    resolved = rules_of(node, store)

    case Values.map(resolved, "properties") do
      nil ->
        []

      properties ->
        keys = properties |> Map.keys() |> Enum.sort()

        order =
          Values.list(Engine.annotations_of(node, store), "order") ||
            Values.list(Values.map(resolved, "annotations"), "order") || []

        first = order |> Enum.filter(&(&1 in keys)) |> Enum.uniq()
        first ++ (keys -- first)
    end
  end

  # Whether an object takes keys its properties do not list: any, for one without properties.
  def allows_other_keys?(node, store) do
    case rules_of(node, store) do
      nil -> false
      resolved -> truthy?(resolved["additionalProperties"]) or not is_map(resolved["properties"])
    end
  end

  defp truthy?(value), do: value not in [nil, false, 0, ""]

  def annotations(node, store), do: Engine.annotations_of(node, store) || %{}

  # What a node's rules say a field renders as, or nil for a oneOf of shapes.
  def render_as(node, store, depth \\ 0, chain \\ []) do
    resolved = Engine.resolve_node(node, store)

    cond do
      # A schema that comes back to itself, such as a list of such lists, stops.
      is_nil(resolved) or depth > @max_depth or resolved in chain ->
        nil

      is_list(resolved["enum"]) or Map.has_key?(resolved, "const") or
          Engine.const_list?(resolved, store) ->
        if boolean_choice?(values_of(resolved, store)), do: "boolean", else: "select"

      is_list(resolved["oneOf"]) ->
        # A nullable field is what its other branch is.
        case non_null_branch(resolved, store) do
          nil -> nil
          rules -> render_as(rules, store, depth + 1, [resolved | chain])
        end

      true ->
        case resolved["type"] do
          "string" ->
            %{"date" => "date", "date-time" => "date-time", "semver" => "version"}[
              resolved["format"]
            ] || "text"

          "array" ->
            if render_as(resolved["items"], store, depth + 1, [resolved | chain]) == "select",
              do: "multiselect",
              else: "list"

          type when type in ["integer", "number"] ->
            "number"

          "boolean" ->
            "boolean"

          _ ->
            if object_node?(resolved), do: "object"
        end
    end
  end
end
