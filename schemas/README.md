# Featurevisor Schemas for Elixir

This package validates data against the [schemas](https://featurevisor.com/docs/schemas/) a Featurevisor datafile carries, with the same rules, messages and conditions as `@featurevisor/schemas` in JavaScript.

Schemas are experimental, so their API may change in a minor release, as in JavaScript.

## Installation

```elixir
def deps do
  [
    {:featurevisor, "~> 2.3"},
    {:featurevisor_schemas, "~> 2.3"}
  ]
end
```

The package needs the same version of `featurevisor`.

## Usage

```elixir
schemas = FeaturevisorSchemas.create(f)

case FeaturevisorSchemas.validate(schemas, "signUp", params) do
  {:ok, params} -> create_account(params)
  {:error, issues} -> render_errors(FeaturevisorSchemas.flatten(issues))
end
```

A validation answers through the SDK's module API as an evaluation of the schema, so modules' `after_evaluation` and `observe_evaluation` see it, with its reason and each issue's path, code and mutation, never a value or a message. Handles describe a schema's fields for rendering a form, and checks in code run after the rules and their evaluation. See the [Elixir SDK documentation](https://featurevisor.com/docs/sdks/elixir/#schemas) for handles, messages, refinements and option sources.

## License

MIT
