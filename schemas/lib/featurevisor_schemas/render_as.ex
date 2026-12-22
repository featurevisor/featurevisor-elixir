defmodule FeaturevisorSchemas.RenderAs do
  @moduledoc """
  What a field is rendered as, from `FeaturevisorSchemas.Handle.render_as/1`, as a macro, so a typo
  fails to compile and a name matches in a pattern:

      require FeaturevisorSchemas.RenderAs

      case Handle.render_as(field) do
        FeaturevisorSchemas.RenderAs.select() -> :select
        _ -> :input
      end

  Names stay strings.
  """

  @values [
    "text",
    "date",
    "date-time",
    "version",
    "number",
    "boolean",
    "select",
    "multiselect",
    "object",
    "list"
  ]

  @typedoc "One of the names."
  @type t :: String.t()

  @doc "Every name."
  @spec all() :: [String.t()]
  def all, do: @values

  @doc "`text`."
  defmacro text, do: "text"

  @doc "`date`."
  defmacro date, do: "date"

  @doc "`date-time`."
  defmacro date_time, do: "date-time"

  @doc "`version`."
  defmacro version, do: "version"

  @doc "`number`."
  defmacro number, do: "number"

  @doc "`boolean`."
  defmacro boolean, do: "boolean"

  @doc "`select`."
  defmacro select, do: "select"

  @doc "`multiselect`."
  defmacro multiselect, do: "multiselect"

  @doc "`object`."
  defmacro object, do: "object"

  @doc "`list`."
  defmacro list, do: "list"
end
