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

    case quoted(rest) do
      {quoted_key, after_quoted} -> parse(after_quoted, "", [{:key, quoted_key} | steps])
      nil -> parse_bracket(rest, steps)
    end
  end

  defp parse(<<character::utf8, rest::binary>>, key, steps),
    do: parse(rest, key <> <<character::utf8>>, steps)

  # A byte that is not UTF-8 is part of the key as it is.
  defp parse(<<byte, rest::binary>>, key, steps), do: parse(rest, key <> <<byte>>, steps)

  # A key in quotes in brackets, from just after the bracket: the key whatever it holds, a bracket
  # or an escaped quote included, and what follows the bracket after it. Nil where no bracket
  # follows the closing quote, which reads as the older bracket does.
  defp quoted(<<quote, rest::binary>>) when quote in [?", ?'], do: quoted(rest, quote, [])
  defp quoted(_rest), do: nil

  defp quoted(<<?\\, character::utf8, rest::binary>>, quote, inside),
    do: quoted(rest, quote, [<<character::utf8>>, "\\" | inside])

  defp quoted(<<quote, ?], rest::binary>>, quote, inside) do
    text = inside |> Enum.reverse() |> IO.iodata_to_binary()
    {unescape(text, quote), rest}
  end

  defp quoted(<<character::utf8, rest::binary>>, quote, inside),
    do: quoted(rest, quote, [<<character::utf8>> | inside])

  defp quoted(_rest, _quote, _inside), do: nil

  # Double quotes read as JSON reads them, and an escape JSON does not know stands for the
  # character after it.
  defp unescape(text, ?") do
    case Jason.decode("\"" <> text <> "\"") do
      {:ok, key} -> key
      {:error, _} -> drop_escapes(text)
    end
  end

  defp unescape(text, _quote), do: drop_escapes(text)

  defp drop_escapes(text), do: Regex.replace(~r/\\(.)/su, text, "\\1")

  defp parse_bracket(rest, steps) do
    {inside, after_bracket} =
      case :binary.split(rest, "]") do
        [inside, after_bracket] -> {inside, after_bracket}
        [inside] -> {inside, ""}
      end

    # A token reads as what it is before its quotes come off, so ["0"] stays the key 0.
    bracket = if inside == "", do: :items, else: step(inside, unquote_key(inside))

    parse(after_bracket, "", [bracket | steps])
  end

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

  # Whether `parse` reads a key as that one key, so `2fa` does and `2`, `*` and `a.b` do not.
  def reads_as_key?(key),
    do:
      key != "" and key != "*" and not index?(key) and not String.contains?(key, [".", "[", "]"])

  # A path with a key after it: by a dot, or quoted in brackets as a JSON string where a path
  # would read the key otherwise, such as `labels["member.joined"]`.
  def join_key(at, key) do
    cond do
      not reads_as_key?(key) -> at <> "[" <> FeaturevisorSchemas.Values.quote_text(key) <> "]"
      at == "" -> key
      true -> at <> "." <> key
    end
  end

  # A path with an index after it.
  def join_index(at, index), do: if(at == "", do: to_string(index), else: "#{at}.#{index}")

  # A path as a handle writes it, the one writer of paths: keys by dots, each quoted in brackets
  # where a path would read it otherwise, indexes by dots, `[]` for every item and `*` for
  # every value.
  def format(steps) do
    Enum.reduce(steps, "", fn
      {:key, key}, text -> join_key(text, key)
      {:index, index}, text -> join_index(text, index)
      :items, text -> text <> "[]"
      :values, text -> if(text == "", do: "*", else: text <> ".*")
    end)
  end

  # The path of an issue, as the inputs of a form give theirs: indexes by dots, and keys as
  # `format` writes them.
  def format_path([key]) when is_binary(key) do
    if reads_as_key?(key), do: key, else: join_key("", key)
  end

  def format_path(path) do
    Enum.reduce(path, "", fn
      part, text when is_integer(part) -> join_index(text, part)
      part, text -> join_key(text, to_string(part))
    end)
  end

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

  # The longest path a form's fields have, so a path a request makes up costs nothing past it.
  def max_steps, do: 256

  # Paths kept as a tree, so asking whether any of many sits at or inside one costs its length.
  def tree_add(tree, []), do: tree || %{}

  def tree_add(tree, [part | rest]) do
    tree = tree || %{}
    Map.put(tree, part, tree_add(Map.get(tree, part), rest))
  end

  def tree_reaches?(nil, _path), do: false
  def tree_reaches?(_tree, []), do: true
  def tree_reaches?(tree, [part | rest]), do: tree_reaches?(Map.get(tree, part), rest)

  def steps_of(path), do: Enum.map(path, &if(is_integer(&1), do: {:index, &1}, else: {:key, &1}))
end
