defmodule FeaturevisorSchemas.Paths do
  @moduledoc false

  # Field paths as form libraries write them: address.city, items.0.name,
  # items[].name, labels.*. A step is {:key, key}, {:index, index}, :items or :values.

  @index ~r/\A(?:0|[1-9][0-9]{0,8})\z/

  def index?(text), do: is_binary(text) and Regex.match?(@index, text)

  # One classifier for a token: * is every value, a whole number an index, anything else a key.
  defp step("*", _key), do: :values

  defp step(text, key) do
    if index?(text), do: {:index, String.to_integer(text)}, else: {:key, key}
  end

  def part({:key, key}), do: key
  def part({:index, index}), do: Integer.to_string(index)
  def part(:items), do: "[]"
  def part(:values), do: "*"

  # A number after a dot or in brackets is an index, so items.0 and items[0] are the same.
  def parse(path), do: parse(path, "", [])

  defp parse("", key, steps), do: Enum.reverse(push(steps, key))
  defp parse("." <> rest, key, steps), do: parse(rest, "", push(steps, key))

  defp parse("[" <> rest, key, steps) do
    steps = push(steps, key)

    {inside, after_bracket} =
      case :binary.split(rest, "]") do
        [inside, after_bracket] -> {inside, after_bracket}
        [inside] -> {inside, ""}
      end

    # A token reads as what it is before its quotes come off, so ["0"] stays the key 0.
    bracket = if inside == "", do: :items, else: step(inside, unquote_key(inside))

    parse(after_bracket, "", [bracket | steps])
  end

  defp parse(<<character::utf8, rest::binary>>, key, steps),
    do: parse(rest, key <> <<character::utf8>>, steps)

  # A byte that is not UTF-8 is part of the key as it is.
  defp parse(<<byte, rest::binary>>, key, steps), do: parse(rest, key <> <<byte>>, steps)

  defp push(steps, ""), do: steps
  defp push(steps, key), do: [step(key, key) | steps]

  # One quote at each end goes, either kind, as the pattern /^["']|["']$/g takes them.
  defp unquote_key(text) do
    text
    |> then(
      &if(String.starts_with?(&1, ["\"", "'"]),
        do: binary_part(&1, 1, byte_size(&1) - 1),
        else: &1
      )
    )
    |> then(
      &if(String.ends_with?(&1, ["\"", "'"]), do: binary_part(&1, 0, byte_size(&1) - 1), else: &1)
    )
  end

  # A step as it sits in an issue's path: a key as it is, an index as a number.
  def part_value({:key, key}), do: key
  def part_value({:index, index}), do: index

  def format(steps), do: steps |> Enum.map_join(".", &part/1) |> String.replace(".[]", "[]")

  # A field's message path: keys, [] for items and * for an open object's values.
  def message_path(field), do: message_steps(parse(field))

  def message_steps(steps) do
    Enum.map(steps, fn
      {:key, key} -> key
      :values -> "*"
      _ -> "[]"
    end)
  end

  def at_or_inside?(inner, outer),
    do: length(inner) >= length(outer) and Enum.take(inner, length(outer)) == outer

  def matches_steps?(path, steps) do
    length(path) >= length(steps) and
      path
      |> Enum.zip(steps)
      |> Enum.all?(fn
        {part, {:index, index}} -> part == index
        {part, {:key, key}} -> part == key
        _ -> true
      end)
  end

  def steps_of(path), do: Enum.map(path, &if(is_integer(&1), do: {:index, &1}, else: {:key, &1}))
end
