# Release notes

## 2.4.0

Changes for anyone upgrading, in the SDK and in the schemas package. Update both together.

- A validation's value, `{:ok, value}` and what `Handle.validate!/3` returns, is now the value as the rules read it, where it was always the value you gave. A value they read as it is comes back as it was given, a struct included. One they change, by leaving out an excluded or blank field, trimming text or dropping the fields of a variant that was not chosen, comes back as the maps and lists the package works with. A value you gave never changes.
- A value is read once before any rule sees it, so a field that is `excluded` is not there and never required, a field that says `blank: absent` is not there when it is `nil`, empty or all white space, and text that says `trim: true` has none around it. White space is the set JavaScript trims, which differs from `String.trim/1` at U+0085 and U+FEFF. Rules, conditions, lookups, checks in code and option sources all see what was read, and a check's `input` is read the same way.
- A schema node with a keyword or a `format` this release does not read now fails every value closed with a `refineError` issue and one `schema_keyword_unsupported` diagnostic, where it was ignored before. `format` reads `date`, `date-time` and `semver`, and any other name, such as `email`, is a project's own `pattern`.
- A `title` that is empty or all white space is no title. An issue about a field with a real `title` is worded in the form's words, such as `Display name must be at least 2 characters long.`, where it named the path and what it found. An untitled field keeps its message. A message function that answers no text passes to the next message.
- `FieldConstraints` of an `integer` has `step` of its `multipleOf`, or 1, and `min` and `max` follow exclusive limits and the multiple, where `step` was always 1. A `number` has no `step`.
- `before` and `after` read a date alone, such as `2026-12-24`, on either side, as midnight UTC. A date alone did not match before, so a condition that relied on that now matches.
- `Featurevisor.portable_timestamp/1` answers `nil` for a time on a day that does not exist, such as February 30, where it raised.
- `Handle.subscribe/2` also calls back when the context or the sticky values change what the schema's rules say, where it called back for a new datafile alone.
- `uniqueItems` finds a repeat in one pass over the list, where it compared every pair.
- A reference that comes back to a schema already being followed, at the same place in the value, fails closed at once with `refineError` and `schema_reference_depth`, where branches that each led back multiplied to as many steps as a value was deep. The diagnostic's message says so.
- A listed `const` or `enum` value is checked against every `format`, not only `date-time`.
- Text that is not UTF-8 never raises: an invalid byte counts as one character and matches no pattern. A pattern that backtracks is cut short after a fixed amount of work and matches nothing.
- `Handle.from_form_data/2` reads a fraction for an `integer` field as the number, takes the raw body as text, ignores a name of more than 256 steps, and raises an `ArgumentError` that says what it takes for a map, which has lost the order of its names.
- A `Decimal` validates as a number, and where two keys become the same text, such as `:name` and `"name"`, the text key wins. Any other struct is still a map of its fields.
- What a validation remembers having reported, such as each schema key not found, holds at most 1,024 entries before it starts again.
- Releases before this one do not know `blank`, so they accept an empty text for a required field whose schema says `blank: absent`. Setting `engines` on a target does not stop that, so upgrade every application that checks such a form before you rely on it.
- A schema without a `hash` has what its rules say of it worked out once per datafile revision, where it was worked out on every validation.
- Schema specs list differing constraints in a fixed order, and tell a target of schema "2" and a datafile without a target from one that does not deliver the schema.

Aligned with JavaScript's package, new in this release. The schemas package is experimental, so these breaking changes of its names take JavaScript's, and the SDK itself does not change:

- `FeaturevisorSchemas.ValidationError` is `FeaturevisorSchemas.Error`, and it has `flattened`, the issues by field, filled when it is raised, beside `schema` and `issues`.
- `FeaturevisorSchemas.Constraints` is `FeaturevisorSchemas.FieldConstraints`.
- `FeaturevisorSchemas.flatten/1` is `FeaturevisorSchemas.flatten_issues/1`, beside `order_issues/2`.

- A form's `:messages` take the shape of a schema's `messages`: a key holding text or a function is an issue code, and a key holding a map is a field, written out, such as `"address.city"` or `"items[]"`, or nested, `%{address: %{city: ...}}`, and an item is `[]` at any index. Both word the same field.
- `IssueCode` no longer lists `dependentRequired`, which JavaScript reports as `required`, so `IssueCode` and `RenderAs` name exactly the codes and kinds there are.

API changes of the schemas package, new in this release:

- `FeaturevisorSchemas.flatten_issues/1` returns a `FeaturevisorSchemas.FlattenedIssues` struct, which still matches `%{form_errors: _, field_errors: _}`, and Jason encodes it as `formErrors` and `fieldErrors`, as JavaScript does. A comparison with a plain map is no longer equal.
- `Issue`, `FieldConstraints` and `Progress` encode with Jason in JavaScript's shape: an issue leaves out `mutation` when no mutation set the rule, and constraints use `minLength`, `maxLength` and the other JavaScript names and leave out what is unset.
- `FeaturevisorSchemas.Issue.new/3` builds an issue from a path, a code and a message, with an empty schema and no params, to flatten or order beside the schema's own.
- `FeaturevisorSchemas.IssueCode` and `FeaturevisorSchemas.RenderAs` hold every issue code and render name as macros, which match in patterns and fail to compile when mistyped.
- `Handle.searchable?/1` is `Handle.can_search?/1`, with no alias, and `FieldConstraints.step` is typed as a number like `min` and `max`.
- A schema key the datafile does not have leaves nothing behind per key beyond the bounded record of diagnostics already told.

Also new in the schemas package:

- Form data reads by the value. Each row and each open value is found under the mutations its own value brings, rows posted under far indexes or out of order by their places, and a field several variants share by the variant the value chooses, so `0042` stays text for a bank and is 42 for a card. Only a box reads a missing answer as `false`, an optional object nothing was posted for is absent, a key of an object that allows any value is read as text, and readings that go round end at the first one seen again.
- A key a path would read otherwise is written quoted in brackets, `labels["member.joined"]`, wherever a path is written, and `field` takes a whole number as a row's index.
- `readOnly` on an object reaches its fields, an open object's value issue carries its key in `params`, `additionalProperties: true` has fields of any value, and a missing discriminator names only a mutation that changes which variants there are.
- A limit looked up by a field with no value waits without an issue or a diagnostic, and `progress` counts a choice a lookup took away as missing.
- `version` follows a datafile that keeps its revision, a saved optional object that holds nothing starts as nothing saved, and checks and lookups run only for a field the rules have now. A check reading its own field across rows lists the other rows as dependents, and its params must be JSON values.
- Schema specs fail each case of a refused spec with the refusals of its own, or the spec's, and reach fields by walking keys and indexes. A construct's keys in the SDK's words are listed in order of code points.
- A module's API has `find_unsupported_condition/2`, the first construct in conditions the SDK does not know, in words, or `nil`. It is an addition, and nothing else in the SDK changes. A schema node whose mutations' or issues' conditions hold such a construct fails the value with `refineError` and `schema_keyword_unsupported` with `keyword: "conditions"` and the `construct`, where such conditions did not match.
- A mutation whose operation reaches nothing, such as a `set` under a field that is not there, an `append` to a list that is not there or a `remove` past a list's end, fails the value closed with `refineError` at the node and one `schema_mutation_error`, where it was applied as the SDK applies a variable's. Operations apply in order, and a `set` may add a key or an item at a list's end.
- A field's handle from a view runs the `issues` entries of the objects around it whose `path` is the field or lies inside it, judged on the view's whole input with the value in the field's place. `with_input` on a field of a view keeps the view's whole input and places the value at the field, and a field a view starts at is never excluded by what is around it.
- A handle outside a view applies the mutations whose conditions read no input, answered with the instance's context.
- `from_form_data/3` takes `context:` and, where the schema has mutations, reads again under a view of what it read, up to ten times. Rows come in index order from 0 and every row posted stays, an empty item named by its index is an empty string, an `integer` reads a sign and digits and a `number` a decimal, names through `__proto__`, `prototype` or `constructor` are left out, and a key quoted in brackets is one key.
- `starting_values` never starts an object its parent does not require from defaults alone, and reading treats an optional object that holds no value once read as absent. It asks for no other through `dependentRequired`, and `starting_values` keeps a key added to an open object, whatever it holds. A field inside such an object has the object's own fields among its dependents.
- A required key of an open object is worded by its own key in `messages` and its values by `"*"`, in whole validation and in a field's handle alike, and a form's messages win.
- `dependents` and `progress` follow the keys of an open object, `progress` counts a schema that holds itself at every depth the value reaches, and rules, `issues` entries and checks name a list's item and an open object's value alike, in a whole value and in a field's handle.
- `progress` counts fields that take a value, never an object, an empty list is missing, and a value that is no longer a choice is missing.
- `FieldConstraints` has `min_items` and `max_items` for a list, and an item without a title takes its list's in its issues and `params["title"]`.
- An `enum` issue of a list of consts names the mutation that changed one of its branches.
- A check answers `true`, `false` or `{:invalid, params}`, whose params join its issue's and fill its message, never over `refine` or `title`. Checks that reach one place run in order, lookups first, and stop at the first that fails. A check's issue on a field only a mutation adds has that field's title.
- `reads` and `dependents` include what checks and option sources name in their `reads`, each such read listing the check's field among its dependents.
- `dependents` of a path also lists what reads around it and what reads inside it, bar the fields at or inside the path. A field's handle runs a check that reads only inside the field. The fields of an object its parent always requires no longer list each other.
- `version` is the schema's hash and a digest of what its rules read outside the value in the handle's context, not the context itself, so a context change nothing reads keeps it.
- `get/3`, and a call's options, refuse an option they do not take with an `ArgumentError` that names the shape, since ignoring a misplaced context could turn a server's rules off.
- A spec that lint refuses, which the execution protocol lists with `_test.refusal`, fails every one of its cases with one error for each refusal, in the form `source, path: message`, without building anything for it, and the other specs run as usual.
- Schema specs of the CLI take `stickyFeatures`, `stickyVariables`, `expectedConstraints` and `expectedExcluded`, and `expectedConstraints` may name `minItems` and `maxItems`. A constraints path that names no field fails, and the rows of a schema that is itself a list are walked.
- A module's API has `get_generation`, a number that grows when the datafile, the context, sticky values or the modules change, before any listener hears of it.

New:

- A package's evaluation reads values with `Featurevisor.PackageEvaluationScope.read/2`, the attribute, global variable or feature's variable a condition's `valueFrom` reads, in the same session and with the entry as what asked. It answers `{:ok, value}`, with `{:ok, nil}` for a null, or `:error` for none. A read that fails fails the whole of `evaluate` and only itself in `read`.
- Schemas judge `oneOf` variants, objects told apart by one field, as one object for a value. The field is required, an unknown choice is an `enum` issue, and the fields of other variants are left out. The constant that tells them apart can sit in a schema a field references, such as `method: { "schema": "card" }`.
- A mutation's path can go on past a `schema` reference and changes that use of the schema alone.
- Limits, lengths, counts and an `enum` can be read from an attribute, a variable or a table, with `ifMissing` saying what to do without a value, and so can a field's `default` and an issues entry's `params`.
- New rules `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf` and `dependentRequired`, with issue codes of the same names, and `"date"` from `Handle.render_as/1` for `format: date`.
- An issue names the mutation that asked for its rule, and a mutation that adds one key to `required` is never named for the others.
- A handle has `excluded?/1`, `payload/1`, `progress/1`, `dependents/2`, `version/1`, `hash/1`, `starting_values/3` and `from_form_data/2`, to render a form, show what is left, validate again at the right time, start a form from a saved record and read what a browser posts. `from_form_data/2` takes the `{name, text}` tuples `URI.query_decoder/1` gives, which keep the order a browser posted. `FeaturevisorSchemas.order_issues/2` puts issues in the order of the form, and it and `flatten_issues/1` take any map with a `path`, so a finding your server makes under a code of its own goes beside its field like the rest.
- A field's handle given `:undefined` reads the field as absent.
- `progress` lists an object's fields in the order `required` lists them, then those `dependentRequired` brings, then what the fields hold by name, and a `required` issue brought by several keys names the first by name, in order of code points, as in every SDK.
- `from_form_data` reads choices written as constants, such as `oneOf: [{const: 1}, {const: 2}]`, as the numbers or booleans they are, nullable or not, and a list that can be `null` by its name given several times. Both were read as text before, which the field's rules refused.

Fixes in the schemas package, new in this release:

- What a request sends can no longer decide how long a validation takes. A `oneOf` whose branches lead back to their own schema took twice as long with every level, and checks and mutations beside many failing rows, long field paths and large groups of fields took time that grew with the square of their size. A field path of more than 256 steps is validated on its own.
- Validating every field of a view, or starting a form from many rows, reads the view's input once, not once per field.
- A listener for `:datafile_set`, `:context_set` or a sticky event that your application registered before creating the schemas instance reads the new rules from a handle it holds.
- Closing a schemas instance takes the listeners its subscriptions put on the Featurevisor instance off it.
- What a package keeps of the datafile, its schemas, what a schema says of itself without a hash, the diagnostics already told and what a handle describes, is keyed by a count of datafiles set, where it was keyed by revision or by the SDK's generation. Another datafile set with the same revision is read as it is, and a new context or sticky values no longer make a datafile's schemas again, which cost a large datafile tens of milliseconds on the read after each.
- An instance that crashes or is dropped without `close` takes its schemas owner, table and kept schemas with it, where the owner stayed.
- An issue about a key or a value that is no UTF-8 encodes with Jason, with U+FFFD for each such byte, rather than raising.
- `Handle.from_form_data/2` reads invalid UTF-8 as the web does, with U+FFFD, so what it returns always encodes, and a body such as `a=1&&b` has no empty pair.
- A view places a field far past the end of a list (more than 1,024 beyond it) on its own, where its index made a list as long.

Faster, with the same answers:

- Validation reads a value that is already plain, as JSON decodes to, without rebuilding it, counts text in code points only when its bytes do not settle `minLength` and `maxLength`, finds that an object's required keys are all there without working them out, and walks objects and lists without building lists of pairs.
- Reading a value for `trim` and `blank`, matching a node's mutations, a view's copy of a schema, a handle's path text and the wording of an issue each do only what the value or the schema needs. A mutation's conditions are matched once for a node and a value in one validation, where reading and judging each matched them.
- A handle keeps what it describes, for the process, until the datafile, the context or the sticky values change, so a view's fields no longer each describe their subtree from the root again for every member read.
- The schemas of a datafile that is read often are kept in one persistent term, read without a copy, made again after a datafile update and erased by the instance's owner a few seconds later or when the instance closes.
- A package's evaluation builds what conditions and reads need only when one asks, and a value found in an `enum` by exact match skips the deep comparison.

## 2.3.0

- Every evaluation runs four phases once each: `before_evaluation`, the evaluation, `after_evaluation` and the new `observe_evaluation`, which sees what the caller gets with where it came from, `:application`, `:dependency` or `:bulk`. One that raises, throws or exits reports `module_observer_error` once per module and datafile revision.
- `Featurevisor.Evaluation` gained `key`, the entry it read, set on every evaluation, and `details`, a package's answer. `to_map/1` writes `key` too, so a diagnostic's `evaluation` has it.
- The module API's `evaluate` was renamed `read`, unchanged, and a new `evaluate` answers for a package's entry through `after_evaluation` and `observe_evaluation`, returning a `Featurevisor.Evaluation`. A package written for the old `evaluate` fails with an error naming `read` until it moves, which is why `featurevisor_schemas` depends on its own release exactly. `after_evaluation` now sees package evaluations, so a module that changes every evaluation without checking its type changes those too.
- A schema validation answers through the new `evaluate`, so modules observe it, and its result follows what `after_evaluation` returns. A mutation whose condition fails, such as one reading a dependency cycle, fails the value closed with one `refineError`, where before it failed only itself. Checks in code run after the evaluation.
- A module hook that throws or exits fails a getter with reason `:error`, where before the throw or exit escaped the getter, and `read` goes on past a `before_evaluation` that throws, as past one that raises. The evaluation's `error`, and a package evaluation's, is a `Featurevisor.CallbackError` with the `kind` and `reason`, never the bare term.
- An `after_evaluation` that answers anything but a `Featurevisor.Evaluation`, such as `nil`, fails the evaluation with reason `:error`, where before a getter failed reading a field of nothing and a schema validation raised.
- A failed evaluation is named as a successful one would be: its `key`, `feature_key` and `variable_key` name the feature or variable a module's `before_evaluation` redirected to, where before they named the one asked for.
- A module's options hold the datafile and the sticky values as the instance's views, where before a package evaluation's were maps copied for every validation with a `before_evaluation` module, and a getter's for every read while any module had `before_evaluation` or `after_evaluation`. A getter with such a module went from about 70 microseconds to 7 at 50 features, and from 2 milliseconds to 8 at 2,000. The top level datafile stays a map, but its `"features"`, `"variables"` and `"segments"`, its sections and the sticky values are read only views, read with Access, such as `opts.datafile["features"]["checkout"]` or `get_in/2`, which works as before. `Map.get/2`, `Map.fetch/2`, `Map.has_key?/2` and `Map.keys/1` on a view give wrong answers without raising, and `Enum` does not work on one, so a module that used them reads an entry by key, or asks `Featurevisor.get_feature_keys/1` for the keys. A view is valid only during the callback: keep the entries you need, not the view, since it raises once the datafile or the sticky values are replaced. A child's modules may get a plain map for sticky values, which Access reads the same way.
- A context holding a term JSON cannot, such as a `DateTime`, keeps the memo of dependencies within one call, where before such a dependency read twice was evaluated twice. The memo compares the context rather than encoding it, so a dependency read costs the same however large the context is, where before it walked the whole context twice.
- An evaluation that fails while evaluating, such as when a `bucket_key` hook raises, skips `after_evaluation` and keeps the call's default value, and a variation or a variable whose flag failed reports one `evaluation_error`, where before it reported two.
- A failed variation or variable returns the call's default whatever failed, a module's `before_evaluation` or `after_evaluation`, the evaluation or its dependencies, a global variable's included, and the detailed evaluation carries it with reason `:error`. Before, only one that failed while evaluating kept the default, and any other failure returned `nil`. A dependency never gets the caller's default.
- A `before_evaluation` that answers anything but options fails the evaluation with an error naming the module, where before a getter failed with a `BadMapError`, and a package evaluation went on.
- A `read`'s failures and a module API `match_conditions` that fails report `evaluation_error` from the instance, so the reading module's own subscription gets them too, where before they were reported as that module's and it never heard them.
- A package's failed evaluation, such as a schema validation reading a dependency cycle, reports `evaluation_error` from the instance, with no module name, to every diagnostic subscriber, the package's own included, as JavaScript does. Before, it was reported as the package module's own, with its name.
- A module added in the middle of an evaluation, such as by a diagnostic callback, misses that one evaluation, since the modules that observe are read once per read. It takes part from the next.
- The memo of dependencies within one call is a speedup, never a change of answer, and only the count of evaluations and observations differs when it does not apply. A context of any size keeps it. It does not apply to a dependency whose answer is not plain JSON, such as a variable value holding a struct, to the evaluation whose `before_evaluation` replaced the sticky values, or to a read after another process changed the datafile or the modules meanwhile. A dependency read in another context than the last read of it is evaluated again.
- A reason a module gives as text, as `after_evaluation` may, reaches a debug diagnostic and the OpenFeature provider's `featurevisorReason` as it is, where before it raised.
- An `after_evaluation` that returns a new evaluation without a `key` has the key put on it as soon as it returns, so observers and the caller never get one keyless.
- A module's `setup` that throws or exits fails as one that raises: it reports `module_setup_error` with a `Featurevisor.CallbackError`, its `close` runs, and its name is free again. Before, the throw or exit escaped `add_module` and the name stayed held, so no module of that name could be added afterwards.

## 2.2.0

- Conditions written for a newer release than the SDK, such as an operator or a `valueFrom` source it does not know, fail closed and report [`condition_unsupported`](#evaluation-errors), in definitions and in a package's conditions alike. Before, an unknown key was ignored and an unknown operator answered `false`, which `not` turned into a match.
- A comparison can read its other side through `valueFrom`, from the context, a global variable or a feature's variable, and in a package's conditions from its readers.
- A package's conditions holding a segment that fails closed no longer match under `not`, and a reader's leaf with no `value` and no `valueFrom` answers `includes` and `notIncludes` with `false`, as JavaScript does.
- A package's conditions given as JSON text are kept parsed for at most 1,000 texts per datafile, where before every text was kept.
- A package's readers may be named by atoms or given as a keyword list, where before only names as text answered a leaf.
- A comparison lint refuses and Core never writes, such as one with no operator or a negative number or a fraction in a variable's path, does not match and never fails the evaluation, so the next rule is tried and `not` around it matches. Before, such a path failed the evaluation with reason `:error`, and a comparison with no operator reported `condition_match_error`.
