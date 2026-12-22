defmodule Featurevisor.Server do
  @moduledoc false
  use GenServer

  alias Featurevisor.{DatafileStore, EntityCollection, StickyStore}
  alias Featurevisor.Module, as: FeaturevisorModule

  @empty_datafile %{
    "schemaVersion" => "2",
    "revision" => "unknown",
    "segments" => %{},
    "features" => %{},
    "variables" => %{}
  }

  @closed_snapshot %{
    datafile: @empty_datafile,
    context: %{},
    sticky_features: nil,
    sticky_variables: nil,
    generation: 0,
    log_level: :fatal,
    reports_debug: false,
    on_diagnostic: nil,
    modules: [],
    evaluation_modules: [],
    observers: [],
    pending_modules: [],
    subscriptions: [],
    listeners: %{},
    regex_cache: nil,
    closed: true
  }
  @request_cache_key {__MODULE__, :request_cache}

  def start(options) do
    GenServer.start(__MODULE__, options)
  end

  def start_link(options) do
    case Map.get(options, :name) do
      nil -> GenServer.start_link(__MODULE__, options)
      name -> GenServer.start_link(__MODULE__, options, name: name)
    end
  end

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true, write_concurrency: true])

    {:ok, store} = DatafileStore.start(self())
    Process.monitor(store)
    {:ok, sticky_store} = StickyStore.start(self())
    Process.monitor(sticky_store)

    sticky_table =
      StickyStore.create(
        sticky_store,
        Map.get(options, :sticky_features),
        Map.get(options, :sticky_variables)
      )

    regex_cache = DatafileStore.create(store, @empty_datafile)

    snapshot = %{
      reports_debug: false,
      datafile: @empty_datafile,
      context: Map.get(options, :context, %{}),
      sticky_features: Map.get(options, :sticky_features),
      sticky_variables: Map.get(options, :sticky_variables),
      sticky_table: sticky_table,
      generation: 0,
      log_level: Map.get(options, :log_level, :info),
      on_diagnostic: Map.get(options, :on_diagnostic),
      modules: [],
      evaluation_modules: [],
      observers: [],
      pending_modules: [],
      subscriptions: [],
      listeners: %{},
      regex_cache: regex_cache,
      closed: false
    }

    snapshot = reports_debug(snapshot)
    publish(table, snapshot)

    {:ok,
     %{
       table: table,
       snapshot: snapshot,
       store: store,
       sticky_store: sticky_store,
       dependency_index: nil
     }}
  end

  @impl true
  def handle_call(:table, _from, state), do: {:reply, state.table, state}

  def handle_call({:set_datafile, incoming, replace}, from, state) do
    if state.snapshot.closed do
      {:reply, :closed, state}
    else
      previous = state.snapshot.datafile
      current = if replace, do: incoming, else: merge_datafile(previous, incoming)

      # Only a datafile_set listener or an info diagnostic receiver reads the
      # details, so only then are they and the dependency closure worked out.
      # Without them the index is dropped, and the next update that is read
      # builds it again from the datafile it has.
      {details, index} =
        if receives?(state.snapshot, :datafile_set, :info),
          do: datafile_details(previous, current, replace, state.dependency_index, incoming),
          else: {nil, nil}

      handle_call(
        {:update,
         fn snapshot ->
           {{:ok, details},
            snapshot
            |> Map.put(:datafile, current)
            |> Map.put(:normalization_update, {replace, incoming})}
         end},
        from,
        %{state | dependency_index: index}
      )
    end
  end

  def handle_call({:update, fun}, _from, state) do
    {reply, snapshot} = fun.(state.snapshot)

    datafile_changed =
      Map.has_key?(snapshot, :normalization_update) or
        snapshot.datafile !== state.snapshot.datafile

    snapshot = reports_debug(%{snapshot | generation: state.snapshot.generation + 1})

    snapshot =
      if snapshot.sticky_features !== state.snapshot.sticky_features or
           snapshot.sticky_variables !== state.snapshot.sticky_variables do
        %{
          snapshot
          | sticky_table:
              StickyStore.create(
                state.sticky_store,
                snapshot.sticky_features,
                snapshot.sticky_variables
              )
        }
      else
        snapshot
      end

    snapshot =
      if datafile_changed do
        cache =
          case snapshot[:normalization_update] do
            {false, incoming} ->
              DatafileStore.create(
                state.store,
                nil,
                state.snapshot.regex_cache,
                incoming
              )

            _ ->
              DatafileStore.create(state.store, snapshot.datafile)
          end

        %{snapshot | regex_cache: cache}
      else
        snapshot
      end

    snapshot = Map.delete(snapshot, :normalization_update)
    publish(state.table, snapshot)

    # A count that moves only when the datafile does, which the generation, moving on every
    # update of context, sticky values and modules, cannot tell, for what a package keeps of it.
    if datafile_changed,
      do: :ets.update_counter(state.table, :datafile_generation, 1, {:datafile_generation, 0})

    # Moves only when the schemas do, so what follows from them alone outlives a merge of
    # anything else. A section a merge leaves alone is the same term, which costs nothing to compare.
    if datafile_changed and schemas_of(snapshot) !== schemas_of(state.snapshot),
      do: :ets.update_counter(state.table, :schemas_generation, 1, {:schemas_generation, 0})

    # What an evaluation can answer follows these, which listener and diagnostic registrations,
    # moving the generation too, do not.
    if datafile_changed or snapshot.context !== state.snapshot.context or
         snapshot.sticky_features !== state.snapshot.sticky_features or
         snapshot.sticky_variables !== state.snapshot.sticky_variables or
         snapshot.modules !== state.snapshot.modules,
       do: :ets.update_counter(state.table, :change_count, 1, {:change_count, 0})

    # An observer that failed is reported again for the next datafile.
    if datafile_changed, do: forget_observer_failures(state.table, snapshot.regex_cache)

    if snapshot.regex_cache != state.snapshot.regex_cache,
      do: DatafileStore.retire(state.store, state.snapshot.regex_cache)

    if snapshot.sticky_table != state.snapshot.sticky_table,
      do: StickyStore.retire(state.sticky_store, state.snapshot.sticky_table)

    # Compact the large temporary update heap, without adding collection work
    # to evaluations or ordinary context, sticky and module state changes.
    {:reply, reply, %{state | snapshot: snapshot},
     if(datafile_changed, do: :hibernate, else: :infinity)}
  end

  def handle_call(:close, _from, state) do
    snapshot = state.snapshot
    modules = snapshot.modules

    snapshot = %{
      snapshot
      | closed: true,
        modules: [],
        evaluation_modules: [],
        observers: [],
        subscriptions: [],
        listeners: %{},
        generation: snapshot.generation + 1
    }

    publish(state.table, snapshot)
    {:reply, modules, %{state | snapshot: snapshot}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, store, reason}, %{store: store} = state),
    do: {:stop, {:datafile_store_exit, reason}, state}

  def handle_info({:DOWN, _ref, :process, store, reason}, %{sticky_store: store} = state),
    do: {:stop, {:sticky_store_exit, reason}, state}

  @impl true
  def terminate(_reason, state) do
    case state.snapshot do
      snapshot when is_map(snapshot) ->
        publish(state.table, %{
          snapshot
          | closed: true,
            modules: [],
            evaluation_modules: [],
            observers: [],
            subscriptions: [],
            listeners: %{}
        })

        modules = snapshot.modules

        task =
          Task.async(fn ->
            Enum.each(modules, fn module ->
              if module.close do
                try do
                  module.close.()
                rescue
                  _error -> :ok
                catch
                  _kind, _reason -> :ok
                end
              end
            end)
          end)

        Task.await(task, :infinity)

      _ ->
        :ok
    end

    :ok
  end

  # Whether anything receives a :debug diagnostic, the instance's handler or a module's, so
  # an evaluation builds the diagnostic of how it went only then.
  defp reports_debug(snapshot) do
    receives =
      Featurevisor.Diagnostic.allowed?(snapshot.log_level, :debug) or
        Enum.any?(snapshot.subscriptions, &Featurevisor.Diagnostic.allowed?(&1.log_level, :debug))

    %{snapshot | reports_debug: receives}
  end

  @doc false
  # Deletes the records of observers that failed with an earlier datafile. One recorded
  # against the current datafile, since its snapshot was published, stays, or that failure
  # would be reported twice.
  def forget_observer_failures(table, current) do
    :ets.select_delete(table, [
      {{{:observer_failed, :_, :"$1"}}, [{:"=/=", :"$1", {:const, current}}], [true]}
    ])
  end

  def update(pid, fun), do: GenServer.call(pid, {:update, fun})

  def set_datafile(pid, incoming, replace),
    do: GenServer.call(pid, {:set_datafile, incoming, replace})

  def table(pid), do: GenServer.call(pid, :table)

  # How often what an evaluation can answer from has changed.
  def change_count(table) do
    case :ets.lookup(table, :change_count) do
      [{_, count}] -> count
      [] -> 0
    end
  end

  defp schemas_of(%{datafile: datafile}) when is_map(datafile), do: datafile["schemas"]
  defp schemas_of(_snapshot), do: nil

  def close(pid), do: GenServer.call(pid, :close)

  def snapshot(table) do
    case Process.get(@request_cache_key) do
      nil -> read_snapshot(table)
      cache -> cached_snapshot(table, cache)
    end
  end

  def with_request_cache(fun) do
    previous = Process.get(@request_cache_key)
    Process.put(@request_cache_key, %{pinned: []})

    try do
      fun.()
    after
      Process.get(@request_cache_key, %{})
      |> Map.get(:pinned, [])
      |> Enum.each(&StickyStore.unpin/1)

      if is_nil(previous),
        do: Process.delete(@request_cache_key),
        else: Process.put(@request_cache_key, previous)
    end
  end

  def seed_request_cache(table, snapshot) do
    if cache = Process.get(@request_cache_key) do
      cache =
        if not snapshot.closed and snapshot.sticky_table not in cache.pinned and
             StickyStore.pin(snapshot.sticky_table) do
          Map.put(cache, :pinned, [snapshot.sticky_table | cache.pinned])
        else
          cache
        end

      Process.put(@request_cache_key, Map.put(cache, table, {snapshot.generation, snapshot}))
    end

    :ok
  end

  defp cached_snapshot(table, cache) do
    generation = :ets.lookup_element(table, :generation, 2)

    case Map.get(cache, table) do
      {^generation, snapshot} ->
        snapshot

      _ ->
        cache_and_read_snapshot(table, cache)
    end
  rescue
    ArgumentError -> @closed_snapshot
  end

  defp cache_and_read_snapshot(table, cache) do
    snapshot = read_snapshot(table)

    cond do
      snapshot.closed or snapshot.sticky_table in cache.pinned ->
        Process.put(@request_cache_key, Map.put(cache, table, {snapshot.generation, snapshot}))
        snapshot

      StickyStore.pin(snapshot.sticky_table) ->
        current = read_snapshot(table)

        if current.generation == snapshot.generation and not current.closed do
          cache = Map.put(cache, :pinned, [snapshot.sticky_table | cache.pinned])
          Process.put(@request_cache_key, Map.put(cache, table, {snapshot.generation, snapshot}))
          snapshot
        else
          StickyStore.unpin(snapshot.sticky_table)
          cache_and_read_snapshot(table, cache)
        end

      true ->
        current = read_snapshot(table)

        if current.generation == snapshot.generation,
          do: @closed_snapshot,
          else: cache_and_read_snapshot(table, cache)
    end
  end

  defp read_snapshot(table) do
    case :ets.lookup(table, :snapshot) do
      [{:snapshot, snapshot}] -> snapshot
      [] -> @closed_snapshot
    end
  rescue
    ArgumentError -> @closed_snapshot
  end

  # Validate the generation after pinning it. Retirement can race with an
  # unvalidated reader, but never with one already using the generation.
  def with_snapshot(table, fun) do
    snap = snapshot(table)

    cond do
      snap.closed ->
        fun.(@closed_snapshot)

      pin(snap.regex_cache) and StickyStore.pin(snap.sticky_table) ->
        use_snapshot(table, snap, fun)

      true ->
        unpin(snap.regex_cache)

        current = snapshot(table)

        if current.regex_cache == snap.regex_cache and current.sticky_table == snap.sticky_table,
          do: fun.(@closed_snapshot),
          else: with_snapshot(table, fun)
    end
  end

  defp use_snapshot(table, snap, fun) do
    if unchanged?(table, snap) or current?(snapshot(table), snap) do
      try do
        fun.(snap)
      after
        unpin(snap.regex_cache)
        StickyStore.unpin(snap.sticky_table)
      end
    else
      unpin(snap.regex_cache)
      StickyStore.unpin(snap.sticky_table)
      with_snapshot(table, fun)
    end
  end

  # Whether the snapshot is still the published one, by its generation, which every update
  # moves, so a getter copies the snapshot out of the table once rather than twice. Published
  # but not yet numbered, a snapshot reads as changed, and the full check below decides.
  defp unchanged?(table, snap) do
    :ets.lookup_element(table, :generation, 2) == snap.generation
  rescue
    ArgumentError -> false
  end

  defp current?(current, snap) do
    current.regex_cache == snap.regex_cache and current.sticky_table == snap.sticky_table and
      not current.closed
  end

  defp pin(table) do
    :ets.safe_fixtable(table, true)
  rescue
    ArgumentError -> false
  end

  defp unpin(table) do
    :ets.safe_fixtable(table, false)
  rescue
    ArgumentError -> :ok
  end

  # The datafile's own keys. Every other top level key is a section, or carried as it is.
  @datafile_keys ~w(schemaVersion revision featurevisorVersion segments features variables)

  @doc false
  def section_names(datafile),
    do: for({name, value} <- datafile, name not in @datafile_keys, is_map(value), do: name)

  def materialize_datafile(datafile) do
    Enum.reduce(["features", "variables", "segments"], datafile, fn kind, result ->
      Map.put(result, kind, EntityCollection.materialize(datafile[kind] || %{}))
    end)
  end

  defp publish(table, snapshot) do
    datafile =
      Enum.reduce(["features", "variables", "segments"], snapshot.datafile, fn kind, result ->
        Map.put(result, kind, %EntityCollection{table: snapshot.regex_cache, kind: kind})
      end)

    # Sections are read by entry from the store, so a snapshot read copies none of them.
    datafile =
      Enum.reduce(section_names(snapshot.datafile), datafile, fn name, result ->
        Map.put(result, name, %EntityCollection{
          table: snapshot.regex_cache,
          kind: {:section, name}
        })
      end)

    published = %{
      snapshot
      | datafile: datafile,
        sticky_features:
          if(is_nil(snapshot.sticky_features),
            do: nil,
            else: StickyStore.view(snapshot.sticky_table, :features)
          ),
        sticky_variables:
          if(is_nil(snapshot.sticky_variables),
            do: nil,
            else: StickyStore.view(snapshot.sticky_table, :variables)
          )
    }

    :ets.insert(table, {:snapshot, published})
    :ets.insert(table, {:generation, snapshot.generation})
  end

  def parse_datafile(datafile) when is_binary(datafile), do: Jason.decode(datafile)
  def parse_datafile(datafile) when is_map(datafile), do: {:ok, datafile}
  def parse_datafile(_), do: {:error, ArgumentError.exception("Invalid datafile")}

  def valid_datafile?(datafile) do
    is_map(datafile) and is_binary(datafile["schemaVersion"]) and
      is_binary(datafile["revision"]) and is_map(datafile["segments"]) and
      is_map(datafile["features"]) and
      (is_nil(datafile["variables"]) or is_map(datafile["variables"]))
  end

  def merge_datafile(existing, incoming) do
    merged = %{
      "schemaVersion" => incoming["schemaVersion"],
      "revision" => incoming["revision"],
      "featurevisorVersion" => incoming["featurevisorVersion"],
      "segments" => Map.merge(existing["segments"] || %{}, incoming["segments"] || %{}),
      "features" => Map.merge(existing["features"] || %{}, incoming["features"] || %{}),
      "variables" => Map.merge(existing["variables"] || %{}, incoming["variables"] || %{})
    }

    # Sections merge by entry, as segments do. A top level value that is not an object is replaced whole.
    extras = fn datafile -> Map.drop(datafile, @datafile_keys) end

    Map.merge(extras.(existing), extras.(incoming), fn _name, previous, next ->
      if is_map(previous) and is_map(next), do: Map.merge(previous, next), else: next
    end)
    |> Map.merge(merged)
  end

  @doc false
  # The entries of each section whose hash changed, by section name, for modules that cache by entry.
  def changed_sections(previous, current) do
    Enum.uniq(section_names(previous) ++ section_names(current))
    |> Map.new(fn name ->
      before = if is_map(previous[name]), do: previous[name], else: %{}
      next = if is_map(current[name]), do: current[name], else: %{}
      hash = fn entry -> if is_map(entry), do: entry["hash"], else: nil end

      changed =
        Enum.filter(Map.keys(before), fn key ->
          old = hash.(before[key])
          new = hash.(next[key])
          not Map.has_key?(next, key) or old in [nil, ""] or new in [nil, ""] or old != new
        end)

      {name, Enum.sort(changed ++ (Map.keys(next) -- Map.keys(before)))}
    end)
  end

  @doc false
  # Whether an event's details reach anyone: a listener, or a receiver of the
  # diagnostic the SDK reports with them, at its level.
  def receives?(snapshot, event, level) do
    Map.get(snapshot.listeners, event, []) != [] or
      Featurevisor.Diagnostic.allowed?(snapshot.log_level, level) or
      Enum.any?(snapshot.subscriptions, &Featurevisor.Diagnostic.allowed?(&1.log_level, level))
  end

  @doc false
  # The top level keys whose values differ between two contexts, sorted. A merge
  # can change only the keys it carries, given as incoming, and a replace any key
  # of either context. nil is a value, so a key set to nil where it was absent
  # has changed. `!=` compares numbers by value, so 30 and 30.0 are the same,
  # and maps key by key and lists item by item.
  def changed_context_keys(previous, next, nil) do
    changed =
      Enum.filter(Map.keys(previous), &(not Map.has_key?(next, &1) or previous[&1] != next[&1]))

    Enum.sort(changed ++ Enum.reject(Map.keys(next), &Map.has_key?(previous, &1)))
  end

  def changed_context_keys(previous, next, incoming) do
    incoming
    |> Map.keys()
    |> Enum.filter(&(not Map.has_key?(previous, &1) or previous[&1] != next[&1]))
    |> Enum.sort()
  end

  def datafile_details(previous, current, replace, index \\ nil, incoming \\ nil) do
    if Enum.all?(["features", "variables", "segments"], &(map_size(previous[&1] || %{}) == 0)) do
      # Every incoming entity is already announced. Defer graph traversal until
      # an update can affect definitions retained from an earlier datafile.
      {%{
         revision: current["revision"],
         previousRevision: previous["revision"],
         revisionChanged: previous["revision"] != current["revision"],
         features: current["features"] |> Map.keys() |> Enum.sort(),
         variables: (current["variables"] || %{}) |> Map.keys() |> Enum.sort(),
         segments: (current["segments"] || %{}) |> Map.keys() |> Enum.sort(),
         replaced: replace,
         sections: changed_sections(previous, current)
       }, index}
    else
      dependent_datafile_details(previous, current, replace, index, incoming)
    end
  end

  defp dependent_datafile_details(previous, current, replace, index, incoming) do
    touched = if replace or is_nil(incoming), do: nil, else: incoming
    changed = changed_entities(previous, current, touched, "features")
    variables = changed_entities(previous, current, touched, "variables")

    segments =
      Enum.filter(
        touched_keys(previous, current, touched, "segments"),
        &(get_in(previous, ["segments", &1]) != get_in(current, ["segments", &1]))
      )

    {features, variables, index} =
      if index || changed != [] || variables != [] || segments != [] do
        index = index || Featurevisor.DependencyIndex.new(previous)
        {features, variables} = expand_dependencies(index.reverse, changed, variables, segments)
        index = Featurevisor.DependencyIndex.update(index, previous, current, touched)
        {features, variables} = expand_dependencies(index.reverse, features, variables, segments)
        {features, variables, index}
      else
        {changed, variables, index}
      end

    {%{
       revision: current["revision"],
       previousRevision: previous["revision"],
       revisionChanged: previous["revision"] != current["revision"],
       features: Enum.sort(features),
       variables: Enum.sort(variables),
       # The dependency expansion adds features and variables only, so these are
       # the changed definitions.
       segments: Enum.sort(segments),
       replaced: replace,
       sections: changed_sections(previous, current)
     }, index}
  end

  defp touched_keys(previous, current, nil, kind),
    do: Enum.uniq(Map.keys(previous[kind] || %{}) ++ Map.keys(current[kind] || %{}))

  defp touched_keys(_previous, _current, incoming, kind), do: Map.keys(incoming[kind] || %{})

  defp changed_entities(previous, current, touched, kind) do
    keys =
      Enum.uniq(Map.keys(previous[kind] || %{}) ++ Map.keys((touched || current)[kind] || %{}))

    Enum.filter(keys, fn key ->
      old = get_in(previous, [kind, key, "hash"])
      new = get_in(current, [kind, key, "hash"])
      old in [nil, ""] or new in [nil, ""] or old != new
    end)
  end

  defp expand_dependencies(graph, features, variables, segments) do
    roots =
      Enum.map(features, &{"features", &1}) ++
        Enum.map(variables, &{"variables", &1}) ++ Enum.map(segments, &{"segments", &1})

    # Keep leaf notifications in the result without scheduling a traversal for
    # each retained hashless root or each terminal dependent.
    pending = Enum.filter(roots, &Map.has_key?(graph, &1))
    affected = dependency_closure(pending, MapSet.new(roots), graph)

    {for({"features", key} <- affected, do: key), for({"variables", key} <- affected, do: key)}
  end

  defp dependency_closure([], affected, _graph), do: affected

  defp dependency_closure([key | rest], affected, graph) do
    next = Map.get(graph, key, MapSet.new()) |> MapSet.difference(affected)
    pending = Enum.filter(next, &Map.has_key?(graph, &1))
    dependency_closure(pending ++ rest, MapSet.union(affected, next), graph)
  end

  def module_id(%FeaturevisorModule{id: nil} = module), do: %{module | id: make_ref()}
  def module_id(%FeaturevisorModule{} = module), do: module
end
