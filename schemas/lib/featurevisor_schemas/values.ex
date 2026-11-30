defmodule FeaturevisorSchemas.Values do
  @moduledoc false

  # Values as JSON has them, the way the JavaScript package reads them: maps
  # with string keys, lists, numbers, strings, booleans and nil.

  @max_depth 256

  def kind_of(nil), do: "null"
  def kind_of(value) when is_boolean(value), do: "boolean"
  def kind_of(value) when is_binary(value), do: "string"
  def kind_of(value) when is_number(value), do: "number"
  def kind_of(value) when is_list(value), do: "array"
  def kind_of(value) when is_map(value), do: "object"
  def kind_of(_value), do: "undefined"

  # A number with no fraction, so 2.0 is an integer, as in JavaScript.
  # A number as JavaScript reads it, a double, so integers above 2^53 compare as JavaScript compares
  # them. An integer beyond any double stays as it is.
  def binary64(value) when is_integer(value) do
    :erlang.float(value)
  rescue
    ArgumentError -> value
  end

  def binary64(value), do: value

  def integer?(value) when is_integer(value), do: true
  def integer?(value) when is_float(value), do: value == Float.round(value)
  def integer?(_value), do: false

  def primitive?(value), do: not is_list(value) and not is_map(value)

  # Deep equality of JSON values: lists item by item, maps key by key, numbers by value.
  def same?(first, second) when is_number(first) and is_number(second),
    do: binary64(first) == binary64(second)

  def same?(first, second) when is_list(first) and is_list(second),
    do:
      length(first) == length(second) and
        Enum.all?(Enum.zip(first, second), fn {a, b} -> same?(a, b) end)

  def same?(first, second) when is_map(first) and is_map(second),
    do:
      map_size(first) == map_size(second) and
        Enum.all?(first, fn {key, item} ->
          Map.has_key?(second, key) and same?(item, second[key])
        end)

  def same?(first, second), do: first === second

  @doc false
  # A value as Jason decodes JSON: string keys, atoms other than booleans and nil
  # as strings, structs as maps of their fields, and dates as ISO 8601 text.
  def plain(value, depth \\ 0)
  def plain(value, depth) when depth > @max_depth, do: value

  def plain(value, _depth)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value), do: value

  def plain(value, _depth) when is_atom(value), do: Atom.to_string(value)
  def plain(%DateTime{} = value, _depth), do: DateTime.to_iso8601(value)
  def plain(%NaiveDateTime{} = value, _depth), do: NaiveDateTime.to_iso8601(value)
  def plain(%Date{} = value, _depth), do: Date.to_iso8601(value)
  def plain(%Time{} = value, _depth), do: Time.to_iso8601(value)

  def plain(%_{} = value, depth),
    do: value |> Map.from_struct() |> Map.drop([:__meta__]) |> plain(depth)

  def plain(value, depth) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), plain(item, depth + 1)} end)

  def plain(value, depth) when is_list(value), do: Enum.map(value, &plain(&1, depth + 1))
  def plain(value, _depth), do: value

  # The length of a string in code points, as the rules count it. String.length counts graphemes.
  def length_of(text), do: text |> String.to_charlist() |> length()

  # A number as JavaScript writes it: 2 for 2.0, 0.0001, 1e+21.
  def number_text(value) when is_integer(value), do: Integer.to_string(value)
  def number_text(value) when value == 0, do: "0"

  def number_text(value) when is_float(value) do
    # Erlang writes the shortest digits that read back as the same double.
    [mantissa | exponent] = value |> abs() |> Float.to_string() |> String.split("e")
    [whole, fraction] = String.split(mantissa, ".")
    exponent = if exponent == [], do: 0, else: String.to_integer(hd(exponent))
    digits = String.trim_leading(whole <> fraction, "0")

    point =
      String.length(whole) + exponent - (String.length(whole <> fraction) - String.length(digits))

    digits = String.trim_trailing(digits, "0")
    digits = if digits == "", do: "0", else: digits
    count = String.length(digits)
    sign = if value < 0, do: "-", else: ""

    text =
      cond do
        count <= point and point <= 21 ->
          digits <> String.duplicate("0", point - count)

        0 < point and point <= 21 ->
          String.slice(digits, 0, point) <> "." <> String.slice(digits, point..-1//1)

        -6 < point and point <= 0 ->
          "0." <> String.duplicate("0", -point) <> digits

        true ->
          mantissa =
            if count == 1,
              do: digits,
              else: String.first(digits) <> "." <> String.slice(digits, 1..-1//1)

          mantissa <>
            "e" <> if(point - 1 < 0, do: "-", else: "+") <> Integer.to_string(abs(point - 1))
      end

    sign <> text
  end

  # JSON text as JavaScript's JSON.stringify writes it, for messages.
  def stringify(value) when is_number(value), do: number_text(value)

  def stringify(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &stringify/1) <> "]"

  def stringify(value) when is_map(value),
    do:
      "{" <>
        Enum.map_join(value, ",", fn {key, item} ->
          quote_text(to_string(key)) <> ":" <> stringify(item)
        end) <> "}"

  def stringify(value) when is_binary(value), do: quote_text(value)

  def stringify(value) do
    case Jason.encode(value) do
      {:ok, text} -> text
      {:error, _} -> inspect(value)
    end
  end

  def quote_text(text) do
    case Jason.encode(text) do
      {:ok, quoted} -> quoted
      {:error, _} -> inspect(text)
    end
  end

  # A key of a node, or nil.
  def child(node, key) when is_map(node), do: Map.get(node, key)
  def child(_node, _key), do: nil

  def has?(node, key) when is_map(node), do: Map.has_key?(node, key)
  def has?(_node, _key), do: false

  def string(node, key) do
    case child(node, key) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  def number(node, key) do
    case child(node, key) do
      value when is_number(value) -> value
      _ -> nil
    end
  end

  def list(node, key) do
    case child(node, key) do
      value when is_list(value) -> value
      _ -> nil
    end
  end

  def map(node, key) do
    case child(node, key) do
      value when is_map(value) -> value
      _ -> nil
    end
  end
end
