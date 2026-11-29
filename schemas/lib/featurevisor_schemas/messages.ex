defmodule FeaturevisorSchemas.Messages do
  @moduledoc false

  # How issues are worded: the form's messages, then the schema's, then the
  # application's, then the default. A scope is {messages, base}, and a lookup
  # is %{mpath, scopes, title, own}.

  alias FeaturevisorSchemas.{Paths, Values}

  @separator <<0x1F>>
  @placeholder ~r/\{\{|\}\}|\{([^{}]*)\}/
  @list_placeholder ~r/\{(?:options|titles)\}/
  @type_names %{
    "string" => "a string",
    "integer" => "an integer",
    "number" => "a number",
    "boolean" => "a boolean",
    "object" => "an object",
    "array" => "an array",
    "primitive" => "a string, number, boolean or null"
  }

  def lookup(mpath \\ [], scopes \\ [], title \\ nil, own \\ nil),
    do: %{mpath: mpath, scopes: scopes, title: title, own: own}

  # A form's messages by field path, keyed by message path.
  def form_messages(messages) do
    Enum.reduce(messages || %{}, %{}, fn {field, codes}, by_path ->
      key = field |> to_string() |> Paths.message_path() |> Enum.join(@separator)
      codes = Map.new(codes, fn {code, message} -> {to_string(code), message} end)
      Map.update(by_path, key, codes, &Map.merge(&1, codes))
    end)
  end

  defp navigate(messages, steps, from) do
    steps
    |> Enum.drop(from)
    |> Enum.reduce_while(messages, fn step, node ->
      case Values.child(node, step) do
        next when is_map(next) -> {:cont, next}
        _ -> {:halt, nil}
      end
    end)
  end

  def format_param(value) when is_list(value), do: Enum.map_join(value, ", ", &format_param/1)
  def format_param(value) when is_binary(value), do: value
  def format_param(nil), do: "null"
  def format_param(value) when is_boolean(value), do: to_string(value)
  def format_param(value) when is_number(value), do: Values.number_text(value)
  def format_param(value), do: Values.stringify(value)

  # Fills {name} from params. Lists are joined with commas, and {{ and }} write braces.
  def fill(template, params) do
    Regex.replace(@placeholder, template, fn
      "{{", _ -> "{"
      "}}", _ -> "}"
      # A name the params lack fills nothing, as undefined does in JavaScript.
      _, name -> if Map.has_key?(params, name), do: format_param(params[name]), else: ""
    end)
  end

  defp apply_message(message, params, _info) when is_binary(message), do: fill(message, params)

  defp apply_message(message, params, info) when is_function(message, 2),
    do: to_string(message.(params, info))

  # Only text and a function word an issue. Any other value is passed over.
  defp wording?(message), do: is_binary(message) or is_function(message, 2)

  defp param(params, name),
    do: if(Map.has_key?(params, name), do: format_param(params[name]), else: "undefined")

  defp subject([]), do: "Value"
  defp subject(path), do: "Value at " <> Values.quote_text(Enum.map_join(path, ".", &to_string/1))

  defp items(params, name), do: if(params[name] == 1, do: "item", else: "items")

  # The default wording of each issue, in lint's English.
  def default_message(code, params, path) do
    at = subject(path)

    case code do
      "type" ->
        type = params["type"]

        "#{at} must be #{Map.get(@type_names, type, format_param(type))} (got #{param(params, "received")})."

      "const" ->
        "#{at} must equal #{Values.stringify(params["const"])}."

      "enum" ->
        listed = if Map.has_key?(params, "titles"), do: params["titles"], else: params["options"]

        # An option source's lookup knows no list to name.
        if is_list(listed),
          do:
            "#{at} must be one of #{Enum.map_join(listed, ", ", &if(is_binary(&1), do: &1, else: Values.stringify(&1)))}.",
          else: "#{at} is not one of its choices."

      "minimum" ->
        "#{at} must be at least #{param(params, "minimum")} (got #{param(params, "value")})."

      "maximum" ->
        "#{at} must be at most #{param(params, "maximum")} (got #{param(params, "value")})."

      "minLength" ->
        "#{at} must be at least #{param(params, "minLength")} characters long (got #{param(params, "length")})."

      "maxLength" ->
        "#{at} must be at most #{param(params, "maxLength")} characters long (got #{param(params, "length")})."

      "pattern" ->
        "#{at} does not match the expected pattern."

      "format" ->
        if params["format"] == "date-time",
          do: "#{at} must be a timestamp such as 2026-01-31T09:00:00Z.",
          else: "#{at} must be a version such as 1.2.3."

      "minItems" ->
        "#{at} must have at least #{param(params, "minItems")} #{items(params, "minItems")} (got #{param(params, "count")})."

      "maxItems" ->
        "#{at} must have at most #{param(params, "maxItems")} #{items(params, "maxItems")} (got #{param(params, "count")})."

      "uniqueItems" ->
        "#{at} must not repeat items (item #{param(params, "index")} repeats an earlier one)."

      "required" ->
        "#{at} is required."

      "additionalProperties" ->
        "#{at} is not allowed."

      "oneOf" ->
        if params["matches"] == 0,
          do: "#{at} does not match any of the allowed shapes.",
          else:
            "#{at} must match exactly one of the allowed shapes (matched #{param(params, "matches")})."

      "refine" ->
        "#{at} is not valid."

      "refineError" ->
        "#{at} could not be checked."

      "schemaNotFound" ->
        if Map.has_key?(params, "field"),
          do:
            "Field #{Values.stringify(params["field"])} was not found in schema #{Values.stringify(params["schema"])}.",
          else: "Schema #{Values.stringify(params["schema"])} was not found."

      _ ->
        "#{at} is not valid."
    end
  end

  defp fits?(message, true) when is_binary(message),
    do: not Regex.match?(@list_placeholder, message)

  defp fits?(_message, _listless), do: true

  # The message an issue carries, the first of: a check's own message, the
  # form's for the field, the schema's from the outside in, an issue entry's
  # own, the application's for the code, and the default. A message is for the
  # field it names, never for fields inside it.
  def choose(code, params, path, lookup, sources, own_message \\ nil)

  def choose(_code, params, _path, _lookup, _sources, own) when is_binary(own),
    do: fill(own, params)

  def choose(code, params, path, lookup, sources, nil) do
    # An option source's enum names no list, so a wording that fills one in is passed over.
    listless =
      code == "enum" and not Map.has_key?(params, "options") and
        not Map.has_key?(params, "titles")

    form = get_in(sources.form, [Enum.join(lookup.mpath, @separator), code])

    cond do
      wording?(form) and fits?(form, listless) ->
        apply_message(form, params, sources.info)

      template = schema_message(code, lookup, listless) ->
        fill(template, params)

      is_binary(lookup.own) and fits?(lookup.own, listless) ->
        fill(lookup.own, params)

      wording?(app = sources.app[code]) and fits?(app, listless) ->
        apply_message(app, params, sources.info)

      true ->
        default_message(code, params, path)
    end
  end

  defp schema_message(code, lookup, listless) do
    Enum.find_value(lookup.scopes, fn {messages, base} ->
      if base <= length(lookup.mpath) do
        template = messages |> navigate(lookup.mpath, base) |> Values.child(code)
        if is_binary(template) and fits?(template, listless), do: template
      end
    end)
  end
end
