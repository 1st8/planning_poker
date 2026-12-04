defmodule PlanningPokerWeb.PlanningSessionLive.IssueCommentsComponent do
  @moduledoc """
  Renders the issue's comments in a layout box of their own below the issue,
  each comment in its own card and always open.

  The provider has already dropped GitLab's system and internal notes, so every
  entry here was written by a person. Bodies are markdown and go through the
  same pipeline as the description, inside the same asset-proxy wrapper, so
  images and collapsible blocks behave identically.
  """
  use PlanningPokerWeb, :html

  alias PlanningPokerWeb.PlanningSessionLive.CollaborativeIssueEditorComponent

  attr :issue, :map, required: true

  def issue_comments(assigns) do
    assigns = assign(assigns, :comments, List.wrap(assigns.issue["comments"]))

    ~H"""
    <section :if={@comments != []} id="issue-comments">
      <.layout_box title={"Comments (#{length(@comments)})"}>
        <ol class="flex flex-col gap-4">
          <li
            :for={comment <- @comments}
            class="flex flex-col gap-2 rounded-box border border-base-300 bg-base-200 p-4"
          >
            <p class="text-sm text-base-content/70">
              <span class="font-medium text-base-content">
                {get_in(comment, ["author", "name"]) || "Unknown"}
              </span>
              <span :if={format_datetime(comment["createdAt"])}>
                · {format_datetime(comment["createdAt"])}
              </span>
            </p>
            <div
              class="collaborative-editor prose max-w-none"
              phx-hook="ProxyGitLabAssets"
              data-project-id={@issue["projectId"]}
              id={"comment-#{comment["id"]}"}
            >
              {Phoenix.HTML.raw(CollaborativeIssueEditorComponent.render_markdown(comment["body"]))}
            </div>
          </li>
        </ol>
      </.layout_box>
    </section>
    """
  end
end
