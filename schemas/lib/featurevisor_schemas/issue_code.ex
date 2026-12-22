defmodule FeaturevisorSchemas.IssueCode do
  @moduledoc """
  The code of an issue as a macro, so a typo fails to compile and a code matches in a pattern:

      require FeaturevisorSchemas.IssueCode, as: Code

      case issue.code do
        Code.required() -> "fill it in"
        Code.min_length() -> "too short"
        _ -> issue.message
      end

  Codes stay strings on the wire.
  """

  @values [
    "type",
    "const",
    "enum",
    "minimum",
    "maximum",
    "exclusiveMinimum",
    "exclusiveMaximum",
    "multipleOf",
    "minLength",
    "maxLength",
    "pattern",
    "format",
    "minItems",
    "maxItems",
    "uniqueItems",
    "required",
    "additionalProperties",
    "dependentRequired",
    "oneOf",
    "refine",
    "refineError",
    "schemaNotFound"
  ]

  @typedoc "One of the names."
  @type t :: String.t()

  @doc "Every name."
  @spec all() :: [String.t()]
  def all, do: @values

  @doc "`type`."
  defmacro type, do: "type"

  @doc "`const`."
  defmacro const, do: "const"

  @doc "`enum`."
  defmacro enum, do: "enum"

  @doc "`minimum`."
  defmacro minimum, do: "minimum"

  @doc "`maximum`."
  defmacro maximum, do: "maximum"

  @doc "`exclusiveMinimum`."
  defmacro exclusive_minimum, do: "exclusiveMinimum"

  @doc "`exclusiveMaximum`."
  defmacro exclusive_maximum, do: "exclusiveMaximum"

  @doc "`multipleOf`."
  defmacro multiple_of, do: "multipleOf"

  @doc "`minLength`."
  defmacro min_length, do: "minLength"

  @doc "`maxLength`."
  defmacro max_length, do: "maxLength"

  @doc "`pattern`."
  defmacro pattern, do: "pattern"

  @doc "`format`."
  defmacro format, do: "format"

  @doc "`minItems`."
  defmacro min_items, do: "minItems"

  @doc "`maxItems`."
  defmacro max_items, do: "maxItems"

  @doc "`uniqueItems`."
  defmacro unique_items, do: "uniqueItems"

  @doc "`required`."
  defmacro required, do: "required"

  @doc "`additionalProperties`."
  defmacro additional_properties, do: "additionalProperties"

  @doc "`dependentRequired`."
  defmacro dependent_required, do: "dependentRequired"

  @doc "`oneOf`."
  defmacro one_of, do: "oneOf"

  @doc "`refine`."
  defmacro refine, do: "refine"

  @doc "`refineError`."
  defmacro refine_error, do: "refineError"

  @doc "`schemaNotFound`."
  defmacro schema_not_found, do: "schemaNotFound"
end
