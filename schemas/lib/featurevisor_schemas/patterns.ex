defmodule FeaturevisorSchemas.Patterns do
  @moduledoc false

  # Schema patterns, written for JavaScript's RegExp without flags, compiled to
  # mean the same in Erlang's :re, which is PCRE. It runs with :unicode and
  # without :ucp, so \b stays ASCII. Without the rewrites, PCRE's $ matches
  # before a final line break, its . takes \r, its \s misses NBSP and the BOM,
  # \h and \v are classes, and [:alpha:] inside a class is a POSIX class.
  #
  # One difference stays: JavaScript without flags reads a string in UTF-16
  # units, so ^.$ refuses an emoji there and accepts it here.

  @spaces "\\t\\n\\x{0B}\\f\\r \\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}"
  @not_spaces "\\x{00}-\\x{08}\\x{0E}-\\x{1F}\\x{21}-\\x{9F}\\x{A1}-\\x{167F}\\x{1681}-\\x{1FFF}\\x{200B}-\\x{2027}" <>
                "\\x{202A}-\\x{202E}\\x{2030}-\\x{205E}\\x{2060}-\\x{2FFF}\\x{3001}-\\x{FEFE}\\x{FF00}-\\x{10FFFF}"
  @not_digits "\\x{00}-\\x{2F}\\x{3A}-\\x{10FFFF}"
  @not_word "\\x{00}-\\x{2F}\\x{3A}-\\x{40}\\x{5B}-\\x{5E}\\x{60}\\x{7B}-\\x{10FFFF}"

  # The pattern compiled, or nil when :re cannot compile it, kept in the owner's table.
  def compile(source, cache) do
    case lookup(cache, source) do
      {:ok, compiled} ->
        compiled

      :error ->
        compiled =
          with translated when is_binary(translated) <- translate(source),
               {:ok, regex} <- :re.compile(translated, [:unicode]) do
            regex
          else
            _ -> nil
          end

        store(cache, source, compiled)
        compiled
    end
  end

  defp lookup(nil, _source), do: :error

  defp lookup(cache, source) do
    case :ets.lookup(cache, {:pattern, source}) do
      [{_, compiled}] -> {:ok, compiled}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp store(nil, _source, _compiled), do: :ok

  defp store(cache, source, compiled) do
    if :ets.info(cache, :size) < 4096, do: :ets.insert(cache, {{:pattern, source}, compiled})
  rescue
    ArgumentError -> :ok
  end

  # Whether a value matches, false for text that is not UTF-8.
  def match?(regex, text) do
    :re.run(text, regex, [{:capture, :none}]) == :match
  rescue
    ArgumentError -> false
  end

  # JavaScript's pattern in PCRE's syntax, or nil for one it cannot mean the same.
  def translate(source) do
    if String.valid?(source), do: source |> String.to_charlist() |> walk(false, []), else: nil
  catch
    :lone_surrogate -> nil
  end

  defp walk([], _in_class, out), do: out |> Enum.reverse() |> IO.iodata_to_binary()

  defp walk([?\\, ?u | rest] = all, in_class, out) do
    case unit(all) do
      {value, after_unit} when value in 0xD800..0xDBFF ->
        case unit(after_unit) do
          {low, after_low} when low in 0xDC00..0xDFFF ->
            walk(after_low, in_class, [
              hex(0x10000 + (value - 0xD800) * 0x400 + (low - 0xDC00)) | out
            ])

          # A lone surrogate is no character in UTF-8, so the pattern cannot mean what it says.
          _ ->
            throw(:lone_surrogate)
        end

      {value, _after} when value in 0xDC00..0xDFFF ->
        throw(:lone_surrogate)

      {value, after_unit} ->
        walk(after_unit, in_class, [hex(value) | out])

      nil ->
        walk(rest, in_class, ["u" | out])
    end
  end

  defp walk([?\\, code | rest], in_class, out) do
    {text, rest} = escape(code, rest, in_class)
    walk(rest, in_class, [text | out])
  end

  defp walk([?] | rest], true, out), do: walk(rest, false, ["]" | out])
  # PCRE reads [: inside a class as a POSIX class, where JavaScript reads the characters.
  defp walk([?[ | rest], true, out), do: walk(rest, true, ["\\[" | out])
  defp walk([character | rest], true, out), do: walk(rest, true, [<<character::utf8>> | out])

  # Any character, as JavaScript reads an empty negated class, and nothing, as it reads an empty class.
  defp walk([?[, ?^, ?] | rest], false, out),
    do: walk(rest, false, ["[\\x{00}-\\x{10FFFF}]" | out])

  defp walk([?[, ?] | rest], false, out), do: walk(rest, false, ["(?!)" | out])
  defp walk([?[, ?^ | rest], false, out), do: walk(rest, true, ["[^" | out])
  defp walk([?[ | rest], false, out), do: walk(rest, true, ["[" | out])
  defp walk([?^ | rest], false, out), do: walk(rest, false, ["\\A" | out])
  defp walk([?$ | rest], false, out), do: walk(rest, false, ["\\z" | out])
  defp walk([?. | rest], false, out), do: walk(rest, false, ["[^\\n\\r\\x{2028}\\x{2029}]" | out])

  defp walk([?{ | rest] = all, false, out) do
    case quantifier(rest, []) do
      {quantifier, after_quantifier} -> walk(after_quantifier, false, [quantifier | out])
      nil -> walk(tl(all), false, ["\\{" | out])
    end
  end

  defp walk([?} | rest], false, out), do: walk(rest, false, ["\\}" | out])
  defp walk([character | rest], false, out), do: walk(rest, false, [<<character::utf8>> | out])

  defp escape(?d, rest, true), do: {"0-9", rest}
  defp escape(?d, rest, false), do: {"[0-9]", rest}
  defp escape(?D, rest, true), do: {@not_digits, rest}
  defp escape(?D, rest, false), do: {"[^0-9]", rest}
  defp escape(?w, rest, true), do: {"A-Za-z0-9_", rest}
  defp escape(?w, rest, false), do: {"[A-Za-z0-9_]", rest}
  defp escape(?W, rest, true), do: {@not_word, rest}
  defp escape(?W, rest, false), do: {"[^A-Za-z0-9_]", rest}
  defp escape(?s, rest, true), do: {@spaces, rest}
  defp escape(?s, rest, false), do: {"[" <> @spaces <> "]", rest}
  defp escape(?S, rest, true), do: {@not_spaces, rest}
  defp escape(?S, rest, false), do: {"[^" <> @spaces <> "]", rest}
  defp escape(?v, rest, _in_class), do: {"\\x{0B}", rest}
  defp escape(?b, rest, true), do: {"\\x{08}", rest}
  defp escape(?b, rest, false), do: {"\\b", rest}
  defp escape(?B, rest, true), do: {"B", rest}
  defp escape(?B, rest, false), do: {"\\B", rest}
  defp escape(code, rest, _in_class) when code in [?n, ?r, ?t, ?f], do: {<<?\\, code>>, rest}

  defp escape(?x, [a, b | rest] = all, _in_class) do
    if hex_digit?(a) and hex_digit?(b), do: {"\\x{" <> <<a, b>> <> "}", rest}, else: {"x", all}
  end

  defp escape(?x, rest, _in_class), do: {"x", rest}

  defp escape(?c, [letter | rest], _in_class) when letter in ?a..?z or letter in ?A..?Z,
    do: {hex(rem(letter, 32)), rest}

  defp escape(?c, rest, _in_class), do: {"\\\\c", rest}
  defp escape(?0, rest, _in_class), do: {"\\x{00}", rest}
  defp escape(code, rest, _in_class) when code in ?1..?9, do: {<<?\\, code>>, rest}
  # An escape JavaScript does not know is the letter, not PCRE's \h, \p or \Q.
  defp escape(code, rest, _in_class) when code in ?a..?z or code in ?A..?Z, do: {<<code>>, rest}
  defp escape(code, rest, _in_class) when code < 128, do: {<<?\\, code>>, rest}
  defp escape(code, rest, _in_class), do: {<<code::utf8>>, rest}

  defp unit([?\\, ?u, a, b, c, d | rest]) do
    if Enum.all?([a, b, c, d], &hex_digit?/1),
      do: {List.to_integer([a, b, c, d], 16), rest},
      else: nil
  end

  defp unit(_), do: nil

  defp hex(value), do: "\\x{" <> Integer.to_string(value, 16) <> "}"

  defp hex_digit?(c), do: c in ?0..?9 or c in ?a..?f or c in ?A..?F

  # A brace that starts {n}, {n,} or {n,m} is a quantifier, and any other is a brace.
  defp quantifier(rest, _acc) do
    {first, rest} = Enum.split_while(rest, &(&1 in ?0..?9))

    case {first, rest} do
      {[], _} ->
        nil

      {_, [?} | after_brace]} ->
        {"{" <> List.to_string(first) <> "}", after_brace}

      {_, [?, | after_comma]} ->
        {second, after_second} = Enum.split_while(after_comma, &(&1 in ?0..?9))

        case after_second do
          [?} | after_brace] ->
            {"{" <> List.to_string(first) <> "," <> List.to_string(second) <> "}", after_brace}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end
end
