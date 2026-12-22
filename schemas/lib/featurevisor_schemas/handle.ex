defmodule FeaturevisorSchemas.Handle do
  @moduledoc """
  A schema's handle, or a field's. Everything it does reads the current
  datafile when it is used, so one handle stays right for the life of an
  application. A handle is a plain term, safe to keep and share.
  """

  alias FeaturevisorSchemas.{
    CheckInfo,
    Dependents,
    Derived,
    Engine,
    Error,
    FormData,
    Issue,
    MessageInfo,
    Messages,
    Option,
    Paths,
    Progress,
    Reading,
    Store,
    Values,
    Views
  }

  # How often defaults are read again under what they gave. Two that depend on each other never settle.
  @max_starting_rounds 10
  # The most schemas a form starts through, one inside another.
  @max_reference_depth Values.max_reference_depth()

  defstruct [:schemas, :key, :view, options: %{}, form: %{}, steps: []]

  @typedoc "A handle. Read it through this module's functions, since its fields may change."
  @type t :: %__MODULE__{}

  # A schema's own handle. Its checks in code have their paths read here, once for it and for every
  # view and field's handle it gives.
  @doc false
  def new(schemas, key, options),
    do: new(schemas, key, Map.put(options, :checks, checks_in(options)), [], nil)

  defp new(schemas, key, options, steps, view) do
    %__MODULE__{
      schemas: schemas,
      key: key,
      options: options,
      form: Messages.form_messages(options[:messages]),
      steps: steps,
      view: view
    }
  end

  @doc "The schema's key, such as `signUp`."
  @spec key(t()) :: String.t()
  def key(%__MODULE__{key: key}), do: key

  @doc "The field's path in its schema, such as `address.city` or `items[].name`, or empty for the schema."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{steps: steps}), do: Paths.format(steps)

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

  The value on success is the value as the rules read it, which is what to send
  or store. A value they read as it is comes back as it was given, a struct
  included. One they change, by leaving out fields that are `excluded` or blank
  and by trimming text, comes back as the maps and lists the package works with.
  The value given never changes. Giving `:undefined` to a field's handle says it
  has no value, which passes unless the object around it requires the field.
  """
  @spec validate(t(), term(), keyword()) :: {:ok, term()} | {:error, [Issue.t()]}
  def validate(%__MODULE__{} = handle, value, options \\ []) do
    context = context_option(options)
    input = plain(value)
    # The rules run in the schema's evaluation, and checks in code after it.
    {run, located, read} = answered(handle, context, input)
    checks = if located, do: checks(handle), else: []

    issues =
      if checks == [],
        do: Enum.reverse(run.issues),
        else: run_checks(handle, run, located, checks, context)

    cond do
      issues != [] -> {:error, issues}
      read == input -> {:ok, value}
      true -> {:ok, read}
    end
  end

  defp plain(:undefined), do: :undefined
  defp plain(value), do: Values.plain(value)

  @doc "The value when it passes, or raises `FeaturevisorSchemas.Error` with the issues."
  @spec validate!(t(), term(), keyword()) :: term()
  def validate!(handle, value, options \\ []) do
    case validate(handle, value, options) do
      {:ok, value} -> value
      {:error, issues} -> raise Error, schema: handle.key, issues: issues
    end
  end

  @doc "Whether a value passes."
  @spec valid?(t(), term(), keyword()) :: boolean()
  def valid?(handle, value, options \\ []), do: match?({:ok, _}, validate(handle, value, options))

  @doc "The handle for a field at a path, such as `address.city`, `items[].name` or `labels.*`."
  @spec field(t(), String.t() | non_neg_integer()) :: t()
  def field(%__MODULE__{} = handle, index) when is_integer(index) and index >= 0,
    do:
      new(
        handle.schemas,
        handle.key,
        handle.options,
        handle.steps ++ [{:index, index}],
        handle.view
      )

  def field(%__MODULE__{} = handle, path),
    do:
      new(
        handle.schemas,
        handle.key,
        handle.options,
        handle.steps ++ Paths.parse(path),
        handle.view
      )

  @doc false
  # The handle for one of an object's fields by its key, the same handle `field/2`
  # gives when the key reads as itself, and its own for a key such as `a.b`,
  # `*` or `2024`, which a path would read otherwise.
  def child(handle, key) do
    if Paths.reads_as_key?(key),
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
  input, and the `:context`, applied at every depth. It answers for the input as
  it is now, so make another when a value changes. One made from a view keeps
  that view's context, under the one given.
  """
  @spec with_input(t(), term(), keyword()) :: t()
  def with_input(handle, input, options \\ []) do
    given = context_option(options)
    view = handle.view
    # A view made from a view keeps its context, under what this one is given.
    own = view && view.context
    context = if own, do: Map.merge(own, given || %{}), else: given
    inside = if view, do: Enum.drop(handle.steps, view.start), else: []

    # A field of a view keeps the view's whole input, with this field's value replaced, so the
    # mutations around it still see the rest. One that names no single place starts at itself.
    placed =
      view != nil and Enum.all?(inside, &match?({kind, _} when kind in [:key, :index], &1)) and
        Views.placeable?(view.values, inside)

    view =
      if placed,
        do: %{
          values: Views.place(view.values, inside, plain(input)),
          context: context,
          start: view.start
        },
        else: %{values: plain(input), context: context, start: length(handle.steps)}

    new(handle.schemas, handle.key, handle.options, handle.steps, view)
  end

  @doc """
  The fields, relative to this handle, that its mutations' and issues' conditions read, and on
  the schema's handle what its checks in code and option sources say they read.
  """
  @spec reads(t()) :: [String.t()]
  def reads(handle) do
    own =
      derive(
        handle,
        [],
        fn _described -> Views.reads_of(written(handle), store(handle)) end,
        false
      )

    extra =
      handle
      |> check_paths()
      |> Enum.flat_map(& &1.reads)
      |> Enum.map(&Dependents.canonical_read/1)
      |> Enum.uniq()
      |> Enum.reject(&(&1 in own))

    own ++ extra
  end

  # The checks of the schema's handle, for the field each is on and what it says it reads. An
  # option source that only searches reads fields too.
  defp check_paths(%__MODULE__{steps: []} = handle), do: handle.options.checks
  defp check_paths(_handle), do: []

  @doc """
  The fields, relative to this handle, whose rules read the field at `path`, so a form
  validates them again when it changes: where a mutation's or an issue entry's conditions
  read it, the fields that mutation changes and the field that entry reports at, matching now
  or not. A field told of what is inside it, such as a list whose items may not repeat, is
  one of what is inside. A row's path, such as `items.2.room`, gives that row's fields,
  `items.2.price`.
  """
  @spec dependents(t(), String.t()) :: [String.t()]
  def dependents(handle, path) do
    steps = Paths.parse(path)

    # No form holds a field so deep.
    if length(steps) > Paths.max_steps(), do: [], else: dependents_at(handle, steps)
  end

  defp dependents_at(handle, steps) do
    known =
      derive(
        handle,
        %{index: %{}, keys: [], reaching: %{}},
        fn _described -> dependents_index(handle) end,
        false
      )

    general = Store.with_open_keys(store(handle), written(handle), steps)
    read = Dependents.canonical_read(general)
    changed = named(known.index, known.keys, read, general, steps)
    list = Enum.map(changed, &Paths.format/1)

    case check_paths(handle) do
      [] ->
        list

      checks ->
        reaching = named(known.reaching, Map.keys(known.reaching), read, general, steps)
        checked(list, checks, changed, reaching, read, steps)
    end
  end

  # The steps of the fields an index names for a change at `steps`: those of what reads this
  # field, what reads around it and what reads inside it, the field itself left out.
  defp named(index, keys, read, general, steps) do
    read_steps = Paths.parse(read)

    at = fn key, key_steps ->
      Enum.map(Map.get(index, key, []), &Dependents.place_dependent(&1, key_steps, steps))
    end

    # A change inside what a rule reads changes what it reads, so what reads around this field
    # is a dependent too, the nearest first and never the whole value. Only the prefixes are
    # looked up, not the whole index.
    around =
      for n <- (length(steps) - 1)..1//-1,
          key = general |> Enum.take(n) |> Dependents.canonical_read(),
          is_map_key(index, key),
          dependent <- at.(key, Paths.parse(key)),
          do: dependent

    # A change here changes everything inside it, so what reads a field inside is a dependent
    # too, except the fields at or inside this one, which validating it covers.
    within = fn inner ->
      byte_size(inner) > byte_size(read) and String.starts_with?(inner, read) and
        binary_part(inner, byte_size(read), 1) in [".", "["] and
        Paths.at_or_inside?(Paths.parse(inner), read_steps)
    end

    inner = for key <- keys, within.(key), dependent <- at.(key, Paths.parse(key)), do: dependent

    Enum.uniq(
      Enum.reject(at.(read, read_steps), &(&1 == steps)) ++
        Enum.reject(around ++ inner, &Paths.at_or_inside?(&1, steps))
    )
  end

  # What a check in code or an option source reads makes its field one to validate again,
  # named as the check names it. One that reads its own field across rows or keys, such as a
  # unique email, makes the fields of the others dependents. A check can name any one row or
  # key, which a schema's rules cannot, so its paths are compared by step.
  defp checked(list, checks, changed, reached, read, steps) do
    # A check also waits while a field it reads, or its own, is malformed, so what changes the
    # rules there changes its answer.
    waits_for = fn waited ->
      length = length(waited)

      Enum.any?(changed, &(length(&1) >= length and meets?(waited, &1))) or
        Enum.any?(reached, &meets?(waited, &1))
    end

    # Asked for every row or key at once, the field of the others is the field itself.
    others = if Enum.any?(steps, &(&1 in [:items, :values])), do: read

    heads = heads_of([steps | changed ++ reached])

    Enum.reduce(checks, list, fn check, list ->
      %{steps: owner, reads: reads, target: target} = check

      asked? =
        may_meet?(heads, check.heads) and target not in list and
          (not Paths.at_or_inside?(owner, steps) or target == others) and
          (Enum.any?(reads, &(meets?(&1, steps) or waits_for.(&1))) or
             (length(owner) < length(steps) and meets?(owner, steps)) or
             waits_for.(owner))

      if asked?, do: list ++ [target], else: list
    end)
  end

  # The keys paths start with, or nil where one is empty or starts with anything else.
  defp heads_of(paths) do
    heads = Enum.map(paths, &List.first/1)
    if Enum.all?(heads, &match?({:key, _key}, &1)), do: Enum.uniq(heads)
  end

  # Paths that start with other keys never meet, so most checks of a large form are passed over.
  defp may_meet?(heads, others),
    do: heads == nil or others == nil or Enum.any?(others, &(&1 in heads))

  # Whether steps lead to, around or inside what others do, where [] is every index and * every key.
  defp meets?([step | steps], [other | others]),
    do: (reaches?(step, other) or reaches?(other, step)) and meets?(steps, others)

  defp meets?(_steps, _others), do: true

  defp dependents_index(%__MODULE__{steps: []} = handle) do
    store = store(handle)
    Store.dependents(store, handle.key, Store.entry(store, handle.key))
  end

  defp dependents_index(handle), do: Dependents.dependents_of(written(handle), store(handle))

  # The node as the datafile holds it, whose every mutation and issue says what its rules read.
  defp written(handle) do
    store = store(handle)

    with root when root != nil <- Store.entry(store, handle.key),
         field when field != nil <- Store.locate(store, root, handle.steps) do
      field.node
    else
      _ -> nil
    end
  end

  @doc """
  Every field required now, relative to this handle, under the mutations that match its input
  and context, inside the objects and rows the input holds, by dots with each row's index,
  and those of them without a value. It describes, and validates nothing. Without an input,
  the fields the value itself requires, all missing.
  """
  @spec progress(t()) :: Progress.t()
  def progress(handle) do
    derive(handle, %Progress{}, fn _described -> progress_of(handle) end, false)
  end

  defp progress_of(handle) do
    store = store(handle)
    root = Store.entry(store, handle.key)
    view = handle.view

    Store.read(store, handle.key, view && view.context, fn context, match, read ->
      adjust = Views.adjuster(match)

      walk =
        if view,
          do: %{
            value: values_of(handle, view, root, adjust, context),
            from: view.start,
            adjust: adjust
          }

      case Store.locate(store, root, handle.steps, %{mpath: [], scopes: []}, walk) do
        nil ->
          %Progress{}

        field ->
          result =
            Views.progress_of(
              field.node,
              if(view, do: field.value, else: %{}),
              adjust,
              store,
              read
            )

          struct(Progress, result)
      end
    end)
  end

  @doc "Whether the field does not apply now, itself or with one it sits in: not judged, and not sent."
  @spec excluded?(t()) :: boolean()
  def excluded?(handle),
    do: derive(handle, false, fn described -> described != nil and described.excluded end)

  @doc """
  In a view, its input as the rules read it, before validating: without fields that are
  excluded or blank, and with text trimmed where the rules say, such as for a draft. Nothing
  else changes, and the input itself never does. What `validate/3` answers with is this,
  judged too. A field's is its part of that, or nil for one that is not there, and so is
  every handle outside a view. An input of nil answers nil too, so where absent and null
  differ, read the input itself.
  """
  @spec payload(t()) :: term()
  def payload(handle) do
    value =
      derive(handle, :undefined, fn described ->
        if described, do: Map.get(described, :value, :undefined), else: :undefined
      end)

    if value == :undefined, do: nil, else: value
  end

  @doc "The hash the build wrote for the schema, or nil when the datafile has no such schema. A field's handle gives its schema's."
  @spec hash(t()) :: String.t() | nil
  def hash(handle) do
    case Store.entry(store(handle), handle.key) do
      %{"hash" => hash} when is_binary(hash) -> hash
      _ -> nil
    end
  end

  @doc """
  Text that changes whenever the same value could validate otherwise: with a datafile that
  changes the schema, and with the context or the sticky values its rules read.
  """
  @spec version(t()) :: String.t()
  def version(handle) do
    store = store(handle)

    context = if handle.view, do: handle.view.context, else: nil

    case Store.contextual_version(store, handle.key, context) do
      nil -> to_string(store.api.get_revision.())
      version -> version
    end
  end

  @doc "Its annotations, over those of a schema its field references."
  @spec annotations(t()) :: map()
  def annotations(handle),
    do:
      derive(handle, %{}, fn described ->
        own = Derived.annotations(node_of(described), store(handle))

        # With readOnly where an object it sits in is read only.
        if described != nil and described[:read_only] == true and own["readOnly"] != true,
          do: Map.put(own, "readOnly", true),
          else: own
      end)

  # The keys of an object's fields: those its `order` annotation lists, then the rest in name order.
  defp field_keys(handle),
    do:
      derive(handle, [], fn described ->
        Derived.field_keys(node_of(described), store(handle))
      end)

  defp node_of(nil), do: nil
  defp node_of(described), do: described.node

  @doc "An object's fields' handles, in its order, or none for any other value."
  @spec fields(t()) :: [t()]
  def fields(handle), do: Enum.map(field_keys(handle), &child(handle, &1))

  @doc "The HTML validation attributes its rules imply, with required from the object it sits in."
  @spec constraints(t()) :: FeaturevisorSchemas.FieldConstraints.t()
  def constraints(handle),
    do:
      derive(handle, %FeaturevisorSchemas.FieldConstraints{}, fn described ->
        Derived.constraints(
          node_of(described),
          described != nil and described.required,
          store(handle)
        )
      end)

  @doc "An object's fields' constraints by dot path, such as `address.city`."
  @spec field_constraints(t()) :: %{String.t() => FeaturevisorSchemas.FieldConstraints.t()}
  def field_constraints(handle),
    do:
      derive(handle, %{}, fn described ->
        Derived.field_constraints(node_of(described), store(handle))
      end)

  @doc "The choices the field allows, in the order its rules list them, empty when it lists none."
  @spec options(t()) :: [Option.t()]
  def options(handle),
    do: derive(handle, [], fn described -> Derived.options(node_of(described), store(handle)) end)

  @doc "An object's fields' choices by dot path, for the fields that list some."
  @spec field_options(t()) :: %{String.t() => [Option.t()]}
  def field_options(handle),
    do:
      derive(handle, %{}, fn described ->
        Derived.field_options(node_of(described), store(handle))
      end)

  @doc "The schema's own choice for a value, or nil."
  @spec option(t(), term()) :: Option.t() | nil
  def option(handle, value) do
    value = Values.plain(value)
    Enum.find(options(handle), &Values.same?(&1.value, value))
  end

  @doc "What the rules say the field renders as, such as `text`, `select` or `date`, or nil for a oneOf of shapes."
  @spec render_as(t()) :: String.t() | nil
  def render_as(handle),
    do:
      derive(handle, nil, fn described -> Derived.render_as(node_of(described), store(handle)) end)

  @doc """
  The values a form starts with: each field's `default`, under what `saved` holds, such as a
  record someone is editing. A key the schema does not have is left out, such as the record's
  `id`, which would fail the form. A field saved as null starts empty rather than from its
  default, and no record, or one saved as null, starts from the defaults. A default can follow
  what another field starts with, as its mutation says, so they are read again under the
  values they gave until they give the same. Changes nothing it is given, and checks nothing.
  """
  @spec starting_values(t(), term(), keyword()) :: term()
  def starting_values(handle, saved \\ nil, options \\ []) do
    # Nothing says which of a record's keys are the schema's before a datafile has it.
    if Store.entry(store(handle), handle.key) == nil do
      %{}
    else
      saved = if is_nil(saved), do: :undefined, else: plain(saved)
      above = if path(handle) == "", do: [handle.key], else: []
      start = fn values -> handle |> with_input(values, options) |> start(saved, above) end

      values =
        Enum.reduce_while(1..(@max_starting_rounds - 1)//1, start.(saved), fn _round, values ->
          next = start.(values)
          if Values.same?(next, values), do: {:halt, values}, else: {:cont, next}
        end)

      if values == :undefined and render_as(handle) == "object",
        do: %{},
        else: unless_undefined(values)
    end
  end

  defp unless_undefined(:undefined), do: nil
  defp unless_undefined(values), do: values

  # What this field starts with, from its saved value or its default, or :undefined for
  # neither. `above` holds the schemas it sits in, by key. One that comes back to itself, such
  # as a tree, starts one level deep where nothing is saved, with what a default `written` in
  # it holds left as it is, and goes no deeper than validating does where it is saved.
  defp start(handle, saved, above, written \\ false, optional \\ false) do
    store = store(handle)
    node = handle |> derive(nil, & &1) |> node_of()
    references = Views.references_of(node, store)

    cond do
      (written or saved == :undefined) and Enum.any?(references, &(&1 in above)) -> saved
      length(above) >= @max_reference_depth -> saved
      true -> start_value(handle, node, store, saved, above ++ references, written, optional)
    end
  end

  defp start_value(handle, node, store, saved, above, written, optional) do
    given =
      if saved == :undefined,
        do: Map.get(Derived.annotations(node, store), "default", :undefined),
        else: saved

    written = written or saved == :undefined
    render_as = Derived.render_as(node, store)

    cond do
      # Saved as nothing, which a form shows as an empty input, and never as the default.
      is_nil(given) ->
        :undefined

      render_as == "list" and is_list(given) ->
        given
        |> Enum.with_index()
        |> Enum.map(fn
          {nil, _index} -> nil
          {row, index} -> handle |> field(Integer.to_string(index)) |> start(row, above, written)
        end)

      render_as != "object" or (given != :undefined and not is_map(given)) ->
        given

      true ->
        start_object(handle, node, store, given, above, written, optional)
    end
  end

  defp start_object(handle, node, store, given, above, written, optional) do
    keys = Derived.field_keys(node, store)

    own =
      Enum.reduce(keys, %{}, fn key, values ->
        keep(handle, values, key, Values.own(given, key), {above, written}, true)
      end)

    # Any other key is one the schema allows, or one it would refuse the whole form for. Somebody
    # added it, so it stays whatever it holds.
    values =
      if is_map(given) and Derived.allows_other_keys?(node, store),
        do:
          given
          |> Map.keys()
          |> Enum.reject(&(&1 in keys))
          |> Enum.reduce(own, fn key, values ->
            keep(handle, values, key, given[key], {above, written}, false)
          end),
        else: own

    if is_map(given) or (not optional and map_size(values) > 0), do: values, else: :undefined
  end

  # `listed` is whether the key is one `properties` lists, which alone can be left out as an
  # untouched group.
  defp keep(handle, values, key, value, {above, written}, listed) do
    # An object nothing was saved for starts only where the object around it requires it.
    found =
      if is_nil(value) do
        :undefined
      else
        field = child(handle, key)
        optional = listed and not constraints(field).required

        # An optional object saved with no value, as a form keeps an untouched group, starts as
        # one nothing was saved for, as validating reads it as absent.
        saved = if optional and reads_as_nothing?(field, value), do: :undefined, else: value
        start(field, saved, above, written, optional)
      end

    if found == :undefined, do: values, else: Map.put(values, key, found)
  end

  # Whether a saved value is an object that holds no value, as an untouched group does: empty, or
  # with every value blank as reading reads it. An excluded field's value is a value, since it
  # starts with it for when it applies.
  defp reads_as_nothing?(handle, saved) do
    store = store(handle)

    cond do
      not is_map(saved) ->
        false

      map_size(saved) == 0 ->
        true

      not Store.fact(store, handle.key, Store.entry(store, handle.key), :input) ->
        false

      true ->
        node = handle |> derive(nil, & &1) |> node_of()
        reading = Reading.new(fn node, _value -> node end, store, true)
        {read, _reading} = Reading.read(reading, node, saved)
        read == %{}
    end
  end

  @doc """
  Reads the names and texts a browser posts, by this schema's types, as one value for `validate/3`.
  `data` is a list of `{name, text}` in the order they were posted, which
  `URI.query_decoder/1` gives for a body, or the raw body as text, which is read as
  `URLSearchParams` reads it. Names such as `address.city` or `items[0].name`
  nest, a name given several times fills a list field, an empty text leaves its field out, or
  makes it null where the field takes null, numbers and booleans are read from their text,
  and names the schema does not describe are left out. A checkbox nobody ticked is false.
  A `:context` is merged over the instance's for the mutations that match: where the schema has
  any, the data is read again under a view of what it read, up to ten times, so the fields a
  mutation brings, such as a variant it appends, are read too.

  Names with brackets that a framework already parsed into nested maps are no input for it.
  """
  @spec from_form_data(t(), [{String.t(), String.t()}] | String.t(), keyword()) :: term()
  def from_form_data(handle, body, options \\ [])

  def from_form_data(handle, body, options) when is_binary(body) do
    # An empty piece, as in `a=1&&b`, is no pair, as `URLSearchParams` reads it.
    pieces = body |> String.split("&") |> Enum.reject(&(&1 == ""))

    from_form_data(
      handle,
      pieces |> Enum.join("&") |> URI.query_decoder() |> Enum.to_list(),
      options
    )
  end

  def from_form_data(handle, data, options) do
    unless is_list(data) and
             Enum.all?(data, &match?({name, text} when is_binary(name) and is_binary(text), &1)) do
      raise ArgumentError,
            "from_form_data takes a list of {name, text} tuples in the order they were posted, " <>
              "or the raw body as text, which is read with URI.query_decoder/1. " <>
              "A map, such as conn.params, has lost the order of its names and its brackets. " <>
              "Got: #{inspect(data, limit: 3)}"
    end

    # Text that is not UTF-8 reads as `URLSearchParams` reads it, with U+FFFD for each invalid
    # part, so what comes back always encodes.
    data =
      Enum.map(data, fn {name, text} -> {Values.valid_text(name), Values.valid_text(text)} end)

    context = context_option(options)

    # It starts from no input at its own place, whatever a view holds there, so a body reads the
    # same however it is reached. Around a field of a view, the view's input stays.
    {first, rows} = read_form(with_input(handle, :undefined, context: context), data, nil)

    # Mutations can bring fields a form posts, such as a variant for business accounts, and the
    # variant a value chooses says how a field several share reads, so it is read again under a
    # view of what it read, until a reading comes back. Readings that go round stop at the
    # first one seen again.
    if reads_form_again?(handle),
      do: reread_form(handle, data, context, first, rows, [Values.text_of(first)], 1),
      else: first
  end

  defp reread_form(_handle, _data, _context, value, _rows, _seen, round)
       when round >= @max_starting_rounds,
       do: value

  defp reread_form(handle, data, context, value, rows, seen, round) do
    {next, next_rows} = read_form(with_input(handle, value, context: context), data, rows)
    text = Values.text_of(next)

    if text in seen,
      do: next,
      else: reread_form(handle, data, context, next, next_rows, [text | seen], round + 1)
  end

  defp reads_form_again?(handle) do
    store = store(handle)

    case Store.entry(store, handle.key) do
      nil -> false
      root -> Store.fact(store, handle.key, root, :form_again)
    end
  end

  # What a form posted, read in this handle's view, whose input is the last reading: each name
  # is found as validating walks to it, under the mutations that match the last reading and the
  # context, in the variant it chooses. rows says where the last reading's rows sit.
  defp read_form(handle, data, rows) do
    store = store(handle)
    root = Store.entry(store, handle.key)
    view = handle.view

    if root == nil do
      {%{}, nil}
    else
      Store.read(store, handle.key, view.context, fn context, match, read ->
        adjust = Views.adjuster(match)
        values = values_of(handle, view, root, adjust, context)

        case Store.locate(store, root, handle.steps, %{mpath: [], scopes: []}, %{
               value: values,
               from: view.start,
               adjust: adjust
             }) do
          nil ->
            {%{}, nil}

          field ->
            reads = Store.fact(store, handle.key, root, :values)

            FormData.read(field.node, data, store, %{
              value: field.value,
              adjust: adjust,
              rows: rows,
              read: if(reads, do: read)
            })
        end
      end)
    end
  end

  @doc "Whether an option source suggests choices for this field."
  @spec can_search?(t()) :: boolean()
  def can_search?(handle), do: source(handle, :search) != nil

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
  Calls back when the datafile changes this handle's schema, or the context or the sticky
  values change what its rules say of it, until the returned function is called.
  """
  @spec subscribe(t(), (-> any())) :: (-> :ok)
  def subscribe(handle, listener) do
    store = store(handle)
    key = handle.key
    id = {:subscription, make_ref()}
    :ets.insert(store.table, {id, Store.contextual_version(store, key)})

    notify = fn _details ->
      changed(store, id, key, listener)
      :ok
    end

    stops =
      for event <- [:datafile_set, :context_set, :sticky_features_set, :sticky_variables_set],
          do: Featurevisor.on(store.instance, event, notify)

    # Kept with the instance, so closing it takes the listeners off the Featurevisor instance.
    :ets.insert(store.table, {{:stops, id}, stops})

    fn ->
      Enum.each(stops, & &1.())
      forget(store, id)
    end
  end

  defp changed(store, id, key, listener) do
    with [{_, before}] <- :ets.lookup(store.table, id),
         version when version != before <- Store.contextual_version(store, key) do
      :ets.insert(store.table, {id, version})
      listener.()
    end
  rescue
    # Closing the instance leaves nothing to compare with.
    ArgumentError -> :ok
  end

  defp forget(store, id) do
    :ets.delete(store.table, id)
    :ets.delete(store.table, {:stops, id})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # nil for none, since a view's context only exists when one is given.
  # The context a call is given, in its options. A call takes `context:` and nothing else, and an
  # option it does not take, such as a context passed where `context: context` belongs, raises an
  # error naming the shape, since ignoring it could turn a server's rules off without a word.
  defp context_option(options) do
    options = Map.new(options)

    case Map.keys(options) -- [:context] do
      [] ->
        Map.get(options, :context)

      unknown ->
        raise ArgumentError,
              "A call takes the option context: context, as a keyword list, and not " <>
                "#{inspect(unknown)}. Pass a context as context: %{...}."
    end
  end

  # Runs fun with a run in a read of the schema, so modules see it and its conditions read
  # the context they leave, for what answers nothing on its own.
  defp evaluated(handle, given, fun) do
    store = store(handle)
    root = Store.entry(store, handle.key)

    Store.read(store, handle.key, context_for(handle, given), fn context, match, read ->
      fun.(new_run(handle, context, match, read, root))
    end)
  end

  # Validates a value against the schema's rules in the schema's evaluation as an answer,
  # so modules see the validation through every phase and observers count it, and answers
  # from what comes back: valid drops the rules' issues, and an evaluation that failed, or
  # invalid with no issue to show, fails the value closed, since no value can be shown to
  # meet rules that could not be read. The value is the one the rules judged, as they read
  # it, which is what a valid one answers with: a field that does not apply is never
  # judged, so it is never handed on either.
  defp answered(handle, given, input) do
    store = store(handle)
    context = context_for(handle, given)

    {evaluation, outcome} =
      Store.evaluate(store, handle.key, context, fn context, match, read ->
        # The schema, resolved once for the rules and the hash.
        root = Store.entry(store, handle.key)
        run = new_run(handle, context, match, read, root)
        {run, located, value} = apply_rules(handle, input, run, root)
        {validation_answer(run, root), {run, located, value}}
      end)

    {run, located, value} =
      outcome || {new_run(handle, context || %{}, fn _, _ -> false end, nil, nil), nil, input}

    cond do
      evaluation.reason == "valid" ->
        {if(run.issues == [], do: run, else: %{run | issues: []}), located, value}

      evaluation.reason == :error or run.issues == [] ->
        failed = Engine.report(%{run | issues: []}, root_position(), "refineError", %{})
        {Engine.translate(failed, 1), nil, value}

      true ->
        {run, located, value}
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

  defp issue_detail(issue) do
    # An entry's key tells apart entries that report at one path. It is authored text, never a value.
    refine = if issue.code == "refine", do: issue.params["refine"]

    %{path: issue.path, code: issue.code}
    |> then(&if(is_binary(refine), do: Map.put(&1, :refine, refine), else: &1))
    |> then(&if(issue.mutation, do: Map.put(&1, :mutation, issue.mutation), else: &1))
  end

  # A view's context comes first, with one given to the call merged over it.
  defp context_for(%__MODULE__{view: nil}, given), do: given
  defp context_for(%__MODULE__{view: %{context: nil}}, given), do: given
  defp context_for(%__MODULE__{view: %{context: own}}, given), do: Map.merge(own, given || %{})

  defp new_run(handle, context, match, read, root) do
    store = store(handle)

    sources = %{
      form: handle.form,
      app: FeaturevisorSchemas.app_messages(handle.schemas),
      info: %MessageInfo{context: context}
    }

    facts = if root, do: Store.facts(store, handle.key, root)

    reading =
      if facts && facts.input, do: Reading.new(Views.adjuster(match, true), store)

    Engine.new_run(
      handle.key,
      sources,
      FeaturevisorSchemas.translator(handle.schemas),
      store,
      match,
      read: read,
      reading: reading,
      facts: facts,
      # Only a schema's own root is the node the datafile holds.
      clean: facts != nil and facts.clean and handle.steps == []
    )
  end

  defp check_info(handle, options) do
    store = store(handle)
    root = Store.entry(store, handle.key)
    view = handle.view

    Store.read(store, handle.key, context_for(handle, context_option(options)), fn context,
                                                                                   match,
                                                                                   _read ->
      input =
        if view && root,
          do: values_of(handle, view, root, Views.adjuster(match), context),
          else: nil

      %CheckInfo{input: input, context: context}
    end)
  end

  # How a handle outside a view walks: with the mutations whose conditions read no input,
  # answered by `match` in the schema's evaluation, or with those that always apply where
  # nothing answers, and nothing for a schema with neither.
  defp plain_walk(facts, match, fail_closed \\ false) do
    cond do
      (match != nil and facts) && facts.context_mutates ->
        %{
          value: :undefined,
          from: 0,
          adjust: Views.adjuster(Views.context_only(match), fail_closed),
          open: true
        }

      facts && facts.always ->
        %{value: :undefined, from: 0, adjust: Views.always(), open: true}

      true ->
        nil
    end
  end

  # A view's values as the rules read them, from the handle `with_input` was called on.
  defp read_view(handle, root, values, reading) do
    case reading do
      nil ->
        {values, nil}

      reading ->
        from = handle.view.start

        start =
          if from == 0,
            do: %{node: root},
            else: Store.locate(store(handle), root, Enum.take(handle.steps, from))

        if start, do: Reading.read(reading, start.node, values), else: {values, reading}
    end
  end

  # A view's values as its rules read them, for the fields that describe themselves from them.
  defp values_of(handle, view, root, adjust, context) do
    store = store(handle)

    if Store.fact(store, handle.key, root, :input) do
      for_view(handle, context, {:values, root}, fn ->
        {values, _} = read_view(handle, root, view.values, Reading.new(adjust, store))
        values
      end)
    else
      view.values
    end
  end

  # What is worked out from a view's own values, kept for the process, since every field of a form
  # asks for the same: reading the input and judging its entries cost as much as the whole form.
  # It holds for the same view, datafile, context and sticky values, and for the context the
  # modules leave, and is bounded as what handles describe is. The kind carries the node it was
  # made from, which can be older than the datafile's count.
  @views_key {__MODULE__, :views}
  @max_views 8

  defp for_view(handle, context, kind, make) do
    store = store(handle)
    view = handle.view
    token = {Store.generation(store), Store.context_version(store)}

    key =
      {store.table, handle.key, Enum.take(handle.steps, view.start), view, token, context, kind}

    case Enum.find(Process.get(@views_key, []), fn {kept, _} -> kept === key end) do
      {_, found} ->
        found

      nil ->
        found = make.()

        kept = alive(Process.get(@views_key, []))
        Process.put(@views_key, Enum.take([{key, found} | kept], @max_views))

        found
    end
  end

  # A value read outside a view: as a field, which can be absent, or as a schema's own value or a list's item.
  defp read_alone(node, value, steps, reading) do
    case List.last(steps) do
      last when last == nil or last == :items or (is_tuple(last) and elem(last, 0) == :index) ->
        Reading.read(reading, node, value)

      _ ->
        {read, reading} =
          Reading.read(reading, %{"properties" => %{"field" => node}}, %{"field" => value})

        {Values.own(read, "field"), reading}
    end
  end

  # Where this handle's field sits in its schema, or nil when the datafile lacks
  # it. In a view, the fields around it read the view's values, with the value
  # being validated in the field's place. Answers {located, run}.
  defp locate_field(handle, value, run, root) do
    store = store(handle)
    view = handle.view

    if root == nil do
      {nil, run}
    else
      steps = handle.steps
      inside = if view, do: Enum.drop(steps, view.start), else: []

      # A row far past the end of its list, or a path too long for any form, is judged alone
      # rather than placed.
      placeable = view != nil and Views.placeable?(view.values, inside)

      given =
        if view, do: if(placeable, do: Views.place(view.values, inside, value), else: view.values)

      # The field's own value put back, so what was read of the view's values holds.
      own = view != nil and given === view.values

      {values, reading} =
        cond do
          view == nil ->
            {nil, run.reading}

          own and run.reading != nil ->
            {values, reading} =
              for_view(handle, run.sources.info.context, {:read, root}, fn ->
                read_view(handle, root, given, run.reading)
              end)

            {values, %{reading | adjust: run.reading.adjust}}

          true ->
            read_view(handle, root, given, run.reading)
        end

      walk =
        if view,
          do: %{value: values, from: view.start, adjust: Views.adjuster(run.match, true)},
          else: plain_walk(run.facts, run.match, true)

      case Store.locate(store, root, steps, %{mpath: [], scopes: []}, walk) do
        nil ->
          {nil, %{run | reading: reading}}

        field ->
          # A path that names one place in a view has been read there. Any other is read alone.
          placed =
            placeable and
              Enum.all?(inside, &match?({kind, _} when kind in [:key, :index], &1))

          {read, reading} =
            cond do
              reading == nil -> {value, nil}
              placed -> {field.value, reading}
              true -> read_alone(field.node, value, steps, reading)
            end

          located = %{
            node: field.node,
            lookup: Messages.lookup(field.mpath, field.scopes, item_title(field, store)),
            # An optional object the input does not hold, or that holds no values once read, asks
            # for none of its fields, as validating the whole input does not.
            required:
              field.required and
                not (placed and length(inside) > 1 and field.around == :undefined),
            dependent_on: field.dependent_on,
            around: field.around,
            excluded: field.excluded,
            value: read,
            input: if(root_view?(handle), do: values, else: read),
            list_title: field.list_title,
            open_key: open_key(steps, field.mpath),
            whole: whole_of(handle, root, placed, inside, values, own, run)
          }

          {located, %{run | reading: reading}}
      end
    end
  end

  # For a field of a view, the view's whole input, whose objects' entries about the field it runs:
  # where the view starts, the input with the field's value in its place, and the field's path
  # from the view's root. Only a schema with entries pays for it.
  defp whole_of(handle, root, placed, inside, values, own, run) do
    store = store(handle)

    if placed and inside != [] and run.facts != nil and run.facts.entries do
      start =
        if handle.view.start == 0,
          do: %{node: root, mpath: [], scopes: []},
          else: Store.locate(store, root, Enum.take(handle.steps, handle.view.start))

      if start do
        %{
          node: start.node,
          value: values,
          at: Engine.position([], Messages.lookup(start.mpath, start.scopes)),
          inside: Enum.map(inside, &Paths.part_value/1),
          shared: own
        }
      end
    end
  end

  # The issues a field's own node cannot report: those the entries of the objects around it
  # report about the field, or a field inside it, judged on the view's whole input. Their paths
  # start at the field, as its own do.
  defp entries_around(handle, %{node: node, value: value, at: at, inside: inside} = whole, run) do
    fresh = %{
      run
      | issues: [],
        failed: false,
        shapes: [],
        depth: 0,
        following: [],
        trials: %{}
    }

    # Every field of a form asks for the same input, so where its entries report is found once,
    # and only the fields they report about word them.
    reported? =
      not whole.shared or
        Paths.tree_reaches?(
          for_view(handle, run.sources.info.context, {:entries, node}, fn ->
            noting = Engine.validate_node(node, value, %{fresh | translate: nil}, at)

            for %{code: "refine", path: path} <- noting.issues,
                reduce: nil,
                do: (tree -> Paths.tree_add(tree, path))
          end),
          inside
        )

    if reported?, do: entries_at(node, value, at, inside, fresh, run), else: run
  end

  defp entries_at(node, value, at, inside, fresh, run) do
    around = Engine.validate_node(node, value, %{fresh | entries_above: length(inside)}, at)

    Enum.reduce(Enum.reverse(around.issues), run, fn issue, run ->
      if issue.code == "refine" and Paths.at_or_inside?(issue.path, inside),
        do: %{
          run
          | issues: [%{issue | path: Enum.drop(issue.path, length(inside))} | run.issues],
            failed: true
        },
        else: run
    end)
  end

  # The key of an open object's value, where the steps end at one.
  defp open_key(steps, mpath) do
    with {:key, key} <- List.last(steps), "*" <- List.last(mpath), do: key, else: (_ -> nil)
  end

  # An item without a title of its own takes its list's, which a field's handle for it reads here.
  defp item_title(field, store),
    do: if(Engine.title_of(field.node, store) == nil, do: field.list_title)

  # The schema's rules on a value, with the value as they read it: the run, where the field
  # sits, and what the rules judged.
  defp apply_rules(handle, value, run, root) do
    {located, run} = locate_field(handle, value, run, root)

    run =
      cond do
        located == nil ->
          # A field the schema lacks is not a schema the datafile lacks.
          if root == nil, do: Store.report_missing(run.store, handle.key)

          params =
            if handle.steps == [],
              do: %{"schema" => handle.key},
              else: %{"schema" => handle.key, "field" => path(handle)}

          Engine.report(run, Engine.position([], Messages.lookup()), "schemaNotFound", params)

        # Whatever it holds, what does not apply is not judged.
        located.excluded ->
          run

        # A field validated alone, as form libraries' field validators do, is absent, and fails only if required.
        located.value == :undefined and handle.steps != [] ->
          if located.required do
            # A key an open object requires is worded by its own key, as validating the whole
            # value words it, while its value's rules are worded by "*".
            open =
              match?({:key, _}, List.last(handle.steps)) and
                List.last(located.lookup.mpath) == "*"

            {lookup, node} =
              if open,
                do:
                  {%{
                     located.lookup
                     | mpath: Enum.drop(located.lookup.mpath, -1) ++ [name(handle)]
                   }, nil},
                else: {located.lookup, located.node}

            Engine.report_missing(run, [], name(handle), lookup, node, located.dependent_on)
          else
            run
          end

        true ->
          at = Engine.position([], located.lookup, located.around)

          # A value of an open object carries its key in its issues, as validating the whole value does.
          at = Map.put(at, :value_key, located.open_key)

          Engine.validate_node(located.node, located.value, run, at)
      end

    run =
      if located && not located.excluded && located.whole,
        do: entries_around(handle, located.whole, run),
        else: run

    # Last, once mutations have named their issues, the application's translate function words them.
    run = Engine.translate(run, length(run.issues))

    {value, run} =
      if located && run.reading do
        {settled, reading} = Reading.settled(run.reading, located.node, located.value)
        {settled, %{run | reading: reading}}
      else
        {value, run}
      end

    {run, located, value}
  end

  defp root_view?(handle),
    do: handle.steps != [] and handle.view != nil and handle.view.start == 0

  # Whether a source's step reaches a handle's: [] every index, * every key.
  defp reaches?(:items, own), do: own == :items or match?({:index, _}, own)
  defp reaches?(:values, own), do: own == :values or match?({:key, _}, own)
  defp reaches?(step, own), do: step == own

  # The checks in code a handle's options hold, its sources' lookups first, then its refinements,
  # with their paths as steps. A source that only searches has nothing to call.
  defp checks_in(options) do
    lookups = for source <- options[:option_sources] || [], do: {source, :lookup, source.lookup}
    refinements = for each <- options[:refine] || [], do: {each, :refine, each.check}

    for {given, kind, callable} <- lookups ++ refinements do
      steps = Paths.parse(given.path)
      reads = Enum.map(given.reads || [], &Paths.parse/1)

      %{
        key: given.key,
        message: given.message,
        kind: kind,
        path: given.path,
        steps: steps,
        reads: reads,
        callable: callable,
        target: Paths.format(steps),
        heads: heads_of([steps | reads])
      }
    end
  end

  # The checks in code this handle runs, its own or a field's share.
  defp checks(handle) do
    handle.options.checks
    |> Enum.filter(& &1.callable)
    |> Enum.flat_map(fn %{steps: owner, reads: reads} = check ->
      cond do
        handle.steps == [] ->
          [check]

        # A field's handle carries the checks at or inside it.
        length(owner) < length(handle.steps) ->
          []

        # One that reads outside the field needs the whole input, which only a view from the
        # schema's root holds. One that reads only inside it is matched against the issues the
        # handle has, so its reads are made relative to the handle, as the check's path is.
        not root_view?(handle) and
            not Enum.all?(reads, &Paths.at_or_inside?(&1, handle.steps)) ->
          []

        Enum.zip(handle.steps, owner) |> Enum.all?(fn {own, step} -> reaches?(step, own) end) ->
          own = length(handle.steps)

          [
            %{
              check
              | steps: Enum.drop(owner, own),
                reads:
                  if(root_view?(handle), do: reads, else: Enum.map(reads, &Enum.drop(&1, own)))
            }
          ]

        true ->
          []
      end
    end)
  end

  defp run_checks(handle, run, located, checks, context) do
    rule_issues = Enum.reverse(run.issues)
    # In a view from the root, a field's checks see the whole input with the value in its place,
    # as they would validating the schema, and the issues of the fields they read hold them back.
    read_issues =
      if root_view?(handle) and Enum.any?(checks, &(&1.reads != [])),
        do: root_rule_issues(handle, located.input, context),
        else: rule_issues

    refused = Enum.reduce(rule_issues, nil, &Paths.tree_add(&2, &1.path))

    info = %CheckInfo{input: located.input, context: run.sources.info.context}

    # The checks that reach one place run in the order given, and stop at the first that fails,
    # so a typo one finds is never sent to the service the next asks.
    {found, _failed} =
      Enum.reduce(checks, {[], MapSet.new()}, fn check, {found, failed} ->
        # An issue in a field the check reads holds back every target.
        if Enum.any?(check.reads, fn read ->
             Enum.any?(read_issues, &Paths.matches_steps?(&1.path, read))
           end) do
          {found, failed}
        else
          # A check sees what the rules do, so none runs for a field that is excluded or blank.
          targets = if located.excluded, do: [], else: expand(located.value, check.steps, [])

          Enum.reduce(targets, {found, failed}, fn {target_path, target}, {found, failed} ->
            cond do
              Paths.tree_reaches?(refused, target_path) ->
                {found, failed}

              MapSet.member?(failed, target_path) ->
                {found, failed}

              # A check runs only for a field the value's rules have now, so none runs in a
              # variant the context does not offer, as none runs behind a rule issue.
              not applies?(run, located, target_path) ->
                {found, failed}

              true ->
                case check_code(check, target, info, handle) do
                  nil ->
                    {found, failed}

                  {code, params} ->
                    reported = report_check(run, located, code, check, target_path, params)
                    {Enum.reverse(reported, found), MapSet.put(failed, target_path)}
                end
            end
          end)
        end
      end)

    rule_issues ++ Enum.reverse(found)
  end

  defp applies?(_run, _located, []), do: true

  defp applies?(run, located, path) do
    start = Map.put(located.lookup, :list_title, located.list_title)
    walk = %{value: located.value, from: 0, adjust: Views.adjuster(run.match)}

    case Store.locate(run.store, located.node, Paths.steps_of(path), start, walk) do
      nil -> false
      field -> not field.excluded
    end
  end

  # What a check answers: nil for a pass, or the code of its issue with the params it gave. A
  # refinement passes with true, and fails with false or {:invalid, params}, whose params join
  # its issue's and fill its message.
  defp check_code(check, target, info, handle) do
    case {check.kind, check.callable.(target, info)} do
      {_, {:error, reason}} ->
        {broke(handle, check, reason), %{}}

      {:refine, true} ->
        nil

      {:refine, {:invalid, params}} when is_map(params) ->
        # An issue's params hold JSON values only, so every SDK and a server's response can carry them.
        case not_json(params) do
          nil ->
            {"refine", params}

          stray ->
            {broke(
               handle,
               check,
               %ArgumentError{
                 message:
                   "Check #{inspect(check.key)} gave params that hold more than JSON values, at #{stray}."
               }
             ), %{}}
        end

      {:refine, _} ->
        {"refine", %{}}

      {:lookup, {:ok, _}} ->
        nil

      {:lookup, _} ->
        {"enum", %{}}
    end
  rescue
    error -> {broke(handle, check, error), %{}}
  catch
    _kind, value -> {broke(handle, check, value), %{}}
  end

  # Where a check's params hold more than JSON values, such as a tuple, a function or an atom, as
  # the name of the param, or nil where they hold JSON values only.
  defp not_json(params) do
    Enum.find_value(params, fn {name, value} ->
      if json_value?(value, 0), do: nil, else: to_string(name)
    end)
  end

  defp json_value?(value, _depth)
       when is_binary(value) or is_boolean(value) or is_nil(value) or is_integer(value),
       do: true

  defp json_value?(value, _depth) when is_float(value), do: true
  defp json_value?(_value, depth) when depth > 64, do: false

  defp json_value?(value, depth) when is_list(value),
    do: Enum.all?(value, &json_value?(&1, depth + 1))

  defp json_value?(value, depth) when is_map(value) and not is_struct(value),
    do:
      Enum.all?(value, fn {key, item} ->
        (is_binary(key) or is_atom(key)) and json_value?(item, depth + 1)
      end)

  defp json_value?(_value, _depth), do: false

  # A check that raises, throws, exits or answers an error fails closed, and says why once.
  defp broke(handle, check, error) do
    Store.check_failed(store(handle), handle.key, check.key, check.path, error)
    "refineError"
  end

  # The concrete paths a check's steps reach in a value, with the value at each.
  defp expand(:undefined, _steps, _path), do: []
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

  defp report_check(run, located, code, check, path, given) do
    store = run.store

    # The field as the value's mutations leave it, as the rules' issues name it, so one a
    # mutation adds has its title. An item without a title of its own takes its list's.
    start = Map.put(located.lookup, :list_title, located.list_title)
    walk = %{value: located.value, from: 0, adjust: Views.adjuster(run.match)}

    steps = Paths.steps_of(path)

    {lookup, open_key} =
      case Store.locate(store, located.node, steps, start, walk) do
        nil ->
          mpath = located.lookup.mpath ++ Enum.map(path, &to_string/1)
          {Messages.lookup(mpath, located.lookup.scopes), nil}

        field ->
          title = Engine.title_of(field.node, store) || field.list_title
          open_key = if path == [], do: located.open_key, else: open_key(steps, field.mpath)
          {Messages.lookup(field.mpath, field.scopes, title), open_key}
      end

    # What a refinement that failed gave for its message, never over `refine` or `title`.
    extra =
      given
      |> Map.new(fn {name, value} -> {to_string(name), value} end)
      |> Map.drop(["refine", "title"])

    params =
      if check.kind == :refine,
        do: Map.put(extra, "refine", check.key),
        else: %{"optionSource" => check.key}

    own = if code == "refineError", do: nil, else: check.message
    reporting = %{run | issues: []}

    at = Map.put(Engine.position(path, lookup), :value_key, open_key)
    reported = Engine.report(reporting, at, code, params, own)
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

  defp describe_plain(handle, root, facts, match, read, reads) do
    store = store(handle)
    walk = plain_walk(facts, match)

    case Store.locate(store, root, handle.steps, %{mpath: [], scopes: []}, walk) do
      nil ->
        nil

      field when reads == false and walk == nil ->
        field

      field ->
        adjust = if walk, do: walk.adjust, else: fn node, _value -> node end

        %{
          node: Views.resolve_tree(field.node, :undefined, adjust, store, read, :undefined, true),
          required: field.required,
          excluded: field.excluded,
          read_only: field.read_only,
          value: :undefined
        }
    end
  end

  # What this handle describes: its node, in a view resolved with the matching mutations
  # applied at every depth and what its keywords read in their place, and where its field
  # stands. With open, it keeps every variant, whichever one the view's values say.
  defp describe(handle, root, reads, open) do
    store = store(handle)
    view = handle.view

    if view == nil do
      facts = Store.facts(store, handle.key, root)

      # What its keywords read, and the mutations that read the context alone, follow the
      # context around it, with no condition that reads the input matched.
      if reads or facts.context_mutates,
        do:
          Store.read(store, handle.key, nil, fn _context, match, read ->
            describe_plain(handle, root, facts, match, if(reads, do: read), reads)
          end),
        else: describe_plain(handle, root, facts, nil, nil, reads)
    else
      # A view's mutations match in the schema's evaluation, with the view's context.
      Store.read(store, handle.key, view.context, fn context, match, read ->
        adjust = Views.adjuster(match)
        values = values_of(handle, view, root, adjust, context)
        walk = %{value: values, from: view.start, adjust: adjust}

        case Store.locate(store, root, handle.steps, %{mpath: [], scopes: []}, walk) do
          nil ->
            nil

          field ->
            %{
              node:
                Views.resolve_tree(
                  field.node,
                  field.value,
                  adjust,
                  store,
                  if(reads, do: read),
                  field.around,
                  open or field.open
                ),
              required: field.required,
              excluded: field.excluded,
              read_only: field.read_only,
              value: field.value
            }
        end
      end)
    end
  end

  # What a member derives from what the handle describes, which is worked out only for what
  # reads it, so reads, dependents and progress, which read the schema as written, never pay
  # for it.
  defp derive(handle, otherwise, make, describes \\ true, open \\ false)

  defp derive(handle, otherwise, make, false, _open) do
    case Store.entry(store(handle), handle.key) do
      nil -> otherwise
      _root -> make.(nil)
    end
  end

  defp derive(handle, otherwise, make, true, open) do
    store = store(handle)

    case described(store, handle, open) do
      :none -> otherwise
      described -> make.(described)
    end
  end

  # What a handle describes, kept for the process with the few others it asked for last, since a
  # form reads a field's constraints, whether it is excluded and its payload one after another,
  # and a view's fields each describe from the root. It holds while the datafile's revision and
  # the context and sticky values are those it was worked out under, and for the same view, so
  # a new input is a new view. :none for a schema the datafile lacks, which is never kept.
  #
  # It sits in the process dictionary, so it is bounded: the 32 entries last used, the oldest
  # dropped, since a long lived process, such as a web server's, would otherwise keep every
  # view's input it ever described.
  @described_key {__MODULE__, :described}
  @max_described 32

  # What this process keeps of an instance holds its inputs and schemas, so it goes when this
  # process closes the instance, or with what it next works out once another one has.
  @doc false
  def forget_instance(table) do
    for name <- [@views_key, @described_key], kept = Process.get(name) do
      Process.put(name, Enum.reject(kept, &(table_of(&1) == table)))
    end

    :ok
  end

  defp alive(kept), do: Enum.filter(kept, &(:ets.info(table_of(&1), :owner) != :undefined))

  # A view's entry is {key, found}, a description's {key, token, described}.
  defp table_of(entry), do: entry |> elem(0) |> elem(0)

  defp described(store, handle, open) do
    token = {Store.generation(store), Store.context_version(store)}
    key = {store.table, handle.key, handle.steps, handle.view, open}
    kept = Process.get(@described_key, [])

    case List.keyfind(kept, key, 0) do
      {_key, ^token, described} ->
        described

      _ ->
        case Store.entry(store, handle.key) do
          nil ->
            :none

          root ->
            described = describe(handle, root, Store.fact(store, handle.key, root, :values), open)
            kept = alive(List.keydelete(kept, key, 0))

            Process.put(
              @described_key,
              Enum.take([{key, token, described} | kept], @max_described)
            )

            described
        end
    end
  end
end
