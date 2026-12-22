# Featurevisor Schemas for Elixir

This package validates data against the [schemas](https://featurevisor.com/docs/schemas/) a Featurevisor datafile carries, with the same rules, messages and conditions as `@featurevisor/schemas` in JavaScript.

Schemas are experimental, so their API may change in a minor release, as in JavaScript.

## Installation

```elixir
def deps do
  [
    {:featurevisor, "~> 2.4"},
    {:featurevisor_schemas, "~> 2.4"}
  ]
end
```

The package needs the same version of `featurevisor`.

## Usage

```elixir
schemas = FeaturevisorSchemas.create(f)

case FeaturevisorSchemas.validate(schemas, "signUp", params) do
  {:ok, params} -> create_account(params)
  {:error, issues} -> render_errors(FeaturevisorSchemas.flatten_issues(issues))
end
```

A validation answers through the SDK's module API as an evaluation of the schema, so modules' `after_evaluation` and `observe_evaluation` see it, with its reason and each issue's path, code and mutation, never a value or a message. Handles describe a schema's fields for rendering a form, and checks in code run after the rules and their evaluation. The value on success is the value as the rules read it: without what the schema leaves out, such as an excluded or blank field, and with text trimmed where it says. A value they read as it is comes back as it was given. Handles also start a form (`Handle.starting_values/3`), show what is left (`Handle.progress/1`), say which fields to validate again (`Handle.dependents/2`) and read what a browser posts (`Handle.from_form_data/2`, which takes the `{name, text}` tuples `URI.query_decoder/1` gives, not the nested maps Plug parses). `FeaturevisorSchemas.order_issues/2` puts issues in the order of the form.

See the [Elixir SDK documentation](https://featurevisor.com/docs/sdks/elixir/#schemas) for handles, messages, refinements and option sources.

## License

MIT
