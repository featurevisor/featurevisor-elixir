defmodule Featurevisor.Conditions do
  @moduledoc false

  alias Featurevisor.{Bucketer, Semver}

  def parse_conditions(value, report, cache \\ nil)
  def parse_conditions("*", _report, _cache), do: "*"

  def parse_conditions(value, report, cache) when is_binary(value) do
    case decode(value, cache) do
      {:ok, parsed} ->
        parsed

      {:error, error} ->
        report.(%{
          level: :error,
          code: "conditions_parse_error",
          message: "Error parsing conditions",
          originalError: error,
          details: %{conditions: value}
        })

        value
    end
  end

  def parse_conditions(value, _report, _cache), do: value

  def parse_segments(value, cache \\ nil)

  def parse_segments(value, cache) when is_binary(value) do
    if String.starts_with?(value, "{") or String.starts_with?(value, "[") do
      case decode(value, cache) do
        {:ok, parsed} -> parsed
        {:error, error} -> raise error
      end
    else
      value
    end
  end

  def parse_segments(value, _cache), do: value

  defp decode(value, nil), do: Jason.decode(value)

  defp decode(value, cache) do
    key = {:expression, value}

    case :ets.lookup(cache, key) do
      [{^key, parsed}] ->
        {:ok, parsed}

      [] ->
        case Jason.decode(value) do
          {:ok, parsed} = result ->
            :ets.insert_new(cache, {key, parsed})
            result

          error ->
            error
        end
    end
  end

  # The one condition engine, for flags, variables and a package's own conditions.
  # options carry the context and the instance's reads, and a package's readers in
  # :readers, for leaves only it knows, such as input.
  def matches?(conditions, options) do
    match_expression(conditions, options)
  catch
    :invalid_conditions -> false
  end

  defp match_expression(:invalid_conditions, _options), do: throw(:invalid_conditions)
  defp match_expression("*", _options), do: true
  defp match_expression([], _options), do: false

  defp match_expression(values, options) when is_list(values),
    do: Enum.all?(values, &match_expression(&1, options))

  defp match_expression(key, options) when is_binary(key) do
    case read_segment(key, options) do
      nil ->
        false

      segment ->
        conditions = segment["conditions"]

        if attribute_only?(conditions),
          do: match_expression(conditions, options),
          else:
            Featurevisor.EvaluationSession.segment(options.session, key, fn ->
              match_expression(conditions, options)
            end)
    end
  end

  # Attributes first: after the unknown check nothing else sits beside one.
  defp match_expression(%{"attribute" => _} = condition, options) do
    case condition do
      # Two attributes compared need only the context. Anything else on the other
      # side is read through the dependency session.
      %{"valueFrom" => %{"attribute" => _}} ->
        attribute?(condition, options.context, options.regex_cache, options.report)

      %{"valueFrom" => from} ->
        reads?(condition, from, options)

      _ ->
        literal?(condition, options.context, options.regex_cache, options.report)
    end
  end

  defp match_expression(%{"variable" => _} = condition, options) do
    case condition do
      %{"valueFrom" => from} -> reads?(condition, from, options)
      _ -> options.condition_leaf.(condition, options)
    end
  end

  defp match_expression(%{"feature" => _} = condition, options),
    do: options.condition_leaf.(condition, options)

  defp match_expression(%{"and" => values}, options) when is_list(values),
    do: values != [] and Enum.all?(values, &match_expression(&1, options))

  defp match_expression(%{"or" => values}, options) when is_list(values),
    do: Enum.any?(values, &match_expression(&1, options))

  defp match_expression(%{"not" => values}, options) when is_list(values),
    do: values != [] and not Enum.all?(values, &match_expression(&1, options))

  # A leaf only a package knows, such as input, is read through the package's
  # reader. The unknown check leaves one reader's key per leaf, so walking the
  # readers, of which there are few, finds it.
  defp match_expression(leaf, %{readers: readers} = options) when is_map(leaf) do
    case Featurevisor.Supported.reader_key(leaf, readers) do
      nil -> false
      kind -> reader_leaf?(leaf, kind, readers, options)
    end
  end

  defp match_expression(_, _), do: false

  # An attribute, a variable or a feature's variable compared with what its
  # valueFrom reads, with the safe rule for a missing side. Nothing on the other
  # side is read when the left side is missing, since nothing can match.
  defp reads?(leaf, from, options) do
    case read(leaf, options) do
      :missing -> false
      value -> reads_matched?(value, read(from, options), Map.get(leaf, "operator"))
    end
  rescue
    error in [Featurevisor.RequirementCycleError, Featurevisor.RequirementError] ->
      reraise error, __STACKTRACE__

    error ->
      reraise Featurevisor.RequirementError, [message: Exception.message(error)], __STACKTRACE__
  end

  # What one side of a comparison reads: an attribute from the context, a key a
  # package's reader answers, or a global or feature's variable through the
  # dependency session, with its compiled path. :missing when it reads nothing,
  # as for a variable with no value.
  defp read(%{"attribute" => attribute}, options) when is_binary(attribute),
    do: Bucketer.context_value(options.context, attribute)

  defp read(source, options) do
    case Featurevisor.Supported.reader_key(source, Map.get(options, :readers)) do
      nil ->
        case source do
          %{"variable" => variable} when is_binary(variable) ->
            options.condition_leaf.({:read, source}, options)

          _ ->
            :missing
        end

      name ->
        reader_read(options.readers, name, source)
    end
  end

  defp reader_read(readers, name, source) do
    case Map.fetch!(readers, name).(reader_path(Map.fetch!(source, name))) do
      {:ok, value} -> value
      _ -> :missing
    end
  end

  defp reader_path(path) when is_binary(path), do: path
  defp reader_path(path) when is_number(path) or is_boolean(path), do: to_string(path)
  defp reader_path(_path), do: ""

  # A leaf a package's reader answers, compared with a value or what its
  # valueFrom reads. value is always a value, even a map naming a reader.
  defp reader_leaf?(%{"operator" => operator} = leaf, kind, readers, options)
       when is_binary(operator) do
    value = reader_read(readers, kind, leaf)

    case leaf do
      %{"valueFrom" => from} ->
        case Featurevisor.Supported.reader_key(from, readers) do
          # An attribute, a variable or a feature's variable is read as any
          # comparison reads them, with the safe rule for a missing side.
          nil ->
            value != :missing and reads_matched?(value, read_other(from, options), operator)

          # Two of a package's reads keep the answers they have had since 4.14. A
          # pattern read from a value is one nobody reviewed, so it never runs.
          other ->
            not String.ends_with?(operator, "atches") and
              with_nothing?(value, operator, reader_read(readers, other, from), leaf, options)
        end

      %{"value" => compared} ->
        package_compare(value, operator, compared, leaf, options)

      _ ->
        with_nothing?(value, operator, :missing, leaf, options)
    end
  end

  defp reader_leaf?(_leaf, _kind, _readers, _options), do: false

  defp read_other(from, options) do
    read(from, options)
  rescue
    error in [Featurevisor.RequirementCycleError, Featurevisor.RequirementError] ->
      reraise error, __STACKTRACE__

    error ->
      reraise Featurevisor.RequirementError, [message: Exception.message(error)], __STACKTRACE__
  end

  # A package's read compared with a value that may be missing, as JavaScript
  # compares with undefined: equals matches only an absent read, notEquals only a
  # present one, null included, includes and notIncludes find nothing to look
  # for, and every other operator compares with null.
  defp with_nothing?(value, "equals", :missing, _leaf, _options), do: value == :missing
  defp with_nothing?(value, "notEquals", :missing, _leaf, _options), do: value != :missing
  defp with_nothing?(_value, "includes", :missing, _leaf, _options), do: false
  defp with_nothing?(_value, "notIncludes", :missing, _leaf, _options), do: false

  defp with_nothing?(value, operator, :missing, leaf, options),
    do: package_compare(value, operator, nil, leaf, options)

  defp with_nothing?(value, operator, compared, leaf, options),
    do: package_compare(value, operator, compared, leaf, options)

  defp package_compare(:missing, operator, compared, leaf, options),
    do: compare(nil, false, operator, compared, leaf, options.regex_cache)

  defp package_compare(value, operator, compared, leaf, options),
    do: compare(value, true, operator, compared, leaf, options.regex_cache)

  # Operators that match when only the other side of a comparison is missing.
  @negatives ~w(notEquals notIn notIncludes notIncludesAny notContains semverNotEquals)
  # Patterns, which never read their pattern, and operators that take no value,
  # which never compare with a read.
  @no_read ~w(matches notMatches exists notExists isNull notNull empty notEmpty)

  # Compares two reads, the left side and what valueFrom reads, which may be
  # :missing. A missing side follows one safe rule: no operator matches a missing
  # left side, which callers answer before reading the other side, and with only
  # the other side missing, each negative operator matches as the complement of
  # its positive one. Patterns are never read, and operators that take no value
  # never compare with a read.
  defp reads_matched?(_value, _other, operator) when operator in @no_read, do: false
  defp reads_matched?(_value, :missing, operator), do: operator in @negatives
  defp reads_matched?(value, other, operator), do: compare(value, true, operator, other, %{}, nil)

  defp read_segment(key, %{entity_source: read}), do: read.("segments", key)

  defp read_segment(key, options),
    do:
      Featurevisor.Normalize.get(
        options.datafile,
        "segments",
        key,
        options.regex_cache,
        options.report
      )

  defp attribute_only?("*"), do: false

  # A comparison whose other side reads a variable or a feature needs the dependency session.
  defp attribute_only?(%{"attribute" => _} = leaf) do
    case leaf do
      %{"valueFrom" => from} -> is_map(from) and is_map_key(from, "attribute")
      _ -> true
    end
  end

  defp attribute_only?(values) when is_list(values), do: Enum.all?(values, &attribute_only?/1)

  defp attribute_only?(value) when is_map(value) do
    Enum.any?(["and", "or", "not"], fn key ->
      is_list(value[key]) and attribute_only?(value[key])
    end)
  end

  defp attribute_only?(_), do: false

  def all_conditions?("*", _context, _regex_cache, _report), do: true

  def all_conditions?(conditions, context, regex_cache, report) when is_list(conditions) do
    Enum.all?(conditions, &all_conditions?(&1, context, regex_cache, report))
  end

  def all_conditions?(%{"attribute" => _} = condition, context, regex_cache, report),
    do: attribute?(condition, context, regex_cache, report)

  def all_conditions?(%{"and" => values}, context, cache, report) when is_list(values),
    do: Enum.all?(values, &all_conditions?(&1, context, cache, report))

  def all_conditions?(%{"or" => values}, context, cache, report) when is_list(values),
    do: Enum.any?(values, &all_conditions?(&1, context, cache, report))

  def all_conditions?(%{"not" => []}, _context, _cache, _report), do: false

  def all_conditions?(%{"not" => values}, context, cache, report) when is_list(values),
    do: not Enum.all?(values, &all_conditions?(&1, context, cache, report))

  def all_conditions?(_, _, _, _), do: false

  def all_segments?("*", _context, _segments, _cache, _report), do: true

  def all_segments?(key, context, segments, cache, report) when is_binary(key) do
    case segments[key] do
      nil ->
        false

      segment ->
        all_conditions?(
          parse_conditions(segment["conditions"], report, cache),
          context,
          cache,
          report
        )
    end
  end

  def all_segments?(values, context, segments, cache, report) when is_list(values),
    do: Enum.all?(values, &all_segments?(&1, context, segments, cache, report))

  def all_segments?(%{"and" => values}, context, segments, cache, report) when is_list(values),
    do: Enum.all?(values, &all_segments?(&1, context, segments, cache, report))

  def all_segments?(%{"or" => values}, context, segments, cache, report) when is_list(values),
    do: Enum.any?(values, &all_segments?(&1, context, segments, cache, report))

  def all_segments?(%{"not" => []}, _, _, _, _), do: false

  def all_segments?(%{"not" => values}, context, segments, cache, report) when is_list(values),
    do: not Enum.all?(values, &all_segments?(&1, context, segments, cache, report))

  def all_segments?(_, _, _, _, _), do: false

  # An attribute compared with a literal value, or with another attribute. A
  # comparison that raises reports condition_match_error and does not match.
  defp attribute?(condition, context, cache, report) do
    case condition do
      %{"valueFrom" => from} -> attributes?(condition, from, context)
      _ -> literal?(condition, context, cache, report)
    end
  rescue
    error -> match_error(error, condition, context, report)
  end

  # Two attributes compared. Only an attribute is read from the context alone, and
  # nothing on the other side is read when the left side is missing.
  defp attributes?(condition, %{"attribute" => source}, context) when is_binary(source) do
    %{"attribute" => attribute, "operator" => operator} = condition

    case Bucketer.context_value(context, attribute) do
      :missing -> false
      value -> reads_matched?(value, Bucketer.context_value(context, source), operator)
    end
  end

  defp attributes?(_condition, _from, _context), do: false

  # An attribute compared with a literal value, as conditions-today.json pins it.
  defp literal?(condition, context, cache, report) do
    %{"attribute" => attribute, "operator" => operator} = condition

    case Bucketer.context_value(context, attribute) do
      :missing -> compare(nil, false, operator, Map.get(condition, "value"), condition, cache)
      value -> compare(value, true, operator, Map.get(condition, "value"), condition, cache)
    end
  rescue
    error -> match_error(error, condition, context, report)
  end

  defp match_error(error, condition, context, report) do
    report.(%{
      level: :warn,
      code: "condition_match_error",
      message: Exception.message(error),
      originalError: error,
      details: %{condition: condition, context: context}
    })

    false
  end

  def value_matches?(
        context_value,
        %{"operator" => operator} = condition,
        cache,
        present \\ true
      ),
      do: compare(context_value, present, operator, Map.get(condition, "value"), condition, cache)

  # A value read from the context, a variable or a package's reader, compared with
  # what the condition compares it with. present is false for a missing read, and
  # condition gives a pattern its regexFlags.
  defp compare(context_value, present, operator, value, condition, cache) do
    case operator do
      "equals" ->
        present and strict_equal?(context_value, value)

      "notEquals" ->
        not present or not strict_equal?(context_value, value)

      "exists" ->
        present

      "notExists" ->
        not present

      "isNull" ->
        present and is_nil(context_value)

      "notNull" ->
        present and not is_nil(context_value)

      "empty" ->
        present and empty_value?(context_value, true)

      "notEmpty" ->
        present and empty_value?(context_value, false)

      "before" ->
        compare_dates(context_value, value, :lt)

      "after" ->
        compare_dates(context_value, value, :gt)

      "in" ->
        present and is_list(value) and Enum.any?(value, &strict_equal?(&1, context_value)) and
          in_value?(context_value)

      "notIn" ->
        present and is_list(value) and in_value?(context_value) and
          not Enum.any?(value, &strict_equal?(&1, context_value))

      "contains" ->
        strings?(context_value, value) and String.contains?(context_value, value)

      "notContains" ->
        strings?(context_value, value) and not String.contains?(context_value, value)

      "startsWith" ->
        strings?(context_value, value) and String.starts_with?(context_value, value)

      "endsWith" ->
        strings?(context_value, value) and String.ends_with?(context_value, value)

      "matches" ->
        strings?(context_value, value) and
          regex_match?(cache, value, Map.get(condition, "regexFlags", ""), context_value)

      "notMatches" ->
        strings?(context_value, value) and
          not regex_match?(cache, value, Map.get(condition, "regexFlags", ""), context_value)

      "greaterThan" ->
        numbers?(context_value, value) and binary64(context_value) > binary64(value)

      "greaterThanOrEquals" ->
        numbers?(context_value, value) and binary64(context_value) >= binary64(value)

      "lessThan" ->
        numbers?(context_value, value) and binary64(context_value) < binary64(value)

      "lessThanOrEquals" ->
        numbers?(context_value, value) and binary64(context_value) <= binary64(value)

      "includes" ->
        is_list(context_value) and primitive?(value) and
          Enum.any?(context_value, &strict_equal?(&1, value))

      "notIncludes" ->
        is_list(context_value) and primitive?(value) and
          not Enum.any?(context_value, &strict_equal?(&1, value))

      operator when operator in ["includesAny", "notIncludesAny"] ->
        present and is_list(context_value) and is_list(value) and
          Enum.all?(value, &primitive?/1) and
          Enum.any?(value, fn candidate ->
            Enum.any?(context_value, &strict_equal?(&1, candidate))
          end) == (operator == "includesAny")

      "semverEquals" ->
        semver(context_value, value, &(&1 == 0))

      "semverNotEquals" ->
        semver(context_value, value, &(&1 != 0))

      "semverGreaterThan" ->
        semver(context_value, value, &(&1 == 1))

      "semverGreaterThanOrEquals" ->
        semver(context_value, value, &(&1 >= 0))

      "semverLessThan" ->
        semver(context_value, value, &(&1 == -1))

      "semverLessThanOrEquals" ->
        semver(context_value, value, &(&1 <= 0))

      _ ->
        false
    end
  end

  defp strict_equal?(left, right) when is_number(left) and is_number(right),
    do: binary64(left) == binary64(right)

  defp strict_equal?(left, right), do: left === right

  # A number as JavaScript reads it, a double, so integers above 2^53 compare as JavaScript
  # compares them. An integer beyond any double stays as it is.
  defp binary64(value) when is_integer(value) do
    :erlang.float(value)
  rescue
    ArgumentError -> value
  end

  defp binary64(value), do: value

  defp primitive?(value),
    do: is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value)

  defp in_value?(value), do: is_binary(value) or is_number(value) or is_nil(value)

  defp strings?(left, right), do: is_binary(left) and is_binary(right)
  defp numbers?(left, right), do: is_number(left) and is_number(right)

  defp empty_value?(value, expected) when is_binary(value), do: value == "" == expected
  defp empty_value?(value, expected) when is_list(value), do: value == [] == expected

  defp empty_value?(value, expected) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {key, _value} -> is_binary(key) end) and
      map_size(value) == 0 == expected
  end

  defp empty_value?(_value, _expected), do: false

  defp compare_dates(left, right, direction) do
    with {:ok, left_date} <- date_time(left), {:ok, right_date} <- date_time(right) do
      DateTime.compare(left_date, right_date) == direction
    else
      _ -> false
    end
  end

  @doc false
  def portable_date(value), do: date_time(value)

  defp date_time(%DateTime{} = value), do: bounded_date(value)
  defp date_time(value) when is_binary(value), do: iso_date(value)
  defp date_time(_), do: :error

  defp iso_date(value) do
    pattern =
      ~r/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|([+-])([0-9]{2}):([0-9]{2}))\z/

    if Regex.match?(pattern, value) and not String.starts_with?(value, "0000-") and
         valid_date_offset?(value) do
      normalized =
        Regex.replace(~r/(\.[0-9]{3})[0-9]{1,6}(?=Z|[+-][0-9]{2}:[0-9]{2}\z)/, value, "\\1")

      case DateTime.from_iso8601(normalized) do
        {:ok, date, _offset} -> bounded_date(date)
        error -> error
      end
    else
      :error
    end
  end

  defp valid_date_offset?(value) do
    case Regex.run(~r/([+-])([0-9]{2}):([0-9]{2})\z/, value) do
      nil ->
        true

      [_, _, hour, minute] ->
        h = String.to_integer(hour)
        m = String.to_integer(minute)
        (h < 14 and m <= 59) or (h == 14 and m == 0)
    end
  end

  # The year is checked first. Before Elixir 1.17, converting a year beyond 9999 raises.
  defp bounded_date(%DateTime{year: year} = value) when year >= 1 and year <= 9999 do
    milliseconds = DateTime.to_unix(value, :millisecond)

    if abs(value.utc_offset + value.std_offset) <= 14 * 3600 and
         milliseconds >= -62_135_596_800_000 and milliseconds <= 253_402_300_799_999 do
      {:ok, DateTime.truncate(value, :millisecond)}
    else
      :error
    end
  end

  defp bounded_date(_value), do: :error

  defp semver(left, right, predicate) when is_binary(left) and is_binary(right) do
    case Semver.compare(left, right) do
      value when is_integer(value) -> predicate.(value)
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp semver(_, _, _), do: false

  defp regex_match?(cache, pattern, flags, value) do
    key = {pattern, flags}

    regex =
      case :ets.lookup(cache, key) do
        [{^key, regex}] ->
          regex

        [] ->
          options =
            flags |> String.graphemes() |> Enum.reject(&(&1 == "g")) |> Enum.map(&regex_option!/1)

          {:ok, regex} =
            Regex.compile(
              "(*UTF)" <> normalize_portable_regex(pattern, flags),
              Enum.join(options)
            )

          :ets.insert_new(cache, {key, regex})
          regex
      end

    Regex.match?(regex, value)
  end

  defp regex_option!("i"), do: "i"
  defp regex_option!("m"), do: "m"
  defp regex_option!("s"), do: "s"

  defp regex_option!(flag),
    do: raise(ArgumentError, "unsupported regular expression flag #{flag}")

  # JavaScript's whitespace and line terminators, for \\s, and everything else, for \\S in a class.
  @portable_spaces "\\t\\n\\x{0B}\\f\\r \\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}"
  @portable_not_spaces "\\x{00}-\\x{08}\\x{0E}-\\x{1F}\\x{21}-\\x{9F}\\x{A1}-\\x{167F}\\x{1681}-\\x{1FFF}\\x{200B}-\\x{2027}" <>
                         "\\x{202A}-\\x{202E}\\x{2030}-\\x{205E}\\x{2060}-\\x{2FFF}\\x{3001}-\\x{FEFE}\\x{FF00}-\\x{10FFFF}"

  # A portable pattern in PCRE's syntax, meaning what it means in JavaScript with the same flags:
  # \\d and \\w are ASCII, \\s is JavaScript's whitespace, a dot refuses only JavaScript's line
  # terminators, and without m a $ matches at the very end, never before a final line break as
  # PCRE's does. It walks code points, so a combining mark never hides a bracket.
  defp normalize_portable_regex(pattern, flags) do
    options = %{multiline: String.contains?(flags, "m"), dot_all: String.contains?(flags, "s")}

    pattern
    |> String.codepoints()
    |> normalize_regex_chars(false, options, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp normalize_regex_chars([], _in_class, _options, result), do: result

  defp normalize_regex_chars(["\\", code | rest], in_class, options, result) do
    replacement =
      case {in_class, code} do
        {true, "d"} -> "0-9"
        {true, "D"} -> "\\x{0}-\\x{2F}\\x{3A}-\\x{10FFFF}"
        {true, "w"} -> "A-Za-z0-9_"
        {true, "W"} -> "\\x{0}-\\x{2F}\\x{3A}-\\x{40}\\x{5B}-\\x{5E}\\x{60}\\x{7B}-\\x{10FFFF}"
        {true, "s"} -> @portable_spaces
        {true, "S"} -> @portable_not_spaces
        {false, "d"} -> "[0-9]"
        {false, "D"} -> "[^0-9]"
        {false, "w"} -> "(?-i:[A-Za-z0-9_])"
        {false, "W"} -> "(?-i:[^A-Za-z0-9_])"
        {false, "s"} -> "[" <> @portable_spaces <> "]"
        {false, "S"} -> "[^" <> @portable_spaces <> "]"
        _ -> "\\" <> code
      end

    normalize_regex_chars(rest, in_class, options, [replacement | result])
  end

  defp normalize_regex_chars(["]" | rest], true, options, result),
    do: normalize_regex_chars(rest, false, options, ["]" | result])

  defp normalize_regex_chars([char | rest], true, options, result),
    do: normalize_regex_chars(rest, true, options, [char | result])

  defp normalize_regex_chars(["[" | rest], false, options, result),
    do: normalize_regex_chars(rest, true, options, ["[" | result])

  defp normalize_regex_chars(["$" | rest], false, %{multiline: false} = options, result),
    do: normalize_regex_chars(rest, false, options, ["\\z" | result])

  defp normalize_regex_chars(["." | rest], false, %{dot_all: false} = options, result),
    do: normalize_regex_chars(rest, false, options, ["[^\\n\\r\\x{2028}\\x{2029}]" | result])

  defp normalize_regex_chars([char | rest], false, options, result),
    do: normalize_regex_chars(rest, false, options, [char | result])
end
