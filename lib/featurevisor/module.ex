defmodule Featurevisor.Module do
  @moduledoc "Evaluation and lifecycle extension for a Featurevisor instance."

  alias Featurevisor.{Diagnostic, Evaluation}

  @typedoc """
  What `observe_evaluation` gets beside the evaluation: where it came from,
  `:application` when the application asked, through a getter, a child's or a
  package's function, `:dependency` when another evaluation asked for it, and
  `:bulk` for the reads `get_feature_evaluations` and
  `get_global_variable_evaluations` make themselves, and the context after
  every module's `before_evaluation`.
  """
  @type observe_options :: %{source: :application | :dependency | :bulk, context: map()}

  @type api :: %{
          get_revision: (-> String.t()),
          get_generation: (-> non_neg_integer()),
          on_diagnostic: (function(), keyword() -> function()),
          report_diagnostic: (Diagnostic.t() | map() -> :ok),
          get_entry: (String.t(), String.t() -> term() | nil),
          get_entry_keys: (String.t() -> [String.t()]),
          match_conditions: (term(), map() | nil, map() | keyword() -> boolean()),
          evaluate: (map(), (Featurevisor.PackageEvaluationScope.t() -> map()) -> Evaluation.t()),
          read: (map(), (Featurevisor.PackageEvaluationScope.t() -> term()) -> term())
        }

  @type t :: %__MODULE__{
          name: String.t() | nil,
          setup: (api() -> any()) | nil,
          before_evaluation: (map() -> map()) | nil,
          bucket_key: (map() -> String.t()) | nil,
          bucket_value: (map() -> non_neg_integer()) | nil,
          after_evaluation: (Evaluation.t(), map() -> Evaluation.t()) | nil,
          observe_evaluation: (Evaluation.t(), observe_options() -> any()) | nil,
          close: (-> any()) | nil
        }

  defstruct [
    :name,
    :setup,
    :before_evaluation,
    :bucket_key,
    :bucket_value,
    :after_evaluation,
    :observe_evaluation,
    :close,
    :id
  ]

  @doc false
  # The modules with an evaluation hook, which evaluations run. A module without
  # one, such as a package's, then costs evaluations nothing: they keep reading
  # the datafile and sticky values in place rather than as maps for the hooks.
  # Observing is not taking part: an observer sees the result once it is built.
  def with_evaluation_hooks(modules) do
    Enum.filter(modules, fn module ->
      module.before_evaluation != nil or module.bucket_key != nil or
        module.bucket_value != nil or module.after_evaluation != nil
    end)
  end

  @doc false
  # The modules that observe, kept beside the others so a getter checks one list.
  def observers(modules), do: Enum.filter(modules, &(&1.observe_evaluation != nil))

  @doc false
  # Calls a module's hook, raising what it throws or exits with as a CallbackError, so an
  # evaluation fails the same way whatever the hook did, and the session remembers it.
  def call(hook, argument) do
    hook.(argument)
  catch
    kind, reason when kind in [:throw, :exit] ->
      reraise Featurevisor.CallbackError.wrap(kind, reason, __STACKTRACE__), __STACKTRACE__
  end

  @doc false
  # A module's before_evaluation, which must answer options: one that answers anything else
  # fails the evaluation as a raise does, naming the module, before the next module gets it.
  def before_evaluation(module, options) do
    case call(module.before_evaluation, options) do
      %{} = options when not is_struct(options) ->
        options

      _ ->
        raise ArgumentError,
              "before_evaluation of #{module.name || "a module"} returned no options"
    end
  end

  @doc false
  # A module's after_evaluation, which must answer an evaluation: one that answers nothing,
  # or anything else, fails the evaluation as a raise does, naming the module. A new
  # evaluation without a key gets key, the one the phase began with, as soon as the module
  # returns it, so nothing observes it keyless and nothing writes into it afterwards.
  def after_evaluation(module, evaluation, options, key) do
    case call(module.after_evaluation, evaluation, options) do
      %Evaluation{key: nil} = evaluation ->
        %{evaluation | key: key}

      %Evaluation{} = evaluation ->
        evaluation

      _ ->
        raise ArgumentError,
              "after_evaluation of #{module.name || "a module"} returned no evaluation"
    end
  end

  @doc false
  def call(hook, first, second) do
    hook.(first, second)
  catch
    kind, reason when kind in [:throw, :exit] ->
      reraise Featurevisor.CallbackError.wrap(kind, reason, __STACKTRACE__), __STACKTRACE__
  end
end
