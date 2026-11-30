defmodule Featurevisor.Module do
  @moduledoc "Evaluation and lifecycle extension for a Featurevisor instance."

  alias Featurevisor.{Diagnostic, Evaluation}

  @type api :: %{
          get_revision: (-> String.t()),
          on_diagnostic: (function(), keyword() -> function()),
          report_diagnostic: (Diagnostic.t() | map() -> :ok),
          get_entry: (String.t(), String.t() -> term() | nil),
          get_entry_keys: (String.t() -> [String.t()]),
          match_conditions: (term(), map() | nil, map() | keyword() -> boolean()),
          evaluate: (map(), (Featurevisor.PackageEvaluationScope.t() -> term()) -> term())
        }

  @type t :: %__MODULE__{
          name: String.t() | nil,
          setup: (api() -> any()) | nil,
          before_evaluation: (map() -> map()) | nil,
          bucket_key: (map() -> String.t()) | nil,
          bucket_value: (map() -> non_neg_integer()) | nil,
          after_evaluation: (Evaluation.t(), map() -> Evaluation.t()) | nil,
          close: (-> any()) | nil
        }

  defstruct [
    :name,
    :setup,
    :before_evaluation,
    :bucket_key,
    :bucket_value,
    :after_evaluation,
    :close,
    :id
  ]

  @doc false
  # The modules with an evaluation hook, which evaluations run. A module without
  # one, such as a package's, then costs evaluations nothing: they keep reading
  # the datafile and sticky values in place rather than as maps for the hooks.
  def with_evaluation_hooks(modules) do
    Enum.filter(modules, fn module ->
      module.before_evaluation != nil or module.bucket_key != nil or
        module.bucket_value != nil or module.after_evaluation != nil
    end)
  end
end
