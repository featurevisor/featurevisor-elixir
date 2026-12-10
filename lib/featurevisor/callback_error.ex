defmodule Featurevisor.CallbackError do
  @moduledoc """
  A module's or a package's callback that threw or exited, as an evaluation's `error`, or a
  module's `setup` that did, as the `original_error` of `module_setup_error`. `kind` is
  `:throw` or `:exit`, and `reason` what it threw or exited with. A callback that raises gives
  its own exception instead.
  """

  defexception [:kind, :reason]

  @type t :: %__MODULE__{kind: :throw | :exit, reason: term()}

  @impl true
  def message(%__MODULE__{kind: :throw, reason: reason}),
    do: "a callback threw #{inspect(reason)}"

  def message(%__MODULE__{kind: :exit, reason: reason}),
    do: "a callback exited with #{inspect(reason)}"

  @doc false
  # An exception for whatever a callback raised, threw or exited with.
  def wrap(:error, reason, stacktrace), do: Exception.normalize(:error, reason, stacktrace)
  def wrap(kind, reason, _stacktrace), do: %__MODULE__{kind: kind, reason: reason}
end
