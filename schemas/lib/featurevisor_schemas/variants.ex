defmodule FeaturevisorSchemas.Variants do
  @moduledoc false

  # A oneOf whose branches are objects told apart by one field, which holds another constant in
  # each, as one object for a value: the fields beside the oneOf, then those of the branch the
  # value's own field says it is. Variants are %{key, branches: [%{node, value}]}.

  alias FeaturevisorSchemas.{Engine, Values}

  defp fields_of(node), do: Values.map(node, "properties") || %{}

  # The constant a branch's field holds, or :undefined for a field that holds no one text,
  # number or boolean.
  defp constant_at(branch, key, store) do
    value =
      case Map.fetch(fields_of(branch), key) do
        {:ok, field} -> Values.own(Engine.follow_node(field, store), "const")
        :error -> :undefined
      end

    if is_nil(value) or is_map(value) or is_list(value), do: :undefined, else: value
  end

  defp find(nodes, store) do
    branches =
      Enum.filter(nodes, fn node ->
        is_map(node) and is_map(node["properties"]) and
          Map.get(node, "type", :undefined) in [:undefined, "object"]
      end)

    if length(branches) < 2 or length(branches) != length(nodes) do
      nil
    else
      # In name order, so every SDK finds the same one. Lint refuses a second.
      [first | _] = branches

      first
      |> fields_of()
      |> Map.keys()
      |> Enum.sort()
      |> Enum.find_value(fn key ->
        values = Enum.map(branches, &constant_at(&1, key, store))

        if distinct?(values) do
          %{
            key: key,
            branches:
              Enum.zip_with(branches, values, fn node, value -> %{node: node, value: value} end)
          }
        end
      end)
    end
  end

  defp distinct?(values) do
    Enum.all?(values, &(&1 != :undefined)) and
      length(Enum.uniq_by(values, &Values.binary64/1)) == length(values)
  end

  # The variants a node has, or nil for one that has none.
  def variants_of(node, store) when is_map(node) do
    with branches when is_list(branches) <- node["oneOf"],
         nodes = Enum.map(branches, &Engine.follow_node(&1, store)),
         # A branch that is the node itself would be a variant of itself without end, which lint refuses.
         false <- Enum.any?(nodes, &(&1 == node)) do
      find(nodes, store)
    else
      _ -> nil
    end
  end

  def variants_of(_node, _store), do: nil

  # The branch a value says it is, or -1 while its field is missing or holds no branch's constant.
  defp chosen(%{key: key, branches: branches}, value) do
    given = Values.own(value, key)
    Enum.find_index(branches, &Values.same?(&1.value, given)) || -1
  end

  # The field that tells the variants apart, as a form offers it: a choice of every variant, with
  # what each branch's annotations say about it, under what the node itself says of the field
  # beside its oneOf.
  defp choice_of(node, %{key: key, branches: branches}, store) do
    shared = Values.child(Values.map(node, "properties"), key)

    if is_map(shared) and (Map.has_key?(shared, "schema") or Map.has_key?(shared, "enum")) do
      shared
    else
      options =
        branches
        |> Enum.with_index()
        |> Enum.reduce(%{}, fn {%{value: value}, index}, options ->
          said =
            Map.delete(
              Engine.annotations_of(Enum.at(node["oneOf"], index), store) || %{},
              "order"
            )

          if map_size(said) > 0, do: Map.put(options, option_key(value), said), else: options
        end)

      own = if is_map(shared), do: shared, else: %{}

      # Followed, since a reference left in would lead to the first branch's constant for every branch.
      first = Map.get(fields_of(hd(branches).node), key, %{})
      rules = Engine.follow_node(first, store) || %{}

      messages =
        Map.merge(Values.map(rules, "messages") || %{}, Values.map(first, "messages") || %{})

      rules
      |> then(&if(messages == %{}, do: &1, else: Map.put(&1, "messages", messages)))
      |> Map.merge(own)
      |> Map.merge(%{
        "enum" => Enum.map(branches, & &1.value),
        "annotations" => Map.merge(%{"options" => options}, own["annotations"] || %{})
      })
      |> Map.delete("const")
    end
  end

  defp option_key(value) when is_binary(value), do: value
  defp option_key(value), do: Values.stringify(value)

  defp listed(first, second),
    do: if(is_list(first), do: first, else: []) ++ if(is_list(second), do: second, else: [])

  defp maps(node, branch, keyword),
    do: Map.merge(Values.map(node, keyword) || %{}, Values.map(branch, keyword) || %{})

  @unchosen "\u0000unchosen"

  # Whether a node is a variant no value has chosen, whose `additionalProperties` says only that
  # nobody can tell an extra key yet, not that any key is a field.
  def unchosen?(node), do: is_map(node) and Map.get(node, @unchosen) == true

  def unchosen_key, do: @unchosen

  # A node with one of its branches, or none, as one object: the shared fields, then the branch's own.
  defp settle(node, %{key: key, branches: branches} = variants, index, store) do
    branch = if index == -1, do: %{}, else: Enum.at(branches, index).node

    order =
      listed(
        Values.child(node["annotations"], "order"),
        Values.child(branch["annotations"], "order")
      )

    required = Enum.uniq(listed([key], listed(node["required"], branch["required"])))

    settled = %{
      "type" => "object",
      "properties" =>
        Map.put(maps(node, branch, "properties"), key, choice_of(node, variants, store)),
      "required" => required,
      "annotations" =>
        Map.merge(
          Values.map(node, "annotations") || %{},
          if(order == [], do: %{}, else: %{"order" => order})
        )
    }

    # Nobody can say which keys are extra before a variant is chosen.
    settled =
      case additional(node, branch, index) do
        {:ok, value} -> Map.put(settled, "additionalProperties", value)
        :error -> settled
      end

    # A variant no value has chosen allows any key only because nobody can tell an extra one yet.
    settled = if index == -1, do: Map.put(settled, @unchosen, true), else: settled

    settled =
      if node["dependentRequired"] || branch["dependentRequired"],
        do: Map.put(settled, "dependentRequired", maps(node, branch, "dependentRequired")),
        else: settled

    # The node's own messages, mutations and issues apply around its variants, and a branch's inside it.
    settled =
      Enum.reduce(["oneOf", "messages", "issues"], settled, fn keyword, settled ->
        case Map.fetch(branch, keyword) do
          {:ok, value} -> Map.put(settled, keyword, value)
          :error -> settled
        end
      end)

    case branch["mutations"] do
      mutations when is_list(mutations) ->
        shared = listed([key], node["required"])

        Map.put(settled, "mutations", Enum.map(mutations, &beside_mutation(&1, node, shared)))

      _ ->
        settled
    end
  end

  defp additional(_node, _branch, -1), do: {:ok, true}

  defp additional(node, branch, _index) do
    case Map.get(branch, "additionalProperties") do
      nil -> Map.fetch(node, "additionalProperties")
      value -> {:ok, value}
    end
  end

  defp beside_mutation(mutation, node, required) when is_map(mutation) do
    case mutation["operations"] do
      operations when is_list(operations) ->
        Map.put(mutation, "operations", Enum.map(operations, &beside(&1, node, required)))

      _ ->
        mutation
    end
  end

  defp beside_mutation(mutation, _node, _required), do: mutation

  # A branch's operation on the variant it is part of. One that sets or removes a whole list or
  # map of the branch's, such as its required, leaves what the node shares in place, and says
  # which keys are its own.
  defp beside(%{"op" => op, "path" => [keyword]} = operation, node, required)
       when op in ["set", "remove"] and keyword in ["required", "properties", "dependentRequired"] do
    value = operation["value"]

    case keyword do
      "required" ->
        own = if is_list(value), do: value, else: []
        %{"op" => "set", "path" => [keyword], "value" => required ++ own, "own" => own}

      _ ->
        %{
          "op" => "set",
          "path" => [keyword],
          "value" =>
            Map.merge(Values.map(node, keyword) || %{}, if(is_map(value), do: value, else: %{})),
          "own" => if(is_map(value), do: Map.keys(value), else: [])
        }
    end
  end

  defp beside(operation, _node, _required), do: operation

  # A node with variants as one object for a value: its shared fields with those of the variant
  # the value says it is, and with none of any variant before it says. Nil for a node without variants.
  def variant_for(node, value, store) do
    case variants_of(node, store) do
      nil -> nil
      variants -> settle(node, variants, chosen(variants, value), store)
    end
  end

  # The first variant that has a field the variants do not share, for a path no value has chosen
  # one for.
  def variant_with(node, key, store) do
    case variants_of(node, store) do
      nil ->
        nil

      %{branches: branches} = variants ->
        index = Enum.find_index(branches, &Map.has_key?(fields_of(&1.node), key)) || -1

        settle(node, variants, index, store)
    end
  end

  # Whether a field belongs to one of a node's variants, rather than to them all.
  def of_variant?(node, key, store) do
    case variants_of(node, store) do
      nil -> false
      variants -> Enum.any?(variants.branches, &Map.has_key?(fields_of(&1.node), key))
    end
  end

  # The fields a value holds that belong only to variants it is not, such as a card's on a bank transfer.
  def stray_fields(node, value, store) do
    case variants_of(node, store) do
      nil ->
        []

      variants when is_map(value) ->
        own = fields_of(settle(node, variants, chosen(variants, value), store))

        value
        |> Map.keys()
        |> Enum.filter(&(not Map.has_key?(own, &1) and of_variant?(node, &1, store)))

      _ ->
        []
    end
  end
end
