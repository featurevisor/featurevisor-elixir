defmodule FeaturevisorSchemas.Owner do
  @moduledoc false
  use GenServer

  # Owns the table of compiled patterns and diagnostics already reported, so
  # they outlive the process that created the instance. The module's close
  # stops it, when the Schemas instance or the Featurevisor instance closes.

  def start, do: GenServer.start(__MODULE__, nil)

  def table(pid), do: GenServer.call(pid, :table)

  def stop(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(nil),
    do:
      {:ok,
       :ets.new(__MODULE__, [:set, :public, read_concurrency: true, write_concurrency: true])}

  @impl true
  def handle_call(:table, _from, table), do: {:reply, table, table}
end

defmodule FeaturevisorSchemas.Store do
  @moduledoc false

  # What a Schemas instance reads through its Featurevisor instance: the module
  # API, the datafile's schemas by entry, and the owner's table.

  alias FeaturevisorSchemas.{Messages, Values}

  @section "schemas"

  defstruct [:instance, :api, :table, :owner, :remove]

  def entry(store, key) do
    case store.api.get_entry.(@section, key) do
      entry when is_map(entry) -> entry
      _ -> nil
    end
  end

  def keys(store), do: store.api.get_entry_keys.(@section)

  # What changes when the schema does, through the schemas it references too, since its hash covers them.
  def version(store, key) do
    case entry(store, key) do
      nil -> nil
      %{"hash" => hash} when is_binary(hash) -> hash
      entry -> :erlang.phash2(entry)
    end
  end

  # Runs fun in a read of the schema, as a getter runs a flag's: modules' before_evaluation
  # sees it, and its conditions read the context they leave. Conditions read through the
  # SDK, so a segment means in a schema what it means in a flag. fun gets the context and a
  # matcher of conditions and an input reader. Nothing observes a read, for what answers
  # nothing on its own, such as a field's description.
  def read(store, schema, context, fun) do
    store.api.read.(request(schema, context), fn scope ->
      fun.(scope.context, matcher(scope))
    end)
  end

  # Runs fun in the schema's evaluation, through every module phase, as read does and then
  # after_evaluation and observe_evaluation, so modules see the validation. fun answers
  # {answer, result}: the reason and details for modules, and what the validation keeps
  # for itself, given back as {evaluation, result}, with result nil when fun did not
  # answer. A condition that fails makes the answer :error and stops fun, while an error of
  # the application's own that fun raises, such as a translator's, is raised again once
  # modules have seen the evaluation fail, unless a condition failed before it.
  def evaluate(store, schema, context, fun) do
    # What fun leaves for the caller, in this process only: a callback cannot set a
    # variable of the function that called it.
    outcome = {__MODULE__, make_ref()}

    try do
      evaluate(store, schema, context, fun, outcome)
    after
      Process.delete(outcome)
    end
  end

  defp evaluate(store, schema, context, fun, outcome) do
    evaluation =
      store.api.evaluate.(request(schema, context), fn scope ->
        match = matcher(scope)

        watched = fn conditions, reader ->
          try do
            match.(conditions, reader)
          catch
            kind, reason ->
              Process.put(outcome, :condition_failed)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end
        end

        try do
          {answer, result} = fun.(scope.context, watched)
          Process.put(outcome, {:result, result})
          answer
        catch
          kind, reason ->
            if Process.get(outcome) != :condition_failed,
              do: Process.put(outcome, {:raised, kind, reason, __STACKTRACE__})

            :erlang.raise(kind, reason, __STACKTRACE__)
        end
      end)

    case Process.get(outcome) do
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
      {:result, result} -> {evaluation, result}
      _ -> {evaluation, nil}
    end
  end

  defp request(schema, context), do: %{type: "schema", key: schema, context: context || %{}}

  defp matcher(scope) do
    fn conditions, reader ->
      Featurevisor.PackageEvaluationScope.match_conditions(scope, conditions, %{
        "input" => reader
      })
    end
  end

  # Whether a diagnostic is new for the datafile of the current revision, which
  # forgets what was reported for an earlier one.
  defp once?(store, id) do
    revision = store.api.get_revision.()

    case :ets.lookup(store.table, :revision) do
      [{:revision, ^revision}] ->
        :ok

      _ ->
        :ets.match_delete(store.table, {{:reported, :_}})
        :ets.insert(store.table, {:revision, revision})
    end

    :ets.insert_new(store.table, {{:reported, id}})
  rescue
    ArgumentError -> true
  end

  defp report(store, level, code, message, details, original \\ nil) do
    diagnostic = %{level: level, code: code, message: message, details: details}
    diagnostic = if original, do: Map.put(diagnostic, :originalError, original), else: diagnostic
    store.api.report_diagnostic.(diagnostic)
  end

  def unsupported_pattern(store, pattern) do
    if once?(store, {:pattern, pattern}) do
      report(
        store,
        :error,
        "schema_pattern_unsupported",
        "Pattern #{Values.quote_text(pattern)} does not compile in Elixir, so it fails every value.",
        %{pattern: pattern}
      )
    end
  end

  def mutation_failed(store, schema, error) do
    if once?(store, {:mutation, schema}) do
      report(
        store,
        :error,
        "schema_mutation_error",
        "A mutation of schema #{Values.quote_text(schema)} cannot be applied, so the rules it changes fail every value.",
        %{schemaKey: schema},
        error
      )
    end
  end

  def reference_too_deep(store, schema) do
    if once?(store, {:depth, schema}) do
      report(
        store,
        :error,
        "schema_reference_depth",
        "Schema #{Values.quote_text(schema)} fails the value closed, since the value is nested more than 128 references deep.",
        %{schemaKey: schema}
      )
    end
  end

  # A check in code or an option source's lookup that raised, threw, exited or
  # answered an error, once per schema and check key. Path is as the check
  # wrote it, or empty.
  def check_failed(store, schema, check, path, error) do
    if once?(store, {:check, schema, check}) do
      report(
        store,
        :error,
        "schema_check_error",
        "Check #{Values.quote_text(check)} of schema #{Values.quote_text(schema)} threw or rejected, so the value it checks fails closed.",
        %{schemaKey: schema, check: check, path: path || ""},
        error
      )
    end
  end

  # Reports schema_not_found once per key and datafile revision.
  def report_missing(store, key) do
    if once?(store, {:missing, key}) do
      report(
        store,
        :warn,
        "schema_not_found",
        "Schema \"#{key}\" is not in the datafile. Check that a target delivers it.",
        %{schemaKey: key}
      )
    end
  end

  # Follows a path from a node, through references, properties, array items
  # and the values an open object allows. It stops at oneOf, and gives nil for
  # a path the schema does not describe. In a walk, each node on the way, and
  # each schema it references, has its matching mutations applied for the value there.
  # A walk is %{value, start, adjust}.
  def locate(store, root, steps, mpath \\ [], scopes \\ [], walk \\ nil) do
    initial = %{
      node: root,
      value: walk && walk.value,
      mpath: mpath,
      scopes: scopes,
      required: false
    }

    steps
    |> Enum.with_index()
    |> Enum.reduce_while(initial, fn {step, index}, location ->
      in_view = walk != nil and index >= walk.start
      adjust = if in_view, do: walk.adjust, else: fn node, _value -> node end

      case resolve_through(store, adjust.(location.node, location.value), location, adjust, []) do
        nil -> {:halt, nil}
        {resolved, scopes} -> descend(step, resolved, %{location | scopes: scopes}, in_view)
      end
    end)
  end

  # The node's messages, then those of each schema it references, at the same depth.
  defp resolve_through(store, resolved, location, adjust, seen) when is_map(resolved) do
    scopes =
      case Values.map(resolved, "messages") do
        nil -> location.scopes
        messages -> location.scopes ++ [{messages, length(location.mpath)}]
      end

    case Values.string(resolved, "schema") do
      nil ->
        if Values.list(resolved, "oneOf"), do: nil, else: {resolved, scopes}

      key ->
        if key in seen,
          do: nil,
          else:
            resolve_through(
              store,
              adjust.(entry(store, key), location.value),
              %{location | scopes: scopes},
              adjust,
              [
                key | seen
              ]
            )
    end
  end

  defp resolve_through(_store, _resolved, _location, _adjust, _seen), do: nil

  defp descend({:key, key}, resolved, location, in_view) do
    properties = Values.map(resolved, "properties")
    # A key `required` lists is required whatever `properties` holds.
    required = key in (Values.list(resolved, "required") || [])

    next =
      cond do
        is_map(properties) and Map.has_key?(properties, key) ->
          %{location | node: properties[key], mpath: location.mpath ++ [key], required: required}

        is_map(Values.map(resolved, "additionalProperties")) ->
          %{
            location
            | node: resolved["additionalProperties"],
              mpath: location.mpath ++ ["*"],
              required: required
          }

        true ->
          nil
      end

    case next do
      nil ->
        {:halt, nil}

      next ->
        {:cont, if(in_view, do: %{next | value: Values.child(location.value, key)}, else: next)}
    end
  end

  defp descend(:values, resolved, location, in_view) do
    case Values.map(resolved, "additionalProperties") do
      nil ->
        {:halt, nil}

      # * names no one value.
      additional ->
        next = %{location | node: additional, mpath: location.mpath ++ ["*"], required: false}
        {:cont, if(in_view, do: %{next | value: nil}, else: next)}
    end
  end

  # An index or []: every item of an array is described alike.
  defp descend(step, resolved, location, in_view) do
    if Values.string(resolved, "type") == "array" do
      node = Map.get(resolved, "items", %{"type" => "string"})
      next = %{location | node: node, mpath: location.mpath ++ ["[]"], required: false}

      value =
        case {step, location.value} do
          {{:index, index}, list} when is_list(list) -> Enum.at(list, index)
          _ -> nil
        end

      {:cont, if(in_view, do: %{next | value: value}, else: next)}
    else
      {:halt, nil}
    end
  end

  def lookup(mpath, scopes, title \\ nil), do: Messages.lookup(mpath, scopes, title)
end
