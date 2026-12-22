defmodule FeaturevisorSchemas.Patterns do
  @moduledoc false

  # Schema patterns, written for JavaScript's RegExp with the u flag, compiled to
  # mean the same in Erlang's :re, which is PCRE. Both read code points, so ^.$
  # takes an emoji in each. It runs with :unicode and without :ucp, so \b stays
  # ASCII. Without the rewrites, PCRE's $ matches before a final line break, its
  # . takes \r, its \s misses NBSP and the BOM, \h and \v are classes, and
  # [:alpha:] inside a class is a POSIX class. What the u flag rejects, such as
  # an escaped letter without a meaning or a lone brace, does not compile here
  # either, so it fails every value as it does in JavaScript.

  @spaces "\\t\\n\\x{0B}\\f\\r \\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}"
  @not_spaces "\\x{00}-\\x{08}\\x{0E}-\\x{1F}\\x{21}-\\x{9F}\\x{A1}-\\x{167F}\\x{1681}-\\x{1FFF}\\x{200B}-\\x{2027}" <>
                "\\x{202A}-\\x{202E}\\x{2030}-\\x{205E}\\x{2060}-\\x{2FFF}\\x{3001}-\\x{FEFE}\\x{FF00}-\\x{10FFFF}"
  @not_digits "\\x{00}-\\x{2F}\\x{3A}-\\x{10FFFF}"
  @not_word "\\x{00}-\\x{2F}\\x{3A}-\\x{40}\\x{5B}-\\x{5E}\\x{60}\\x{7B}-\\x{10FFFF}"

  @cache_limit 4096

  # The pattern compiled, or nil when :re cannot compile it, kept in the owner's
  # table by source, failures too, so each compiles once. At the limit the
  # table forgets its patterns and starts again, which bounds it.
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
    if :ets.update_counter(cache, :patterns, 1, {:patterns, 0}) > @cache_limit do
      :ets.match_delete(cache, {{:pattern, :_}, :_})
      :ets.insert(cache, {:patterns, 1})
    end

    :ets.insert(cache, {{:pattern, source}, compiled})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # How much work a match may take before it is read as no match, since a pattern that
  # backtracks can take minutes on a value a request chose.
  @match_limit 100_000
  @recursion_limit 5_000

  # Whether a value matches, false for text that is not UTF-8 and for a match that hit a limit.
  def match?(regex, text) do
    :re.run(text, regex, [
      {:capture, :none},
      {:match_limit, @match_limit},
      {:match_limit_recursion, @recursion_limit}
    ]) == :match
  rescue
    ArgumentError -> false
  end

  # JavaScript's pattern in PCRE's syntax, or nil for one the u flag rejects or
  # that cannot mean the same. Outside a class the walk is :out, and inside it
  # is {:in, last, pending}: the class's last item, which a dash can make the
  # low end of a range, and whether a range waits for its high end.
  def translate(source) do
    if String.valid?(source), do: source |> String.to_charlist() |> walk(:out, []), else: nil
  catch
    :lone_surrogate -> nil
    :unsupported -> nil
  end

  defp walk([], _state, out), do: out |> Enum.reverse() |> IO.iodata_to_binary()

  defp walk([?\\, ?u | rest] = all, state, out) do
    state = item(state, :character)

    case unit(all) do
      {value, after_unit} when value in 0xD800..0xDBFF ->
        case unit(after_unit) do
          {low, after_low} when low in 0xDC00..0xDFFF ->
            walk(after_low, state, [
              hex(0x10000 + (value - 0xD800) * 0x400 + (low - 0xDC00)) | out
            ])

          # A lone surrogate is no character in UTF-8, so the pattern cannot mean what it says.
          _ ->
            throw(:lone_surrogate)
        end

      {value, _after} when value in 0xDC00..0xDFFF ->
        throw(:lone_surrogate)

      {value, after_unit} ->
        walk(after_unit, state, [hex(value) | out])

      nil ->
        # \u{...}, a code point.
        case rest do
          [?{ | digits] ->
            {hexadecimal, after_digits} = Enum.split_while(digits, &hex_digit?/1)

            case {hexadecimal, after_digits} do
              {[_ | _], [?} | after_brace]} ->
                value = List.to_integer(hexadecimal, 16)
                if value > 0x10FFFF, do: throw(:unsupported)
                walk(after_brace, state, [hex(value) | out])

              _ ->
                throw(:unsupported)
            end

          _ ->
            throw(:unsupported)
        end
    end
  end

  defp walk([?\\, code | rest], state, out) do
    {text, rest} = escape(code, rest, state != :out)
    walk(rest, item(state, if(code in ~c"dDwWsS", do: :class, else: :character)), [text | out])
  end

  defp walk([?\\], _state, _out), do: throw(:unsupported)

  defp walk([?] | rest], {:in, _last, _pending}, out), do: walk(rest, :out, ["]" | out])

  defp walk([?-, next | rest], {:in, last, false}, out) when last != :none and next != ?],
    do: walk([next | rest], {:in, last, true}, ["-" | out])

  # PCRE reads [: inside a class as a POSIX class, where JavaScript reads the characters.
  defp walk([?[ | rest], {:in, _, _} = state, out),
    do: walk(rest, item(state, :character), ["\\[" | out])

  defp walk([character | rest], {:in, _, _} = state, out),
    do: walk(rest, item(state, :character), [<<character::utf8>> | out])

  # Any character, as JavaScript reads an empty negated class, and nothing, as it reads an empty class.
  defp walk([?[, ?^, ?] | rest], :out, out),
    do: walk(rest, :out, ["[\\x{00}-\\x{10FFFF}]" | out])

  defp walk([?[, ?] | rest], :out, out), do: walk(rest, :out, ["(?!)" | out])
  defp walk([?[, ?^ | rest], :out, out), do: walk(rest, {:in, :none, false}, ["[^" | out])
  defp walk([?[ | rest], :out, out), do: walk(rest, {:in, :none, false}, ["[" | out])
  defp walk([?^ | rest], :out, out), do: walk(rest, :out, ["\\A" | out])
  defp walk([?$ | rest], :out, out), do: walk(rest, :out, ["\\z" | out])
  defp walk([?. | rest], :out, out), do: walk(rest, :out, ["[^\\n\\r\\x{2028}\\x{2029}]" | out])

  defp walk([?{ | rest], :out, out) do
    case quantifier(rest, []) do
      {quantifier, after_quantifier} -> walk(after_quantifier, :out, [quantifier | out])
      nil -> throw(:unsupported)
    end
  end

  defp walk([character | _rest], :out, _out) when character in [?}, ?]], do: throw(:unsupported)
  defp walk([character | rest], :out, out), do: walk(rest, :out, [<<character::utf8>> | out])

  # Notes an item of a class, refusing a range bounded by a class such as \d, as u does.
  defp item(:out, _atom), do: :out

  defp item({:in, last, true}, atom) do
    if atom == :class or last == :class, do: throw(:unsupported), else: {:in, :none, false}
  end

  defp item({:in, _last, false}, atom), do: {:in, atom, false}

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
  defp escape(?B, _rest, true), do: throw(:unsupported)
  defp escape(?B, rest, false), do: {"\\B", rest}
  defp escape(code, rest, _in_class) when code in [?n, ?r, ?t, ?f], do: {<<?\\, code>>, rest}

  defp escape(?x, [a, b | rest], _in_class) do
    if hex_digit?(a) and hex_digit?(b),
      do: {"\\x{" <> <<a, b>> <> "}", rest},
      else: throw(:unsupported)
  end

  defp escape(?x, _rest, _in_class), do: throw(:unsupported)

  defp escape(?c, [letter | rest], _in_class) when letter in ?a..?z or letter in ?A..?Z,
    do: {hex(rem(letter, 32)), rest}

  defp escape(?c, _rest, _in_class), do: throw(:unsupported)
  defp escape(?0, [next | _rest], _in_class) when next in ?0..?9, do: throw(:unsupported)
  defp escape(?0, rest, _in_class), do: {"\\x{00}", rest}
  # A back reference, which lint refuses in delivered schemas.
  defp escape(code, rest, _in_class) when code in ?1..?9, do: {<<?\\, code>>, rest}
  defp escape(?-, rest, true), do: {"\\-", rest}
  # Characters the u flag lets an escape name as themselves.
  defp escape(code, rest, _in_class) when code in ~c"^$\\.*+?()[]{}|/", do: {<<?\\, code>>, rest}
  # The u flag rejects an escape without a meaning, such as \a or \- outside a class.
  defp escape(_code, _rest, _in_class), do: throw(:unsupported)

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
