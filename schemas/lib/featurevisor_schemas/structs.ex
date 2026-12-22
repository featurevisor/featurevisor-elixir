defmodule FeaturevisorSchemas.Issue do
  @moduledoc """
  One problem with a value, with what an application needs to word it.

  `path` holds keys and indexes, `code` names what went wrong, such as
  `"required"` or `"minLength"`, and `params` hold what the message is filled
  from. `mutation` names the mutation that set the rule, when one did.
  """

  defstruct [:message, :code, :mutation, schema: "", path: [], params: %{}]

  @type t :: %__MODULE__{
          message: String.t(),
          path: [String.t() | non_neg_integer()],
          code: String.t(),
          params: map(),
          schema: String.t(),
          mutation: String.t() | nil
        }

  @doc """
  An issue of your own, from a path, a code and a message, such as one your server finds that
  a schema cannot, for `FeaturevisorSchemas.flatten_issues/1` and `FeaturevisorSchemas.order_issues/2`.
  Its schema is empty and its params are empty.

      FeaturevisorSchemas.Issue.new(["email"], "taken", "That email is registered")
  """
  @spec new([String.t() | non_neg_integer()], String.t(), String.t()) :: t()
  def new(path, code, message) when is_list(path),
    do: %__MODULE__{path: path, code: code, message: message}

  @doc "The path as a field name with dots, such as `items.0.name`."
  @spec field(t()) :: String.t()
  def field(%__MODULE__{path: path}), do: FeaturevisorSchemas.Paths.format_path(path)
end

# The members JavaScript's issues have, with `mutation` left out when no mutation set the rule.
defimpl Jason.Encoder, for: FeaturevisorSchemas.Issue do
  def encode(issue, options) do
    members = [
      message: FeaturevisorSchemas.Values.utf8(issue.message),
      path: FeaturevisorSchemas.Values.utf8(issue.path),
      code: issue.code,
      params: FeaturevisorSchemas.Values.utf8(issue.params),
      schema: issue.schema
    ]

    members = if issue.mutation, do: members ++ [mutation: issue.mutation], else: members
    Jason.Encode.keyword(members, options)
  end
end

defimpl String.Chars, for: FeaturevisorSchemas.Issue do
  def to_string(%{path: [], message: message, code: code}), do: "#{message} (#{code})"

  def to_string(issue),
    do: "#{FeaturevisorSchemas.Issue.field(issue)}: #{issue.message} (#{issue.code})"
end

defmodule FeaturevisorSchemas.Error do
  @moduledoc """
  Raised by `FeaturevisorSchemas.validate!/4` when a value fails: the `schema` validated, its
  `issues`, and `flattened`, the issues by field as `FeaturevisorSchemas.flatten_issues/1` gives
  them, so one handler answers every bad request.
  """
  defexception [:schema, :flattened, issues: []]

  @impl true
  def exception(fields) do
    fields = Map.new(fields)
    issues = Map.get(fields, :issues, [])

    struct!(
      __MODULE__,
      Map.put_new_lazy(fields, :flattened, fn -> FeaturevisorSchemas.flatten_issues(issues) end)
    )
  end

  @impl true
  def message(%{schema: schema, issues: issues}) do
    count = if length(issues) == 1, do: "1 issue", else: "#{length(issues)} issues"

    case issues do
      [first | _] -> "#{schema}: #{count}. #{first.message}"
      [] -> "#{schema}: #{count}."
    end
  end
end

defmodule FeaturevisorSchemas.FlattenedIssues do
  @moduledoc """
  Issues' messages grouped by field, as `FeaturevisorSchemas.flatten_issues/1` returns them. It matches
  `%{form_errors: _, field_errors: _}`, and encodes with Jason as JavaScript's
  `{"formErrors": [...], "fieldErrors": {...}}`.
  """
  defstruct form_errors: [], field_errors: %{}

  @type t :: %__MODULE__{
          form_errors: [String.t()],
          field_errors: %{String.t() => [String.t()]}
        }
end

defimpl Jason.Encoder, for: FeaturevisorSchemas.FlattenedIssues do
  def encode(flattened, options),
    do:
      Jason.Encode.keyword(
        [
          formErrors: FeaturevisorSchemas.Values.utf8(flattened.form_errors),
          fieldErrors: FeaturevisorSchemas.Values.utf8(flattened.field_errors)
        ],
        options
      )
end

defmodule FeaturevisorSchemas.FieldConstraints do
  @moduledoc """
  The HTML validation attributes a field's rules imply, nil where the rules set none. It encodes
  with Jason as JavaScript's `FieldConstraints`: `required`, `minLength`, `maxLength`, `min`,
  `max`, `step`, `multiple`, `minItems` and `maxItems`, leaving out what is unset.
  """
  defstruct required: false,
            min_length: nil,
            max_length: nil,
            min: nil,
            max: nil,
            step: nil,
            multiple: false,
            min_items: nil,
            max_items: nil

  @type t :: %__MODULE__{
          required: boolean(),
          min_length: non_neg_integer() | nil,
          max_length: non_neg_integer() | nil,
          min: number() | nil,
          max: number() | nil,
          step: number() | nil,
          multiple: boolean(),
          min_items: non_neg_integer() | nil,
          max_items: non_neg_integer() | nil
        }

  @doc false
  def members(%__MODULE__{} = constraints) do
    [
      required: constraints.required || nil,
      minLength: constraints.min_length,
      maxLength: constraints.max_length,
      min: constraints.min,
      max: constraints.max,
      step: constraints.step,
      multiple: constraints.multiple || nil,
      minItems: constraints.min_items,
      maxItems: constraints.max_items
    ]
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
  end

  @doc "The constraints as HTML attributes, only those set, such as `required` and `maxlength`."
  @spec attributes(t()) :: map()
  def attributes(%__MODULE__{} = constraints) do
    %{
      required: constraints.required || nil,
      minlength: constraints.min_length,
      maxlength: constraints.max_length,
      min: constraints.min,
      max: constraints.max,
      step: constraints.step,
      multiple: constraints.multiple || nil
    }
    |> Map.reject(fn {_name, value} -> is_nil(value) end)
  end
end

defimpl Jason.Encoder, for: FeaturevisorSchemas.FieldConstraints do
  def encode(constraints, options),
    do: Jason.Encode.keyword(FeaturevisorSchemas.FieldConstraints.members(constraints), options)
end

defmodule FeaturevisorSchemas.Progress do
  @moduledoc """
  What a form has yet to fill: every field required now, by dots with each row's index, such as
  `guests.1.email`, and those of them without a value.
  """
  @derive Jason.Encoder
  defstruct required: [], missing: []
  @type t :: %__MODULE__{required: [String.t()], missing: [String.t()]}
end

defmodule FeaturevisorSchemas.Option do
  @moduledoc """
  A choice a field allows: its value, its title when the schema or a source
  gives one, and every field said about it, the value included.
  """
  defstruct [:value, :title, fields: %{}]

  @type t :: %__MODULE__{value: term(), title: String.t() | nil, fields: map()}

  @doc false
  def build(value, entry) do
    fields =
      Map.put(
        if(is_map(entry), do: Map.new(entry, fn {k, v} -> {to_string(k), v} end), else: %{}),
        "value",
        value
      )

    %__MODULE__{
      value: value,
      title: if(is_binary(fields["title"]), do: fields["title"]),
      fields: fields
    }
  end
end

defimpl Jason.Encoder, for: FeaturevisorSchemas.Option do
  def encode(option, options), do: Jason.Encode.map(option.fields, options)
end

defmodule FeaturevisorSchemas.MessageInfo do
  @moduledoc "What a message function and a translator get besides the issue: the context validation uses."
  defstruct context: %{}
  @type t :: %__MODULE__{context: map()}
end

defmodule FeaturevisorSchemas.CheckInfo do
  @moduledoc "What a check in code gets besides the value at its path: the whole input and the context."
  defstruct [:input, context: %{}]
  @type t :: %__MODULE__{input: term(), context: map()}

  @doc "The value at a path in the input, such as `password` or `items.0.name`, or nil."
  @spec read(t(), String.t()) :: term()
  def read(%__MODULE__{input: input}, path) do
    path
    |> FeaturevisorSchemas.Paths.parse()
    |> Enum.reduce_while(input, fn
      {:key, key}, current when is_map(current) -> {:cont, Map.get(current, key)}
      {:index, index}, current when is_list(current) -> {:cont, Enum.at(current, index)}
      _step, _current -> {:halt, nil}
    end)
  end
end

defmodule FeaturevisorSchemas.Refinement do
  @moduledoc """
  A check in code that rules cannot express, such as whether a username is
  taken. `check` gets the value at `path` and a `FeaturevisorSchemas.CheckInfo`,
  and returns true when the value passes, false when it does not, or
  `{:error, reason}` when it cannot tell. It runs after the rules, and only
  where they found no issue at or inside its path, nor in a field it `reads`.
  A check that errors, raises or exits reports `refineError`.

      %FeaturevisorSchemas.Refinement{
        key: "passwordsMatch",
        path: "confirm",
        reads: ["password"],
        message: "Passwords must match",
        check: fn value, info -> value == FeaturevisorSchemas.CheckInfo.read(info, "password") end
      }
  """
  @enforce_keys [:key, :check]
  defstruct [:key, :check, :message, path: "", reads: []]

  @type t :: %__MODULE__{
          key: String.t(),
          check: (term(), FeaturevisorSchemas.CheckInfo.t() -> boolean() | {:error, term()}),
          path: String.t(),
          reads: [String.t()],
          message: String.t() | nil
        }
end

defmodule FeaturevisorSchemas.OptionSource do
  @moduledoc """
  Choices for a field that come from the application, such as cities from a
  service. `search` gets a query and returns `{:ok, choices}`, each a value or
  a map with a `"value"`. `lookup` gets a value and returns `{:ok, fields}` for
  the choice it finds, `:error` for none, which reports `enum`, or
  `{:error, reason}` when it cannot tell, which reports `refineError`.
  """
  @enforce_keys [:key, :path]
  defstruct [:key, :path, :search, :lookup, :message, reads: []]

  @type t :: %__MODULE__{
          key: String.t(),
          path: String.t(),
          search:
            (String.t(), FeaturevisorSchemas.CheckInfo.t() -> {:ok, list()} | {:error, term()})
            | nil,
          lookup:
            (term(), FeaturevisorSchemas.CheckInfo.t() ->
               {:ok, map()} | :error | {:error, term()})
            | nil,
          reads: [String.t()],
          message: String.t() | nil
        }
end
