defmodule FeaturevisorSchemas.ReadmeTest do
  # Runs the snippets of the README's Schemas part against the `signUp` of the website's "Test the
  # rules", built by the CLI with the annotations of "Schema annotations" (test/fixtures), so what
  # the README shows is what the package answers. Each snippet must be in the README word for word.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{FieldConstraints, Handle, Option, Progress}

  @readme File.read!(Path.expand("../../README.md", __DIR__))
  @datafile Path.expand("fixtures/sign-up-datafile.json", __DIR__)

  @value %{
    "email" => "user-1@example.com",
    "confirmEmail" => "user-1@example.com",
    "displayName" => "A",
    "country" => "nl",
    "accountType" => "personal"
  }

  setup do
    datafile = @datafile |> File.read!() |> Jason.decode!()
    f = Featurevisor.create_featurevisor(datafile: datafile, log_level: :fatal)
    s = FeaturevisorSchemas.create(f)
    on_exit(fn -> Featurevisor.close(f) end)
    %{f: f, s: s, sign_up: FeaturevisorSchemas.get(s, "signUp")}
  end

  defp run(snippet, binding) do
    assert @readme =~ snippet, "the README does not show:\n#{snippet}"
    {result, _binding} = Code.eval_string(snippet, binding, __ENV__)
    result
  end

  test "validating and reading the issues", %{s: s} do
    assert {:error, [issue]} = FeaturevisorSchemas.validate(s, "signUp", @value)
    assert issue.message == "Use at least 2 characters"

    assert issue |> Jason.encode!() |> Jason.decode!() == %{
             "message" => "Use at least 2 characters",
             "path" => ["displayName"],
             "code" => "minLength",
             "params" => %{"minLength" => 2, "length" => 1, "title" => "Display name"},
             "schema" => "signUp"
           }

    assert %{form_errors: [], field_errors: %{"displayName" => ["Use at least 2 characters"]}} =
             run("FeaturevisorSchemas.flatten_issues(issues)", issues: [issue])

    assert FeaturevisorSchemas.keys(s) == ["address", "signUp"]

    assert {:error, [%{code: "schemaNotFound"}]} =
             FeaturevisorSchemas.validate(s, "singUp", @value)

    assert_raise FeaturevisorSchemas.Error, fn ->
      FeaturevisorSchemas.validate!(s, "signUp", @value)
    end
  end

  test "constraints, choices and annotations", %{sign_up: sign_up} do
    constraints = Handle.field_constraints(sign_up)
    assert constraints["email"].required
    assert %{required: true, min_length: 2, max_length: 40} = constraints["displayName"]
    assert %FieldConstraints{min_length: 8, required: false} = constraints["password"]
    assert constraints["invites"].multiple

    displayed =
      run(~s{sign_up |> Handle.field("displayName") |> Handle.constraints()}, sign_up: sign_up)

    assert %FieldConstraints{required: true, min_length: 2, max_length: 40} = displayed

    assert FieldConstraints.attributes(displayed) == %{
             required: true,
             minlength: 2,
             maxlength: 40
           }

    country = Handle.field(sign_up, "country")

    assert run("Enum.map(Handle.options(country), & &1.fields)", country: country) == [
             %{"value" => "nl", "title" => "Netherlands", "flag" => "nl", "region" => "benelux"},
             %{"value" => "de", "title" => "Germany", "flag" => "de", "region" => "dach"},
             %{"value" => "be", "title" => "Belgium", "hidden" => true}
           ]

    assert run(~s|Handle.option(country, "nl").title|, country: country) == "Netherlands"
    assert run(~s|Handle.option(country, "fr")|, country: country) == nil

    assert Handle.annotations(sign_up)["title"] == "Create your account"

    assert Handle.annotations(Handle.field(sign_up, "email"))["placeholder"] ==
             "user-1@example.com"

    assert Handle.annotations(country)["default"] == "nl"

    assert sign_up |> Handle.fields() |> Enum.map(&Handle.path/1) |> Enum.take(5) ==
             ["displayName", "email", "country", "accountType", "address"]

    assert Handle.render_as(country) == "select"
    assert Handle.render_as(Handle.field(sign_up, "invites")) == "list"
    assert Handle.hash(FeaturevisorSchemas.get(country.schemas, "nothing")) == nil
  end

  test "starting a form", %{sign_up: sign_up} do
    assert run("Handle.starting_values(sign_up)", sign_up: sign_up) == %{"country" => "nl"}

    saved = ~s(%{"id" => 7, "displayName" => "Ada", "accountType" => nil})

    assert run("Handle.starting_values(sign_up, #{saved})", sign_up: sign_up) ==
             %{"country" => "nl", "displayName" => "Ada"}

    assert run(~s|Handle.starting_values(Handle.field(sign_up, "invites[]"))|, sign_up: sign_up) ==
             %{}
  end

  test "following the values typed so far", %{f: f, sign_up: sign_up} do
    values = %{"accountType" => "business", "country" => "nl"}

    assert run(~s{(sign_up |> Handle.field("taxId") |> Handle.constraints()).required},
             sign_up: sign_up
           ) == false

    assert run(
             ~s{(sign_up |> Handle.with_input(values) |> Handle.field("taxId") |> Handle.constraints()).required},
             sign_up: sign_up,
             values: values
           ) == true

    assert Handle.reads(sign_up) |> Enum.sort() ==
             Enum.sort([
               "accountType",
               "country",
               "confirmEmail",
               "email",
               "displayName",
               "invites[].admin"
             ])

    Featurevisor.set_context(f, %{"plan" => "paid"})

    assert sign_up
           |> Handle.with_input(%{})
           |> Handle.field("displayName")
           |> Handle.constraints()
           |> Map.fetch!(:max_length) == 80
  end

  test "leaving out what does not apply", %{sign_up: sign_up} do
    view =
      Handle.with_input(sign_up, %{
        "email" => "user-1@example.com",
        "displayName" => "Ada",
        "accountType" => "personal",
        "taxId" => "NL123456789B01"
      })

    assert @readme =~ "# every field but \"taxId\""

    assert run(
             ~s{view |> Handle.fields() |> Enum.reject(&Handle.excluded?/1) |> Enum.map(&Handle.name/1)},
             view: view
           ) == [
             "displayName",
             "email",
             "country",
             "accountType",
             "address",
             "confirmEmail",
             "invites",
             "password",
             "referredBy"
           ]

    assert run("Handle.payload(view)", view: view) ==
             %{
               "email" => "user-1@example.com",
               "displayName" => "Ada",
               "accountType" => "personal"
             }
  end

  test "what is left", %{sign_up: sign_up} do
    input = ~s(%{"accountType" => "business", "displayName" => "Ada"})

    assert run(
             "sign_up |> Handle.with_input(#{input}) |> Handle.progress()",
             sign_up: sign_up
           ) == %Progress{
             required: ["email", "confirmEmail", "displayName", "country", "accountType", "taxId"],
             missing: ["email", "confirmEmail", "country", "taxId"]
           }
  end

  test "what to validate again", %{f: f, sign_up: sign_up} do
    assert run(~s|Handle.dependents(sign_up, "accountType")|, sign_up: sign_up) == ["taxId"]

    assert run(~s|Handle.dependents(sign_up, "email")|, sign_up: sign_up) ==
             ["confirmEmail", "displayName"]

    assert run(~s|Handle.dependents(sign_up, "invites.2.admin")|, sign_up: sign_up) ==
             ["invites.2.name"]

    before = Handle.version(sign_up)
    Featurevisor.set_context(f, %{"plan" => "paid"})
    assert run("Handle.version(sign_up) == before", sign_up: sign_up, before: before) == false
  end

  test "choosing the messages", %{s: s} do
    leaderboard = [
      messages: %{
        "displayName" => %{
          "maxLength" => "Names on the leaderboard fit {maxLength} characters"
        }
      }
    ]

    assert run(~s|FeaturevisorSchemas.get(s, "signUp", leaderboard)|,
             s: s,
             leaderboard: leaderboard
           )
           |> Handle.validate(%{@value | "displayName" => String.duplicate("a", 41)})
           |> elem(1)
           |> Enum.map(& &1.message) == ["Names on the leaderboard fit 40 characters"]
  end

  test "reading form data", %{sign_up: sign_up} do
    body =
      "email=user-1%40example.com&displayName=Ada&country=nl&accountType=business&" <>
        "taxId=NL123456789B01&invites.0.email=a%40b.co&invites.0.admin=on&unknown=1"

    value = run("Handle.from_form_data(sign_up, body)", sign_up: sign_up, body: body)

    assert value["invites"] == [%{"admin" => true, "email" => "a@b.co"}]
    refute Map.has_key?(value, "unknown")
    assert Handle.from_form_data(sign_up, body |> URI.query_decoder() |> Enum.to_list()) == value
  end

  test "placing issues", %{s: s, sign_up: sign_up} do
    value = %{"confirmEmail" => "x", "email" => "y", "displayName" => "A", "extra" => 1}
    {:error, issues} = FeaturevisorSchemas.validate(s, "signUp", value)
    view = Handle.with_input(sign_up, value)

    [first | _] =
      run(
        "FeaturevisorSchemas.order_issues(issues, view)",
        issues: Enum.shuffle(issues),
        view: view
      )

    assert first.path == ["displayName"]

    assert %Option{} = %Option{value: 1}
  end
end
