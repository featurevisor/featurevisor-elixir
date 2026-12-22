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

  # A form's messages, keyed by message path. They take the shape of a schema's `messages`: a key
  # holding text or a function is an issue code, and a key holding a map is a field, written as
  # a path such as `"address.city"` or `"items[]"`, or nested, `%{address: %{city: ...}}`, as
  # `field` reads one, and an item is `[]` at any index.
  def form_messages(messages) do
    messages
    |> Kernel.||(%{})
    |> Map.new()
    |> collect([])
    |> Enum.reduce(%{}, fn {steps, code, message}, by_path ->
      key = steps |> Paths.message_steps() |> Enum.join(@separator)
      Map.update(by_path, key, %{code => message}, &Map.put(&1, code, message))
    end)
  end

  defp collect(fields, steps) do
    Enum.flat_map(fields, fn
      {name, message} when is_binary(message) or is_function(message, 2) ->
        [{steps, to_string(name), message}]

      {name, nested} when is_map(nested) ->
        collect(nested, steps ++ Paths.parse(to_string(name)))

      _other ->
        []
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

  # What a message says, or nil for a function that answers no text, which the next message then words.
  defp apply_message(message, params, _info) when is_binary(message), do: fill(message, params)

  defp apply_message(message, params, info) when is_function(message, 2) do
    said = message.(params, info)
    if is_binary(said), do: said
  end

  # Only text and a function word an issue. Any other value is passed over.
  defp wording?(message), do: is_binary(message) or is_function(message, 2)

  defp param(params, name),
    do: if(Map.has_key?(params, name), do: format_param(params[name]), else: "undefined")

  defp subject([]), do: "Value"
  defp subject(path), do: "Value at " <> Values.quote_text(Enum.map_join(path, ".", &to_string/1))

  defp items(params, name), do: if(params[name] == 1, do: "item", else: "items")

  defp characters(params, name), do: if(params[name] == 1, do: "character", else: "characters")

  @kinds %{
    "string" => "text",
    "integer" => "a whole number",
    "number" => "a number",
    "boolean" => "yes or no"
  }
  @formats %{
    "date" => "a date such as 2026-01-31",
    "date-time" => "a timestamp such as 2026-01-31T09:00:00Z",
    "semver" => "a version such as 1.2.3"
  }

  # The choices an enum names, or nil for none: their titles when every one has one, since those
  # are what a person picks from.
  defp choices(params) do
    listed = if Map.has_key?(params, "titles"), do: params["titles"], else: params["options"]

    if is_list(listed) and listed != [],
      do: Enum.map_join(listed, ", ", &if(is_binary(&1), do: &1, else: Values.stringify(&1)))
  end

  # The default wording for a field that has a title: what is wrong, in the words of the form it
  # is in. What was found stays in the issue's params, since whoever typed it can see it.
  defp titled_message(title, code, params) do
    case code do
      "type" ->
        case Map.fetch(@kinds, params["type"]) do
          {:ok, kind} -> "#{title} must be #{kind}."
          :error -> "#{title} is not valid."
        end

      # A box that has to be ticked.
      "const" ->
        if params["const"] == true,
          do: "#{title} is required.",
          else: "#{title} must be #{format_param(params["const"])}."

      "enum" ->
        if choices = choices(params),
          do: "#{title} must be one of #{choices}.",
          else: "#{title} is not one of its choices."

      "minimum" ->
        "#{title} must be at least #{param(params, "minimum")}."

      "maximum" ->
        "#{title} must be at most #{param(params, "maximum")}."

      "exclusiveMinimum" ->
        "#{title} must be more than #{param(params, "exclusiveMinimum")}."

      "exclusiveMaximum" ->
        "#{title} must be less than #{param(params, "exclusiveMaximum")}."

      "multipleOf" ->
        "#{title} must be a multiple of #{param(params, "multipleOf")}."

      "minLength" ->
        "#{title} must be at least #{param(params, "minLength")} #{characters(params, "minLength")} long."

      "maxLength" ->
        "#{title} must be at most #{param(params, "maxLength")} #{characters(params, "maxLength")} long."

      "pattern" ->
        "#{title} is not in the expected format."

      "format" ->
        "#{title} must be #{param(@formats, params["format"])}."

      "minItems" ->
        "#{title} must have at least #{param(params, "minItems")} #{items(params, "minItems")}."

      "maxItems" ->
        "#{title} must have at most #{param(params, "maxItems")} #{items(params, "maxItems")}."

      "uniqueItems" ->
        "#{title} must not have the same item twice."

      "required" ->
        "#{title} is required."

      code when code in ["oneOf", "refine"] ->
        "#{title} is not valid."

      "refineError" ->
        "#{title} could not be checked."

      _ ->
        nil
    end
  end

  # The default wording of each issue: a titled field's own, or else lint's English, which names
  # the path and what was found for whoever wrote the code.
  def default_message(code, params, path, mpath) do
    # A schema's own title names the whole form, not a field in it.
    title = params["title"]
    titled = if mpath != [] and is_binary(title), do: titled_message(title, code, params)

    titled || untitled_message(code, params, path)
  end

  defp untitled_message(code, params, path) do
    at = subject(path)

    case code do
      "type" ->
        type = params["type"]

        "#{at} must be #{Map.get(@type_names, type, format_param(type))} (got #{param(params, "received")})."

      "const" ->
        "#{at} must equal #{Values.stringify(params["const"])}."

      "enum" ->
        if choices = choices(params),
          do: "#{at} must be one of #{choices}.",
          else: "#{at} is not one of its choices."

      "minimum" ->
        "#{at} must be at least #{param(params, "minimum")} (got #{param(params, "value")})."

      "maximum" ->
        "#{at} must be at most #{param(params, "maximum")} (got #{param(params, "value")})."

      "exclusiveMinimum" ->
        "#{at} must be more than #{param(params, "exclusiveMinimum")} (got #{param(params, "value")})."

      "exclusiveMaximum" ->
        "#{at} must be less than #{param(params, "exclusiveMaximum")} (got #{param(params, "value")})."

      "multipleOf" ->
        "#{at} must be a multiple of #{param(params, "multipleOf")} (got #{param(params, "value")})."

      "minLength" ->
        "#{at} must be at least #{param(params, "minLength")} #{characters(params, "minLength")} long (got #{param(params, "length")})."

      "maxLength" ->
        "#{at} must be at most #{param(params, "maxLength")} #{characters(params, "maxLength")} long (got #{param(params, "length")})."

      "pattern" ->
        "#{at} does not match the expected pattern."

      "format" ->
        "#{at} must be #{param(@formats, params["format"])}."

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

    form =
      if map_size(sources.form) > 0,
        do: get_in(sources.form, [Enum.join(lookup.mpath, @separator), code])

    ((wording?(form) and fits?(form, listless)) && apply_message(form, params, sources.info)) ||
      ((template = schema_message(code, lookup, listless)) && fill(template, params)) ||
      ((is_binary(lookup.own) and fits?(lookup.own, listless)) && fill(lookup.own, params)) ||
      ((wording?(app = sources.app[code]) and fits?(app, listless)) &&
         apply_message(app, params, sources.info)) ||
      default_message(code, params, path, lookup.mpath)
  end

  defp schema_message(_code, %{scopes: []}, _listless), do: nil

  defp schema_message(code, lookup, listless) do
    Enum.find_value(lookup.scopes, fn {messages, base} ->
      if base <= length(lookup.mpath) do
        template = messages |> navigate(lookup.mpath, base) |> Values.child(code)
        if is_binary(template) and fits?(template, listless), do: template
      end
    end)
  end
end
