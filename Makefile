FEATUREVISOR_PROJECT ?= ../featurevisor/examples/example-1

.PHONY: deps deps-openfeature deps-schemas format format-check compile test test-openfeature test-schemas credo dialyzer docs docs-openfeature docs-schemas package package-openfeature package-schemas check check-base check-openfeature check-schemas escript escript-schemas test-example-1

deps:
	mix deps.get

deps-openfeature:
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix deps.get

deps-schemas:
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix deps.get

format:
	mix format

format-check:
	mix format --check-formatted

compile:
	mix compile --warnings-as-errors

test:
	mix test

test-openfeature:
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix test

test-schemas:
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix test

credo:
	mix credo --strict

dialyzer:
	mix dialyzer

docs:
	mix docs --warnings-as-errors

docs-openfeature:
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix docs --warnings-as-errors

docs-schemas:
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix docs --warnings-as-errors

package:
	mix hex.build

package-openfeature:
	cd openfeature && env -u FEATUREVISOR_OPENFEATURE_PATH mix hex.build

package-schemas:
	cd schemas && env -u FEATUREVISOR_SCHEMAS_PATH mix hex.build

escript:
	mix escript.build

# The CLI with schema specs, built from the schemas project.
escript-schemas:
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix escript.build

check-base: format-check compile test credo dialyzer docs package

check-openfeature: deps-openfeature
	cd openfeature && mix format --check-formatted
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix compile --warnings-as-errors
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix test
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix credo --strict
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix dialyzer
	cd openfeature && FEATUREVISOR_OPENFEATURE_PATH=.. mix docs --warnings-as-errors
	cd openfeature && env -u FEATUREVISOR_OPENFEATURE_PATH mix hex.build

check-schemas: deps-schemas
	cd schemas && mix format --check-formatted
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix compile --warnings-as-errors
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix test
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix credo --strict
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix dialyzer
	cd schemas && FEATUREVISOR_SCHEMAS_PATH=.. mix docs --warnings-as-errors
	cd schemas && env -u FEATUREVISOR_SCHEMAS_PATH mix hex.build

check: check-base check-openfeature check-schemas

test-example-1: test escript
	./featurevisor test --projectDirectoryPath=$(FEATUREVISOR_PROJECT) --onlyFailures
