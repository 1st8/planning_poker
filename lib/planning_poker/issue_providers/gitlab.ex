defmodule PlanningPoker.IssueProviders.Gitlab do
  @moduledoc """
  GitLab issue provider adapter.

  Reads issues through GitLab's GraphQL API and updates them through REST.

  ## Configuration

  Requires the following environment variables:
  - `GITLAB_SITE` - GitLab instance URL (defaults to "https://gitlab.com")
  - `GITLAB_GROUP` - GitLab group path to fetch issues from (e.g., "tixxt")
  - `GITLAB_LABEL` - Label to filter issues by (defaults to "Backlog::Planning")

  ## Authentication

  Uses OAuth access tokens obtained through the GitLab OAuth flow.
  The token must be passed when creating the client:

      client = Gitlab.client(token: user_token)
  """

  require Logger

  @behaviour PlanningPoker.IssueProvider

  # The priority lives on the work item as a custom field, not on the issue type,
  # so it is fetched as a second top-level field of the same query rather than as
  # a second request. Work items share the numeric id of the issue they represent.
  @get_issue_query """
    query GetIssue($issueId: IssueID!, $workItemId: WorkItemID!) {
      workItem(id: $workItemId) {
        widgets {
          ... on WorkItemWidgetCustomFields {
            customFieldValues {
              customField {
                name
              }
              ... on WorkItemSelectFieldValue {
                selectedOptions {
                  value
                }
              }
            }
          }
        }
      }
      issue(id: $issueId) {
        id
        iid
        title
        description
        descriptionHtml
        referencePath: reference(full: true)
        webUrl
        projectId
        epic {
          title
          reference: reference(full: true)
        }
        milestone {
          title
        }
        labels {
          nodes {
            title
            color
            textColor
          }
        }
        author {
          name
        }
        createdAt
        notes {
          nodes {
            id
            body
            system
            internal
            createdAt
            author {
              name
            }
          }
        }
      }
    }
  """

  # The list asks for the same issues twice in one request: once as issues, for
  # the fields and the comment count (work items only count threads, not
  # notes), and once as work items, which are the only way to reach the
  # priority custom field. Both use the same filters and order, and are joined
  # on the numeric id they share.
  @list_issues_query """
    query ListIssues($group: ID!, $labels: [String!]!) {
      group(fullPath: $group) {
        issues(
          labelName: $labels
          state: opened
          weight: "none"
          sort: RELATIVE_POSITION_ASC
          includeSubgroups: true
          first: 100
        ) {
          nodes {
            id
            title
            referencePath: reference(full: true)
            webUrl
            author {
              name
            }
            createdAt
            userNotesCount
          }
        }
        workItems(
          labelName: $labels
          state: opened
          weight: "none"
          sort: RELATIVE_POSITION_ASC
          includeDescendants: true
          first: 100
        ) {
          nodes {
            id
            widgets {
              ... on WorkItemWidgetCustomFields {
                customFieldValues {
                  customField {
                    name
                  }
                  ... on WorkItemSelectFieldValue {
                    selectedOptions {
                      value
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  """

  @impl PlanningPoker.IssueProvider
  def client(opts \\ []) do
    token = Keyword.fetch!(opts, :token)

    middleware = [
      {Tesla.Middleware.BaseUrl, System.get_env("GITLAB_SITE", "https://gitlab.com")},
      {Tesla.Middleware.Headers, [{"AUTHORIZATION", "Bearer #{token}"}]},
      Tesla.Middleware.JSON
    ]

    Tesla.client(middleware)
  end

  @doc """
  Fetches issues from a GitLab group by label.

  Returns open issues without weight (unestimated) matching the configured label,
  in the order they appear on the GitLab issue board.

  ## Options

  - `:group` - GitLab group path (defaults to GITLAB_GROUP env var)
  - `:label` - Label to filter by (defaults to GITLAB_LABEL env var or "Backlog::Planning")

  ## Returns

  - `{:ok, issues}` where issues is a list of maps with id, title, referencePath,
    webUrl, author, createdAt, commentCount and priority
  - `{:error, reason}` on failure, including `:invalid_response` when GitLab
    reports errors instead of data, e.g. for an unknown group
  """
  @impl PlanningPoker.IssueProvider
  def fetch_issues(client, opts \\ []) do
    group = Keyword.get(opts, :group, System.get_env("GITLAB_GROUP"))
    label = Keyword.get(opts, :label, System.get_env("GITLAB_LABEL", "Backlog::Planning"))

    unless group do
      raise "GITLAB_GROUP environment variable must be set"
    end

    case Tesla.post(client, "/api/graphql", %{
           operationName: "ListIssues",
           variables: %{group: group, labels: [label]},
           query: @list_issues_query
         }) do
      {:ok, %{status: 401}} ->
        Logger.error("Unauthorized fetching issues (token expired?)")
        {:error, :unauthorized}

      {:ok, %{body: %{"data" => %{"group" => %{} = group_data}}}} ->
        priorities = list_priorities(group_data)

        issues =
          group_data
          |> get_in(["issues", "nodes"])
          |> List.wrap()
          |> Enum.map(&normalize_list_issue(&1, priorities))

        Logger.debug("Fetched #{length(issues)} issues group=#{group} label=#{label}")
        {:ok, issues}

      {:ok, env} ->
        Logger.error("Failed to fetch issues group=#{group}: #{inspect(env.body)}")
        {:error, :invalid_response}

      {:error, reason} = error ->
        Logger.error("Failed to fetch issues: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Fetches detailed information for a specific GitLab issue.

  ## Arguments

  - `client` - Tesla client from `client/1`
  - `issue_id` - GitLab global ID (e.g., "gid://gitlab/Issue/123")
  - `opts` - Additional options (currently unused)

  ## Returns

  - `{:ok, issue}` where issue contains full details including description, epic, author, etc.
  - `{:error, reason}` on failure

  The returned issue map includes:
  - All fields from the GraphQL query
  - `:base_url` - The GitLab instance base URL (atom key)
  - `"sections"` - Parsed issue sections for collaborative editing (if IssueSection module available)
  """
  @impl PlanningPoker.IssueProvider
  def fetch_issue(client, issue_id, _opts \\ []) do
    case Tesla.post(client, "/api/graphql", %{
           operationName: "GetIssue",
           variables: %{
             issueId: issue_id,
             workItemId: work_item_id(issue_id)
           },
           query: @get_issue_query
         }) do
      {:ok, %{status: 401}} ->
        Logger.error("Unauthorized fetching issue #{issue_id} (token expired?)")
        {:error, :unauthorized}

      {:ok, env} ->
        issue =
          get_in(env.body, [
            "data",
            "issue"
          ])

        if issue do
          enhanced_issue =
            issue
            |> Map.put(:base_url, System.get_env("GITLAB_SITE", "https://gitlab.com"))
            |> Map.put("priority", extract_priority(env.body))
            |> Map.put("comments", extract_comments(issue))
            |> Map.put("labels", extract_labels(issue))

          {:ok, enhanced_issue}
        else
          {:error, :not_found}
        end

      {:error, reason} = error ->
        Logger.error("Failed to fetch issue #{issue_id}: #{inspect(reason)}")
        error
    end
  end

  @doc """
  Updates a GitLab issue with new attributes.

  Uses the REST API endpoint: PUT /projects/:id/issues/:issue_iid

  ## Arguments

  - `client` - Tesla client from `client/1`
  - `project_id` - Project ID or path (e.g., "1st8/planning_poker" or "42")
  - `issue_iid` - Issue internal ID (e.g., "123" for #123)
  - `attrs` - Map of attributes to update (supports: description, title, labels, etc.)

  ## Returns

  - `{:ok, issue}` where issue is the updated issue map
  - `{:error, reason}` on failure

  ## Example

      iex> client = Gitlab.client(token: "oauth-token")
      iex> Gitlab.update_issue(client, "1st8/planning_poker", "42", %{description: "Updated"})
      {:ok, %{"id" => 123, "iid" => 42, "description" => "Updated", ...}}
  """
  @impl PlanningPoker.IssueProvider
  def update_issue(client, project_id, issue_iid, attrs) do
    # URL-encode the project_id to handle paths like "1st8/planning_poker"
    encoded_project_id = URI.encode_www_form(project_id)
    path = "/api/v4/projects/#{encoded_project_id}/issues/#{issue_iid}"

    case Tesla.put(client, path, attrs) do
      {:ok, %{status: 401}} ->
        Logger.error("Unauthorized updating issue #{issue_iid} (token expired?)")
        {:error, :unauthorized}

      {:ok, env} ->
        issue = env.body

        if issue do
          # Convert REST API response to match GraphQL format
          enhanced_issue =
            issue
            |> normalize_rest_issue()
            |> Map.put(:base_url, System.get_env("GITLAB_SITE", "https://gitlab.com"))

          Logger.debug("Updated issue #{issue_iid} in project #{project_id}")
          {:ok, enhanced_issue}
        else
          {:error, :not_found}
        end

      {:error, reason} = error ->
        Logger.error("Failed to update issue #{issue_iid}: #{inspect(reason)}")
        error
    end
  end

  # GitLab returns activity entries and human comments through the same list:
  # "changed the description" and "assigned to @x" arrive as notes with
  # system: true and vastly outnumber the real ones. Internal notes are meant
  # for the team only, so they are dropped too. Oldest first.
  defp extract_comments(issue) do
    issue
    |> get_in(["notes", "nodes"])
    |> List.wrap()
    |> Enum.reject(&(&1["system"] || &1["internal"]))
    |> Enum.sort_by(& &1["createdAt"])
    |> Enum.map(
      &%{
        "id" => &1["id"],
        "body" => &1["body"],
        "author" => %{"name" => get_in(&1, ["author", "name"])},
        "createdAt" => &1["createdAt"]
      }
    )
  end

  # Every issue in a session carries the label it was selected by, so showing
  # it would only add noise to each one.
  defp extract_labels(issue) do
    planning_label = System.get_env("GITLAB_LABEL", "Backlog::Planning")

    issue
    |> get_in(["labels", "nodes"])
    |> List.wrap()
    |> Enum.reject(&(&1["title"] == planning_label))
  end

  # Work items share the numeric id of the issue they represent.
  defp work_item_id("gid://gitlab/Issue/" <> id), do: "gid://gitlab/WorkItem/" <> id
  defp work_item_id(issue_id), do: issue_id

  # Reads the "Priority" single-select custom field out of the work item widgets.
  # Returns nil when the instance has no custom fields, the field is not defined,
  # or it is defined but left unset on this issue.
  defp extract_priority(body) do
    body
    |> get_in(["data", "workItem", "widgets"])
    |> priority_from_widgets()
  end

  defp priority_from_widgets(widgets) do
    widgets
    |> List.wrap()
    |> Enum.flat_map(&(&1 |> Map.get("customFieldValues") |> List.wrap()))
    |> Enum.find(&(get_in(&1, ["customField", "name"]) == "Priority"))
    |> selected_option_value()
  end

  defp selected_option_value(nil), do: nil

  defp selected_option_value(field_value) do
    case field_value |> Map.get("selectedOptions") |> List.wrap() do
      [%{"value" => value} | _] -> value
      _ -> nil
    end
  end

  # Private helper to normalize REST API response to match GraphQL format
  defp normalize_rest_issue(issue) do
    %{
      "id" => "gid://gitlab/Issue/#{issue["id"]}",
      "iid" => to_string(issue["iid"]),
      "projectId" => issue["project_id"],
      "title" => issue["title"],
      "description" => issue["description"],
      "descriptionHtml" => issue["description_html"],
      "referencePath" => issue["references"]["full"],
      "webUrl" => issue["web_url"],
      "author" => %{"name" => get_in(issue, ["author", "name"])},
      "createdAt" => issue["created_at"]
    }
    |> maybe_add_epic(issue)
  end

  # Maps the numeric id of each listed work item to its priority, which is how
  # the issues in the same response find theirs.
  defp list_priorities(group_data) do
    group_data
    |> get_in(["workItems", "nodes"])
    |> List.wrap()
    |> Map.new(&{numeric_id(&1["id"]), priority_from_widgets(&1["widgets"])})
  end

  defp normalize_list_issue(issue, priorities) do
    %{
      "id" => issue["id"],
      "title" => issue["title"],
      "referencePath" => issue["referencePath"],
      "webUrl" => issue["webUrl"],
      "author" => %{"name" => get_in(issue, ["author", "name"])},
      "createdAt" => issue["createdAt"],
      # Excludes system notes, so it matches what the detail view lists.
      "commentCount" => issue["userNotesCount"],
      "priority" => Map.get(priorities, numeric_id(issue["id"]))
    }
  end

  defp numeric_id(global_id) when is_binary(global_id),
    do: global_id |> String.split("/") |> List.last()

  defp numeric_id(_), do: nil

  defp maybe_add_epic(result, issue) do
    case issue["epic"] do
      nil ->
        result

      epic ->
        Map.put(result, "epic", %{"title" => epic["title"], "reference" => epic["reference"]})
    end
  end
end
