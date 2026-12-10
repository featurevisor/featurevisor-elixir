defmodule FeaturevisorSchemas.Handle do
  @moduledoc """
  A schema's handle, or a field's. Everything it does reads the current
  datafile when it is used, so one handle stays right for the life of an
  application. A handle is a plain term, safe to keep and share.
  """

  alias FeaturevisorSchemas.{
    CheckInfo,
    Derived,
    Engine,
    Issue,
    MessageInfo,
    Messages,
    Option,
    Paths,
    Store,
    ValidationError,
    Values,
    Views
  }

  defstruct [:schemas, :key, :path, :view, options: %{}, form: %{}, steps: []]

  @typedoc "A handle. Read it through this module's functions, since its fields may change."
  @type t :: %__MODULE__{}

  @doc false
  def new(schemas, key, options, steps \\ [], view \\ nil) do
    %__MODULE__{
      schemas: schemas,
      key: key,
      options: options,
      form: Messages.form_messages(options[:messages]),
      steps: steps,
      path: Paths.format(steps),
      view: view
    }
  end

  @doc "The schema's key, such as `signUp`."
  @spec key(t()) :: String.t()
  def key(%__MODULE__{key: key}), do: key

  @doc "The field's path in its schema, such as `address.city` or `items[].name`, or empty for the schema."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{path: path}), do: path

  @doc "Its own key in the object it sits in, such as `city`, or empty for the schema itself."
  @spec name(t()) :: String.t()
  def name(%__MODULE__{steps: []}), do: ""
  def name(%__MODULE__{steps: steps}), do: steps |> List.last() |> Paths.part()

  defp store(handle), do: FeaturevisorSchemas.store(handle.schemas)

  @doc """
  Validates a value: `{:ok, value}` when it passes, or `{:error, issues}`. Maps
  with string or atom keys, lists, primitives and structs are read as JSON has
  them. Checks in code run in order, after the rules. A `:context` given is
  merged over the instance's.
  """
  @spec validate(t(), term(), keyword()) :: {:ok, term()} | {:error, [Issue.t()]}
  def validate(%__MODULE__{} = handle, value, options \\ []) do
    context = context_option(options)
    input = Values.plain(value)
    # The rules run in the schema's evaluation, and checks in code after it.
    {run, located} = answered(handle, context, input)
    checks = if located, do: checks(handle), else: []

    issues =
      if checks == [],
        do: Enum.reverse(run.issues),
        else: run_checks(handle, run, located, checks, input, context)

    if issues == [], do: {:ok, value}, else: {:error, issues}
  end

  @doc "The value when it passes, or raises `FeaturevisorSchemas.ValidationError` with the issues."
  @spec validate!(t(), term(), keyword()) :: term()
  def validate!(handle, value, options \\ []) do
    case validate(handle, value, options) do
      {:ok, value} -> value
      {:error, issues} -> raise ValidationError, schema: handle.key, issues: issues
    end
  end

  @doc "Whether a value passes."
  @spec valid?(t(), term(), keyword()) :: boolean()
  def valid?(handle, value, options \\ []), do: match?({:ok, _}, validate(handle, value, options))

  @doc "The handle for a field at a path, such as `address.city`, `items[].name` or `labels.*`."
  @spec field(t(), String.t()) :: t()
  def field(%__MODULE__{} = handle, path),
    do:
      new(
        handle.schemas,
        handle.key,
        handle.options,
        handle.steps ++ Paths.parse(path),
        handle.view
      )

  # The handle for one of an object's fields by its key, the same handle `field/2`
  # gives when the key reads as itself, and its own for a key such as `a.b`,
  # `*` or `2024`, which a path would read otherwise.
  defp child(handle, key) do
    if key != "" and key != "*" and not Paths.index?(key) and
         not String.contains?(key, [".", "[", "]"]),
       do: field(handle, key),
       else:
         new(
           handle.schemas,
           handle.key,
           handle.options,
           handle.steps ++ [{:key, key}],
           handle.view
         )
  end

  @doc """
  The same handle with an input, such as the values a form has so far: its
  members describe the rules with every mutation whose conditions match that
  input, and the `:context`, applied at every depth.
  """
  @spec with_input(t(), term(), keyword()) :: t()
  def with_input(handle, input, options \\ []) do
    view = %{
      values: Values.plain(input),
      context: context_option(options),
      start: length(handle.steps)
    }

    new(handle.schemas, handle.key, handle.options, handle.steps, view)
  end

  @doc "The fields, relative to this handle, that its mutations' and issues' conditions read."
  @spec reads(t()) :: [String.t()]
  def reads(handle),
    do:
      derive(handle, [], fn _node, _required ->
        Views.reads_of(described_node(handle, nil), store(handle))
      end)

  @doc "Its annotations, over those of a schema its field references."
  @spec annotations(t()) :: map()
  def annotations(handle),
    do: derive(handle, %{}, fn node, _ -> Derived.annotations(node, store(handle)) end)

  # The keys of an object's fields: those its `order` annotation lists, then the rest in key order.
  defp field_keys(handle),
    do: derive(handle, [], fn node, _ -> Derived.field_keys(node, store(handle)) end)

  @doc "An object's fields' handles, in its order, or none for any other value."
  @spec fields(t()) :: [t()]
  def fields(handle), do: Enum.map(field_keys(handle), &child(handle, &1))

  @doc "The HTML validation attributes its rules imply, with required from the object it sits in."
  @spec constraints(t()) :: FeaturevisorSchemas.Constraints.t()
  def constraints(handle),
    do:
      derive(handle, %FeaturevisorSchemas.Constraints{}, fn node, required ->
        Derived.constraints(node, required, store(handle))
      end)

  @doc "An object's fields' constraints by dot path, such as `address.city`."
  @spec field_constraints(t()) :: %{String.t() => FeaturevisorSchemas.Constraints.t()}
  def field_constraints(handle),
    do: derive(handle, %{}, fn node, _ -> Derived.field_constraints(node, store(handle)) end)

  @doc "The choices the field allows, in the order its rules list them, empty when it lists none."
  @spec options(t()) :: [Option.t()]
  def options(handle),
    do: derive(handle, [], fn node, _ -> Derived.options(node, store(handle)) end)

  @doc "An object's fields' choices by dot path, for the fields that list some."
  @spec field_options(t()) :: %{String.t() => [Option.t()]}
  def field_options(handle),
    do: derive(handle, %{}, fn node, _ -> Derived.field_options(node, store(handle)) end)

  @doc "The schema's own choice for a value, or nil."
  @spec option(t(), term()) :: Option.t() | nil
  def option(handle, value) do
    value = Values.plain(value)
    Enum.find(options(handle), &Values.same?(&1.value, value))
  end

  @doc "What the rules say the field renders as, such as `text`, `select` or `date-time`, or nil for a oneOf of shapes."
  @spec render_as(t()) :: String.t() | nil
  def render_as(handle),
    do: derive(handle, nil, fn node, _ -> Derived.render_as(node, store(handle)) end)

  @doc "Whether an option source suggests choices for this field."
  @spec searchable?(t()) :: boolean()
  def searchable?(handle), do: source(handle, :search) != nil

  @doc """
  Suggestions from the field's option source for a query: `{:ok, options}`,
  empty without a source that searches, or the source's `{:error, reason}`.
  """
  @spec search(t(), String.t(), keyword()) :: {:ok, [Option.t()]} | {:error, term()}
  def search(handle, query, options \\ []) do
    case source(handle, :search) do
      nil ->
        {:ok, []}

      source ->
        case source.search.(query, check_info(handle, options)) do
          {:ok, items} when is_list(items) -> suggestions(source, items)
          {:error, reason} -> {:error, reason}
          other -> {:error, {:invalid_search, source.key, other}}
        end
    end
  end

  defp suggestions(source, items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, options} ->
      case Values.plain(item) do
        %Option{} = option ->
          {:cont, {:ok, options ++ [option]}}

        %{"value" => value} = fields ->
          {:cont, {:ok, options ++ [Option.build(value, fields)]}}

        # A map without a value, such as %{"id" => 1}, would vanish from the list unseen.
        map when is_map(map) ->
          {:halt, {:error, {:invalid_search, source.key, item}}}

        value ->
          {:cont, {:ok, options ++ [Option.build(value, nil)]}}
      end
    end)
  end

  @doc """
  The choice for a value: `{:ok, option}` from the schema's own choices or else
  the field's option source, `:error` for none, or the source's `{:error, reason}`.
  """
  @spec lookup(t(), term(), keyword()) :: {:ok, Option.t()} | :error | {:error, term()}
  def lookup(handle, value, options \\ []) do
    with nil <- option(handle, value),
         source when source != nil <- source(handle, :lookup) do
      value = Values.plain(value)

      case source.lookup.(value, check_info(handle, options)) do
        {:ok, fields} -> {:ok, Option.build(value, fields)}
        {:error, reason} -> {:error, reason}
        _ -> :error
      end
    else
      %Option{} = own -> {:ok, own}
      nil -> :error
    end
  end

  @doc """
  Calls back when the datafile changes this handle's schema, until the returned function is called.
  """
  @spec subscribe(t(), (-> any())) :: (-> :ok)
  def subscribe(handle, listener) do
    key = handle.key

    Featurevisor.on(store(handle).instance, :datafile_set, fn details ->
      if key in Map.get(details[:sections] || %{}, "schemas", []), do: listener.()
    end)
  end

  defp context_option(options), do: options |> Map.new() |> Map.get(:context, %{})

  # Runs fun with a run in a read of the schema, so modules see it and its conditions read
  # the context they leave, for what answers nothing on its own.
  defp evaluated(handle, given, fun) do
    Store.read(store(handle), handle.key, context_for(handle, given), fn context, match ->
      fun.(new_run(handle, context, match))
    end)
  end

  # Validates a value against the schema's rules in the schema's evaluation as an answer,
  # so modules see the validation through every phase and observers count it, and answers
  # from what comes back: valid drops the rules' issues, and an evaluation that failed, or
  # invalid with no issue to show, fails the value closed, since no value can be shown to
  # meet rules that could not be read.
  defp answered(handle, given, input) do
    store = store(handle)
    context = context_for(handle, given)

    {evaluation, outcome} =
      Store.evaluate(store, handle.key, context, fn context, match ->
        # The schema, resolved once for the rules and the hash.
        root = Store.entry(store, handle.key)
        {run, located} = apply_rules(handle, input, new_run(handle, context, match), root)
        {validation_answer(run, root), {run, located}}
      end)

    {run, located} = outcome || {new_run(handle, context, fn _, _ -> false end), nil}

    cond do
      evaluation.reason == "valid" ->
        {if(run.issues == [], do: run, else: %{run | issues: []}), located}

      evaluation.reason == :error or run.issues == [] ->
        failed = Engine.report(%{run | issues: []}, root_position(), "refineError", %{})
        {Engine.translate(failed, 1), nil}

      true ->
        {run, located}
    end
  end

  defp root_position, do: Engine.position([], Messages.lookup())

  # What a validation of the schema's rules answers for modules: its reason, and each
  # issue by its path, its code and its mutation, never a value or a message.
  defp validation_answer(run, nil),
    do: %{reason: "schema_not_found", details: %{valid: false, issues: issue_details(run)}}

  defp validation_answer(%{failed: false}, %{"hash" => hash}) when is_binary(hash),
    do: %{reason: "valid", details: %{valid: true, hash: hash, issues: []}}

  defp validation_answer(%{failed: false}, _root),
    do: %{reason: "valid", details: %{valid: true, issues: []}}

  defp validation_answer(run, %{"hash" => hash}) when is_binary(hash),
    do: %{reason: "invalid", details: %{valid: false, hash: hash, issues: issue_details(run)}}

  defp validation_answer(run, _root),
    do: %{reason: "invalid", details: %{valid: false, issues: issue_details(run)}}

  # Oldest first, as the issues are reported.
  defp issue_details(run), do: run.issues |> Enum.reverse() |> Enum.map(&issue_detail/1)

  defp issue_detail(%Issue{mutation: nil} = issue), do: %{path: issue.path, code: issue.code}

  defp issue_detail(issue),
    do: %{path: issue.path, code: issue.code, mutation: issue.mutation}

  # A view's context comes first, with one given to the call merged over it.
  defp context_for(%__MODULE__{view: nil}, given), do: given
  defp context_for(%__MODULE__{view: view}, given), do: Map.merge(view.context, given)

  defp new_run(handle, context, match) do
    sources = %{
      form: handle.form,
      app: FeaturevisorSchemas.app_messages(handle.schemas),
      info: %MessageInfo{context: context}
    }

    Engine.new_run(
      handle.key,
      sources,
      FeaturevisorSchemas.translator(handle.schemas),
      store(handle),
      match
    )
  end

  defp check_info(handle, options) do
    input = if handle.view, do: handle.view.values

    %CheckInfo{
      input: input,
      context: evaluated(handle, context_option(options), & &1.sources.info.context)
    }
  end

  # Where this handle's field sits in its schema, or nil when the datafile lacks
  # it. In a view, the fields around it read the view's values, with the value
  # being validated in the field's place.
  defp locate(handle, value, run, root) do
    store = store(handle)

    case root do
      nil ->
        nil

      root when handle.steps == [] and is_nil(handle.view) ->
        {root, Messages.lookup()}

      root when is_nil(handle.view) ->
        case Store.locate(store, root, handle.steps) do
          nil -> nil
          field -> {field.node, Messages.lookup(field.mpath, field.scopes)}
        end

      root ->
        view = handle.view

        walk = %{
          value: Views.place(view.values, Enum.drop(handle.steps, view.start), value),
          start: view.start,
          adjust: Views.adjuster(run.match, true)
        }

        case Store.locate(store, root, handle.steps, [], [], walk) do
          nil -> nil
          field -> {field.node, Messages.lookup(field.mpath, field.scopes)}
        end
    end
  end

  defp apply_rules(handle, value, run, root) do
    case locate(handle, value, run, root) do
      nil ->
        # A field the schema lacks is not a schema the datafile lacks.
        if root == nil, do: Store.report_missing(run.store, handle.key)

        params =
          if handle.steps == [],
            do: %{"schema" => handle.key},
            else: %{"schema" => handle.key, "field" => handle.path}

        {finish(
           Engine.report(run, Engine.position([], Messages.lookup()), "schemaNotFound", params)
         ), nil}

      {node, lookup} = located ->
        {finish(Engine.validate_node(node, value, run, Engine.position([], lookup))), located}
    end
  end

  # Last, once mutations have named their issues, the application's translate function words them.
  defp finish(run), do: Engine.translate(run, length(run.issues))

  defp root_view?(handle),
    do: handle.steps != [] and handle.view != nil and handle.view.start == 0

  # Whether a source's step reaches a handle's: [] every index, * every key.
  defp reaches?(:items, own), do: own == :items or match?({:index, _}, own)
  defp reaches?(:values, own), do: own == :values or match?({:key, _}, own)
  defp reaches?(step, own), do: step == own

  # The checks in code this handle runs, its sources' lookups first, then its refinements, its own or a field's share.
  defp checks(handle) do
    lookups =
      for source <- handle.options[:option_sources] || [],
          source.lookup,
          do: {source.key, source.message, :lookup, source.path, source.reads, source.lookup}

    refinements =
      for refinement <- handle.options[:refine] || [],
          do:
            {refinement.key, refinement.message, :refine, refinement.path, refinement.reads,
             refinement.check}

    Enum.flat_map(lookups ++ refinements, fn {key, message, kind, path, reads, callable} ->
      owner = Paths.parse(path)
      reads = Enum.map(reads || [], &Paths.parse/1)

      check = %{
        key: key,
        message: message,
        kind: kind,
        path: path,
        steps: owner,
        reads: reads,
        callable: callable
      }

      cond do
        handle.steps == [] ->
          [check]

        # A field's handle carries the checks at or inside it. One that reads other
        # fields needs the whole input, which only a view from the schema's root holds.
        (reads != [] and not root_view?(handle)) or length(owner) < length(handle.steps) ->
          []

        Enum.zip(handle.steps, owner) |> Enum.all?(fn {own, step} -> reaches?(step, own) end) ->
          [%{check | steps: Enum.drop(owner, length(handle.steps))}]

        true ->
          []
      end
    end)
  end

  defp run_checks(handle, run, {node, lookup}, checks, input, context) do
    rule_issues = Enum.reverse(run.issues)
    whole = root_view?(handle)
    check_input = if whole, do: Views.place(handle.view.values, handle.steps, input), else: input
    read_issues = if whole, do: root_rule_issues(handle, check_input, context), else: rule_issues
    info = %CheckInfo{input: check_input, context: run.sources.info.context}

    Enum.reduce(checks, rule_issues, fn check, issues ->
      input
      |> expand(check.steps, [])
      |> Enum.reduce(issues, fn {target_path, target}, issues ->
        if blocked?(target_path, check, rule_issues, read_issues) do
          issues
        else
          case check_code(check, target, info, handle) do
            nil -> issues
            code -> issues ++ report_check(run, node, lookup, code, check, target_path)
          end
        end
      end)
    end)
  end

  defp check_code(check, target, info, handle) do
    case {check.kind, check.callable.(target, info)} do
      {_, {:error, reason}} -> broke(handle, check, reason)
      {:refine, true} -> nil
      {:refine, _} -> "refine"
      {:lookup, {:ok, _}} -> nil
      {:lookup, _} -> "enum"
    end
  rescue
    error -> broke(handle, check, error)
  catch
    _kind, value -> broke(handle, check, value)
  end

  # A check that raises, throws, exits or answers an error fails closed, and says why once.
  defp broke(handle, check, error) do
    Store.check_failed(store(handle), handle.key, check.key, check.path, error)
    "refineError"
  end

  # The concrete paths a check's steps reach in a value, with the value at each.
  defp expand(value, [], path), do: [{path, value}]

  defp expand(value, [:items | rest], path) when is_list(value),
    do:
      value
      |> Enum.with_index()
      |> Enum.flat_map(fn {item, index} -> expand(item, rest, path ++ [index]) end)

  defp expand(value, [:values | rest], path) when is_map(value),
    do: Enum.flat_map(value, fn {key, item} -> expand(item, rest, path ++ [key]) end)

  defp expand(value, [{:index, index} | rest], path)
       when is_list(value) and index < length(value),
       do: expand(Enum.at(value, index), rest, path ++ [index])

  defp expand(value, [{:key, key} | rest], path) when is_map(value) and is_map_key(value, key),
    do: expand(value[key], rest, path ++ [key])

  defp expand(_value, _steps, _path), do: []

  defp blocked?(target_path, check, rule_issues, read_issues) do
    Enum.any?(rule_issues, &Paths.at_or_inside?(&1.path, target_path)) or
      Enum.any?(check.reads, fn read ->
        Enum.any?(read_issues, &Paths.matches_steps?(&1.path, read))
      end)
  end

  defp root_rule_issues(handle, input, given) do
    store = store(handle)

    case Store.entry(store, handle.key) do
      nil ->
        []

      root ->
        evaluated(handle, given, fn run ->
          run =
            Engine.validate_node(
              root,
              input,
              %{run | translate: nil},
              Engine.position([], Messages.lookup())
            )

          Enum.reverse(run.issues)
        end)
    end
  end

  defp report_check(run, node, found, code, check, path) do
    store = run.store

    lookup =
      case Store.locate(store, node, Paths.steps_of(path), found.mpath, found.scopes) do
        nil -> Messages.lookup(found.mpath ++ Enum.map(path, &to_string/1), found.scopes)
        field -> Messages.lookup(field.mpath, field.scopes, Engine.title_of(field.node, store))
      end

    params =
      if check.kind == :refine, do: %{"refine" => check.key}, else: %{"optionSource" => check.key}

    own = if code == "refineError", do: nil, else: check.message
    reporting = %{run | issues: []}

    reported = Engine.report(reporting, Engine.position(path, lookup), code, params, own)
    Engine.translate(reported, length(reported.issues)).issues
  end

  defp source(handle, function) do
    own = handle.steps

    Enum.find(handle.options[:option_sources] || [], fn source ->
      steps = Paths.parse(source.path)
      exact = length(steps) == length(own)
      holder = length(steps) == length(own) + 1 and Enum.at(steps, length(own)) == :items

      Map.get(source, function) != nil and (exact or holder) and
        Enum.zip(own, steps) |> Enum.all?(fn {own, step} -> reaches?(step, own) end)
    end)
  end

  defp described_node(handle, view), do: elem(describe(handle, view) || {nil, false}, 0)

  defp describe(handle, view) do
    store = store(handle)

    case Store.entry(store, handle.key) do
      nil ->
        nil

      root when is_nil(view) ->
        case Store.locate(store, root, handle.steps) do
          nil -> nil
          field -> {field.node, field.required}
        end

      root ->
        # A view's mutations match in a read of the schema, with the view's context.
        Store.read(store, handle.key, view.context, fn _context, match ->
          adjust = Views.adjuster(match)
          walk = %{value: view.values, start: view.start, adjust: adjust}

          case Store.locate(store, root, handle.steps, [], [], walk) do
            nil -> nil
            field -> {Views.resolve_tree(field.node, field.value, adjust, store), field.required}
          end
        end)
    end
  end

  # What a member derives from the node.
  defp derive(handle, otherwise, make) do
    if Store.entry(store(handle), handle.key) == nil do
      otherwise
    else
      {node, required} = describe(handle, handle.view) || {nil, false}
      make.(node, required)
    end
  end
end
