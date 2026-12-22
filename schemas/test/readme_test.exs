defmodule FeaturevisorSchemas.ReadmeTest do
  # Runs the snippets of the README's Schemas part against a signUp schema, so what it shows is what
  # the package answers. Each snippet must be in the README word for word.
  use ExUnit.Case, async: true

  alias FeaturevisorSchemas.{Handle, Progress}

  @readme File.read!(Path.expand("../../README.md", __DIR__))

  @sign_up %{
    "hash" => "signUp1",
    "type" => "object",
    "annotations" => %{
      "title" => "Create your account",
      "order" => [
        "email",
        "confirmEmail",
        "displayName",
        "country",
        "accountType",
        "taxId",
        "invites"
      ]
    },
    "properties" => %{
      "email" => %{
        "type" => "string",
        "pattern" => "^[^@\\s]+@[^@\\s]+$",
        "annotations" => %{"title" => "Email"}
      },
      "confirmEmail" => %{"type" => "string", "annotations" => %{"title" => "Confirm email"}},
      "displayName" => %{
        "type" => "string",
        "minLength" => 2,
        "maxLength" => 40,
        "trim" => true,
        "blank" => "absent",
        "annotations" => %{"title" => "Display name"}
      },
      "country" => %{
        "type" => "string",
        "enum" => ["nl", "de"],
        "annotations" => %{
          "title" => "Country",
          "default" => "nl",
          "options" => %{"nl" => %{"title" => "Netherlands"}, "de" => %{"title" => "Germany"}}
        }
      },
      "accountType" => %{
        "type" => "string",
        "enum" => ["personal", "business"],
        "annotations" => %{"title" => "Account type"}
      },
      "taxId" => %{
        "type" => "string",
        "excluded" => true,
        "annotations" => %{"title" => "Tax ID"}
      },
      "invites" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "properties" => %{
            "email" => %{"type" => "string"},
            "name" => %{"type" => "string"},
            "admin" => %{"type" => "boolean"}
          },
          "required" => ["email"],
          "mutations" => [
            %{
              "key" => "adminInvite",
              "conditions" => [%{"input" => "admin", "operator" => "equals", "value" => true}],
              "operations" => [
                %{"op" => "appendUnique", "path" => ["required"], "value" => "name"}
              ]
            }
          ]
        }
      }
    },
    "required" => ["email", "confirmEmail", "displayName", "country", "accountType"],
    "mutations" => [
      %{
        "key" => "business",
        "conditions" => [
          %{"input" => "accountType", "operator" => "equals", "value" => "business"}
        ],
        "operations" => [
          %{"op" => "set", "path" => ["properties", "taxId", "excluded"], "value" => false},
          %{"op" => "appendUnique", "path" => ["required"], "value" => "taxId"}
        ]
      },
      %{
        "key" => "longerNames",
        "conditions" => [%{"attribute" => "plan", "operator" => "equals", "value" => "paid"}],
        "operations" => [
          %{"op" => "set", "path" => ["properties", "displayName", "maxLength"], "value" => 80}
        ]
      }
    ],
    "issues" => [
      %{
        "key" => "emailsMatch",
        "conditions" => [
          %{
            "input" => "confirmEmail",
            "operator" => "notEquals",
            "valueFrom" => %{"input" => "email"}
          }
        ],
        "path" => "confirmEmail",
        "message" => "The two emails differ"
      }
    ]
  }

  setup do
    datafile = %{
      "schemaVersion" => "4",
      "revision" => "1",
      "segments" => %{},
      "features" => %{},
      "variables" => %{},
      "schemas" => %{"signUp" => @sign_up}
    }

    f = Featurevisor.create_featurevisor(datafile: Jason.encode!(datafile), log_level: :fatal)
    s = FeaturevisorSchemas.create(f)
    on_exit(fn -> Featurevisor.close(f) end)
    %{f: f, s: s, sign_up: FeaturevisorSchemas.get(s, "signUp")}
  end

  defp run(snippet, binding) do
    assert @readme =~ snippet, "the README does not show:\n#{snippet}"
    {result, _binding} = Code.eval_string(snippet, binding, __ENV__)
    result
  end

  test "starting a form", %{sign_up: sign_up} do
    assert run("Handle.starting_values(sign_up)", sign_up: sign_up) == %{"country" => "nl"}

    saved = ~s(%{"id" => 7, "displayName" => "Ada", "accountType" => nil})

    assert run("Handle.starting_values(sign_up, #{saved})", sign_up: sign_up) ==
             %{"country" => "nl", "displayName" => "Ada"}

    assert run(~s|Handle.starting_values(Handle.field(sign_up, "invites[]"))|, sign_up: sign_up) ==
             %{}
  end

  test "leaving out what does not apply", %{sign_up: sign_up} do
    input = %{
      "email" => "user-1@example.com",
      "displayName" => "  Ada ",
      "accountType" => "personal",
      "taxId" => "NL123456789B01"
    }

    view = Handle.with_input(sign_up, input)

    assert run(
             ~s{view |> Handle.fields() |> Enum.reject(&Handle.excluded?/1) |> Enum.map(&Handle.name/1)},
             view: view
           ) == ["email", "confirmEmail", "displayName", "country", "accountType", "invites"]

    assert run("Handle.payload(view)", view: view) ==
             %{
               "accountType" => "personal",
               "displayName" => "Ada",
               "email" => "user-1@example.com"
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
    assert run(~s|Handle.dependents(sign_up, "email")|, sign_up: sign_up) == ["confirmEmail"]

    assert run(~s|Handle.dependents(sign_up, "invites.2.admin")|, sign_up: sign_up) ==
             ["invites.2.name"]

    before = Handle.version(sign_up)
    Featurevisor.set_context(f, %{"plan" => "paid"})
    assert run("Handle.version(sign_up) == before", sign_up: sign_up, before: before) == false
  end

  test "reading form data", %{sign_up: sign_up} do
    body =
      "email=user-1%40example.com&displayName=Ada&country=nl&accountType=business&" <>
        "taxId=NL123456789B01&invites.0.email=a%40b.co&invites.0.admin=on&unknown=1"

    value =
      run(
        """
        data = body |> URI.query_decoder() |> Enum.to_list()

        value = Handle.from_form_data(sign_up, data)
        """,
        sign_up: sign_up,
        body: body
      )

    assert value["invites"] == [%{"admin" => true, "email" => "a@b.co"}]
    refute Map.has_key?(value, "unknown")
    assert Handle.from_form_data(sign_up, body) == value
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

    assert first.path == ["email"]

    assert %{form_errors: [], field_errors: %{"displayName" => [_]}} =
             run("FeaturevisorSchemas.flatten(issues)", issues: issues)
  end
end
