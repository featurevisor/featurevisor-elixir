defmodule FeaturevisorSchemas.Values do
  @moduledoc false

  # Values as JSON has them, the way the JavaScript package reads them: maps
  # with string keys, lists, numbers, strings, booleans and nil.

  @max_depth 256

  # The most references a validation follows inside one another, which limits how
  # deep a value can nest through them: a tree whose nodes each reference the tree's
  # schema can be 128 levels deep. A loop of references at one value, which lint
  # rejects, reaches the limit too. Past it, every walk fails closed.
  def max_reference_depth, do: 128

  def kind_of(nil), do: "null"
  def kind_of(value) when is_boolean(value), do: "boolean"
  def kind_of(value) when is_binary(value), do: "string"
  def kind_of(value) when is_number(value), do: "number"
  def kind_of(value) when is_list(value), do: "array"
  def kind_of(value) when is_map(value), do: "object"
  def kind_of(_value), do: "undefined"

  # A number as JavaScript reads it, a double, so integers above 2^53 compare as JavaScript compares
  # them. An integer beyond any double stays as it is.
  def binary64(value) when is_integer(value) do
    :erlang.float(value)
  rescue
    ArgumentError -> value
  end

  def binary64(value), do: value

  # A number with no fraction, so 2.0 is an integer, as in JavaScript.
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

  # A Decimal is a number, whole where it is whole, and any other struct a map of its fields. It
  # is read from its fields, so nothing here needs the library to be there when this compiles.
  def plain(%{__struct__: Decimal, sign: sign, coef: coef, exp: exp}, _depth)
      when is_integer(coef) and is_integer(exp) do
    cond do
      exp >= 0 -> sign * coef * Integer.pow(10, exp)
      rem(coef, Integer.pow(10, -exp)) == 0 -> sign * div(coef, Integer.pow(10, -exp))
      true -> "#{coef}.0e#{exp}" |> Float.parse() |> elem(0) |> Kernel.*(sign)
    end
  end

  # NaN and infinity are no JSON number.
  def plain(%{__struct__: Decimal, coef: :NaN}, _depth), do: "NaN"

  def plain(%{__struct__: Decimal, sign: sign}, _depth),
    do: if(sign < 0, do: "-Infinity", else: "Infinity")

  def plain(%_{} = value, depth),
    do: value |> Map.from_struct() |> Map.drop([:__meta__]) |> plain(depth)

  # Keys become text. Where two become the same text, such as :a and "a", the text key wins, so
  # which one is kept never depends on the order of the map. A map whose keys are all text, as
  # JSON decodes to, is walked without being rebuilt: what is already plain comes back as the
  # same term, which a comparison of the read value with the one given settles at once.
  def plain(value, depth) when is_map(value) do
    case :maps.fold(&plain_entry(&1, &2, &3, depth + 1), value, value) do
      :other_keys -> plain_other_keys(value, depth)
      plain -> plain
    end
  end

  def plain(value, depth) when is_list(value), do: plain_list(value, depth + 1)
  def plain(value, _depth), do: value

  defp plain_entry(_key, _item, :other_keys, _depth), do: :other_keys

  defp plain_entry(key, item, acc, depth) when is_binary(key) do
    plain = plain(item, depth)
    if plain === item, do: acc, else: :maps.put(key, plain, acc)
  end

  defp plain_entry(_key, _item, _acc, _depth), do: :other_keys

  defp plain_other_keys(value, depth) do
    {texts, others} = Enum.split_with(value, fn {key, _item} -> is_binary(key) end)

    Map.merge(
      Map.new(others, fn {key, item} -> {to_string(key), plain(item, depth + 1)} end),
      Map.new(texts, fn {key, item} -> {key, plain(item, depth + 1)} end)
    )
  end

  defp plain_list([], _depth), do: []

  defp plain_list([item | rest] = list, depth) do
    plain = plain(item, depth)
    tail = plain_list(rest, depth)
    if plain === item and tail === rest, do: list, else: [plain | tail]
  end

  # Text with each invalid part of its UTF-8 replaced by U+FFFD, a maximal run of bytes that
  # begins a sequence counting once, as the web reads text. Valid text is returned as it is.
  def valid_text(text) do
    if String.valid?(text), do: text, else: scrub(text, [])
  end

  defp scrub(<<>>, done), do: done |> Enum.reverse() |> IO.iodata_to_binary()
  defp scrub(<<char::utf8, rest::binary>>, done), do: scrub(rest, [<<char::utf8>> | done])

  defp scrub(<<lead, rest::binary>>, done) do
    {_taken, rest} = invalid_run(lead, rest)
    scrub(rest, ["\uFFFD" | done])
  end

  # What follows a lead byte that no valid sequence completes: the continuation bytes that
  # could still have been part of one.
  defp invalid_run(lead, rest) do
    {bounds, count} =
      cond do
        lead in 0xC2..0xDF -> {{0x80, 0xBF}, 1}
        lead == 0xE0 -> {{0xA0, 0xBF}, 2}
        lead == 0xED -> {{0x80, 0x9F}, 2}
        lead in 0xE1..0xEF -> {{0x80, 0xBF}, 2}
        lead == 0xF0 -> {{0x90, 0xBF}, 3}
        lead in 0xF1..0xF3 -> {{0x80, 0xBF}, 3}
        lead == 0xF4 -> {{0x80, 0x8F}, 3}
        true -> {nil, 0}
      end

    take_continuations(rest, bounds, count, 0)
  end

  defp take_continuations(<<byte, rest::binary>>, {low, high}, count, taken)
       when count > 0 and byte >= low and byte <= high,
       do: take_continuations(rest, {0x80, 0xBF}, count - 1, taken + 1)

  defp take_continuations(rest, _bounds, _count, taken), do: {taken, rest}

  # The length of a string in code points, as the rules count it. String.length counts graphemes.
  # An invalid byte counts as one character.
  def length_of(text), do: count_characters(text, 0)

  defp count_characters(<<_::utf8, rest::binary>>, count), do: count_characters(rest, count + 1)
  defp count_characters(<<_byte, rest::binary>>, count), do: count_characters(rest, count + 1)
  defp count_characters(<<>>, count), do: count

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
      {:error, _} -> Jason.encode!(utf8(text))
    end
  end

  # A value with each byte that is no UTF-8 written as U+FFFD. A key or a value from a request can
  # hold such bytes, which Jason refuses the whole response for.
  def utf8(text) when is_binary(text),
    do: if(String.valid?(text), do: text, else: text |> scrub() |> IO.iodata_to_binary())

  def utf8(list) when is_list(list), do: Enum.map(list, &utf8/1)

  def utf8(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {utf8(key), utf8(value)} end)

  def utf8(value), do: value

  defp scrub(bytes) do
    case :unicode.characters_to_binary(bytes) do
      valid when is_binary(valid) -> valid
      {_, valid, <<_, rest::binary>>} -> [valid, "\uFFFD", scrub(rest)]
    end
  end

  # A key of a node, or nil.
  def child(node, key) when is_map(node), do: Map.get(node, key)
  def child(_node, _key), do: nil

  # The value a map holds for a key, or :undefined for anything else, as JavaScript's
  # undefined tells a key that is not there from one that holds null.
  def own(node, key) when is_map(node), do: Map.get(node, key, :undefined)
  def own(_node, _key), do: :undefined

  # The set `\s` matches and `trim` and `blank` read: U+0009 to U+000D, U+0020, U+00A0,
  # U+1680, U+2000 to U+200A, U+2028, U+2029, U+202F, U+205F, U+3000 and U+FEFF. No
  # language's own trim is this set.
  defguardp white_space(code)
            when code in 0x09..0x0D or code in [0x20, 0xA0, 0x1680, 0x2028, 0x2029] or
                   code in 0x2000..0x200A or code in [0x202F, 0x205F, 0x3000, 0xFEFF]

  def trim(text) when is_binary(text) do
    text = trim_leading(text)
    binary_part(text, 0, kept(text, 0, 0))
  end

  def blank?(text) when is_binary(text), do: trim_leading(text) == ""

  def trim_leading(<<code::utf8, rest::binary>>) when white_space(code), do: trim_leading(rest)
  def trim_leading(text), do: text

  # How many bytes reach the last character that is not white space.
  defp kept(<<code::utf8, rest::binary>>, at, kept) do
    size = byte_size(<<code::utf8>>)
    kept = if white_space(code), do: kept, else: at + size
    kept(rest, at + size, kept)
  end

  defp kept(<<_byte, rest::binary>>, at, _kept), do: kept(rest, at + 1, at + 1)
  defp kept(<<>>, _at, kept), do: kept

  # A title, which text that is empty or all white space is not.
  def title(annotations) do
    case child(annotations, "title") do
      title when is_binary(title) -> if blank?(title), do: nil, else: title
      _ -> nil
    end
  end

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

  # How deep a value is read as text to find a repeat. Deeper than any schema reads, two
  # values are the same, so a hostile one cannot run memory out.
  @max_text_depth 1024
  # The whole numbers a double counts exactly, which are the same number written either way.
  @exact 9_007_199_254_740_992

  # A value as text that two values share when they are the same: numbers by value, objects in
  # any key order.
  def text_of(value, depth \\ 0)
  def text_of(_value, depth) when depth > @max_text_depth, do: "…"

  def text_of(value, depth) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &text_of(&1, depth + 1)) <> "]"

  def text_of(value, depth) when is_map(value) do
    entries =
      value
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, item} ->
        quote_text(key) <> ":" <> text_of(item, depth + 1)
      end)

    "{" <> entries <> "}"
  end

  def text_of(value, _depth) when is_binary(value), do: quote_text(value)
  # A whole number a double counts exactly is its digits, which is most of what lists hold.
  def text_of(value, _depth) when is_integer(value) and value >= -@exact and value <= @exact,
    do: Integer.to_string(value)

  def text_of(value, _depth) when is_number(value), do: number_text(binary64(value))
  def text_of(value, _depth), do: stringify(value)
end
