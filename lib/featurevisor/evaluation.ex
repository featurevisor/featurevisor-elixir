defmodule Featurevisor.Evaluation do
  @moduledoc """
  Detailed result returned by Featurevisor evaluation functions.

  `type` is `:flag`, `:variation` or `:variable` for the SDK's own evaluations,
  and a package's type as text, such as `"schema"`, for a package's. `key` names
  the datafile entry it read: the feature's key, or the one a module's
  `before_evaluation` redirected to, a global variable's own key, or a package
  entry's key. A package's evaluation has its own reasons as text, such as
  `"valid"`, and its answer in `details`. `:error` means it failed, in every type.
  """

  @type reason ::
          :feature_not_found
          | :disabled
          | :no_variations
          | :variation_disabled
          | :variable_not_found
          | :variable_default
          | :variable_disabled
          | :conditions_unmet
          | :variable_composed
          | :variable_override_variation
          | :variable_override_rule
          | :no_match
          | :forced
          | :sticky
          | :rule
          | :allocated
          | :error
          | String.t()

  @type t :: %__MODULE__{}
  defstruct [
    :type,
    :key,
    :feature_key,
    :reason,
    :bucket_key,
    :bucket_value,
    :rule_key,
    :error,
    :enabled,
    :traffic,
    :force_index,
    :force,
    :conditions,
    :sticky_feature,
    :variation,
    :variation_value,
    :variable_key,
    :variable_value,
    :variable_schema,
    :variable,
    :variable_override_index,
    :variable_override_key,
    :variable_override_path,
    :variable_override_paths,
    :details,
    __getter_value_normalized: false,
    # Whether a variable evaluation has no value, worked out when a dependency
    # read returns it, while its definitions are still whole. nil until then.
    __no_value: nil
  ]

  # Reasons whose variable value is a value, null included.
  @valued [
    :sticky,
    :forced,
    :rule,
    :allocated,
    :variable_disabled,
    :variable_override_rule,
    :variable_override_variation,
    :variable_composed
  ]

  @doc false
  # Whether a variable evaluation has no value, as JavaScript's undefined, such as an
  # unknown variable or a disabled feature's without a disabledValue. A comparison
  # reading the variable through valueFrom finds it missing. Null is a value.
  def no_value?(%__MODULE__{__no_value: no_value}) when is_boolean(no_value), do: no_value
  def no_value?(%__MODULE__{variable_value: value}) when not is_nil(value), do: false
  def no_value?(%__MODULE__{reason: reason}) when reason in @valued, do: false

  def no_value?(%__MODULE__{reason: :variable_default} = evaluation),
    do: not Map.has_key?(evaluation.variable_schema || evaluation.variable || %{}, "defaultValue")

  def no_value?(%__MODULE__{reason: :conditions_unmet, variable: variable})
      when is_map(variable) do
    value_key = if variable["useDefaultWhenDisabled"], do: "defaultValue", else: "disabledValue"
    not (Map.has_key?(variable, "compose") or Map.has_key?(variable, value_key))
  end

  def no_value?(%__MODULE__{}), do: true

  # Each public field and its name in the wire representation, in the struct's order.
  @wire [
    type: "type",
    key: "key",
    feature_key: "featureKey",
    reason: "reason",
    bucket_key: "bucketKey",
    bucket_value: "bucketValue",
    rule_key: "ruleKey",
    error: "error",
    enabled: "enabled",
    traffic: "traffic",
    force_index: "forceIndex",
    force: "force",
    conditions: "conditions",
    sticky_feature: "stickyFeature",
    variation: "variation",
    variation_value: "variationValue",
    variable_key: "variableKey",
    variable_value: "variableValue",
    variable_schema: "variableSchema",
    variable: "variable",
    variable_override_index: "variableOverrideIndex",
    variable_override_key: "variableOverrideKey",
    variable_override_path: "variableOverridePath",
    variable_override_paths: "variableOverridePaths",
    details: "details"
  ]

  # Definitions, written as the datafile has them rather than as the SDK keeps them.
  @definitions [:conditions, :traffic, :force, :variation, :variable]

  @doc "Converts an evaluation to its camelCase wire representation."
  @spec to_map(t()) :: map()
  # One clause that reads every field at once and keeps those set, built at compile time,
  # since every evaluation's debug diagnostic carries it. Absent fields are left out, but
  # an unmet root gate's conditions stay, even when nil.
  def to_map(%__MODULE__{
        unquote_splicing(for {field, _} <- @wire, do: {field, Macro.var(field, __MODULE__)})
      }) do
    pairs = []

    unquote_splicing(
      for {field, name} <- Enum.reverse(@wire) do
        var = Macro.var(field, __MODULE__)

        value =
          if field in @definitions,
            do: quote(do: Featurevisor.Normalize.public(unquote(var))),
            else: var

        kept =
          if field == :conditions,
            do: quote(do: not is_nil(unquote(var)) or reason == :conditions_unmet),
            else: quote(do: not is_nil(unquote(var)))

        quote do
          var!(pairs) =
            if unquote(kept),
              do: [{unquote(name), unquote(value)} | var!(pairs)],
              else: var!(pairs)
        end
      end
    )

    :maps.from_list(pairs)
  end
end
