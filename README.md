# Featurevisor Elixir SDK <!-- omit in toc -->

The Featurevisor Elixir SDK evaluates flags, variations and variables in Elixir applications, from a datafile it holds in memory.

## Table of contents <!-- omit in toc -->

- [Install](#install)
- [Create an instance](#create-an-instance)
  - [Supervision](#supervision)
  - [Concurrency](#concurrency)
- [Context](#context)
- [Check a flag](#check-a-flag)
- [Get a variation](#get-a-variation)
- [Get a variable](#get-a-variable)
  - [Typed methods](#typed-methods)
  - [Composed variables](#composed-variables)
- [Default values](#default-values)
- [Evaluate everything at once](#evaluate-everything-at-once)
  - [Hand results from server to client](#hand-results-from-server-to-client)
- [Sticky values](#sticky-values)
- [Update the datafile](#update-the-datafile)
  - [Merge or replace](#merge-or-replace)
  - [Refresh on an interval](#refresh-on-an-interval)
- [Child instances](#child-instances)
- [Events](#events)
  - [`datafile_set`](#datafile_set)
  - [`context_set`](#context_set)
  - [`sticky_features_set`](#sticky_features_set)
  - [`sticky_variables_set`](#sticky_variables_set)
  - [`error`](#error)
- [Diagnostics](#diagnostics)
  - [Evaluation errors](#evaluation-errors)
- [Evaluation details](#evaluation-details)
  - [Evaluation reasons](#evaluation-reasons)
- [Modules](#modules)
  - [Dependency evaluations](#dependency-evaluations)
  - [Register a module](#register-a-module)
  - [Read the datafile from a module](#read-the-datafile-from-a-module)
- [Schemas](#schemas)
  - [Create a schemas instance](#create-a-schemas-instance)
  - [Validate a value](#validate-a-value)
  - [Read the issues](#read-the-issues)
  - [Get a handle](#get-a-handle)
  - [Read constraints and choices](#read-constraints-and-choices)
  - [Read annotations](#read-annotations)
  - [Start a form](#start-a-form)
  - [Follow the values typed so far](#follow-the-values-typed-so-far)
  - [Leave out what does not apply](#leave-out-what-does-not-apply)
  - [Show what is left](#show-what-is-left)
  - [Validate again at the right time](#validate-again-at-the-right-time)
  - [Choose the messages](#choose-the-messages)
  - [Check in code](#check-in-code)
  - [Options from your application](#options-from-your-application)
  - [Read form data](#read-form-data)
  - [Validate on the server](#validate-on-the-server)
  - [Listen for changes](#listen-for-changes)
  - [Values in other shapes](#values-in-other-shapes)
  - [Patterns](#patterns)
  - [When validation fails closed](#when-validation-fails-closed)
- [Close](#close)
- [OpenFeature](#openfeature)
- [CLI usage](#cli-usage)
  - [Test](#test)
  - [Benchmark](#benchmark)
  - [Assess distribution](#assess-distribution)
- [GitHub repositories](#github-repositories)
- [Development](#development)
- [Publishing](#publishing)
- [License](#license)

<!-- FEATUREVISOR_DOCS_BEGIN -->

## Install

Add `featurevisor` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:featurevisor, "~> 2.4"}
  ]
end
```

Then run `mix deps.get`. The SDK supports Elixir 1.15 and later. Upgrading an existing application? Follow the [Elixir migration guide](https://featurevisor.com/docs/migrations/v4/elixir/).

## Create an instance

Read a [datafile](https://featurevisor.com/docs/building-datafiles/) and create an instance with it:

```elixir
datafile =
  "featurevisor-all.json"
  |> File.read!()
  |> Jason.decode!()

f = Featurevisor.create_featurevisor(%{datafile: datafile})

try do
  IO.puts(Featurevisor.enabled?(f, "checkout", %{"userId" => "user-4"}))
after
  Featurevisor.close(f)
end
```

This example closes the instance at once. In a long running application, keep it for every evaluation, or let a [supervisor](#supervision) own it. `datafile` takes a decoded map or the JSON text. Every option is optional, so an instance can start without a datafile and [receive one later](#update-the-datafile):

| Option                                | Sets                             |
| ------------------------------------- | -------------------------------- |
| `datafile`                            | The datafile to evaluate         |
| `context`                             | The [instance context](#context) |
| `sticky_features`, `sticky_variables` | [Sticky values](#sticky-values)  |
| `log_level`, `on_diagnostic`          | [Diagnostics](#diagnostics)      |
| `modules`                             | [Modules](#modules)              |

Create one instance and share it between processes. On a server that handles many users, give each request a [child instance](#child-instances).

### Supervision

In an OTP application, start the instance under your supervisor:

```elixir
children = [
  {Featurevisor,
   name: MyApp.Featurevisor,
   datafile: datafile,
   log_level: :warn}
]

Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
```

Resolve its handle wherever you need it:

```elixir
f = Featurevisor.instance(MyApp.Featurevisor)
```

The supervisor owns shutdown and restart, and module close callbacks run when it stops the instance. Resolve the handle again after a restart. `create_featurevisor/1` is not linked to the calling process, so whoever creates an instance that way calls `Featurevisor.close/1` at shutdown.

### Concurrency

The handle is a plain term, safe to share between processes, and evaluations run concurrently in the calling process. Apply changes, such as `set_datafile`, `set_context`, `set_sticky_features`, `set_sticky_variables`, `add_module` and `remove_module`, from one owner rather than racing them. Callbacks can call the instance again.

## Context

Context is a map of [attribute](https://featurevisor.com/docs/attributes/) values, with string keys, so they match the datafile's attribute names and nested paths. The instance keeps a context of its own, and each evaluation can add to it.

Set it when creating the instance:

```elixir
f = Featurevisor.create_featurevisor(%{
  datafile: datafile,
  context: %{"country" => "nl"}
})
```

Add to it later with `set_context`, or replace it by passing `true`:

```elixir
Featurevisor.set_context(f, %{"userId" => "user-4"})

Featurevisor.set_context(
  f,
  %{
    "userId" => "user-2",
    "country" => "nl"
  },
  true
)
```

Context passed to an evaluation is merged over the instance context for that call only:

```elixir
context = %{
  "userId" => "user-4",
  "country" => "nl"
}

Featurevisor.enabled?(f, "checkout", context)
```

`Featurevisor.get_context(f)` returns the instance context, and `Featurevisor.get_context(f, %{"country" => "de"})` shows it merged with extra values without storing them.

Date conditions take ISO 8601 strings with an explicit time zone, and `DateTime` values, not `Date` or `NaiveDateTime`. Fractions are truncated to milliseconds, and a value that is not a valid date makes both `before` and `after` false.

## Check a flag

`enabled?` reads a [flag](https://featurevisor.com/docs/flags/), as `isEnabled` does in JavaScript. Dutch users have the new `checkout`:

```elixir
context = %{
  "userId" => "user-4",
  "country" => "nl"
}

if Featurevisor.enabled?(f, "checkout", context) do
  # show the new checkout
end
```

## Get a variation

`get_variation` returns the [variation](https://featurevisor.com/docs/variations/) of a feature, or `nil` if the feature is disabled or has none:

```elixir
case Featurevisor.get_variation(f, "pricing", context) do
  "treatment" -> show_new_pricing()
  _ -> show_pricing()
end
```

For `user-4` it returns `"control"`, and for `user-2` it returns `"treatment"`.

## Get a variable

`get_variable` reads a [feature variable](https://featurevisor.com/docs/variables/#feature-variables) with a feature key and a variable key. For `user-4`, the `netherlands` rule sets the buy button's label to `"Nu kopen"`:

```elixir
label = Featurevisor.get_variable(f, "buyButton", "label", context)
```

`get_global_variable` reads a [global variable](https://featurevisor.com/docs/variables/#global-variables) instead. `supportEmail` returns `"support-nl@example.com"` for `user-4`:

```elixir
email = Featurevisor.get_global_variable(f, "supportEmail", context)
```

JSON variables are decoded before they are returned.

### Typed methods

Each typed method returns `nil` when the value has another type, and never parses a string. `get_variable_integer` returns `nil` for the string `"1"`, and `get_variable_boolean` returns `nil` for `"true"`.

| Method                 | Returns                                                 |
| ---------------------- | ------------------------------------------------------- |
| `get_variable_boolean` | `boolean()`                                             |
| `get_variable_string`  | `String.t()`                                            |
| `get_variable_integer` | `integer()`                                             |
| `get_variable_number`  | `number()`, for a variable of type `number` or `double` |
| `get_variable_array`   | `list()`                                                |
| `get_variable_object`  | `map()`                                                 |
| `get_variable_json`    | the decoded JSON                                        |

Each has a global form, such as `get_global_variable_string`:

```elixir
settings = Featurevisor.get_global_variable_object(f, "checkoutSettings", context)
# %{"currency" => "EUR", "paymentMethods" => ["card"]}
```

### Composed variables

Read a [composed global variable](https://featurevisor.com/docs/variables/#compose-values) like any other global variable. For a string `compose` alias, choose the getter for the source's type, such as `get_global_variable_string` for an alias of `supportEmail`. It returns what the source's own getter returns, including decoded JSON and `nil`.

A composition is evaluated in this order:

1. A sticky value for the whole variable, which skips everything after it.
2. Root `conditions`. When they miss, no source is read and no override runs. The result is `disabledValue` when supplied, otherwise `nil`, with reason `:conditions_unmet`.
3. The sources, with their own sticky values, the context and modules taking part as usual.
4. The [overrides](https://featurevisor.com/docs/variables/#override-composed-values), which run as they do for any global variable.

Compositions have no `defaultValue` or `useDefaultWhenDisabled`. With no override match, the reason is `:variable_composed`, and a match reports `:variable_override_rule`, with `variable_override_paths` listing every override that changed the value. Cycles, and chains of more than 256 dependencies, fail the whole evaluation.

## Default values

Pass `default_variation_value` or `default_variable_value` in the options for when an evaluation produces no value, such as a feature missing from the datafile:

```elixir
label =
  Featurevisor.get_variable(f, "buyButton", "label", context, %{
    default_variable_value: "Buy"
  })
```

A default counts as given whenever the key is present, so `""`, `0`, `false` and `nil` are all valid defaults.

A failed variation or variable returns the call's default whatever failed, a module's `before_evaluation` or `after_evaluation`, the evaluation or its dependencies, a global variable's included. The detailed evaluation carries it too, with reason `:error`. Without a default, a failed read returns `nil`. A flag that failed is `false`.

## Evaluate everything at once

`get_feature_evaluations` evaluates every loaded feature, or only the keys you pass:

```elixir
evaluations = Featurevisor.get_feature_evaluations(f, context, ["checkout", "pricing", "buyButton"])
# %{
#   "checkout" => %{enabled: true},
#   "pricing" => %{enabled: true, variation: "control"},
#   "buyButton" => %{enabled: true, variation: "treatment", variables: %{"label" => "Nu kopen"}}
# }
```

`get_global_variable_evaluations` does the same for global variables:

```elixir
variables = Featurevisor.get_global_variable_evaluations(f, context, ["supportEmail", "checkoutSettings"])
```

Leave out the keys to evaluate them all. To see what is loaded without evaluating anything:

- `get_feature_keys(f)` lists every feature in the datafile, enabled or not.
- `get_global_variable_keys(f)` lists global variables, and `get_variable_keys(f, "buyButton")` lists that feature's variables.
- `has_variations?(f, "pricing")` is `true` when a feature has variations, and `false` for an unknown feature.

### Hand results from server to client

Both results encode to JSON in the shape [sticky values](#sticky-values) take. A server can evaluate once per request and pass the results to its client, so the first render matches what the server saw. The JavaScript SDK's [sticky values](https://featurevisor.com/docs/sdks/javascript/#hand-results-from-server-to-client) read them in a browser.

## Sticky values

Sticky values take precedence over the datafile. Use them to keep a user's result fixed, to answer before a datafile has loaded, or in unit tests:

```elixir
f = Featurevisor.create_featurevisor(%{
  sticky_features: %{
    "checkout" => %{"enabled" => true},
    "pricing" => %{"enabled" => true, "variation" => "treatment"}
  },
  sticky_variables: %{"supportEmail" => "support@example.com"}
})
```

A sticky feature can also set `"variables"`. Change sticky values later with `set_sticky_features` and `set_sticky_variables`. Both merge by default, and replace the whole map when passed `true`:

```elixir
Featurevisor.set_sticky_features(f, %{"checkout" => %{"enabled" => false}}, true)
```

Treat the maps you pass as read only, and use a setter to change them.

## Update the datafile

`set_datafile` gives the instance a newer datafile, decoded or as JSON text:

```elixir
accepted = Featurevisor.set_datafile(f, datafile)
```

It returns `true` when the datafile is accepted, even if nothing changed, and `false` when it is rejected or the instance is closed. A rejected datafile leaves the previous one in place and is reported through [diagnostics](#diagnostics), with the reason in the diagnostic's `original_error`.

### Merge or replace

By default, the new datafile is merged into the current one:

- Its features, segments and global variables replace those with the same keys.
- Definitions it does not contain are kept.
- Its `revision` and `schemaVersion` are taken.

Pass `true` to replace the current datafile entirely. Do this when refreshing a complete datafile, so definitions removed from it do not linger:

```elixir
Featurevisor.set_datafile(f, datafile, true)
```

Merging is what lets one instance hold datafiles for several [targets](https://featurevisor.com/docs/targets/), loaded as each part of the application needs them. See [Loading datafiles on demand](https://featurevisor.com/docs/use-cases/on-demand-datafiles/).

### Refresh on an interval

The SDK starts no process of its own and chooses no HTTP client. Refresh from a process you supervise, such as a `GenServer` with `Req`:

```elixir
defmodule MyApp.DatafileRefresher do
  use GenServer

  @url "https://cdn.example.com/featurevisor-all.json"
  @interval :timer.minutes(5)

  def start_link(f), do: GenServer.start_link(__MODULE__, f)

  @impl true
  def init(f) do
    Process.send_after(self(), :refresh, @interval)
    {:ok, f}
  end

  @impl true
  def handle_info(:refresh, f) do
    case Req.get(@url) do
      {:ok, %{status: 200, body: body}} -> Featurevisor.set_datafile(f, body, true)
      _ -> Logger.warning("Could not refresh datafile")
    end

    Process.send_after(self(), :refresh, @interval)
    {:noreply, f}
  end
end
```

A failed fetch keeps the previous datafile. `set_datafile` does not raise for an invalid datafile, it reports it through diagnostics. Stop the process when you close the instance. Each accepted update emits [`:datafile_set`](#datafile-set).

## Child instances

A server handles many users at once, so give each request a child with its own context:

```elixir
child =
  Featurevisor.spawn(f, %{
    "userId" => "user-4",
    "country" => "nl"
  })

Featurevisor.Child.enabled?(child, "checkout")
```

- The child copies the parent's context keys when it is spawned, and its own values win. Keys the parent adds later still reach it.
- Sticky values are not inherited. Pass `sticky_features` and `sticky_variables` as the third argument when the child needs some.
- `Featurevisor.Child` has the parent's evaluation functions, plus `get_context`, `set_context`, `set_sticky_features`, `set_sticky_variables`, `on` and `close`.
- `Featurevisor.Child.close/1` removes the child's listeners, including the ones it registered on its parent.

## Events

`Featurevisor.on/3` subscribes to an event and returns a function that unsubscribes, safe to call more than once. The callback receives the event's details as a map.

### `datafile_set`

Emitted for every accepted datafile:

```elixir
unsubscribe =
  Featurevisor.on(f, :datafile_set, fn details ->
    # details.revision, details.previousRevision, details.revisionChanged,
    # details.replaced, details.features, details.variables and details.segments
    # evaluate the listed features and variables again
  end)

unsubscribe.()
```

The details keep the JavaScript SDK's names, as atoms, so `previousRevision` rather than `previous_revision`, as diagnostic details do. `replaced` says whether the datafile replaced the previous one or merged into it. `features` and `variables` list the keys whose results may have changed: those added, updated or removed, and those that depend on them through conditions, segments and composition sources, however indirectly. Evaluate those again and you have everything that changed.

`segments` lists the segments whose definitions were added, changed or, on a replace, removed. If a new datafile has the `netherlands` segment take Belgium too, `segments` is `["netherlands"]`, and `features` and `variables` include `checkout` and `supportEmail`, whose conditions read it. The first datafile lists every feature, global variable and segment. `sections` lists the changed entries of each [datafile section](#read-the-datafile-from-a-module), such as `schemas`.

### `context_set`

Emitted by `set_context`:

```elixir
Featurevisor.on(f, :context_set, fn details ->
  # details.context is the new instance context
  # details.keys lists the top level keys whose values changed
end)
```

`keys` compares values, so a key set again to the value it already holds is not listed. Starting from the instance context `%{"userId" => "user-4", "country" => "nl"}`:

```elixir
Featurevisor.set_context(f, %{
  "country" => "de"
})
# keys: ["country"]

Featurevisor.set_context(f, %{
  "country" => "de",
  "plan" => "paid"
})
# keys: ["plan"]

Featurevisor.set_context(
  f,
  %{
    "userId" => "user-4",
    "country" => "de"
  },
  true
)
# keys: ["plan"]
```

A replace also lists the keys it removed, as `plan` above. Maps and lists compare item by item, and numbers by value, so `30` and `30.0` are the same. `keys` is sorted.

### `sticky_features_set`

Emitted by `set_sticky_features`, with `features`, every feature that had a sticky value before the call or has one after it, and `replaced`.

### `sticky_variables_set`

Emitted by `set_sticky_variables`, with `variables` and `replaced`.

### `error`

Emitted for every diagnostic at `:error`, with the `diagnostic`.

## Diagnostics

The SDK reports what happens during evaluation as diagnostics, at one of five levels: `:fatal`, `:error`, `:warn`, `:info` and `:debug`. By default, those at `:info` and above go to `Logger`, and errors to standard error, with a `[Featurevisor]` prefix.

`:debug` shows how each value was evaluated, which helps when a result surprises you. Set the level when creating the instance, or later with `set_log_level`. To send diagnostics somewhere else, pass a handler:

```elixir
f = Featurevisor.create_featurevisor(%{
  datafile: datafile,
  log_level: :warn,
  on_diagnostic: fn diagnostic ->
    # send diagnostic.level, code, message and details to your observability system
  end
})

Featurevisor.set_log_level(f, :debug)
```

The Elixir SDK does not report `condition_read_missing`, the optional `:debug` diagnostic for a comparison that [reads its other side](https://featurevisor.com/docs/conditions/#compare-with-another-value) and finds nothing on one side.

Every `Featurevisor.Diagnostic` has a `level`, a `code`, a `message` and a `details` map. Values about an evaluation, such as `featureKey`, `variableKey`, `reason` and `evaluation`, are in `details`. The module, module name and original error say where an error came from, when known.

### Evaluation errors

`conditions_parse_error` is an `:error` diagnostic for malformed stringified conditions. It fires once per selector per datafile load, on first read for v4 datafiles and during `set_datafile` for v3 datafiles. Its `details` contain `conditions` with the raw string, `entityType` and `entityKey`.

Replacing an entity, either in a full replacement or a partial merge, allows its diagnostic to fire again. Retained entities do not repeat it.

The whole malformed selector evaluates to `false`, even under `not`, while other entities keep working and `set_datafile` returns `true` for an otherwise valid datafile. A malformed root gate is unmet and reports `:conditions_unmet`.

`condition_unsupported` is a `:warn` diagnostic for conditions written for a newer release than the SDK, such as an operator or a `valueFrom` source it does not know. Its `details` contain `entityType`, `entityKey`, `construct`, naming what the SDK did not know, and the datafile's `featurevisorVersion`. It fires once per definition and datafile, and a package's conditions, such as a schema's, report it too. The whole conditions block that holds the construct evaluates to `false`, even under `not`, as a parse failure does. Upgrade the SDK, or keep the construct out of the datafile with [`engines`](https://featurevisor.com/docs/targets/#applications-on-older-sdks) on its target.

Regular expression conditions follow Featurevisor's portable subset, which project linting enforces. The `g` flag does nothing here, and an invalid pattern or flag reports `condition_match_error` and does not match.

Dependency cycles fail the whole evaluation with reason `:error`. SDK evaluation errors return the ordinary `false` or `nil` result, and other entities keep working.

## Evaluation details

The `evaluate` functions return how a value was reached, not only the value:

```elixir
Featurevisor.evaluate_flag(f, "checkout", context)
Featurevisor.evaluate_variation(f, "pricing", context)
Featurevisor.evaluate_variable(f, "buyButton", "label", context)
Featurevisor.evaluate_global_variable(f, "supportEmail", context)
```

For `user-4`, `evaluate_flag` returns a `Featurevisor.Evaluation` with these fields set:

| Field          | Value               |
| -------------- | ------------------- |
| `type`         | `:flag`             |
| `key`          | `"checkout"`        |
| `feature_key`  | `"checkout"`        |
| `reason`       | `:rule`             |
| `bucket_key`   | `"user-4.checkout"` |
| `bucket_value` | `89312`             |
| `rule_key`     | `"netherlands"`     |
| `enabled`      | `true`              |

Every evaluation has a type, a `key` and a reason. `key` names the datafile entry it read: the feature's key, or the one a module's `before_evaluation` redirected to, a global variable's own key, or a package entry's key. The others are `nil` unless they apply:

- `feature_key`, `nil` for global variables
- `bucket_key` and `bucket_value`, from 0 to 100,000, and the `rule_key` that matched
- `enabled`, `variation` and `variation_value`
- `variable_key`, `variable_value`, `variable_schema` and the global variable's definition
- `variable_override_key` and `variable_override_index` when a keyed override matched, and `variable_override_path` for a nested one
- `variable_override_paths`, every override path matched in order, for [accumulating overrides](https://featurevisor.com/docs/mutations/#accumulate-overrides). The singular fields describe the last match
- `conditions` when a [root gate](https://featurevisor.com/docs/conditions/) stopped the evaluation
- `error` when evaluation failed
- `details`, a package's answer, such as a [schema](#schemas) validation's

`Featurevisor.Evaluation.to_map/1` gives it with the camel case names JSON uses.

### Evaluation reasons

[Test specs](https://featurevisor.com/docs/testing/) can assert them, written as JSON writes them, without the colon.

| Reason                         | Meaning                                                                          |
| ------------------------------ | -------------------------------------------------------------------------------- |
| `:feature_not_found`           | The feature is not in the datafile                                               |
| `:disabled`                    | The feature is disabled                                                          |
| `:no_variations`               | A variation was requested from a feature without variations                      |
| `:variation_disabled`          | A disabled feature returned its `disabledVariationValue`                         |
| `:variable_not_found`          | The feature variable or global variable is not in the datafile                   |
| `:variable_default`            | The variable returned its default value                                          |
| `:variable_composed`           | A global variable read its composition sources with no override match            |
| `:variable_disabled`           | A disabled feature returned the variable's disabled value                        |
| `:variable_override_variation` | A feature variable override matched inside a variation                           |
| `:variable_override_rule`      | A feature variable override or global variable override matched                  |
| `:conditions_unmet`            | Root conditions did not match. See `conditions`                                  |
| `:no_match`                    | No rule, allocation or variation matched, or the bucket fell outside the rollout |
| `:forced`                      | A `force` entry supplied the result                                              |
| `:sticky`                      | A sticky value supplied the result                                               |
| `:rule`                        | A matching rule supplied the result                                              |
| `:allocated`                   | Bucketing allocated the result                                                   |
| `:error`                       | Evaluation failed. See `error`                                                   |

A package's evaluation has its own type and reasons as text, such as a schema validation's type `"schema"` and reasons `"valid"`, `"invalid"` and `"schema_not_found"`, and `:error` as every type has it. A module that counts entries not found across types compares `to_string(evaluation.reason)` with a suffix of `_not_found`, since the SDK's reasons are atoms and a package's are text.

## Modules

A module hooks into evaluation. It can change the context before an evaluation, change the result after it, watch every result the caller gets, or decide how users are bucketed. Set the callbacks you need on a `Featurevisor.Module`:

```elixir
module = %Featurevisor.Module{
  name: "audit",
  setup: fn api ->
    IO.puts("Ready for revision #{api.get_revision.()}")
  end,
  before_evaluation: fn options ->
    # options.type, options.feature_key, options.variable_key and options.context
    %{options | context: Map.put(options.context, "plan", "paid")}
  end,
  after_evaluation: fn evaluation, _options ->
    evaluation
  end,
  observe_evaluation: fn evaluation, options ->
    # options.source is :application, :dependency or :bulk
    IO.puts("#{evaluation.type} #{evaluation.key} #{options.source}")
  end,
  # between 0 and 100,000
  bucket_value: fn options ->
    options.bucket_value
  end,
  close: fn ->
    # clean up when the instance closes
    :ok
  end
}
```

`before_evaluation` and `after_evaluation` run for flags, variations and both kinds of variable, every module in registration order. A variable evaluation without a feature key is a global one. A module changes an evaluation by returning new options, with a new context, from `before_evaluation`, and a new evaluation from `after_evaluation`, such as `%{evaluation | enabled: false}`. A new evaluation built without a `key` gets the key it replaces as soon as the module returns it, a global variable's own key for a global one. Elixir's values never change in place, so the options, context and evaluation a module gets stay as other evaluations and observers see them. `after_evaluation` runs only for an evaluation that completes, so one that failed in any phase skips it, one that failed while evaluating included, such as when a `bucket_key` hook raised. The call's `default_variation_value` and `default_variable_value` still apply to that one. A hook that raises, throws or exits fails the evaluation with reason `:error`, and a throw or an exit is its `error` as a `Featurevisor.CallbackError`. So does a `before_evaluation` that answers anything but options, or an `after_evaluation` that answers anything but a `Featurevisor.Evaluation`, such as `nil`, with an error naming the module. A variation or a variable whose flag failed fails with the flag's error, reported once. A module without either, or the bucket callbacks, costs evaluations nothing.

They run for a package's evaluations too, such as a [schema](#schemas) validation, with `type` `"schema"` and the schema's `key` instead of a feature key, so context `before_evaluation` adds reaches the schema's conditions too. A module that changes every evaluation in `after_evaluation` changes the validation's answer too, so check `type` before changing one or reading its keys. The datafile and the sticky values in a module's options, a getter's and a package evaluation's alike, are read only views of the instance's own, read with Access during the callback, such as `options.datafile["features"]["checkout"]`, so neither a getter nor a validation copies the datafile. The top level datafile stays a map, but its `"features"`, `"variables"` and `"segments"`, its sections and the sticky values are views, read with Access, as in `options.datafile["features"]["checkout"]` or `get_in/2`. `Map.get/2`, `Map.fetch/2`, `Map.has_key?/2` and `Map.keys/1` on a view give wrong answers without raising, and `Enum` does not work on one. A child's modules may get a plain map for sticky values, which Access reads the same way. A view is valid only during the callback, so keep the entries you need, not the view, since it raises once the datafile or the sticky values are replaced.

`observe_evaluation` sees every evaluation the caller gets, errors included, once each, after `after_evaluation`. It cannot change the answer, since what it returns is ignored. One that raises, throws or exits is reported once per module and datafile revision as `module_observer_error` at `:error`, and the modules after it still observe. `options.source` is `:application` for a getter, a child's or a package's function, `:dependency` for an evaluation another one asked for, observed before the one that asked, and `:bulk` for the reads `get_feature_evaluations` and `get_global_variable_evaluations` make, a child's included. What a module or another process reads meanwhile is its own `:application` read. `options.context` is the context after every `before_evaluation`, a failed evaluation's included, and a failed evaluation's `key` names the feature or variable those modules redirected to, as a successful one's does. A dependency whose session fails, such as one in a cycle or past the depth limit, is not observed, since its failure reaches the evaluation that asked for it, which is. A dependency that fails on its own, such as one whose module raises, is observed as `:error`. A getter pays nothing for observing while no module observes.

The before evaluation and after evaluation phases each use the module membership at the start of that phase, and the bucket key and bucket value phases each use their own. Adding or removing a module during a phase does not change the iteration already in progress.

### Dependency evaluations

[Conditions](https://featurevisor.com/docs/conditions/) and [composition members](https://featurevisor.com/docs/variables/#compose-values) are evaluated through modules too. Their options carry `dependency_of`, naming the requesting evaluation, and `dependency_purpose`, `:condition` for an eligibility check and `:composition` for a consumed member value. Direct calls have neither.

When tracking consumed evaluations, skip eligibility checks, not every read with `dependency_of`, since a variation read through a composition can be an experiment exposure. Within one call, repeated reads with the same inputs and purpose by the same evaluation are memoized, so callbacks can run fewer times than there are reads: a dependency is evaluated, sent to `after_evaluation` and observed once for each evaluation that reads it, however often, since a module may answer it differently for each. Return the same result for the same input during one evaluation, and pass values that change through the context. The memo compares the context it was evaluated in, by exact equality, so a context of any term, however large, keeps it at little cost.

### Register a module

Pass modules when creating the instance, or add them later:

```elixir
f = Featurevisor.create_featurevisor(%{modules: [module]})

remove = Featurevisor.add_module(f, tracking_module)

# later
remove.()
Featurevisor.remove_module(f, "audit")
```

A module whose name is already registered is not added, and reports `duplicate_module`. `Featurevisor.has_module?/2` says whether a module of a name is registered. A module whose `setup` fails is removed again, and its `close` runs.

### Read the datafile from a module

A package, such as [schemas](#schemas), reads the datafile through the API `setup` receives:

- `api.get_generation.()` counts what evaluations read: the number grows with every new datafile, context, sticky value and module, before any listener hears of the change. A package that keeps what it worked out keeps this number beside it, and works it out again once the number is another.
- `api.get_entry.(section, key)` returns an entry of a section, a top level key besides Featurevisor's own whose value is an object, such as `schemas`, or `nil`, and `api.get_entry_keys.(section)` lists a section's keys.
- `api.match_conditions.(conditions, context, type: type, key: key, readers: readers)` answers the package's own conditions with the instance's engine, segments and feature leaves included. `context` is merged over the instance's. `type:` and `key:` name the package's entry, `type` falling back to the module's name, as `dependency_of` and as `condition_unsupported`'s `entityType` and `entityKey`. Readers answer leaves only the package knows, such as `input`, with `{:ok, value}`, or `:error` for no value, and may be named by text or atoms. [`valueFrom`](https://featurevisor.com/docs/conditions/#compare-with-another-value) reads either side from them, `%{"input" => "email"}`, or from the context and variables as any comparison does, so an attribute compares with a field, and a field with a global variable. A condition that cannot be answered does not match and reports `condition_match_error` or `evaluation_error`, and one the SDK does not know reports `condition_unsupported`. Conditions given as JSON text, as Core writes them, are parsed and checked once per text, up to 1,000 texts per datafile, after which the cache starts over. Conditions given as maps or lists are checked on each call.
- `api.find_unsupported_condition.(conditions, readers: readers)` answers the first construct in conditions that neither this SDK nor the readers know, such as an operator from a newer release, in words, or `nil`, and reports nothing. `match_conditions` answers such conditions as not matching, so a package whose conditions tighten what it accepts asks this first, to fail closed instead. Conditions given as JSON text are parsed, and text that is no JSON, such as a segment key, holds none.
- `api.evaluate.(%{type: type, key: key, context: context}, fn scope -> ... end)` answers for the package's own entry as a getter evaluates a flag. Every module's `before_evaluation` runs first, with `type` and `key` naming the entry, and the conditions the function answers with `Featurevisor.PackageEvaluationScope.match_conditions(scope, conditions, readers)` read the context the modules leave, in one dependency session. The function answers `%{reason: reason, details: details}`, the reason as text, and the `Featurevisor.Evaluation` built from it, with the request's type and key, goes through `after_evaluation` and is observed. Build the package's result from the evaluation that comes back. To fail, raise: a raise, throw or exit in any phase, an answer of `"error"`, or a condition that cannot be answered gives reason `:error` with one `evaluation_error`, and once a condition has failed every later one raises it again, so the function can never answer in part. An answer without a reason as text fails with an error naming `read`.
- `api.read.(request, fn scope -> ... end)` reads the entry the same way without answering for it, such as for a field's description, and returns the function's result as it is. No `after_evaluation` runs, nothing is observed, and a condition that cannot be answered fails only itself. A `before_evaluation` that fails reports `evaluation_error` and the read goes on with the options it began with. Its diagnostics reach every subscriber, the reading module's own included. It was named `evaluate` before.

Feature and variable leaves reach modules as dependencies, whose `dependency_of` names the package's entry by `type` and `key`.

## Schemas

Schemas validate data against the [schemas](https://featurevisor.com/docs/schemas/#validate-application-data) your datafiles deliver, with the instance you already have. They use the same rules, messages and conditions as `@featurevisor/schemas` in JavaScript, and a value passes in one SDK when it passes in the others.

Schemas are experimental, so their API may change in a minor release, as in JavaScript. [What stays the same](https://featurevisor.com/docs/schemas/#what-stays-the-same) lists what only a major release changes.

The examples validate `signUp` as [Test the rules](https://featurevisor.com/docs/schemas/mutations/#test-the-rules) shows it whole. It words a few issues itself and gives no field a title. Where an example reads annotations or choices, it adds those of [Schema annotations](https://featurevisor.com/docs/schemas/annotations/), and says so. `Handle` stands for `FeaturevisorSchemas.Handle`, and `f` is an SDK instance with the project's datafile.

### Create a schemas instance

The schemas package is a separate Hex package, released with the same version as the SDK:

```elixir
def deps do
  [
    {:featurevisor, "~> 2.4"},
    {:featurevisor_schemas, "~> 2.4"}
  ]
end
```

Create it from the SDK instance. Call it `s`, as the SDK instance is `f`:

```elixir
s = FeaturevisorSchemas.create(f)
```

It holds no copy of the schemas. Every call reads the datafile `f` has now, so a [new datafile](#update-the-datafile) applies at the next validation. Validate once `f` has its datafile, as you would evaluate flags. What it works out of a schema is kept until a datafile changes it, and it builds no code from text. It and its handles are plain terms, safe to keep in application state and share between processes.

A process that describes fields or validates within a [view](#follow-the-values-typed-so-far) keeps what it last worked out, at most 32 descriptions and 8 views with their input, so the fields of a form do not work it out again. That matters for a process that lives long, such as a `GenServer` or a LiveView. Newer entries push older ones out, and all of them go with the process. `FeaturevisorSchemas.close/1` drops the calling process's at once. After another process closes the instance, or `f` itself is closed, a process drops them the next time it works out something it has not kept.

A child instance has its own context, so create schemas from the parent and pass a child's context to each call.

### Validate a value

```elixir
value = %{
  "email" => "user-1@example.com",
  "confirmEmail" => "user-1@example.com",
  "displayName" => "A",
  "country" => "nl",
  "accountType" => "personal"
}

case FeaturevisorSchemas.validate(s, "signUp", value) do
  {:ok, value} -> create_account(value)
  {:error, issues} -> render_errors(issues)
end
```

- `FeaturevisorSchemas.validate(s, key, value)` returns `{:ok, value}` with what was checked, or `{:error, issues}`. It never coerces, fills defaults or strips keys the schema allows.
- `value` is [what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked), the value as the rules [read it](https://featurevisor.com/docs/schemas/#read-what-people-enter): without what is empty or left out, and with text trimmed. A value they read as it is comes back as you gave it, a struct included. One they change comes back as the maps and lists the package works with. The value you gave never changes.
- `FeaturevisorSchemas.valid?(s, key, value)` returns a boolean, where you need no value back.
- `FeaturevisorSchemas.validate!(s, key, value)` returns that same `value`, or raises `FeaturevisorSchemas.Error`, for a script that wants a value or a stop.
- All three take `context: context` as a last argument, merged over the instance's, for the [conditions](https://featurevisor.com/docs/schemas/mutations/#read-the-context) a schema's rules read.
- A validation runs as the schema's own evaluation, through every [module](#modules) phase, with `type` `"schema"` and the schema's `key`. Context a module adds reaches every condition, as it does for flags. Its `reason` is `"valid"`, `"invalid"` or `"schema_not_found"`, and its `details` hold `valid`, the schema's `hash` and each issue by its `path`, `code` and `mutation`, never a value or a message. The validation follows what `after_evaluation` returns: `"valid"` passes the value, and `:error`, or `"invalid"` with no issues, fails it closed with one `refineError`. Describing a field, its constraints and choices, is a read that nothing observes.
- `FeaturevisorSchemas.keys(s)` lists the schemas the datafile has, in name order by code point, and `FeaturevisorSchemas.has?(s, key)` says whether it has one.

A key the datafile does not have [fails closed](https://featurevisor.com/docs/schemas/#when-validation-fails-closed): every value fails, with one `schemaNotFound` issue, and a `schema_not_found` [diagnostic](#diagnostics) at `:warn`, once per key. A target that forgot to deliver a schema is noticed rather than letting everything through.

A `FeaturevisorSchemas.Error` has the schema's key in `schema`, its `issues`, and `flattened`, the issues by field, so one handler answers every bad request:

```elixir
def create(conn, params) do
  value = FeaturevisorSchemas.validate!(s, "signUp", params)

  json(conn, create_account(value))
rescue
  error in FeaturevisorSchemas.Error ->
    conn |> put_status(400) |> json(error.flattened)
end
```

### Read the issues

Every `FeaturevisorSchemas.Issue` has a `message`, a `path` of object keys and list indices, the `code` of the rule that failed, its `params`, and the `schema` validated. It encodes with Jason in the shape JavaScript writes:

```json
{
  "message": "Use at least 2 characters",
  "path": ["displayName"],
  "code": "minLength",
  "params": { "minLength": 2, "length": 1 },
  "schema": "signUp"
}
```

Validation reports every issue it finds, so a form can mark every field at once. This message is the schema's own, from its [messages](https://featurevisor.com/docs/schemas/#word-the-issues). An issue the schema does not word has a default message in English. It names the path and what it found, such as `Value at "displayName" must be at most 40 characters long (got 41).`, or the field's [title](https://featurevisor.com/docs/schemas/annotations/#title-the-fields) where it has one, `Display name must be at most 40 characters long.`, with the title in `params["title"]` too. A list's item without a title of its own takes its list's, the nearest list's where lists nest, and a row's own fields keep their own, or none. An issue whose rule a [mutation](https://featurevisor.com/docs/schemas/mutations/) set names that in `mutation`.

| Code                                   | Raised when                                                                                | Params                                                                                              |
| -------------------------------------- | ------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------- |
| `type`                                 | The value has another type                                                                 | `type`, `received`                                                                                  |
| `const`, `enum`                        | The value is not one allowed                                                               | `const`, or `options` and `titles`, or `optionSource`                                               |
| `minimum`, `maximum`                   | A number is out of range                                                                   | The limit and `value`                                                                               |
| `exclusiveMinimum`, `exclusiveMaximum` | A number is at or past a limit it must stay within                                         | The limit and `value`                                                                               |
| `multipleOf`                           | An integer is not a whole multiple                                                         | `multipleOf` and `value`                                                                            |
| `minLength`, `maxLength`               | A string is too short or too long                                                          | The limit and `length`                                                                              |
| `pattern`, `format`                    | A string has the wrong shape                                                               | `pattern` or `format`                                                                               |
| `minItems`, `maxItems`                 | A list has too few or too many items                                                       | The limit and `count`                                                                               |
| `uniqueItems`                          | A list repeats an item                                                                     | `index` of the first repeat                                                                         |
| `required`, `additionalProperties`     | A key is missing, or there is one it does not allow                                        | `key`, and `dependentOn`, the key that [brings it](https://featurevisor.com/docs/schemas/#require-keys-together) |
| `oneOf`                                | No branch matches, or more than one does                                                   | `matches`                                                                                           |
| `refine`                               | An `issues` entry matches, or a [check in code](#check-in-code) fails                      | `refine`, the entry's key, and the entry's own `params`                                             |
| `refineError`                          | A check in code fails with an error, a limit has no value, or the schema cannot be applied | `refine`, for a check in code                                                                       |
| `schemaNotFound`                       | The datafile has no such schema or field                                                   | `schema`, and `field`                                                                               |

A `required` issue's path is the missing key's, and an `additionalProperties` issue's is the extra key's, so a form shows both beside the field they are about. A `format` is `date`, `date-time` or `semver`. Any other shape of text, such as an email address, is a project's own `pattern`.

The codes are macros of `FeaturevisorSchemas.IssueCode`, so a typo fails to compile and a code matches in a pattern: `require FeaturevisorSchemas.IssueCode, as: Code`, then `Code.required()` or `Code.min_length()`. `FeaturevisorSchemas.RenderAs` does the same for the names [`render_as`](#read-constraints-and-choices) answers. They stay strings on the wire.

`FeaturevisorSchemas.flatten_issues/1` groups the messages by field, in the shape of Zod's `flattenError`, for showing them without a form library:

```elixir
FeaturevisorSchemas.flatten_issues(issues)
# %FeaturevisorSchemas.FlattenedIssues{
#   form_errors: [],
#   field_errors: %{"displayName" => ["Use at least 2 characters"]}
# }
```

The result is a struct that matches `%{form_errors: _, field_errors: _}`, and Jason writes it as JavaScript's `{"formErrors": [...], "fieldErrors": {...}}`, so a front end that expects Zod's shape reads it as it is. Issues, constraints and progress encode in JavaScript's shape too.

Validation promises no order. `FeaturevisorSchemas.order_issues/2` sorts issues as people read the form, by a handle's fields in their [order](#read-annotations), for a summary at the top or for focusing the first field with one. Give it the handle `Handle.with_input/3` makes for the value, when a choice or a mutation brings some of the fields:

```elixir
{:error, issues} = FeaturevisorSchemas.validate(s, "signUp", value)
view = Handle.with_input(FeaturevisorSchemas.get(s, "signUp"), value)

[first | _] = FeaturevisorSchemas.order_issues(issues, view)
# the issue about "displayName", whichever order validation found them in
```

Issues about the whole value come first, then each object's fields in their order, depth first, rows by index, and keys the schema does not describe last. Issues at one place keep the order they came in.

Both take any map with a `path`, so one your server answers with, under a code of its own, goes beside its field like the rest. Build one with `FeaturevisorSchemas.Issue.new(["email"], "taken", "That email is registered")`, put it in the list, and flatten or order the whole of it.

### Get a handle

A handle is one schema as a term your code holds: it validates, and describes the schema's fields, constraints, choices and annotations for a form. `FeaturevisorSchemas.get(s, key)` gives one, and `Handle` reads it:

```elixir
alias FeaturevisorSchemas.Handle

sign_up = FeaturevisorSchemas.get(s, "signUp")

Handle.validate(sign_up, value)
# the same result as FeaturevisorSchemas.validate(s, "signUp", value)
```

A handle reads the current datafile whenever it is used, so one kept for the life of the application still picks up every new datafile. Making one per call is cheap, but there is no reason to.

| Function                                            | What it gives                                                                                              |
| --------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| `validate`, `valid?`, `validate!`                   | As on `FeaturevisorSchemas`, without the key, and with the context in `context: context`                   |
| `field(handle, path)`                               | The handle of one field, such as `field(sign_up, "displayName")`                                           |
| `fields`                                            | An object's fields' handles, in [order](#read-annotations), each with its `name`                           |
| `constraints`, `field_constraints`                  | HTML validation attributes, by field path with `field_constraints`, [below](#read-constraints-and-choices) |
| `options`, `field_options`, `option(handle, value)` | Its choices, by field path with `field_options`, and one choice by value                                   |
| `render_as`                                         | What its rules say the field renders as, such as `"select"`                                                |
| `annotations`                                       | Its [annotations](#read-annotations)                                                                       |
| `starting_values(handle, saved, context: context)`  | The values [a form starts with](#start-a-form)                                                             |
| `from_form_data(handle, data)`                      | A value read from [form data](#read-form-data)                                                             |
| `with_input(handle, input, context: context)`       | The same handle with an [input](#follow-the-values-typed-so-far), such as the values typed so far          |
| `excluded?`                                         | Whether the field [does not apply](#leave-out-what-does-not-apply) now                                     |
| `payload`                                           | With an input, that input [as the rules read it](#leave-out-what-does-not-apply)                           |
| `progress`                                          | The fields required now, and those [without a value](#show-what-is-left)                                   |
| `reads`                                             | The fields its rules and checks in code read                                                               |
| `dependents(handle, path)`                          | The fields to [validate again](#validate-again-at-the-right-time) when one changes                         |
| `version`                                           | Text that changes when the same value could [validate otherwise](#validate-again-at-the-right-time)        |
| `subscribe(handle, listener)`                       | A call when `version` [changes](#listen-for-changes)                                                       |
| `hash`                                              | Text the build writes, which changes with the schema or what its conditions read                           |
| `key`, `path`, `name`                               | The schema's key, and the field's path and own name                                                        |

`field` takes a field name as form libraries write it: `address.city`, `items.0.name` or `items[0].name`, and `items[].name` for every item alike, or a whole number for a row's index. A key a path would read otherwise, one with a dot or a bracket, an empty one, `*`, or digits that read as an index, is written quoted in brackets as a JSON string, `labels["member.joined"]`, everywhere a path is written: an issue's field, flattened keys, `reads`, `dependents`, `progress`, constraints and messages. The reader takes it back whatever it holds. It follows references, and goes into a nullable object and the [branches one field tells apart](https://featurevisor.com/docs/schemas/#tell-objects-apart). It stops at any other `oneOf`. A field's handle reports issues with paths relative to the field, and a path the schema lacks fails closed with `schemaNotFound`, with the `field` in its params, and with no `schema_not_found` diagnostic, since the schema itself is there.

Form libraries validate an empty field by passing nothing, and a field's handle reads `:undefined` as a missing field. `Handle.validate(Handle.field(sign_up, "taxId"), :undefined)` passes, and the same for `"displayName"` reports `required`, since `signUp` requires a display name. `nil` is the JSON `null`, which is a value.

Before the datafile has arrived, or when its target does not deliver the schema, `Handle.hash/1` is `nil`, so a form can wait for it.

`Handle.field_constraints/1`, `Handle.fields/1`, `Handle.name/1` and `FeaturevisorSchemas.FieldConstraints.attributes/1` are this SDK's conveniences, on top of what JavaScript has.

### Read constraints and choices

`Handle.field_constraints/1` gives each field's `FeaturevisorSchemas.FieldConstraints` by path, named after HTML attributes, so they spread onto an input. Only what a field sets is shown here, and the rest is `nil` or `false`:

```elixir
Handle.field_constraints(sign_up)
# %{
#   "email" => %FieldConstraints{required: true},
#   "confirmEmail" => %FieldConstraints{required: true},
#   "displayName" => %FieldConstraints{required: true, min_length: 2, max_length: 40},
#   "password" => %FieldConstraints{min_length: 8},
#   "country" => %FieldConstraints{required: true},
#   "accountType" => %FieldConstraints{required: true},
#   "taxId" => %FieldConstraints{},
#   "referredBy" => %FieldConstraints{min_length: 2},
#   "invites" => %FieldConstraints{multiple: true},
#   ...
# }

constraints = sign_up |> Handle.field("displayName") |> Handle.constraints()
# %FeaturevisorSchemas.FieldConstraints{required: true, min_length: 2, max_length: 40}

FeaturevisorSchemas.FieldConstraints.attributes(constraints)
# %{required: true, minlength: 2, maxlength: 40}, for a template
```

- `required`, when the key is required, so an input left empty fails
- `min_length` and `max_length`, from the same rules on a string
- `min` and `max`, from a number's limits, so an `integer` with `exclusiveMinimum: 0` has `min: 1`
- `step`, for an `integer`: its `multipleOf`, or 1. A `number` has none, and a number input without one refuses `1.2`, so write `step="any"` before the constraints
- `multiple`, for a list, such as a multiple select, with its `min_items` and `max_items` where it has them, so a form can stop adding rows at the limit and count them

An input left empty fails only some fields. A nullable field reads it as `nil`, an unchecked box as `false` and a list with nothing chosen as `[]`, so those leave `required` out. `pattern` is left out too, since browsers compile patterns their own way, and validation still checks it.

`Handle.options/1` lists a field's choices in the order of its rules, each a `FeaturevisorSchemas.Option` with what its [annotations](https://featurevisor.com/docs/schemas/annotations/#label-the-choices) say, and `Handle.option/2` finds one, for showing a value saved earlier. With the choices that [Give choices their own fields](https://featurevisor.com/docs/schemas/annotations/#give-choices-their-own-fields) gives `country`:

```elixir
country = Handle.field(sign_up, "country")

Enum.map(Handle.options(country), & &1.fields)
# [
#   %{"value" => "nl", "title" => "Netherlands", "flag" => "nl", "region" => "benelux"},
#   %{"value" => "de", "title" => "Germany", "flag" => "de", "region" => "dach"},
#   %{"value" => "be", "title" => "Belgium", "hidden" => true}
# ]

Handle.option(country, "nl").title # "Netherlands"
Handle.option(country, "fr")       # nil
```

A field without choices has none, `[]`, and a schema the datafile lacks has no constraints and no choices, so a form renders before its datafile arrives.

`Handle.render_as/1` answers the switch every generic form writes, from the field's rules alone:

| `render_as`          | From                                              |
| -------------------- | ------------------------------------------------- |
| `"text"`             | `type: string`, or a nullable one                 |
| `"date"`, `"date-time"` | A string with that `format`                    |
| `"version"`          | A string with `format: semver`                    |
| `"number"`           | `type: integer` or `type: number`                 |
| `"boolean"`          | `type: boolean`, or `const: true`                 |
| `"select"`           | Any other `enum`, `const` or `oneOf` of constants |
| `"multiselect"`      | A list whose items are choices                    |
| `"object"`, `"list"` | An object, or any other list                      |

Any other `oneOf` has no `render_as`, and the handle answers `nil`. Your own annotation, such as `input: select`, still wins over it.

### Read annotations

A handle's `annotations` are its node's own, and `fields` gives an object's fields in its `order`. With the annotations of [Schema annotations](https://featurevisor.com/docs/schemas/annotations/):

```elixir
Handle.annotations(sign_up)["title"]                          # "Create your account"
Handle.annotations(Handle.field(sign_up, "email"))["placeholder"] # "user-1@example.com"
Handle.annotations(Handle.field(sign_up, "country"))["default"]   # "nl"

sign_up |> Handle.fields() |> Enum.map(&Handle.path/1)
# ["displayName", "email", "country", "accountType", "address", ...]
```

The three fields `order` lists come first, and the rest follow in name order by Unicode code point, as in every SDK.

Each field from `fields` is the handle `field` gives, with its own `name` and its `path`, the name form libraries and issues use. An object field's `fields` follow its own [`order`](https://featurevisor.com/docs/schemas/annotations/#order-nested-fields), a referenced schema's included, and a handle from `with_input` follows the mutations that [change it](https://featurevisor.com/docs/schemas/annotations/#change-the-order-by-condition). A field or schema the datafile lacks has no annotations, `%{}`. [Schema annotations](https://featurevisor.com/docs/schemas/annotations/) writes them.

### Start a form

`Handle.starting_values/3` gives the values a form starts with, each field's [`default`](https://featurevisor.com/docs/schemas/annotations/#start-a-field-with-a-value), and `starting_values(handle, saved)` puts a saved record's own values over them:

```elixir
Handle.starting_values(sign_up)
# %{"country" => "nl"}

Handle.starting_values(sign_up, %{"id" => 7, "displayName" => "Ada", "accountType" => nil})
# %{"displayName" => "Ada", "country" => "nl"}
```

- A key the schema does not have is left out, such as the record's `id`, since it would fail the whole form.
- A field saved as `nil` starts empty, never from its default, so nobody's cleared answer comes back. A record that is `nil` itself is no record, and starts from the defaults.
- A default follows the [mutations](https://featurevisor.com/docs/schemas/mutations/) that match, in the context and for the values the form starts with. Pass `context: context` third for another context.
- `Handle.starting_values(Handle.field(sign_up, "invites[]"))` is what a new row of a list starts with.

An object the object around it does not require, and nothing was saved for, is left out even where defaults inside it would fill it, so an optional group starts only from a saved record, and its own handle starts with its defaults. An optional object saved with no value at all, such as `%{}` or only blank text where its fields say `blank: absent`, starts as one nothing was saved for, while one that holds only an excluded field's value keeps it. It checks nothing and changes nothing you give it. Before the datafile has arrived it gives `%{}`.

### Follow the values typed so far

A handle's constraints and choices describe the schema's own rules. `Handle.with_input/3` gives the same handle with an input, such as a form's values, and the [mutations](https://featurevisor.com/docs/schemas/mutations/) that match it applied. A tax ID then shows as required once a business account is chosen, before anything is sent:

```elixir
values = %{
  "accountType" => "business",
  "country" => "nl"
}

(sign_up |> Handle.field("taxId") |> Handle.constraints()).required
# false

(sign_up |> Handle.with_input(values) |> Handle.field("taxId") |> Handle.constraints()).required
# true
```

Without an input, a handle applies only the mutations whose conditions read none, answered with the instance's context, so a rollout's or a country's rules show without one. Those that read the input apply only in a view.

Every function follows the input, at every depth: `constraints`, `options`, `render_as`, `annotations`, `fields` and `field`. Make one where you render rather than keeping one. A view follows the instance's context too, so after `Featurevisor.set_context(f, %{"plan" => "paid"})` its constraints give the display name `max_length: 80`, from the `longerNames` mutation. `Handle.reads/1` lists the fields that the conditions of a handle's mutations and issues read, so a form can render again only when one of them changes. For `signUp`, that is `["accountType", "country", "confirmEmail", "email", "displayName", "invites[].admin"]`. On the schema's handle it lists what a [check in code](#check-in-code) or an option source names in its `reads` too.

`Handle.with_input/3` on a field of a view keeps the view's whole input and replaces only that field's value, so the mutations of the objects around it still read the rest. A billing address that applies once billing differs from shipping then stays in play. `readOnly` on an object, its own, beside a reference or set by a mutation, reaches every field inside it, so their handles' annotations say `readOnly: true`. A field's handle from a view validates its value in that place: its own rules, then the `issues` entries of the objects above it whose `path` is the field or lies inside it, judged on the view's whole input with the value in the field's place and reporting at a path that starts at the field. A field's handle outside a view runs only its own node's entries, since it has no input to judge the others on.

### Leave out what does not apply

A field the schema [excludes](https://featurevisor.com/docs/schemas/#leave-out-what-does-not-apply) stays in `fields`, so your form chooses whether to hide it or keep its place. `Handle.excluded?/1` says which, and `Handle.payload/1` is the input as the rules read it. `signUp` leaves the tax ID out of a personal account:

```elixir
view =
  Handle.with_input(sign_up, %{
    "email" => "user-1@example.com",
    "displayName" => "Ada",
    "accountType" => "personal",
    "taxId" => "NL123456789B01"
  })

view |> Handle.fields() |> Enum.reject(&Handle.excluded?/1) |> Enum.map(&Handle.name/1)
# every field but "taxId"

Handle.payload(view)
# %{"email" => "user-1@example.com", "displayName" => "Ada", "accountType" => "personal"}
```

An optional object that holds no value once read is not there, so an optional group nobody filled in asks for none of its fields. A value that is `false` or `0` is a value, a limit looked up by another field waits, with no issue and no diagnostic, while that field has no value unless `ifMissing: {value}` gives one, and a list's rows and an open object's values are never absent. `payload` also leaves out what is empty and trims what the schema trims, and the fields of a variant the input has not chosen. It validates nothing, so it suits a draft, or a form library that submits its own copy of the values. It is `nil` outside a view, for a field the input leaves out, and for an input of `nil` itself, as Elixir has one `nil` for JavaScript's `undefined` and `null`. Where those differ for you, read the input you gave.

To send or store a value, use what `validate` returns, which leaves out the same and passed every rule, as [Send what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked) explains. Nothing checks an excluded field, and a request can hold anything in one, so never store the body itself.

### Show what is left

`Handle.progress/1` lists every field required now that takes a value, never an object, whose own required fields count instead whether it holds a value yet or not, and those of them without a value, an empty list or a value that is no longer one of the field's choices, a list a lookup gives included, for "2 of 6 filled" or a list of what is missing. It follows the values, inside the objects and rows they hold, and validates nothing:

```elixir
sign_up |> Handle.with_input(%{"accountType" => "business", "displayName" => "Ada"}) |> Handle.progress()
# %FeaturevisorSchemas.Progress{
#   required: ["email", "confirmEmail", "displayName", "country", "accountType", "taxId"],
#   missing: ["email", "confirmEmail", "country", "taxId"]
# }
```

Rows are named by their index, such as `invites.1.name`. An object's keys come in the order `required` lists them, then those `dependentRequired` brings, and then what its fields hold, by field name in order of Unicode code points.

### Validate again at the right time

One field's change can make another wrong. `Handle.dependents/2` gives the fields to validate again when a field changes, whether or not the rules that read it match now, so a form checks those and no others:

```elixir
Handle.dependents(sign_up, "accountType")     # ["taxId"]
Handle.dependents(sign_up, "email")           # ["confirmEmail", "displayName"]
Handle.dependents(sign_up, "invites.2.admin") # ["invites.2.name"]
```

What a [check in code](#check-in-code) or an [option source](#options-from-your-application) says it reads is in `Handle.reads/1` too, and the field it checks is one of their dependents. So a city looked up by country is looked up again when the country changes.

`Handle.dependents/2` keeps one promise: validate the field that changed and those it names, and every issue is right again. Some of the names can surprise:

| When this changes                    | This is a dependent                           | Why                                                 |
| ------------------------------------ | --------------------------------------------- | --------------------------------------------------- |
| `lines.0.qty`                        | The field of a check that reads `lines`       | What is inside a list or a group is part of it      |
| `other.city`                         | A field required while `other` exists         | Filling in the city makes the group exist           |
| `address.city`, in an optional group | `address.zip`, which the group requires       | A group nobody filled in requires nothing           |
| `tags.0`                             | `tags`, when its items may not repeat         | The list holds that issue, not the item             |
| `country`, which sets postcode rules | The field of a check that reads the postcode  | A check waits while a field it reads is malformed   |
| `invites.0.email`                    | `invites[].email`, checked for a unique email | A check's field keeps its `[]`, for every other row |
| Any field                            | `""`, when a check has no path                | It judges the whole value                           |

It names what reads the field itself first, then what reads the groups around it, the nearest first, then what reads the fields inside it, and last the fields of checks in code. It leaves out the fields at or inside the one that changed, since validating it covers them.

The rules can change while a form is open too. `Handle.version/1` is the schema's hash and, when its rules read anything but the value, a digest of what they read answers in the handle's context, so it changes with a datafile that changes the schema, and with a context or sticky value only when one of those answers does, such as a limit your application fetched late. A language switch nothing reads keeps it, a datafile set with the same revision that changes a segment, flag or variable the rules read changes it, and it holds no attribute's value in clear. `Handle.subscribe/2` calls back whenever the version changes, a context or sticky change included, so validate again then:

```elixir
before = Handle.version(sign_up)

Featurevisor.set_context(f, %{"plan" => "paid"})

Handle.version(sign_up) == before
# false, since the longerNames mutation reads the plan
```

`Handle.hash/1` is the hash the build wrote for the schema, or `nil` for one the datafile lacks.

### Choose the messages

`:messages` on `create` words every schema's issues, per code, as text with placeholders or a function of the params and the `FeaturevisorSchemas.MessageInfo`:

```elixir
s =
  FeaturevisorSchemas.create(f,
    messages: %{
      "required" => "This field is required",
      "maxLength" => fn params, _info ->
        "#{params["length"]} of #{params["maxLength"]} characters"
      end
    }
  )
```

`:messages` on `FeaturevisorSchemas.get/3` words one form, in the shape a schema's [messages](https://featurevisor.com/docs/schemas/#word-the-issues) take. Define it once, outside the code that renders:

```elixir
leaderboard = [
  messages: %{
    "displayName" => %{
      "maxLength" => "Names on the leaderboard fit {maxLength} characters"
    }
  }
]

leaderboard_sign_up = FeaturevisorSchemas.get(s, "signUp", leaderboard)
```

A key an open object requires is worded by its own key in `messages`, and its values by `"*"`, the same in the whole value and in a field's handle, and a form's messages in that shape win over the schema's. An issue about a value of an open object carries its key in `params["key"]`, never over a key of its own, so `{key} is too long` names it. A key that holds a map is a field's path, as [`field`](#get-a-handle) reads one, so `"address.city" => %{"required" => "Which city?"}` words the same field as `"address" => %{"city" => %{"required" => "Which city?"}}`, and an item is `[]` at any index. A key that holds text or a function is an issue code. Keys can be atoms or text.

For each issue, the first of these that words it wins:

1. A check in code's own message, then the form's.
2. The schema's own, and then the `message` of its [issues](https://featurevisor.com/docs/schemas/#issues) entry.
3. The application's, from `:messages` on `create`.
4. The default, in English.

`:translate` on `create` gets each issue, with the message chosen and a `FeaturevisorSchemas.MessageInfo` holding the context, and returns what the issue says, or `nil` to keep it.

A project writes every message as text or every one as a key. With translations, `:messages` holds keys, such as `errors.required`, and `:translate` turns each into text, where `MyApp.Translate.t/3` is your translation function:

```elixir
s =
  FeaturevisorSchemas.create(f,
    messages: %{
      "required" => "errors.required",
      "pattern" => "errors.pattern"
    },
    translate: fn issue, info ->
      MyApp.Translate.t(issue.message, issue.params, info.context["locale"])
    end
  )
```

A key reaches `:translate` as written, since the package fills a message's `{placeholders}` and changes nothing else, and the last step hands a key on unchanged. Titles and choices' titles can be keys too, which your components translate as they render them, as [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#use-translation-keys) shows. An issue's `params["title"]` and `params["titles"]` hold them as written, so translate those keys before a message names them.

### Check in code

Some checks need your application, such as whether a display name is taken. Give them to a handle in `:refine`, each a `FeaturevisorSchemas.Refinement` with a `key` and a `check`, and the `path` it checks, a `message` and `reads` as it needs them:

```elixir
sign_up =
  FeaturevisorSchemas.get(s, "signUp",
    refine: [
      %FeaturevisorSchemas.Refinement{
        key: "nameAvailable",
        path: "displayName",
        message: "That display name is taken",
        check: fn name, _info -> Accounts.name_available?(name) end
      }
    ]
  )

Handle.validate(sign_up, value)
```

- A check gets the value at its path, and a `FeaturevisorSchemas.CheckInfo` with the `input` and the `context`, which `CheckInfo.read(info, "country")` reads a field of. It returns `true` when the value passes. Both values are as the rules [read them](https://featurevisor.com/docs/schemas/#read-what-people-enter), so a check never sees an empty or excluded field.
- A field's handle runs a check with `reads` only when every field it reads is inside that field, since the handle holds nothing else. A check of `emergencyContacts` that reads `emergencyContacts[].primary` runs on `Handle.field(sign_up, "emergencyContacts")`. On the handle of one row, `[]` names the other rows, so it does not. A check that reads another field runs on the schema's handle, and on a field's handle from [`with_input`](#follow-the-values-typed-so-far), which holds the whole input.
- `input` is the whole value on the schema's handle, and the field's own value on a field's handle, such as `Handle.field(sign_up, "displayName")`. A field's handle from [`with_input`](#follow-the-values-typed-so-far) is the exception: its checks get the whole input, with the field's value in its place.
- It runs after the schema's rules, and only for a field the value's rules have now, so none runs in a variant the context does not offer, and only when nothing at or inside its path has an issue already, so a name that is too short never reaches your database.
- Without a `path`, the check gets the whole value, and runs only when the value has no issue at all. `reads` names other fields whose issues hold it back too, such as `["items"]` for a check of an order's total.
- Its issue has `code` `"refine"` and `params` with `"refine"` set to `"nameAvailable"`, with the field's title. A check that returns `{:error, reason}`, raises or exits gives `refineError`, and validation fails closed, with a [`schema_check_error`](#when-validation-fails-closed) diagnostic that carries the error.
- A check passes with `true` and fails with `false` or `{:invalid, params}`, whose params join its issue's and fill its message, never over `refine` or `title`, and hold JSON values only, or the check fails closed with `schema_check_error`: `{:invalid, %{slug: "ada"}}` fills `{slug}`.
- Checks run in order, lookups first, and the checks that reach one place stop at the first that fails, so a typo the first finds is never sent to the service the next asks. Validation is synchronous, in the calling process, so a check that waits on a service holds the caller.

What a handle checks is fixed when it is created. A check runs once for every row or value its path reaches, one after another, so a list of 1,000 rows calls it 1,000 times. A check that calls a service can keep its answers by value. On a server, give the same key its own `check`, such as a database lookup, so its issue matches the browser's.

### Options from your application

Some lists only your application can answer for, such as cities for a `city` field, as [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#suggest-choices-from-your-api) adds. Give a handle a `FeaturevisorSchemas.OptionSource` in `:option_sources`, with a `key`, a `path`, and a `search`, a `lookup` or both:

```elixir
cities = %FeaturevisorSchemas.OptionSource{
  key: "cities",
  path: "city",
  reads: ["country"],
  message: "Choose a city from the list",
  search: fn query, info -> {:ok, Places.search_cities(info.input["country"], query)} end,
  lookup: fn city, info ->
    case Places.find_city(info.input["country"], city) do
      nil -> :error
      found -> {:ok, %{"title" => found.name}}
    end
  end
}

city =
  s
  |> FeaturevisorSchemas.get("signUp", option_sources: [cities])
  |> Handle.with_input(%{"country" => "nl"})
  |> Handle.field("city")

Handle.search(city, "am")
# {:ok, [%FeaturevisorSchemas.Option{value: "Amsterdam"}, %FeaturevisorSchemas.Option{value: "Amersfoort"}]}

Handle.lookup(city, "Utrecht")
# {:ok, %FeaturevisorSchemas.Option{value: "Utrecht", title: "Utrecht"}}
```

- `search` returns `{:ok, choices}`, each a value or a map with a `"value"`. A handle's `search` passes it the values given to `with_input` as `input`, so the cities follow the country, and `nil` without them. `Handle.can_search?/1` says whether a field has a source that searches.
- `lookup` returns what the source says about a value, `{:ok, fields}` when found, or `:error` when there is none. A handle's `lookup` returns the schema's own choice first, then the source's, for showing a value saved earlier.
- Validation runs `lookup` as a [check in code](#check-in-code): after the schema's rules, only for a value that is there, and not while a field `reads` names has an issue. A field's handle from `with_input` runs it with the whole input, so a field checked as the user types is looked up too. A value it cannot find has `code` `"enum"` and `params` with `"optionSource"` set to `"cities"`, worded by `message`, and otherwise `Value at "city" is not one of its choices.` A lookup that returns `{:error, reason}`, raises or exits gives `refineError` and `schema_check_error`, as a check does.
- Sources that only search change nothing, and suit a field that takes any text but suggests some.

A field whose schema lists its own choices validates against them first, so a lookup only sees a value they allow. On a server, give the same key a `lookup` against your database, so its issue matches the browser's.

### Read form data

A form posted to a server arrives as text. Validation never coerces, so read the names and texts by the schema's types first. `Handle.from_form_data/2` takes the raw body as text, or a list of `{name, text}` tuples in the order a browser posted them, which `URI.query_decoder/1` gives for a body:

```elixir
value = Handle.from_form_data(sign_up, body)
result = Handle.validate(sign_up, value)
```

Each reading finds a name's field as validating walks to it in the reading before: each row and each open value under the mutations its own value brings, so a gift line's message is read, rows posted under far indexes or out of order by their places, and a field several variants share by the variant the value chooses, so `0042` stays text for a bank and is 42 for a card. It starts from no input at its own place, and readings that go round end at the first one seen again. Only a box reads a missing answer as `false`: an `enum: [true, false]` question stays missing, an optional object nothing was posted for is absent, and a key an object that allows any value has is read as text. Pass `context: context` for the mutations that match in it. Where the schema has mutations, the data is read again under a view of what it read, up to ten times, so the fields a mutation brings, such as a variant it appends, are read too. The body is read as `URLSearchParams` reads it: a plus is a space, a bad escape stays as written, bytes that are not UTF-8 read as U+FFFD, and an empty piece such as the one in `a=1&&b` names no field. Anything else, such as a map, raises an `ArgumentError` that says what it takes. Plug's `params` already parse brackets into nested maps, and a map has lost the order of its names, so read the body again, or build the list yourself. The last of a name given twice wins for a field that is no list, which is why the order matters.

| Form data                                                    | Value                                                                                               |
| ------------------------------------------------------------ | --------------------------------------------------------------------------------------------------- |
| Names such as `address.city` or `items.0.name`               | Nested maps and lists                                                                               |
| A name given several times, or `tags[]`                      | A list, for a list field                                                                            |
| An empty string                                              | Missing, or `nil` for a nullable field that is no list, and `""` for a list item named by its index |
| An `integer` field                                           | The number, for a sign and digits, or the text, such as `55.000` or `1e3`                           |
| A `number` field                                             | The number, for a decimal with a point and an exponent, or the text                                 |
| A number too large to hold, such as an ID                    | The text, which the field's type refuses                                                            |
| `on` or `true` in a `boolean` field                          | `true`                                                                                              |
| `false`, or a box left unchecked                             | `false`, as a checkbox sends nothing                                                                |
| A name the schema does not describe                          | Left out, such as a submit button's                                                                 |
| A required list with nothing chosen                          | `[]`, as a multiple select sends nothing                                                            |
| A row of maps with every input empty                         | `%{}`, so every row posted stays                                                                    |
| A name with a `__proto__`, `prototype` or `constructor` step | Left out                                                                                            |
| A key quoted in brackets, `labels["member.joined"]`          | One key, as `field` takes it                                                                        |

Unchecked boxes and empty required lists read this way at every depth, inside a required object no input names too. An optional object no input names stays absent, whatever it requires, as a form that never opened it leaves it. So a form that sends nothing for the `notifications` of [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#add-a-group-and-a-list) has no `notifications`, and one that ticks a box in it reads the other as `false`. Text a field cannot take, such as `yes` for a boolean, stays text, and validation reports its `type`. A list's rows come in index order and are numbered from 0, so a form that removed a row reads the rest in order and a far index is one row. Rows that `[]` or a name given again add come after them, in the order posted. Every row posted stays, so rows are never more than the names posted.

### Validate on the server

`validate` checks a request before it reaches your code:

```elixir
def create(conn, params) do
  context = %{"plan" => conn.assigns.plan}

  case FeaturevisorSchemas.validate(s, "signUp", params, context: context) do
    {:ok, params} ->
      json(conn, Accounts.create!(params))

    {:error, issues} ->
      conn |> put_status(422) |> json(FeaturevisorSchemas.flatten_issues(issues))
  end
end
```

The handler gets [what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked), without any field the schema leaves out, whatever the request sent.

A rule changed in your project reaches the browser and the server at their next datafile, so the two never disagree. A schema whose conditions read who is asking, such as `longerNames` reading `plan`, needs the request's context: pass it as `context:`, as above.

### Listen for changes

Code without a render loop, such as a LiveView that renders again on a message, listens with `Handle.subscribe/2`. It calls back when a new datafile changes the schema, and returns a function that stops it. A change to a schema it references counts. So does a change to a segment, flag or global variable its conditions read, such as `payingAccounts` or `strictNames`, since a schema's [`hash`](#get-a-handle) covers them:

```elixir
pid = self()
country = sign_up |> Handle.field("country")

stop = Handle.subscribe(country, fn -> send(pid, :country_changed) end)
```

A datafile that changes none of these calls nothing. `FeaturevisorSchemas.close(s)` removes its module from the Featurevisor instance.

JavaScript also has `formAction`, which answers a form posted to a server action, and generated types per schema. Neither has a counterpart in this SDK.

### Values in other shapes

A value can be maps with string or atom keys, lists, primitives and structs, and values are read as JSON has them:

- Keys become text. Where two keys become the same text, such as `:name` and `"name"`, the text key wins, so which one is kept never depends on the order of the map.
- A `Decimal` is a number, a whole one where it is whole. NaN and infinity are text. A `DateTime`, `Date`, `NaiveDateTime` and `Time` are their ISO 8601 text, and any other struct is a map of its fields, so a request struct validates as an object.
- Text that is not UTF-8 is a value like any other. Each invalid byte counts as one character, it matches no pattern and no format, and a key made of such bytes is one the schema does not have.
- Lengths count code points, as the other SDKs do, where `String.length/1` counts graphemes.
- `required` applies with or without `properties`, so an object with only `additionalProperties` and `required: ["en-GB"]` must have an `en-GB` key.

### Patterns

Schema patterns are JavaScript regular expressions with the `u` flag, and they mean the same here: `^` and `$` are the start and end of the value, `\s` is JavaScript's whitespace, and `.` reads an emoji as one character, as lengths do. A pattern that does not compile with `u`, such as `[a-z\_]`, fails every value with one `schema_pattern_unsupported` diagnostic. A pattern that backtracks is cut short after a fixed amount of work and matches nothing, so a value a request chose cannot hold a process for minutes.

### When validation fails closed

A schema that fails values closed says why with an `:error` [diagnostic](#diagnostics), so one shows up where flags' errors do:

| Code                         | Reported when                                                                                                                         |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| `schema_not_found`           | A key the datafile does not have is validated, at `:warn`                                                                             |
| `schema_pattern_unsupported` | A pattern does not compile                                                                                                            |
| `schema_mutation_error`      | A mutation cannot be applied or reaches nothing, with the error in `original_error`                                                                      |
| `schema_reference_depth`     | A value nests a schema's references to itself more than 128 deep                                                                      |
| `schema_check_error`         | A [check in code](#check-in-code) or a lookup fails, with its error                                                                   |
| `schema_read_missing`        | A [limit read from elsewhere](https://featurevisor.com/docs/schemas/mutations/#read-limits-from-elsewhere) has no value, and no `ifMissing` |
| `schema_read_invalid`        | A limit reads a value it cannot use, such as text for a `maximum`                                                                     |
| `schema_keyword_unsupported` | The schema has a rule or a `format` this release of the package does not know, or conditions with a construct the SDK does not read, with `keyword: "conditions"` and the construct in `details`                                                         |
| `schema_read_skipped`        | `ifMissing: skip` let a value pass without its limit, at `:debug`                                                                     |

Each but the last fails the value closed, with the issue [Read the issues](#read-the-issues) lists for it. They are reported once until the next datafile, for each schema and what went wrong in it, and `schema_read_skipped` every time, so telemetry can count what passed without its limit. `schema_pattern_unsupported` holds only the `pattern` and is reported once for each pattern. `schema_check_error` has `schemaKey`, `check`, the check's key, and `path`, the check's path as written or an empty string, in its `details`.

A request cannot make validation do unbounded work, so these are bounded:

- 1,024 missing keys and other diagnostics are remembered, and told again past that
- 256 steps in a form data name, and any more are ignored. A field path longer than that is validated on its own and has no dependents
- once for each branch of a `oneOf` that judges a value, where the branches lead back to their own schema
- 1,024 rows past the end of a list, for a field's index in a view, and an index further is judged on its own
- 128 references deep in a value

Handles are plain terms, so there is no cache of field handles to bound.

## Close

`Featurevisor.close/1` removes event listeners and closes modules, and `Featurevisor.Child.close/1` does the same for a child:

```elixir
Featurevisor.close(f)
```

Closing more than once does nothing more. An evaluation already in progress finishes with the datafile it read. Do not close a supervised instance yourself: stop its supervisor or remove it as a child. A closed handle evaluates against an empty datafile, so flags return `false`, variations and variables return `nil`, and the revision is `"unknown"`.

## OpenFeature

The OpenFeature provider is published as a separate Hex package. Applications that only use the Featurevisor SDK do not install or compile OpenFeature or the provider code.

```elixir
def deps do
  [
    {:featurevisor, "~> 2.4"},
    {:featurevisor_openfeature, "~> 2.4"},
    {:open_feature, "~> 0.1.3"}
  ]
end
```

Create a provider that owns its Featurevisor instance:

```elixir
provider =
  FeaturevisorOpenFeature.Provider.new(
    featurevisor_options: %{datafile: datafile}
  )

{:ok, provider} = OpenFeature.set_provider(provider)
client = OpenFeature.get_client()

enabled =
  OpenFeature.Client.get_boolean_value(client, "checkout", false,
    context: %{"targetingKey" => "user-4"}
  )
```

Pass an existing Featurevisor instance for the provider to borrow. The provider does not close it:

```elixir
provider = FeaturevisorOpenFeature.Provider.new(featurevisor: f)
```

OpenFeature uses one flag key while Featurevisor supports flags, variations, feature variables, and global variables:

| OpenFeature key         | Featurevisor evaluation                    |
| ----------------------- | ------------------------------------------ |
| `checkout`              | Flag for feature `checkout`                |
| `checkout:variation`    | Variation for feature `checkout`           |
| `buyButton:label`       | Variable `title` inside feature `checkout` |
| `variable:supportEmail` | Global variable `supportEmail`             |

`targeting_key_field`, `key_separator`, `variation_key`, and `global_variable_prefix` customize this mapping. The targeting key maps to `userId` by default. The global variable prefix defaults to `variable` and cannot contain the separator.

The official OpenFeature Elixir SDK represents evaluation context as a map. The provider accepts `"targetingKey"`, `"targeting_key"`, or `:targeting_key` and copies its string value to the configured Featurevisor targeting field.

The provider implements boolean, string, number, and map resolution. Root `conditions_unmet` maps to OpenFeature `DISABLED`. Compositions and matched overrides map to `TARGETING_MATCH`. Composed values are already evaluated and are not JSON decoded again. Featurevisor evaluation reasons, variation values, revision, schema version, rule keys, bucket information, and override information are mapped to OpenFeature resolution details and flag metadata. Missing definitions, type mismatches, and invalid datafiles use standard OpenFeature errors. Replacing an invalid datafile with a valid one recovers the provider.

The OpenFeature Elixir SDK does not currently expose provider tracking. Featurevisor modules and diagnostics continue to run inside the Featurevisor instance.

An invalid initial datafile makes provider initialization return `{:error, :parse_error}`, independently of `log_level`. A valid update restores evaluation health. Initialize or register the provider again after a failed registration. Shutdown removes provider subscriptions and closes only an owned instance.

See the [OpenFeature provider guide](https://featurevisor.com/docs/sdks/openfeature/) for the shared key convention and providers for other languages.

## CLI usage

Build the escript from this SDK repository's `schemas` project, so schema specs validate their values with [schemas](#schemas) as the JavaScript CLI does:

```bash
cd schemas
FEATUREVISOR_SCHEMAS_PATH=.. mix deps.get
FEATUREVISOR_SCHEMAS_PATH=.. mix escript.build
```

`mix escript.build` at the root builds the same CLI without schemas, where each schema spec case fails asking for them.

The native test runner requires Node.js 24 or later. Install the Node.js CLI in your Featurevisor project:

```bash
npm install --save-dev @featurevisor/cli@^4.0.0
```

Project parsing, test definitions, execution protocol, matrix expansion and datafile generation use `npx featurevisor`. Evaluations run through this Elixir SDK. Use the Node.js CLI directly for authoring commands. This native CLI provides only test, benchmark and distribution commands. The SDK runtime has no Node.js dependency.

Options use kebab case, such as `--project-directory-path`. The camelCase forms from earlier releases still work, and `--root-directory-path` is an alias for `--project-directory-path`. Pass values as `--name=value` or `--name value`. Repeat `--target` to select several targets in order. Run `<command> --help` to list every option.

Duplicate targets are evaluated once, at their first position.

### Test

```bash
./featurevisor test \
  --project-directory-path=/path/to/featurevisor-project \
  --only-failures
```

See [Testing](https://featurevisor.com/docs/testing/) for authoring specs and [Checks](https://featurevisor.com/docs/testing/#checks) for check syntax and operators.

Useful test options:

- `--key-pattern=<pattern>` and `--assertion-pattern=<pattern>` filter tests.
- `--entity-type=scenario` selects scenarios, and `--entity-type=schema` schema specs. `--set=<set>` selects one project set. Omitting `--set` runs all sets.
- `--case=<id>` reruns one expanded case. Copy the opaque ID or rerun command from a failure report.
- `--json --pretty` produces an indented JSON report.
- `--coverage` reports observed rule and override selections. `--uncovered` lists features and global variables without associated specs.
- `--only-failures`, `--quiet`, `--verbose` and `--show-datafile` control diagnostic output.

Schema specs may expect the fields a view leaves out with `expectedExcluded`, a list of paths compared as a set, and a list's `minItems` and `maxItems` with `expectedConstraints`, where only the members a spec names are compared. A spec that lint refuses is listed with its refusals, and the runner fails every one of its cases, with one error for each refusal of the case's own, or the spec's where it has none, `tests/segments/paid.spec.yml, assertions.0.description: Unknown matrix value "row.plan"`, without building anything for it, and runs the other specs as usual.

Segment owners and checks evaluate through ordinary SDK gates with the selected environment, Target, fixed bucket, effective context and sticky state. Selected compiled Target segments remain authoritative. The execution protocol restores missing definitions from its compiled transitive `_segments` map. Attribute only segment chains can run without an environment, while dependent segments require the selected datafile. Check references are preflighted transitively before any getter runs. Synthetic segment helper features are excluded from coverage.

Linting remains a separate authoring step. The native `test` command does not automatically run `lint`.

Printed rerun commands use POSIX shell quoting. JSON reports also include raw argument arrays.

### Benchmark

The examples below use a project without environments. Add `--environment=<name>` if your project configures environments. In a sets project, omit `--set` to run every set or pass `--set=<name>`. Repeat `--target=<key>` to evaluate specific target datafiles. The Node.js CLI validates these options and builds the datafiles. Elixir evaluates them. Replace `checkout` with a feature defined in your project.

```bash
./featurevisor benchmark \
  --project-directory-path=/path/to/featurevisor-project \
  --feature=checkout \
  --context='{"country":"nl"}' \
  --n=1000
```

Use `--variation` for a variation or `--variable=<key>` for a feature variable. Omit `--feature` to benchmark a global variable. Do not combine `--variation` with `--variable`. See [Benchmarking](https://featurevisor.com/docs/cli/#benchmarking).

### Assess distribution

```bash
./featurevisor assess-distribution \
  --project-directory-path=/path/to/featurevisor-project \
  --feature=checkout \
  --populate-uuid=userId \
  --n=1000
```

Repeat `--populate-uuid=<key>` or `--populate-uuid <key>` to generate UUID values for multiple context attributes. Add `--verbose` to print generated contexts. Both measurement commands accept `--n=1000`, `--n 1000`, `-n=1000` and `-n 1000`. Counts must be positive integers. Quote JSON context and paths containing spaces as one shell argument. See [Assess distribution](https://featurevisor.com/docs/cli/#assess-distribution).

## GitHub repositories

- SDK: [featurevisor/featurevisor-elixir](https://github.com/featurevisor/featurevisor-elixir)
- Example application: [featurevisor/featurevisor-example-elixir](https://github.com/featurevisor/featurevisor-example-elixir)

<!-- FEATUREVISOR_DOCS_END -->

<a id="getting-all-evaluations"></a>

<a id="getting-evaluations"></a>

The aggregate evaluation reference has moved to [Evaluate everything at once](#evaluate-everything-at-once).

## Development

Install dependencies and run the complete local gate:

```sh
mix deps.get
make check
```

Run the SDK against the sibling Featurevisor example project:

```sh
make test-example-1
```

The native tests cover runtime conformance and project integration.

Run `mix test test/readme_initialization_test.exs` to execute the actual initialization snippet with an isolated local datafile. The check covers evaluation, cleanup and failures, and also runs in the ordinary SDK suite and CI.

`make check` verifies both the base SDK and OpenFeature provider. The separate `make test-example-1` target requires the sibling Featurevisor monorepo, so checks and publishing workflows run that integration after the package gate.

## Publishing

Before tagging a release:

```sh
make check
mix hex.publish --dry-run
```

The repository publishes `featurevisor`, `featurevisor_openfeature` and `featurevisor_schemas` with the same version. The release workflow verifies the tag, package contents, documentation, and `example-1` integration, then publishes the base package before the provider and schemas packages.

Hex can only resolve the provider's exact base package dependency after the matching `featurevisor` release is visible. The workflow waits for that release before it performs the final provider dry run and publication.

Each published Hex package holds its runtime source, `mix.exs`, the README, the release notes and the licence. Tests and conformance fixtures stay in the repository, which is where the verification runs.

Each release's notes are in [RELEASE_NOTES.md](RELEASE_NOTES.md).

## License

MIT © [Fahad Heylaal](https://fahad19.com)
