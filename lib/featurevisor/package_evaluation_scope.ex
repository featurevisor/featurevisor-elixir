defmodule Featurevisor.PackageEvaluationScope do
  @moduledoc """
  What a package evaluation's callback reads with: the context after every
  module's `before_evaluation`, as a getter's conditions see it, and conditions
  answered with it in the evaluation's one dependency session.

  A scope is for the process that runs the callback, while it runs. Its
  dependency session belongs to that process, so pass the scope to no other
  process, and keep it no longer than the callback.
  """

  @type t :: %__MODULE__{context: map(), match: (term(), map() -> boolean())}

  defstruct [:context, :match]

  @doc """
  Answers conditions as the module API's `match_conditions` does, with readers
  for leaves only the package knows, such as `input`, answering `{:ok, value}`,
  or `:error` for no value.
  """
  @spec match_conditions(t(), term(), map()) :: boolean()
  def match_conditions(%__MODULE__{match: match}, conditions, readers \\ %{}),
    do: match.(conditions, readers)
end
