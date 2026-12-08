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

  def match(conditions, dependencies, readers, type, key) when is_binary(conditions) do
    text = String.trim_leading(conditions)

    # Conditions written as JSON text, as Core writes them by default. A bare
    # segment key stays a key.
    if String.starts_with?(text, ["{", "[", "\""]) do
      case prepared(conditions, text, readers, dependencies) do
        {parsed, found} -> answer(parsed, found, dependencies, readers, type, key)
        :error -> false
      end
    else
      Conditions.matches?(conditions, dependencies)
    end
  end

  # Conditions given as maps or lists have no identity to keep a check by, so they
  # are checked on each call, and reported once all the same.
  def match(conditions, dependencies, readers, type, key)
      when is_map(conditions) or is_list(conditions),
      do:
        answer(
          conditions,
          Supported.find(conditions, readers),
          dependencies,
          readers,
          type,
          key
        )

  def match(conditions, dependencies, _readers, _type, _key),
    do: Conditions.matches?(conditions, dependencies)

  defp answer(conditions, nil, dependencies, readers, _type, _key) do
    # The readers go into this call's options alone, never into the evaluation's,
    # so calls with different readers each read their own.
    options = if readers == %{}, do: dependencies, else: Map.put(dependencies, :readers, readers)
    Conditions.matches?(conditions, options)
  end

  defp answer(_conditions, construct, dependencies, readers, type, key) do
    report_unsupported(construct, dependencies, readers, type, key)
    false
  end

  # JSON text parsed and checked once per text and set of reader names for the
  # current datafile, a later call costing one lookup. Text that does not parse
  # is reported on every call, as JavaScript does, and never kept.
  defp prepared(conditions, text, readers, dependencies) do
    # The datafile's cache, which a closed instance has none of.
    cache = dependencies.regex_cache
    cache_key = {:package, conditions, names(readers)}

    case cache && :ets.lookup(cache, cache_key) do
      [{_key, prepared}] ->
        prepared

      _ ->
        case Jason.decode(text) do
          {:ok, parsed} ->
            prepared = {parsed, Supported.find(parsed, readers)}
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
  defp report_unsupported(construct, dependencies, readers, type, key) do
    cache = dependencies.regex_cache
    report_key = {:package_report, type, key, names(readers), construct}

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

  # The names of a package's readers apart from their order, as a check is kept by them.
  defp names(readers) when map_size(readers) == 0, do: []
  defp names(readers) when map_size(readers) == 1, do: Map.keys(readers)
  defp names(readers), do: readers |> Map.keys() |> Enum.sort()
end
