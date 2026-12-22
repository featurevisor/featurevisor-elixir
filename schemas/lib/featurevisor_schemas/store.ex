defmodule FeaturevisorSchemas.Owner do
  @moduledoc false
  use GenServer

  # Owns the table of compiled patterns and diagnostics already reported, so
  # they outlive the process that created the instance. The module's close
  # stops it, when the Schemas instance or the Featurevisor instance closes.

  # Stops with the instance it serves, however that ends, so a crashed instance leaves no
  # owner, table or kept schemas behind.
  def start(instance), do: GenServer.start(__MODULE__, instance)

  def table(pid), do: GenServer.call(pid, :table)

  def stop(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  # Erasing a persistent term makes every process look for what it still holds of it, so what an
  # earlier generation kept is erased together, a few seconds after the datafile moved on, or at
  # once when much has piled up, never one datafile at a time.
  @erase_after 5_000
  @erase_over 512

  @impl true
  def init(instance) do
    Process.monitor(instance)
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true, write_concurrency: true])
    {:ok, %{table: table, stale: [], count: 0, timer: nil}}
  end

  @impl true
  def handle_call(:table, _from, state), do: {:reply, state.table, state}

  @impl true
  def handle_cast({:erase, terms}, state) do
    state = %{state | stale: terms ++ state.stale, count: state.count + length(terms)}

    cond do
      state.count > @erase_over ->
        {:noreply, erase(state)}

      state.timer == nil ->
        {:noreply, %{state | timer: Process.send_after(self(), :erase, @erase_after)}}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:erase, state), do: {:noreply, erase(state)}
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  # An instance that is closing, or gone, has no listeners left to take off.
  defp unlisten(stop) do
    stop.()
  catch
    :exit, _ -> :ok
  end

  defp erase(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    Enum.each(state.stale, &:persistent_term.erase/1)
    %{state | stale: [], count: 0, timer: nil}
  end

  # What the store kept in persistent terms for this table goes with it, as do the listeners its
  # subscriptions put on the Featurevisor instance.
  @impl true
  def terminate(_reason, state) do
    for [stops] <- :ets.match(state.table, {{:stops, :_}, :"$1"}),
        stop <- stops,
        do: unlisten(stop)

    Enum.each(state.stale, &:persistent_term.erase/1)
    Enum.each(FeaturevisorSchemas.Store.kept(state.table), &:persistent_term.erase/1)
  end
end

defmodule FeaturevisorSchemas.Store do
  @moduledoc false

  # What a Schemas instance reads through its Featurevisor instance: the module
  # API, the datafile's schemas by entry, and the owner's table.

  alias FeaturevisorSchemas.{
    Dependents,
    Derived,
    Engine,
    Messages,
    Paths,
    Reading,
    Values,
    Variants,
    Views
  }

  @section "schemas"
  # How many diagnostics a store remembers having told, before it tells them again.
  @max_reported 1024

  defstruct [:instance, :api, :table, :owner, :remove]

  # A schema as the datafile holds it. Reading one out of the SDK's tables copies it, which costs
  # more than validating a small value, so the schemas of the datafile are kept in one persistent
  # term, which is read without a copy, made on the first read after the SDK's count of datafiles set moves, which
  # a new context or new sticky values never do. The term of the generation before is erased by the
  # owner process, off the validating process's path, and with the instance. Only the datafile's
  # own schemas are in it, so a key it lacks costs nothing. A generation that is read only a few
  # times, such as one a datafile that changes all the time leaves behind, is not worth a term,
  # since erasing one makes every process look for what it still holds, so it is read from the
  # SDK until it has been read @warm times.
  @warm 64

  def entry(store, key) do
    case generation(store) do
      :closed ->
        fetch_entry(store, key)

      generation ->
        term = {__MODULE__, store.table, generation}

        case :persistent_term.get(term, nil) do
          nil ->
            if warm?(store, generation),
              do: remember(store, generation, term, key),
              else: fetch_entry(store, key)

          schemas ->
            Map.get(schemas, key)
        end
    end
  end

  defp warm?(store, generation) do
    case :ets.lookup(store.table, :reads) do
      [{_, ^generation, count}] when count >= @warm ->
        true

      [{_, ^generation, count}] ->
        :ets.insert(store.table, {:reads, generation, count + 1})
        false

      _ ->
        :ets.insert(store.table, {:reads, generation, 1})
        false
    end
  rescue
    ArgumentError -> false
  end

  defp remember(store, generation, term, key) do
    schemas =
      for name <- keys(store), entry = fetch_entry(store, name), into: %{}, do: {name, entry}

    :persistent_term.put(term, schemas)

    case :ets.lookup(store.table, :kept) do
      [{_, ^generation}] ->
        :ok

      [{_, earlier}] ->
        GenServer.cast(store.owner, {:erase, [{__MODULE__, store.table, earlier}]})

      [] ->
        :ok
    end

    :ets.insert(store.table, {:kept, generation})
    Map.get(schemas, key)
  rescue
    ArgumentError -> fetch_entry(store, key)
  end

  # What was kept for an instance that closes, for its owner to erase.
  def kept(table) do
    case :ets.lookup(table, :kept) do
      [{_, generation}] -> [{__MODULE__, table, generation}]
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  defp fetch_entry(store, key) do
    case store.api.get_entry.(@section, key) do
      entry when is_map(entry) -> entry
      _ -> nil
    end
  end

  # A count that moves when a datafile is set and for nothing else, so a new context, sticky
  # values or a module never make what is kept of the datafile again. :closed for an instance
  # that is gone.
  @doc false
  def generation(store) do
    case :ets.lookup(store.instance.table, :datafile_generation) do
      [{_, count}] -> count
      [] -> 0
    end
  rescue
    ArgumentError -> :closed
  end

  # A count that moves when a datafile is set whose schemas differ from the ones before it.
  defp schemas_generation(store) do
    case :ets.lookup(store.instance.table, :schemas_generation) do
      [{_, count}] -> count
      [] -> 0
    end
  rescue
    ArgumentError -> :closed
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
      try do
        fun.(scope.context, matcher(scope), reader(scope))
      after
        Engine.forget_matched()
      end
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
      Engine.forget_matched()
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

        # A read that fails fails the whole evaluation, as a condition does.
        read = fn source ->
          try do
            reader(scope).(source)
          catch
            kind, reason ->
              Process.put(outcome, :condition_failed)
              :erlang.raise(kind, reason, __STACKTRACE__)
          end
        end

        try do
          {answer, result} = fun.(scope.context, watched, read)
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

  # What a keyword or an entry's param reads outside the schema, as valueFrom reads: {:ok, value} or :error.
  defp reader(scope), do: &Featurevisor.PackageEvaluationScope.read(scope, &1)

  # Whether a diagnostic is new for the datafile last set, which forgets what was reported for
  # an earlier one. The count of datafiles set tells them apart, where a revision does not when
  # another datafile is set with the same one.
  defp once?(store, id) do
    datafile = generation(store)

    case :ets.lookup(store.table, :datafile) do
      [{:datafile, ^datafile}] ->
        :ok

      _ ->
        forget_reported(store.table)
        :ets.insert(store.table, {:datafile, datafile})
    end

    if :ets.insert_new(store.table, {{:reported, id}}) do
      # Keys a request names can be anything, so what is remembered is bounded, and told again
      # past it.
      if :ets.update_counter(store.table, :reported, 1, {:reported, 0}) > @max_reported,
        do: forget_reported(store.table)

      true
    else
      false
    end
  rescue
    ArgumentError -> true
  end

  defp forget_reported(table) do
    :ets.match_delete(table, {{:reported, :_}})
    :ets.insert(table, {:reported, 0})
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
        "Schema #{Values.quote_text(schema)} fails the value closed, since its references nest more than #{Values.max_reference_depth()} deep in the value, or come back to it at the same value.",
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

  # A keyword or a format this release does not read, from a newer release, once per schema and name.
  def keyword_unsupported(store, schema, keyword, format) do
    format = if is_nil(format) or is_binary(format), do: format, else: Values.stringify(format)

    if once?(store, {:keyword, schema, keyword, format}) do
      what =
        if format != nil,
          do: "format #{Values.quote_text(format)}",
          else: "keyword #{Values.quote_text(keyword)}"

      details = %{schemaKey: schema, keyword: keyword}
      details = if format != nil, do: Map.put(details, :format, format), else: details

      report(
        store,
        :error,
        "schema_keyword_unsupported",
        "Schema #{Values.quote_text(schema)} uses #{what}, which this release of featurevisor_schemas does not read, so the values it applies to fail closed. Upgrade the package, or keep the keyword out of what this application's target delivers.",
        details
      )
    end
  end

  # Conditions of a node's mutations or issue entries that hold a construct the SDK does not know,
  # such as an operator from a newer release, once per schema and construct.
  def conditions_unsupported(store, schema, construct) do
    if once?(store, {:conditions, schema, construct}) do
      report(
        store,
        :error,
        "schema_keyword_unsupported",
        "Schema #{Values.quote_text(schema)} has conditions with a construct this SDK does not read (#{construct}), so the values it applies to fail closed. Upgrade the SDK, or keep the construct out of what this application's target delivers.",
        %{schemaKey: schema, keyword: "conditions", construct: construct}
      )
    end
  end

  # The first construct in a node's mutations' and issue entries' conditions that the SDK does
  # not know, or nil. Such conditions would not match, so a rule that tightens what the node
  # accepts would let through what it refuses. An SDK that cannot say leaves them as they were.
  def unsupported_conditions(store, node) do
    case store.api do
      %{find_unsupported_condition: find} ->
        constructs =
          for key <- ["mutations", "issues"],
              list = node[key],
              is_list(list),
              entry <- list,
              is_map(entry),
              construct = find.(entry["conditions"], %{readers: %{"input" => nil}}),
              do: construct

        List.first(constructs)

      _ ->
        nil
    end
  end

  # A keyword whose read has no value, or one it cannot use, once per schema and keyword.
  def read_failed(store, code, schema, keyword, read) do
    if once?(store, {code, schema, keyword, read}) do
      message =
        if code == "schema_read_missing",
          do:
            "Keyword #{keyword} of schema #{Values.quote_text(schema)} reads #{read}, which has no value, so the values it applies to fail closed. Give it one, or say what the keyword does without it with ifMissing.",
          else:
            "Keyword #{keyword} of schema #{Values.quote_text(schema)} reads #{read}, whose value it cannot use, so the values it applies to fail closed."

      report(store, :error, code, message, %{schemaKey: schema, keyword: keyword, read: read})
    end
  end

  # Every validation that runs without a limit says so, for telemetry that counts them.
  def read_skipped(store, schema, keyword, read) do
    report(
      store,
      :debug,
      "schema_read_skipped",
      "Schema #{Values.quote_text(schema)} validated without #{keyword}, since #{read} has no value.",
      %{schemaKey: schema, keyword: keyword, read: read}
    )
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

  # What a schema's rules say of it, worked out once per datafile for a schema that has a hash,
  # by what it is and the schema's key, since a validation asks on every call. The hash covers
  # the schemas a schema references. One without a hash is worked out each time.
  @facts [
    :input,
    :values,
    :always,
    :context,
    :clean,
    :mutations,
    :context_mutates,
    :entries,
    :form_again
  ]

  def fact(store, key, root, name) do
    case facts(store, key, root) do
      %{^name => found} -> found
      _ -> work(name, root, store)
    end
  end

  # What a schema's rules say of it, as a map by name: all of them at once, so a validation reads
  # one entry of the table.
  def facts(store, key, root) do
    remembered(store, {:facts, key}, key, root, fn root ->
      Map.new(@facts, &{&1, work(&1, root, store)})
    end)
  end

  # The fields to validate again when another changes, for a whole schema. A form asks at every
  # change of a field, and nothing else does, so it is worked out when first asked for.
  def dependents(store, key, root) do
    remembered(store, {:dependents, key}, key, root, fn root ->
      Dependents.dependents_of(locate(store, root, []).node, store)
    end)
  end

  # What is worked out of a schema, kept until any schema changes, since a merged datafile can
  # change one this schema references and leave its hash as it was.
  defp remembered(store, name, key, root, make) do
    token = {:datafile, schemas_generation(store)}

    case :ets.lookup(store.table, name) do
      [{_, ^token, found}] ->
        found

      _ ->
        # The entry is read again, after the count: the caller's can be older than it, and what
        # is worked out of an older one must never be kept under a newer count.
        found = make.(entry(store, key) || root)
        :ets.insert(store.table, {name, token, found})
        found
    end
  rescue
    ArgumentError -> make.(root)
  end

  # Whether a schema can read a value otherwise than as given: an excluded field, a blank one or trimmed text.
  defp work(:input, root, store), do: Reading.reads_input?(root, store)
  # Whether a schema's keywords read values, at any node and through references.
  defp work(:values, root, store), do: Views.reads_values?(root, store)

  # Whether a schema has mutations that always apply, which a handle outside a view describes it with.
  defp work(:clean, root, store),
    do: not Views.some_node?(root, store, &(not Engine.clean_node?(&1, store)))

  # Whether any node of a schema, through references, has mutations.
  defp work(:mutations, root, store), do: Views.some_node?(root, store, &Engine.mutations?/1)

  defp work(:context_mutates, root, store), do: Views.context_mutates?(root, store)

  # Whether a schema has `issues` entries at any depth, or a mutation that writes them, through
  # references too, which a view's field judges on the whole input.
  defp work(:entries, root, store), do: Views.holds_entries?(root, store)

  # Whether a schema has mutations or variants, so its form data is read again under what it read.
  defp work(:form_again, root, store) do
    Views.some_node?(root, store, fn each ->
      match?([_ | _], Values.list(each, "mutations")) or Variants.variants_of(each, store) != nil
    end)
  end

  defp work(:always, root, store), do: Views.always_changes?(root, store)
  # Whether what a schema says or accepts follows the context, through what its rules read.
  defp work(:context, root, store), do: Views.follows_context?(root, store)

  # A number that changes when the SDK instance's context or sticky values do, which a view's
  # conditions read. The SDK counts before any listener hears of a change, so one registered
  # before this instance reads what follows it too.
  def context_version(store) do
    store.api.get_generation.()
  rescue
    ArgumentError -> 0
  end

  # What changes when the schema does, and for a schema whose rules read anything but the value, a
  # digest of what they read answers in the context given, merged over the instance's: so a
  # change to an attribute nothing reads changes nothing, and no context is held in clear.
  def contextual_version(store, key, context \\ nil) do
    case entry(store, key) do
      nil ->
        nil

      root ->
        version = version_of(root)

        if fact(store, key, root, :context),
          do: fingerprint(store, key, root, version, context),
          else: version
    end
  end

  # Worked out again only once the context, a sticky value or the datafile has changed.
  defp fingerprint(store, key, root, version, context) do
    stamp = {generation(store), context_version(store), context}

    case :ets.lookup(store.table, {:fingerprint, key}) do
      [{_, ^version, ^stamp, made}] ->
        made

      _ ->
        # Read again, after the count in the stamp, for the reason facts are.
        reads = Views.outside_reads_of(entry(store, key) || root, store)

        answers =
          read(store, key, context, fn _context, match, read ->
            none = fn _path -> :error end

            answer = fn work ->
              try do
                work.()
              catch
                _kind, _error -> :error
              end
            end

            Enum.map(reads.conditions, &answer.(fn -> match.(&1, none) end)) ++
              Enum.map(reads.sources, &answer.(fn -> read.(&1) end))
          end)

        made = "#{version} #{Integer.to_string(:erlang.phash2(answers, 4_294_967_296), 36)}"

        if :ets.info(store.table, :size) < 100_000,
          do: :ets.insert(store.table, {{:fingerprint, key}, version, stamp, made})

        made
    end
  rescue
    ArgumentError -> version
  end

  defp version_of(%{"hash" => hash}) when is_binary(hash), do: hash
  defp version_of(entry), do: Integer.to_string(:erlang.phash2(entry, 4_294_967_296))

  # Where the root sits in no steps: its node and the messages around it.
  @string_items %{"type" => "string"}

  # A path with each key that only an open object's values describe as a step to all of them,
  # which is how the paths of what rules read name one. A path the schema does not describe is as
  # it was.
  def with_open_keys(store, root, steps) do
    case root && locate(store, root, steps) do
      %{mpath: mpath} ->
        Enum.zip_with(steps, mpath, fn
          {:key, _key}, "*" -> :values
          step, _part -> step
        end)

      _ ->
        steps
    end
  end

  # Follows a path from a node, through references, properties, array items and the values an
  # open object allows. It stops at oneOf, and gives nil for a path the schema does not
  # describe. In a view, each node on the way, and each schema it references, has its matching
  # mutations applied for the value there. A walk is %{value, from, adjust, open}, with value
  # :undefined for none. Answers %{node, mpath, scopes, value, required, dependent_on, around,
  # excluded, open}.
  def locate(store, root, steps, start \\ %{mpath: [], scopes: []}, walk \\ nil)

  def locate(_store, root, [], start, walk), do: location(root, start, walk)

  def locate(store, root, steps, start, walk) do
    # The path of messages is kept newest first while walking, with its length, so a long path
    # costs its length and not its square.
    initial =
      root
      |> location(start, walk)
      |> Map.merge(%{mpath: Enum.reverse(start.mpath), depth: length(start.mpath)})

    steps
    |> Enum.with_index()
    |> Enum.reduce_while(initial, fn {step, index}, location ->
      in_view = walk != nil and index >= walk.from
      adjust = if in_view, do: walk.adjust

      location = %{location | required: false, dependent_on: nil}
      resolved = if adjust, do: adjust.(location.node, location.value), else: location.node

      # An object that is read only makes every field inside it read only, as `excluded` reaches them.
      location = %{
        location
        | read_only:
            location.read_only or
              Values.child(Engine.annotations_of(location.node, store), "readOnly") == true or
              Values.child(Values.child(resolved, "annotations"), "readOnly") == true
      }

      # Nothing says what is around a field a view starts at, so nothing around it excludes it.
      counts = walk == nil or index >= walk.from

      case resolve_step(store, resolved, step, location, adjust, in_view, [], 0) do
        nil ->
          {:halt, nil}

        {resolved, location} ->
          case descend(store, step, resolved, location, in_view) do
            {:cont, next} when not counts -> {:cont, %{next | excluded: location.excluded}}
            other -> other
          end
      end
    end)
    |> case do
      nil ->
        nil

      found ->
        # No form holds a path so long, so its items take no title of a list around them.
        title = if length(steps) > Paths.max_steps(), do: nil, else: found.list_title
        %{found | mpath: Enum.reverse(found.mpath), list_title: title}
    end
  end

  defp location(root, start, walk) do
    %{
      node: root,
      value: if(walk, do: walk.value, else: :undefined),
      mpath: start.mpath,
      scopes: start.scopes,
      required: false,
      dependent_on: nil,
      around: :undefined,
      excluded: false,
      read_only: false,
      list_title: Map.get(start, :list_title),
      open: walk == nil or Map.get(walk, :open, false) == true,
      indexed: walk && Map.get(walk, :indexed)
    }
  end

  # A value's lists as tuples of each item and what is inside it, for a walk that looks up many
  # rows, so each is found without going through the rows before it. Nil where no list is inside.
  def indexed(list) when is_list(list),
    do: {:items, list |> Enum.map(&{&1, indexed(&1)}) |> List.to_tuple()}

  def indexed(map) when is_map(map) and not is_struct(map) do
    held =
      for {key, item} <- map, inside = indexed(item), inside != nil, into: %{}, do: {key, inside}

    if held == %{}, do: nil, else: held
  end

  def indexed(_value), do: nil

  defp has_field?(node, key),
    do: is_map(node["properties"]) and Map.has_key?(node["properties"], key)

  # The node a step goes from: through variants, a nullable's other branch and references,
  # with the messages of each on the way, at the same depth.
  # A node that leads back to where it started, through a nullable branch or a reference, names
  # no field, so a walk goes no further than a value can nest.
  defp resolve_step(store, resolved, step, location, adjust, in_view, seen, depth) do
    if not is_map(resolved) or depth > Values.max_reference_depth() do
      nil
    else
      scopes =
        case Values.map(resolved, "messages") do
          nil -> location.scopes
          messages -> location.scopes ++ [{messages, location.depth}]
        end

      location = %{location | scopes: scopes}
      key = resolved["schema"]
      {variant, location} = choose_variant(store, resolved, key, step, location, in_view)

      # An object that can be null has the fields of its other branch.
      inner = variant || if(is_binary(key), do: nil, else: Derived.nullable_of(resolved, store))

      cond do
        inner ->
          resolve_step(
            store,
            adjusted(adjust, inner, location.value),
            step,
            location,
            adjust,
            in_view,
            seen,
            depth + 1
          )

        is_list(resolved["oneOf"]) ->
          nil

        not is_binary(key) ->
          {resolved, location}

        key in seen ->
          nil

        true ->
          target = Engine.reference_of(resolved, store)

          resolve_step(
            store,
            adjusted(adjust, target, location.value),
            step,
            location,
            adjust,
            in_view,
            [key | seen],
            depth + 1
          )
      end
    end
  end

  defp adjusted(nil, node, _value), do: node
  defp adjusted(adjust, node, value), do: adjust.(node, value)

  defp choose_variant(_store, _resolved, key, _step, location, _in_view) when is_binary(key),
    do: {nil, location}

  defp choose_variant(store, resolved, _key, step, location, in_view) do
    variant = Variants.variant_for(resolved, location.value, store)

    with {:key, name} <- step,
         true <- variant != nil and not has_field?(variant, name),
         other when other != nil <- Variants.variant_with(resolved, name, store),
         true <- has_field?(other, name) do
      # In a view, a field of a variant the value does not say it is does not apply.
      {other, %{location | excluded: location.excluded or (in_view and not location.open)}}
    else
      _ -> {variant, location}
    end
  end

  # The node of an open object's values: its `additionalProperties` schema, or any value where it
  # is true, though not in variants no value has chosen.
  defp values_node(resolved) do
    case resolved["additionalProperties"] do
      node when is_map(node) -> node
      true -> if Variants.unchosen?(resolved), do: nil, else: Engine.any_value()
      _ -> nil
    end
  end

  defp descend(_store, {:key, key}, resolved, location, in_view) do
    properties = Values.map(resolved, "properties")
    # A key `required` lists is required whatever `properties` holds.
    {required, dependent_on} = required_by(resolved, key, location.value)

    next =
      cond do
        is_map(properties) and Map.has_key?(properties, key) ->
          node = properties[key]

          %{
            location
            | node: node,
              mpath: [key | location.mpath],
              depth: location.depth + 1,
              list_title: nil,
              excluded: location.excluded or Values.child(node, "excluded") == true
          }

        values_node(resolved) != nil ->
          %{
            location
            | node: values_node(resolved),
              mpath: ["*" | location.mpath],
              depth: location.depth + 1,
              list_title: nil
          }

        true ->
          nil
      end

    case next do
      nil ->
        {:halt, nil}

      next ->
        next = %{next | required: required, dependent_on: dependent_on}

        {:cont,
         if(in_view,
           do: %{
             next
             | around: location.value,
               value: Values.own(location.value, key),
               indexed: if(is_map(location.indexed), do: Map.get(location.indexed, key))
           },
           else: next
         )}
    end
  end

  defp descend(_store, :values, resolved, location, in_view) do
    case values_node(resolved) do
      nil ->
        {:halt, nil}

      additional ->
        # * names no one value.
        next = %{
          location
          | node: additional,
            mpath: ["*" | location.mpath],
            depth: location.depth + 1,
            list_title: nil,
            open: true
        }

        {:cont, if(in_view, do: %{next | around: location.value, value: :undefined}, else: next)}
    end
  end

  # An index or []: every item of an array is described alike.
  defp descend(store, step, resolved, location, in_view) do
    if Values.string(resolved, "type") == "array" do
      node = Map.get(resolved, "items", @string_items)

      next = %{
        location
        | node: node,
          mpath: ["[]" | location.mpath],
          depth: location.depth + 1,
          list_title: Engine.title_of(resolved, store) || location.list_title,
          open: location.open or step == :items
      }

      {value, indexed} =
        case {step, location} do
          {{:index, index}, %{indexed: {:items, items}}} when index < tuple_size(items) ->
            elem(items, index)

          {{:index, index}, %{value: list, indexed: nil}} when is_list(list) ->
            {item_at(list, index), nil}

          _ ->
            {:undefined, nil}
        end

      {:cont, if(in_view, do: %{next | value: value, indexed: indexed}, else: next)}
    else
      {:halt, nil}
    end
  end

  # The item of a list at an index, :undefined past its end, by the list function that walks it fastest.
  defp item_at(list, index) do
    :lists.nth(index + 1, list)
  rescue
    FunctionClauseError -> :undefined
  end

  defp required_by(resolved, key, value) do
    cond do
      key in (Values.list(resolved, "required") || []) ->
        {true, nil}

      is_map(Values.map(resolved, "dependentRequired")) ->
        case List.keyfind(Engine.required_keys(resolved, value), key, 0) do
          {_key, trigger} -> {true, trigger}
          nil -> {false, nil}
        end

      true ->
        {false, nil}
    end
  end

  def lookup(mpath, scopes, title \\ nil), do: Messages.lookup(mpath, scopes, title)
end
