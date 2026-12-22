defmodule Featurevisor.PackageConditions do
  @moduledoc false

  # A package's conditions, such as a schema mutation's, as Core writes them,
  # answered by the instance's one engine. Text is parsed and checked here, and
  # the engine answers every leaf, with the package's readers for leaves only the
  # package knows, such as input. Conditions holding a construct neither this SDK
  # nor the readers know do not match, even under not, and neither does a block
  # holding a segment that fails closed.

  alias Featurevisor.{Conditions, Supported}

  # Texts kept parsed and checked per datafile. Past it they start over, as
  # JavaScript's parse cache does. Reports are kept apart, so starting over
  # checks text again but never reports a construct twice.
  @texts_limit 1000

  # Reports kept per datafile, since entry keys and constructs a package makes up
  # at run time could grow them. Past it, the reports start over, so a construct
  # reports again at most once per 1,000 reports, never on every call.
  @reports_limit 1000

  # readers are a package's reads by name, such as input, in a map or a keyword
  # list. Names given as atoms, such as input:, are named as text once per call, and
  # a map named as text already is kept as it is.
  def match(conditions, dependencies, nil, type, key),
    do: match(conditions, dependencies, %{}, [], type, key)

  def match(conditions, dependencies, readers, type, key) when is_map(readers) do
    names = names(readers)

    if text?(names),
      do: match(conditions, dependencies, readers, names, type, key),
      else: match_named(conditions, dependencies, readers, type, key)
  end

  def match(conditions, dependencies, readers, type, key),
    do: match_named(conditions, dependencies, readers, type, key)

  # The first construct in conditions that neither this SDK nor the readers know, in words, or
  # nil: what `match` would answer as not matching, asked without reporting anything. Text is
  # parsed, and text that is no JSON, such as a segment key, holds none.
  def find_unsupported(conditions, readers) do
    names = (readers || %{}) |> Map.new(fn {name, _} -> {to_string(name), true} end) |> names()

    parsed =
      case conditions do
        text when is_binary(text) ->
          trimmed = String.trim_leading(text)

          with true <- String.starts_with?(trimmed, ["{", "[", "\""]),
               {:ok, parsed} <- Jason.decode(trimmed) do
            parsed
          else
            _ -> nil
          end

        other ->
          other
      end

    if is_map(parsed) or is_list(parsed), do: Supported.find(parsed, names)
  end

  defp match_named(conditions, dependencies, readers, type, key) do
    readers = Map.new(readers, fn {name, reader} -> {to_string(name), reader} end)
    match(conditions, dependencies, readers, names(readers), type, key)
  end

  defp match(conditions, dependencies, readers, names, type, key) when is_binary(conditions) do
    text = String.trim_leading(conditions)

    # Conditions written as JSON text, as Core writes them by default. A bare
    # segment key stays a key.
    if String.starts_with?(text, ["{", "[", "\""]) do
      case prepared(conditions, text, names, dependencies) do
        {parsed, found} -> answer(parsed, found, dependencies, readers, names, type, key)
        :error -> false
      end
    else
      Conditions.matches?(conditions, dependencies)
    end
  end

  # Conditions given as maps or lists have no identity to keep a check by, so they
  # are checked on each call, and reported once all the same.
  defp match(conditions, dependencies, readers, names, type, key)
       when is_map(conditions) or is_list(conditions),
       do:
         answer(
           conditions,
           Supported.find(conditions, names),
           dependencies,
           readers,
           names,
           type,
           key
         )

  defp match(conditions, dependencies, _readers, _names, _type, _key),
    do: Conditions.matches?(conditions, dependencies)

  # The readers go into this call's options alone, never into the evaluation's, so
  # calls with different readers each read their own.
  defp answer(conditions, nil, dependencies, _readers, [], _type, _key),
    do: Conditions.matches?(conditions, dependencies)

  # One key, since putting one costs a fraction of merging two.
  defp answer(conditions, nil, dependencies, readers, names, _type, _key),
    do: Conditions.matches?(conditions, Map.put(dependencies, :readers, {names, readers}))

  defp answer(_conditions, construct, dependencies, _readers, names, type, key) do
    report_unsupported(construct, dependencies, names, type, key)
    false
  end

  # JSON text parsed and checked once per text and set of reader names for the
  # current datafile, a later call costing one lookup. Text that does not parse
  # is reported on every call, as JavaScript does, and never kept.
  defp prepared(conditions, text, names, dependencies) do
    # The datafile's cache, which a closed instance has none of.
    cache = dependencies.regex_cache
    cache_key = {:package, conditions, names}

    case cache && :ets.lookup(cache, cache_key) do
      [{_key, prepared}] ->
        prepared

      _ ->
        case Jason.decode(text) do
          {:ok, parsed} ->
            prepared = {parsed, Supported.find(parsed, names)}
            if cache, do: keep(cache, cache_key, prepared)
            prepared

          {:error, error} ->
            dependencies.report.(%{
              level: :error,
              code: "conditions_parse_error",
              message: "Error parsing conditions",
              originalError: error,
              details: %{conditions: conditions}
            })

            :error
        end
    end
  end

  # Text a package makes up at run time cannot grow the cache without bound. At its
  # bound it starts over before keeping one more, as JavaScript's parse cache does,
  # so it never holds more. It holds parses and checks, not reports, so starting
  # over costs nothing visible.
  defp keep(cache, cache_key, prepared) do
    if count(cache, :package_texts) >= @texts_limit do
      :ets.match_delete(cache, {{:package, :_, :_}, :_})
      :ets.insert(cache, {:package_texts, 0})
    end

    if :ets.insert_new(cache, {cache_key, prepared}),
      do: :ets.update_counter(cache, :package_texts, 1, {:package_texts, 0})
  end

  # A construct is reported once per package entry, set of readers and construct
  # for the datafile, apart from the conditions that held it, so the reports kept
  # stay as few as the entries and constructs.
  defp report_unsupported(construct, dependencies, names, type, key) do
    cache = dependencies.regex_cache
    report_key = {:package_report, type, key, names, construct}

    if is_nil(cache) or first_report?(cache, report_key) do
      version = dependencies.datafile["featurevisorVersion"]

      dependencies.report.(Supported.diagnostic(type, key, construct, version))
    end
  end

  defp first_report?(cache, report_key) do
    if :ets.member(cache, report_key) do
      false
    else
      if count(cache, :package_reports) >= @reports_limit do
        :ets.match_delete(cache, {{:package_report, :_, :_, :_, :_}})
        :ets.insert(cache, {:package_reports, 0})
      end

      :ets.insert_new(cache, {report_key}) and count_report(cache)
    end
  end

  # How many texts or reports the cache keeps now.
  defp count(cache, name) do
    case :ets.lookup(cache, name) do
      [{_name, count}] -> count
      [] -> 0
    end
  end

  defp count_report(cache) do
    :ets.update_counter(cache, :package_reports, 1, {:package_reports, 0})
    true
  end

  # The names of a package's readers apart from their order, as a check is kept by
  # them. A map of up to 32 keys holds them in one order already, so only a larger
  # one is sorted.
  defp names(readers) when map_size(readers) <= 32, do: Map.keys(readers)
  defp names(readers), do: readers |> Map.keys() |> Enum.sort()

  defp text?([name | names]), do: is_binary(name) and text?(names)
  defp text?([]), do: true
end
