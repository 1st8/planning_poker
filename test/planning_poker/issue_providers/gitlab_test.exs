defmodule PlanningPoker.IssueProviders.GitlabTest do
  use ExUnit.Case, async: true

  alias PlanningPoker.IssueProviders.Gitlab

  defp list_issue(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "gid://gitlab/Issue/42",
        "title" => "Add user profile page",
        "webUrl" => "https://gitlab.com/acme/app/-/issues/7",
        "referencePath" => "acme/app#7",
        "author" => %{"name" => "Alice Anderson"},
        "createdAt" => "2024-01-15T10:00:00Z",
        "userNotesCount" => 0
      },
      overrides
    )
  end

  defp priority_work_item(id, priority) do
    %{
      "id" => "gid://gitlab/WorkItem/#{id}",
      "widgets" => [
        %{},
        %{
          "customFieldValues" => [
            %{
              "customField" => %{"name" => "Priority"},
              "selectedOptions" => [%{"value" => priority}]
            }
          ]
        }
      ]
    }
  end

  defp list_body(issues, work_items \\ []) do
    %{
      "data" => %{
        "group" => %{
          "issues" => %{"nodes" => issues},
          "workItems" => %{"nodes" => work_items}
        }
      }
    }
  end

  defp fetch_list(body) do
    test_pid = self()

    Tesla.Mock.mock(fn %{method: :post, url: url, body: request_body} ->
      assert url =~ "/api/graphql"
      send(test_pid, {:request, Jason.decode!(request_body)})
      %Tesla.Env{status: 200, body: body}
    end)

    Gitlab.fetch_issues(Gitlab.client(token: "t"), group: "acme", label: "Backlog::Planning")
  end

  describe "fetch_issues/2" do
    test "asks for the group's open, unweighted issues with the label, in board order" do
      fetch_list(list_body([]))

      assert_received {:request, %{"variables" => variables, "query" => query}}
      assert variables == %{"group" => "acme", "labels" => ["Backlog::Planning"]}
      assert query =~ ~s(weight: "none")
      assert query =~ "state: opened"
      assert query =~ "sort: RELATIVE_POSITION_ASC"
      assert query =~ "includeSubgroups: true"
      assert query =~ "includeDescendants: true"
    end

    test "normalizes the fields the lobby relies on" do
      assert {:ok, [issue]} = fetch_list(list_body([list_issue(%{"userNotesCount" => 3})]))

      assert issue["id"] == "gid://gitlab/Issue/42"
      assert issue["title"] == "Add user profile page"
      assert issue["referencePath"] == "acme/app#7"
      assert issue["webUrl"] == "https://gitlab.com/acme/app/-/issues/7"
      assert issue["author"] == %{"name" => "Alice Anderson"}
      assert issue["createdAt"] == "2024-01-15T10:00:00Z"
      assert issue["commentCount"] == 3
    end

    test "joins each issue with the priority of the work item sharing its id" do
      body =
        list_body(
          [list_issue(), list_issue(%{"id" => "gid://gitlab/Issue/43"})],
          [priority_work_item(43, "Urgent - ASAP"), priority_work_item(42, "Low - Nice to Have")]
        )

      assert {:ok, [first, second]} = fetch_list(body)
      assert first["priority"] == "Low - Nice to Have"
      assert second["priority"] == "Urgent - ASAP"
    end

    test "keeps the order of the issues" do
      body =
        list_body([
          list_issue(%{"id" => "gid://gitlab/Issue/2", "title" => "B"}),
          list_issue(%{"id" => "gid://gitlab/Issue/1", "title" => "A"})
        ])

      assert {:ok, issues} = fetch_list(body)
      assert Enum.map(issues, & &1["title"]) == ["B", "A"]
    end

    test "leaves the priority empty when the work item has none or is missing" do
      body =
        list_body(
          [list_issue(), list_issue(%{"id" => "gid://gitlab/Issue/43"})],
          [%{"id" => "gid://gitlab/WorkItem/42", "widgets" => [%{}]}]
        )

      assert {:ok, [first, second]} = fetch_list(body)
      assert first["priority"] == nil
      assert second["priority"] == nil
    end

    test "tolerates an issue without an author" do
      assert {:ok, [issue]} = fetch_list(list_body([list_issue(%{"author" => nil})]))

      assert issue["author"] == %{"name" => nil}
      assert PlanningPokerWeb.PlanningComponents.byline_text(issue) == "Created on 15 Jan 2024"
    end

    test "returns an error when GitLab answers with errors instead of data" do
      body = %{"errors" => [%{"message" => "Field 'workItems' doesn't exist"}]}

      assert {:error, :invalid_response} = fetch_list(body)
    end

    test "returns an error for an unknown group" do
      assert {:error, :invalid_response} = fetch_list(%{"data" => %{"group" => nil}})
    end

    test "returns an unauthorized error when the token is rejected" do
      Tesla.Mock.mock(fn %{method: :post} -> %Tesla.Env{status: 401, body: %{}} end)

      assert {:error, :unauthorized} =
               Gitlab.fetch_issues(Gitlab.client(token: "t"), group: "acme")
    end
  end

  # Shaped after a real response from the GitLab instance this runs against:
  # comments arrive inside the issue, the custom fields alongside it on the work
  # item, and the widget list is mostly empty objects.
  defp graphql_issue(opts \\ []) do
    issue = %{
      "id" => "gid://gitlab/Issue/8075",
      "iid" => "483",
      "title" => "Deutscher Text im englischen UI",
      "webUrl" => "https://gitlab.example/tixxt/core/-/issues/483"
    }

    issue = Map.merge(issue, Keyword.get(opts, :fields, %{}))

    issue =
      case Keyword.fetch(opts, :notes) do
        {:ok, notes} -> Map.put(issue, "notes", %{"nodes" => notes})
        :error -> issue
      end

    data =
      case Keyword.fetch(opts, :widgets) do
        {:ok, widgets} -> %{"issue" => issue, "workItem" => %{"widgets" => widgets}}
        :error -> %{"issue" => issue}
      end

    %{"data" => data}
  end

  defp mock_graphql(body, assert_variables \\ fn _ -> :ok end) do
    Tesla.Mock.mock(fn %{method: :post, url: url, body: request_body} ->
      assert url =~ "/api/graphql"
      assert_variables.(Jason.decode!(request_body)["variables"])
      %Tesla.Env{status: 200, body: body}
    end)
  end

  defp fetch_issue(body) do
    mock_graphql(body)
    Gitlab.fetch_issue(Gitlab.client(token: "t"), "gid://gitlab/Issue/8075")
  end

  describe "fetch_issue/3 priority" do
    defp priority_widgets(value) do
      [
        %{},
        %{},
        %{
          "customFieldValues" => [
            %{
              "customField" => %{"name" => "Priority"},
              "selectedOptions" => [%{"value" => value}]
            }
          ]
        },
        %{}
      ]
    end

    test "reads the Priority custom field off the work item" do
      assert {:ok, issue} =
               fetch_issue(graphql_issue(widgets: priority_widgets("Low - Nice to Have")))

      assert issue["priority"] == "Low - Nice to Have"
    end

    test "asks for the work item under the id the issue shares with it" do
      mock_graphql(
        graphql_issue(widgets: priority_widgets("High - Next Sprint")),
        fn variables ->
          assert variables["issueId"] == "gid://gitlab/Issue/8075"
          assert variables["workItemId"] == "gid://gitlab/WorkItem/8075"
        end
      )

      assert {:ok, _issue} =
               Gitlab.fetch_issue(Gitlab.client(token: "t"), "gid://gitlab/Issue/8075")
    end

    test "leaves priority nil when the field is defined but unset" do
      widgets = [%{"customFieldValues" => [%{"customField" => %{"name" => "Priority"}}]}]

      assert {:ok, issue} = fetch_issue(graphql_issue(widgets: widgets))

      assert issue["priority"] == nil
    end

    test "leaves priority nil when another custom field is set but Priority is not" do
      widgets = [
        %{
          "customFieldValues" => [
            %{
              "customField" => %{"name" => "Team"},
              "selectedOptions" => [%{"value" => "Platform"}]
            }
          ]
        }
      ]

      assert {:ok, issue} = fetch_issue(graphql_issue(widgets: widgets))

      assert issue["priority"] == nil
    end

    test "still returns the issue when the instance has no work item widgets at all" do
      body = %{
        "data" => %{
          "issue" => %{"id" => "gid://gitlab/Issue/8075", "title" => "No custom fields here"},
          "workItem" => nil
        }
      }

      assert {:ok, issue} = fetch_issue(body)

      assert issue["title"] == "No custom fields here"
      assert issue["priority"] == nil
    end
  end

  describe "fetch_issue/3 comments" do
    defp note(attrs) do
      Map.merge(
        %{
          "id" => "gid://gitlab/Note/1",
          "body" => "a comment",
          "system" => false,
          "internal" => false,
          "createdAt" => "2026-09-15T11:09:00Z",
          "author" => %{"name" => "Stefan Bosch"}
        },
        attrs
      )
    end

    test "keeps only the notes a person wrote" do
      notes = [
        note(%{"id" => "n1", "body" => "set status to **To do**", "system" => true}),
        note(%{"id" => "n2", "body" => "MR draft für duplikate: https://example/1"}),
        note(%{"id" => "n3", "body" => "assigned to @kundenbetreuung", "system" => true}),
        note(%{"id" => "n4", "body" => "changed the description", "system" => true})
      ]

      assert {:ok, issue} = fetch_issue(graphql_issue(notes: notes))

      assert [%{"id" => "n2", "body" => "MR draft für duplikate: https://example/1"}] =
               issue["comments"]
    end

    test "drops internal notes" do
      notes = [
        note(%{"id" => "public", "body" => "visible"}),
        note(%{"id" => "hidden", "body" => "team only", "internal" => true})
      ]

      assert {:ok, issue} = fetch_issue(graphql_issue(notes: notes))

      assert [%{"id" => "public"}] = issue["comments"]
    end

    test "returns comments oldest first regardless of the order received" do
      notes = [
        note(%{"id" => "later", "createdAt" => "2026-09-15T11:44:09Z"}),
        note(%{"id" => "earlier", "createdAt" => "2026-09-04T11:16:07Z"}),
        note(%{"id" => "middle", "createdAt" => "2026-09-15T11:09:00Z"})
      ]

      assert {:ok, issue} = fetch_issue(graphql_issue(notes: notes))

      assert ["earlier", "middle", "later"] = Enum.map(issue["comments"], & &1["id"])
    end

    test "carries author and timestamp through" do
      assert {:ok, issue} = fetch_issue(graphql_issue(notes: [note(%{})]))

      assert [comment] = issue["comments"]
      assert comment["author"] == %{"name" => "Stefan Bosch"}
      assert comment["createdAt"] == "2026-09-15T11:09:00Z"
    end

    test "yields an empty list when the issue has only system notes" do
      assert {:ok, issue} = fetch_issue(graphql_issue(notes: [note(%{"system" => true})]))

      assert issue["comments"] == []
    end

    test "yields an empty list when the issue carries no notes at all" do
      assert {:ok, issue} = fetch_issue(graphql_issue())

      assert issue["comments"] == []
    end
  end

  describe "fetch_issue/3 milestone and labels" do
    defp label(title, color \\ "#428BCA") do
      %{"title" => title, "color" => color, "textColor" => "#FFFFFF"}
    end

    test "carries the milestone through" do
      assert {:ok, issue} =
               fetch_issue(graphql_issue(fields: %{"milestone" => %{"title" => "26.4"}}))

      assert issue["milestone"] == %{"title" => "26.4"}
    end

    test "flattens the labels with their colours" do
      labels = [label("bug", "#D9534F"), label("frontend")]

      assert {:ok, issue} =
               fetch_issue(graphql_issue(fields: %{"labels" => %{"nodes" => labels}}))

      assert issue["labels"] == labels
    end

    test "leaves out the label the issues were selected by" do
      labels = [label("Backlog::Planning"), label("bug")]

      assert {:ok, issue} =
               fetch_issue(graphql_issue(fields: %{"labels" => %{"nodes" => labels}}))

      assert Enum.map(issue["labels"], & &1["title"]) == ["bug"]
    end

    test "yields no labels and no milestone when the issue has neither" do
      assert {:ok, issue} = fetch_issue(graphql_issue(fields: %{"milestone" => nil}))

      assert issue["labels"] == []
      assert issue["milestone"] == nil
    end
  end

  describe "fetch_issue/3 errors" do
    test "returns an unauthorized error when the token is rejected" do
      Tesla.Mock.mock(fn %{method: :post} -> %Tesla.Env{status: 401, body: %{}} end)

      assert {:error, :unauthorized} =
               Gitlab.fetch_issue(Gitlab.client(token: "t"), "gid://gitlab/Issue/8075")
    end
  end
end
