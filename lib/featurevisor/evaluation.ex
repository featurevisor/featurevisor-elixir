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

  @doc "Converts an evaluation to its camelCase wire representation."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = evaluation) do
    evaluation
    |> Map.from_struct()
    |> Enum.reject(fn {key, value} ->
      key in [:__getter_value_normalized, :__no_value] or
        (is_nil(value) and not (key == :conditions and evaluation.reason == :conditions_unmet))
    end)
    |> Map.new(fn {key, value} ->
      value =
        if key in [:conditions, :traffic, :force, :variation, :variable],
          do: Featurevisor.Normalize.public(value),
          else: value

      {camelize(key), value}
    end)
  end

  defp camelize(:feature_key), do: "featureKey"
  defp camelize(:bucket_key), do: "bucketKey"
  defp camelize(:bucket_value), do: "bucketValue"
  defp camelize(:rule_key), do: "ruleKey"
  defp camelize(:force_index), do: "forceIndex"
  defp camelize(:variation_value), do: "variationValue"
  defp camelize(:variable_key), do: "variableKey"
  defp camelize(:variable_value), do: "variableValue"
  defp camelize(:variable_schema), do: "variableSchema"
  defp camelize(:variable_override_index), do: "variableOverrideIndex"
  defp camelize(:variable_override_key), do: "variableOverrideKey"
  defp camelize(:variable_override_path), do: "variableOverridePath"
  defp camelize(:sticky_feature), do: "stickyFeature"
  defp camelize(:variable_override_paths), do: "variableOverridePaths"
  defp camelize(key), do: Atom.to_string(key)
end
