defmodule Featurevisor.TestConditions do
  @moduledoc false

  # Conditions answered by the SDK's one engine, as an evaluation answers them,
  # for tests of the comparisons themselves. Segments are read as given, and
  # feature and variable leaves read nothing.
  def matches?(conditions, context, cache, report \\ fn _diagnostic -> :ok end, segments \\ %{}) do
    session = Featurevisor.EvaluationSession.new()

    try do
      Featurevisor.Conditions.matches?(conditions, %{
        context: context,
        regex_cache: cache,
        report: report,
        session: session,
        entity_source: fn "segments", key -> segments[key] end,
        condition_leaf: fn
          {:read, _source}, _options -> :missing
          _leaf, _options -> false
        end
      })
    after
      Featurevisor.EvaluationSession.close(session)
    end
  end
end
