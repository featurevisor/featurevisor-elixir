defmodule FeaturevisorSchemas do
  @moduledoc """
  Validates data against the schemas a Featurevisor datafile carries, with the
  same rules, messages and conditions as `@featurevisor/schemas` in JavaScript.

      schemas = FeaturevisorSchemas.create(f)

      case FeaturevisorSchemas.validate(schemas, "signUp", params) do
        {:ok, params} -> create_account(params)
        {:error, issues} -> render_errors(FeaturevisorSchemas.flatten_issues(issues))
      end

  It holds no copy of the schemas: every call reads the current datafile, so a
  new datafile takes effect at the next validation. The struct is a plain term,
  safe to share between processes.
  """

  alias FeaturevisorSchemas.{Handle, Issue, Owner, Store}

  @name "@featurevisor/schemas"

  @enforce_keys [:store]
  defstruct [:store, :translate, messages: %{}]

  @type message :: String.t() | (map(), FeaturevisorSchemas.MessageInfo.t() -> String.t())
  @typedoc "A Schemas instance. Read it through this module's functions, since its fields may change."
  @type t :: %__MODULE__{store: struct(), translate: function() | nil, messages: map()}

  @doc """
  Schemas for a Featurevisor instance, not a child. Pass a child's context to validate instead.

  Options:

    * `:messages` - the application's messages by issue code, such as
      `%{"required" => "{title} is required"}`, text with placeholders or a
      function of the params and the `FeaturevisorSchemas.MessageInfo`.
    * `:translate` - a function of the issue and the `MessageInfo` that words
      every issue, returning nil to keep the chosen message.
  """
  @spec create(Featurevisor.t(), keyword() | map()) :: t()
  def create(featurevisor, options \\ []) do
    options = Map.new(options)
    {:ok, owner} = Owner.start(featurevisor.pid)
    ref = make_ref()

    # Only one module on an instance can hold the package's name, so later instances register unnamed.
    named = not Featurevisor.has_module?(featurevisor, @name)

    module = %Featurevisor.Module{
      name: if(named, do: @name),
      setup: fn api -> send(self(), {ref, api}) end,
      close: fn -> Owner.stop(owner) end
    }

    # A module without evaluation hooks costs evaluations nothing.
    remove =
      Featurevisor.add_module(featurevisor, module) ||
        (named && Featurevisor.add_module(featurevisor, %{module | name: nil}))

    api =
      receive do
        {^ref, api} -> api
      after
        0 -> nil
      end

    if !remove or is_nil(api) do
      Owner.stop(owner)
      raise ArgumentError, "FeaturevisorSchemas needs an open Featurevisor instance"
    end

    # Validations answer through every module phase since the evaluation contract, which
    # renamed the module API's earlier evaluate to read, so an SDK from before has no read.
    unless Map.has_key?(api, :read) do
      remove.()
      Owner.stop(owner)

      raise ArgumentError,
            "FeaturevisorSchemas needs a Featurevisor SDK whose modules answer package " <>
              "evaluations, #{release()} or later"
    end

    store = %Store{
      instance: featurevisor,
      api: api,
      table: Owner.table(owner),
      owner: owner,
      remove: remove
    }

    %__MODULE__{
      store: store,
      translate: options[:translate],
      messages:
        Map.new(options[:messages] || %{}, fn {code, message} -> {to_string(code), message} end)
    }
  end

  @doc """
  A schema's handle, or one with a form's messages by field path (`:messages`),
  refinements (`:refine`) and option sources (`:option_sources`).
  """
  @spec get(t(), String.t(), keyword()) :: Handle.t()
  def get(%__MODULE__{} = schemas, key, options \\ []),
    do: Handle.new(schemas, key, handle_options(options))

  @handle_options [:messages, :refine, :option_sources]

  # A handle's options are messages, refinements and option sources, and nothing else, so a
  # misspelt one, or a context passed here, is told rather than ignored.
  defp handle_options(options) do
    options = Map.new(options)

    case Map.keys(options) -- @handle_options do
      [] ->
        options

      unknown ->
        raise ArgumentError,
              "A handle takes the options #{inspect(@handle_options)}, and not " <>
                "#{inspect(unknown)}. A context is given to validate, with_input or " <>
                "starting_values as context: context."
    end
  end

  @doc """
  Validates a value: `{:ok, value}` when it passes, or `{:error, issues}`.

  A `:context` given is merged over the instance's, for rules that change by segment.
  """
  @spec validate(t(), String.t(), term(), keyword()) :: {:ok, term()} | {:error, [Issue.t()]}
  def validate(schemas, key, value, options \\ []),
    do: schemas |> get(key) |> Handle.validate(value, options)

  @doc "The value when it passes, or raises `FeaturevisorSchemas.Error` with the issues."
  @spec validate!(t(), String.t(), term(), keyword()) :: term()
  def validate!(schemas, key, value, options \\ []),
    do: schemas |> get(key) |> Handle.validate!(value, options)

  @doc "Whether a value passes."
  @spec valid?(t(), String.t(), term(), keyword()) :: boolean()
  def valid?(schemas, key, value, options \\ []),
    do: schemas |> get(key) |> Handle.valid?(value, options)

  @doc "The keys of the schemas the datafile carries, sorted."
  @spec keys(t()) :: [String.t()]
  def keys(%__MODULE__{store: store}), do: Store.keys(store)

  @doc "Whether the datafile carries a schema."
  @spec has?(t(), String.t()) :: boolean()
  def has?(%__MODULE__{store: store}, key), do: Store.entry(store, key) != nil

  @doc "Removes the module from the Featurevisor instance."
  @spec close(t()) :: :ok
  def close(%__MODULE__{store: store}) do
    store.remove.()
    Owner.stop(store.owner)
    Handle.forget_instance(store.table)
    :ok
  end

  @doc """
  Issues' messages grouped by field, in the shape of Zod's flattenError, as a
  `FeaturevisorSchemas.FlattenedIssues` (`%{form_errors: [...], field_errors: %{"items.0.name" => [...]}}`)
  that Jason writes as `formErrors` and `fieldErrors`. It takes any map with a
  `path` and a `message`, so a finding your server makes, such as `FeaturevisorSchemas.Issue.new/3`,
  goes beside its field like the rest.
  """
  @spec flatten_issues([
          %{required(:path) => [String.t() | integer()], required(:message) => String.t()}
        ]) :: FeaturevisorSchemas.FlattenedIssues.t()
  def flatten_issues(issues) do
    {form, fields} =
      Enum.reduce(issues, {[], %{}}, fn
        %{path: [], message: message}, {form, fields} ->
          {[message | form], fields}

        %{path: path, message: message}, {form, fields} ->
          field = FeaturevisorSchemas.Paths.format_path(path)
          {form, Map.update(fields, field, [message], &[message | &1])}
      end)

    %FeaturevisorSchemas.FlattenedIssues{
      form_errors: Enum.reverse(form),
      field_errors: Map.new(fields, fn {field, messages} -> {field, Enum.reverse(messages)} end)
    }
  end

  @doc """
  Issues in the order a person reads the form, for an error summary or for focusing the first
  field with an issue: issues about the whole value first, then by the handle's fields in
  their order, depth first, rows by index, with a key the schema does not describe after those
  it does. Give it the handle `FeaturevisorSchemas.Handle.with_input/3` makes for the value,
  when mutations or a choice bring some of the fields. Issues at one place keep the order they
  came in. Validation itself promises no order, since each platform walks a value in its own.
  It takes any map with a `path`, as `flatten_issues/1` does.
  """
  @spec order_issues(
          [%{required(:path) => [String.t() | integer()], optional(atom()) => term()}],
          Handle.t()
        ) :: [map()]
  def order_issues(issues, %Handle{} = handle) do
    issues
    |> Enum.with_index()
    |> Enum.map(fn {issue, index} -> {rank(issue.path, handle), index, issue} end)
    |> Enum.sort_by(fn {rank, index, _issue} -> {rank, index} end)
    |> Enum.map(&elem(&1, 2))
  end

  # Where an issue sits among the fields: a position at each step of its path, with a key the
  # schema does not describe past every one it does, and nothing below it ordered. A place
  # comes before the places inside it, which a list compares as a prefix.
  defp rank(path, handle) do
    {rank, _handle} =
      Enum.map_reduce(path, handle, fn
        step, at when is_integer(step) ->
          {step, at && Handle.field(at, Integer.to_string(step))}

        step, at ->
          names = if at, do: Enum.map(Handle.fields(at), &Handle.name/1), else: []

          case Enum.find_index(names, &(&1 == step)) do
            nil -> {:infinity, nil}
            position -> {position, Enum.at(Handle.fields(at), position)}
          end
      end)

    rank
  end

  # The featurevisor release published with this package, which it depends on exactly.
  defp release do
    case Application.spec(:featurevisor_schemas, :vsn) do
      nil -> "the release published with FeaturevisorSchemas"
      version -> "featurevisor #{version}"
    end
  end

  @doc false
  def store(%__MODULE__{store: store}), do: store
  @doc false
  def app_messages(%__MODULE__{messages: messages}), do: messages
  @doc false
  def translator(%__MODULE__{translate: translate}), do: translate
end
