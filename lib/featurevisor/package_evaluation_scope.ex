defmodule Featurevisor.PackageEvaluationScope do
  @moduledoc """
  What a package evaluation's callback reads with: the context after every
  module's `before_evaluation`, as a getter's conditions see it, and conditions
  answered with it in the evaluation's one dependency session.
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
