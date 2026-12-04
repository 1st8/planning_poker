defmodule PlanningPoker.PlanningSession do
  @behaviour :gen_statem

  alias PlanningPoker.{IssueProvider, Planning, IssueSection, TokenCredentials, TokenRefresh}
  alias PlanningPoker.MagicEstimation.NoteParser

  # lobby
  # voting
  # results
  # magic_estimation

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 500
    }
  end

  def start_link(opts) do
    {{:via, _, _} = name, opts} = Keyword.pop(opts, :name)
    {args, opts} = Keyword.pop(opts, :args)
    :gen_statem.start_link(name, __MODULE__, args, opts)
  end

  @impl :gen_statem
  def init(%{id: id, token: %TokenCredentials{} = token}) do
    require Logger

    Logger.info("""
    PlanningSession STARTING
    Session ID: #{inspect(id)}
    Process PID: #{inspect(self())}
    Parent PID: #{inspect(Process.get(:"$ancestors"))}
    Links: #{inspect(Process.info(self(), :links))}
    """)

    timer_ref = schedule_token_refresh(token)

    {:ok, :lobby,
     %{
       id: id,
       start: DateTime.utc_now(),
       options: [1, 2, 3, 5, 8, 13, 21, "?"] |> Enum.map(&to_string/1),
       issues: [],
       token: token,
       token_refresh_timer: timer_ref,
       mode: :magic_estimation,
       opened_issue_ids: MapSet.new(),
       most_recent_issue_id: nil,
       unestimated_issues: [],
       estimated_issues: [],
       magic_hints: %{}
     }}
  end

  # Backward compat: wrap plain token strings (mock, tests)
  def init(%{id: id, token: token}) when is_binary(token) do
    init(%{id: id, token: TokenCredentials.from_string(token)})
  end

  @impl :gen_statem
  def callback_mode, do: [:handle_event_function, :state_enter]

  @impl :gen_statem
  def terminate(reason, state, data) do
    require Logger

    log_level =
      case reason do
        {:shutdown, :closed} -> :warning
        :normal -> :info
        :shutdown -> :info
        {:shutdown, _} -> :warning
        _ -> :error
      end

    Logger.log(log_level, """
    PlanningSession TERMINATED
    Session ID: #{inspect(data.id)}
    Process PID: #{inspect(self())}
    State: #{inspect(state)}
    Reason: #{inspect(reason)}
    Links at termination: #{inspect(Process.info(self(), :links))}
    Data keys: #{inspect(Map.keys(data))}
    Has current_issue: #{inspect(Map.has_key?(data, :current_issue))}
    Has fetch_issues_ref: #{inspect(Map.has_key?(data, :fetch_issues_ref))}
    Has fetch_issue_ref: #{inspect(Map.has_key?(data, :fetch_issue_ref))}
    """)

    :ok
  end

  @impl :gen_statem
  def handle_event(:enter, _event, :lobby, data) do
    {:next_state, :lobby, data |> fetch_issues}
  end

  def handle_event(:enter, _, _state, data) do
    {:keep_state, data}
  end

  def handle_event({:call, from}, {:start_voting, issue_id}, :lobby, data) do
    current_issue =
      data.issues
      |> Enum.find(fn el -> el["id"] == issue_id end)

    data =
      data
      |> Map.put(:current_issue, current_issue)
      |> fetch_current_issue
      |> Map.put(:voting_started_at, DateTime.utc_now())
      |> Map.put(
        :most_recent_issue_id,
        if(MapSet.member?(data.opened_issue_ids, issue_id), do: nil, else: issue_id)
      )
      |> Map.put(:opened_issue_ids, MapSet.put(data.opened_issue_ids, issue_id))

    broadcast_state_change(:voting, data)

    {:next_state, :voting, data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :finish_voting, :voting, data) do
    Planning.clear_readiness(data.id)

    broadcast_state_change(:results, data)
    {:next_state, :results, data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :back_to_lobby, :voting, data) do
    Planning.clear_readiness(data.id)

    broadcast_state_change(:lobby, data)
    {:next_state, :lobby, data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :save_and_back_to_lobby, :voting, data) do
    Planning.clear_readiness(data.id)

    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        # Check if issue has modifications
        has_modifications = IssueSection.has_modifications?(issue["sections"] || [])

        if has_modifications do
          # TODO: Potential race condition - concurrent edits can occur during save operation.
          # Consider adding a "saving" state or locking all sections during save to prevent
          # modifications while the async update is in progress.
          # See: https://github.com/1st8/planning_poker/issues/XX

          # Start async update task
          new_data = update_current_issue(data)
          broadcast_state_change(:voting, new_data)
          {:keep_state, new_data, [{:reply, from, :ok}]}
        else
          # No modifications, just go back to lobby
          broadcast_state_change(:lobby, data)
          {:next_state, :lobby, data, [{:reply, from, :ok}]}
        end
    end
  end

  def handle_event({:call, from}, :start_magic_estimation, :lobby, data) do
    # Create story point markers for the options
    markers =
      data.options
      # Exclude the "?" option
      |> Enum.filter(fn val -> val != "?" end)
      # Convert to integers
      |> Enum.map(fn str ->
        {num, _} = Integer.parse(str)
        num
      end)
      # Sort numerically
      |> Enum.sort()
      |> Enum.map(fn value ->
        %{
          "id" => "marker/#{value}",
          "type" => "marker",
          "value" => Integer.to_string(value),
          "title" => "#{value} Story Points"
        }
      end)

    # Get current participants and create shuffled turn order
    participants = Planning.get_participants!(data.id)
    turn_order = participants |> Enum.map(& &1.id) |> Enum.shuffle()

    data =
      %{
        data
        | unestimated_issues: data.issues ++ markers,
          # Add markers to the estimated column initially
          estimated_issues: []
      }
      |> Map.put(:turn_order, turn_order)
      |> Map.put(:current_turn_index, 0)
      |> Map.put(:current_turn_moves, [])
      |> Map.put(:previous_turn_moves, [])
      # Hints are collected on-demand via request_magic_hints once magic is
      # activated, so each new round starts fresh.
      |> Map.put(:magic_hints, %{})
      |> Map.put(:magic_enabled, false)
      |> Map.put(:magic_applied, MapSet.new())

    broadcast_state_change(:magic_estimation, data)
    {:next_state, :magic_estimation, data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :complete_estimation, :magic_estimation, data) do
    require Logger

    # Calculate weights from the estimated issues positions
    weight_map = calculate_weights_from_positions(data.estimated_issues)

    Logger.info("""
    Complete estimation called
    Estimated issues count: #{length(data.estimated_issues)}
    Weight map: #{inspect(weight_map)}
    Weight map size: #{map_size(weight_map)}
    """)

    # If there are no weights to update, just transition to lobby
    if map_size(weight_map) == 0 do
      Logger.info("No weights to update, transitioning to lobby")
      broadcast_state_change(:lobby, data)
      {:next_state, :lobby, data, [{:reply, from, :ok}]}
    else
      Logger.info("Starting weight updates for #{map_size(weight_map)} issues")
      # Start async weight updates
      new_data = update_issue_weights(data, weight_map)

      # Broadcast the updating state with progress
      broadcast_state_change(:magic_estimation, new_data)

      # Stay in magic_estimation state until updates complete
      {:keep_state, new_data, [{:reply, from, :ok}]}
    end
  end

  def handle_event(
        {:call, from},
        {:update_issue_position, issue_id, from_list, to_list, new_index},
        :magic_estimation,
        data
      ) do
    {issue, source_list, target_list} =
      case {from_list, to_list} do
        {"unestimated-issues", "estimated-issues"} ->
          issue = Enum.find(data.unestimated_issues, fn issue -> issue["id"] == issue_id end)
          {issue, :unestimated_issues, :estimated_issues}

        {"estimated-issues", "unestimated-issues"} ->
          issue = Enum.find(data.estimated_issues, fn issue -> issue["id"] == issue_id end)
          {issue, :estimated_issues, :unestimated_issues}

        {"estimated-issues", "estimated-issues"} ->
          issue = Enum.find(data.estimated_issues, fn issue -> issue["id"] == issue_id end)
          {issue, :estimated_issues, :estimated_issues}

        {"unestimated-issues", "unestimated-issues"} ->
          issue = Enum.find(data.unestimated_issues, fn issue -> issue["id"] == issue_id end)
          {issue, :unestimated_issues, :unestimated_issues}
      end

    # Remove the issue from the source list
    updated_source =
      data[source_list]
      |> Enum.filter(fn i -> i["id"] != issue_id end)

    # Add the issue to the target list at the specified position
    {before_items, after_items} =
      data[target_list]
      |> Enum.filter(fn i -> i["id"] != issue_id end)
      |> Enum.split(new_index)

    updated_target = before_items ++ [issue] ++ after_items

    # Track this move in current_turn_moves (only for non-marker items)
    current_turn_moves =
      if issue["type"] != "marker" do
        [issue_id | Map.get(data, :current_turn_moves, [])] |> Enum.uniq()
      else
        Map.get(data, :current_turn_moves, [])
      end

    # Manual drag overrides any prior magic placement for this issue.
    magic_applied =
      data
      |> Map.get(:magic_applied, MapSet.new())
      |> MapSet.delete(issue_id)

    # Update both lists in the state data
    updated_data =
      data
      |> Map.put(source_list, updated_source)
      |> Map.put(target_list, updated_target)
      |> Map.put(:current_turn_moves, current_turn_moves)
      |> Map.put(:magic_applied, magic_applied)

    broadcast_state_change(:magic_estimation, updated_data)
    {:keep_state, updated_data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, {:toggle_magic, bool}, :magic_estimation, data)
      when is_boolean(bool) do
    updated_data = Map.put(data, :magic_enabled, bool)
    broadcast_state_change(:magic_estimation, updated_data)
    {:keep_state, updated_data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, {:apply_magic, issue_id}, :magic_estimation, data) do
    cond do
      not Map.get(data, :magic_enabled, false) ->
        {:keep_state, data, [{:reply, from, {:error, :magic_disabled}}]}

      MapSet.member?(Map.get(data, :magic_applied, MapSet.new()), issue_id) ->
        {:keep_state, data, [{:reply, from, {:error, :already_placed}}]}

      Enum.any?(data.estimated_issues, fn i -> i["id"] == issue_id end) ->
        {:keep_state, data, [{:reply, from, {:error, :already_placed}}]}

      true ->
        consensus = compute_magic_consensus(data)

        case Map.get(consensus, issue_id) do
          %{status: :ready, target_marker: target} ->
            updated_data = apply_magic_placement(data, issue_id, target)
            broadcast_state_change(:magic_estimation, updated_data)
            {:keep_state, updated_data, [{:reply, from, :ok}]}

          _ ->
            {:keep_state, data, [{:reply, from, {:error, :not_ready}}]}
        end
    end
  end

  def handle_event({:call, from}, :apply_all_magic, :magic_estimation, data) do
    if not Map.get(data, :magic_enabled, false) do
      {:keep_state, data, [{:reply, from, {:error, :magic_disabled}}]}
    else
      applied_set = Map.get(data, :magic_applied, MapSet.new())

      ready_placements =
        data
        |> compute_magic_consensus()
        |> Enum.flat_map(fn
          {issue_id, %{status: :ready, target_marker: target}} ->
            cond do
              MapSet.member?(applied_set, issue_id) -> []
              Enum.any?(data.estimated_issues, fn i -> i["id"] == issue_id end) -> []
              true -> [{issue_id, target}]
            end

          _ ->
            []
        end)

      {updated_data, count} =
        Enum.reduce(ready_placements, {data, 0}, fn {issue_id, target}, {acc, n} ->
          {apply_magic_placement(acc, issue_id, target), n + 1}
        end)

      if count > 0 do
        broadcast_state_change(:magic_estimation, updated_data)
      end

      {:keep_state, updated_data, [{:reply, from, {:ok, count}}]}
    end
  end

  def handle_event({:call, from}, :end_turn, :magic_estimation, data) do
    turn_order = Map.get(data, :turn_order, [])
    current_index = Map.get(data, :current_turn_index, 0)
    current_moves = Map.get(data, :current_turn_moves, [])

    # Calculate next index (wrap around)
    next_index =
      if length(turn_order) > 0 do
        rem(current_index + 1, length(turn_order))
      else
        0
      end

    updated_data =
      data
      |> Map.put(:current_turn_index, next_index)
      |> Map.put(:previous_turn_moves, current_moves)
      |> Map.put(:current_turn_moves, [])

    broadcast_state_change(:magic_estimation, updated_data)
    {:keep_state, updated_data, [{:reply, from, :ok}]}
  end

  def handle_event(
        {:call, from},
        {:sync_turn_order, participant_ids},
        :magic_estimation,
        data
      ) do
    turn_order = Map.get(data, :turn_order, [])
    current_index = Map.get(data, :current_turn_index, 0)

    # Get current active participant ID before filtering
    current_participant_id =
      if length(turn_order) > 0 do
        Enum.at(turn_order, current_index)
      else
        nil
      end

    # Filter turn_order to only include participants still present
    updated_turn_order = Enum.filter(turn_order, fn id -> id in participant_ids end)

    # Add new participants that weren't in the original turn order
    new_participants = Enum.filter(participant_ids, fn id -> id not in turn_order end)
    updated_turn_order = updated_turn_order ++ new_participants

    # Adjust index if the current participant left
    new_index =
      cond do
        # No participants left
        length(updated_turn_order) == 0 ->
          0

        # Current participant is still in the list - find their new index
        current_participant_id in updated_turn_order ->
          Enum.find_index(updated_turn_order, fn id -> id == current_participant_id end)

        # Current participant left - keep same index but wrap if needed
        true ->
          rem(current_index, max(length(updated_turn_order), 1))
      end

    pruned_hints = Map.take(Map.get(data, :magic_hints, %{}), participant_ids)

    updated_data =
      data
      |> Map.put(:turn_order, updated_turn_order)
      |> Map.put(:current_turn_index, new_index)
      |> Map.put(:magic_hints, pruned_hints)

    broadcast_state_change(:magic_estimation, updated_data)
    {:keep_state, updated_data, [{:reply, from, :ok}]}
  end

  def handle_event(
        {:call, from},
        {:update_magic_hints, participant_id, hints},
        :magic_estimation,
        data
      )
      when is_map(hints) do
    # `participant_id` is whatever the LV layer pulled out of the participant
    # struct — string for Mock, integer for GitLab (auth.uid is the numeric
    # GitLab user id). We use it as a map key against turn_order entries
    # produced from the same source, so no binary coercion is needed.
    # Hook sends full state — replace the inner map for this participant.
    parsed =
      hints
      |> Enum.reduce(%{}, fn {issue_id, entry}, acc ->
        raw_head =
          case entry do
            %{"raw_head" => rh} when is_binary(rh) -> rh
            %{raw_head: rh} when is_binary(rh) -> rh
            _ -> ""
          end

        value =
          case NoteParser.parse(raw_head) do
            {:ok, num} -> %{value: num}
            :abstain -> :abstain
            :unparseable -> :unparseable
          end

        Map.put(acc, issue_id, value)
      end)

    updated_hints = Map.put(data.magic_hints, participant_id, parsed)
    updated_data = Map.put(data, :magic_hints, updated_hints)

    broadcast_state_change(:magic_estimation, updated_data)
    {:keep_state, updated_data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :commit_results, :results, data) do
    broadcast_state_change(:lobby, data)
    {:next_state, :lobby, data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :refresh_issues, _state, data) do
    data = data |> fetch_issues
    broadcast_state_change(:lobby, data)
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, :get_state, state, data) do
    {:keep_state, data, [{:reply, from, to_payload(state, data)}]}
  end

  def handle_event({:call, from}, :list_issues, _state, data) do
    {:keep_state, data, [{:reply, from, data[:issues]}]}
  end

  def handle_event({:call, from}, {:change_mode, new_mode}, :lobby, data) do
    data = Map.put(data, :mode, new_mode)
    broadcast_state_change(:lobby, data)
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  # Section editing events (available in voting state)
  def handle_event({:call, from}, {:lock_section, section_id, user_id}, :voting, data) do
    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        user = get_user_from_presence(data.id, user_id)

        case IssueSection.lock_section(issue["sections"], section_id, user) do
          {:ok, updated_sections} ->
            updated_issue = Map.put(issue, "sections", updated_sections)
            new_data = Map.put(data, :current_issue, updated_issue)
            broadcast_state_change(:voting, new_data)
            {:keep_state, new_data, [{:reply, from, :ok}]}

          {:error, reason} ->
            {:keep_state, data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, {:unlock_section, section_id, user_id}, :voting, data) do
    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        case IssueSection.unlock_section(issue["sections"], section_id, user_id) do
          {:ok, updated_sections} ->
            updated_issue = Map.put(issue, "sections", updated_sections)
            new_data = Map.put(data, :current_issue, updated_issue)
            broadcast_state_change(:voting, new_data)
            {:keep_state, new_data, [{:reply, from, :ok}]}

          {:error, reason} ->
            {:keep_state, data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, {:cancel_section_edit, section_id, user_id}, :voting, data) do
    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        case IssueSection.cancel_section_edit(issue["sections"], section_id, user_id) do
          {:ok, updated_sections} ->
            updated_issue = Map.put(issue, "sections", updated_sections)
            new_data = Map.put(data, :current_issue, updated_issue)
            broadcast_state_change(:voting, new_data)
            {:keep_state, new_data, [{:reply, from, :ok}]}

          {:error, reason} ->
            {:keep_state, data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event(
        {:call, from},
        {:update_section_content, section_id, content, user_id},
        :voting,
        data
      ) do
    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        case IssueSection.update_section_content(issue["sections"], section_id, content, user_id) do
          {:ok, updated_sections} ->
            updated_issue = Map.put(issue, "sections", updated_sections)
            new_data = Map.put(data, :current_issue, updated_issue)
            broadcast_state_change(:voting, new_data)
            {:keep_state, new_data, [{:reply, from, :ok}]}

          {:error, reason} ->
            {:keep_state, data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, {:delete_section, section_id, user_id}, :voting, data) do
    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        case IssueSection.mark_section_deleted(issue["sections"], section_id, user_id) do
          {:ok, updated_sections} ->
            updated_issue = Map.put(issue, "sections", updated_sections)
            new_data = Map.put(data, :current_issue, updated_issue)
            broadcast_state_change(:voting, new_data)
            {:keep_state, new_data, [{:reply, from, :ok}]}

          {:error, reason} ->
            {:keep_state, data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, {:restore_section, section_id}, :voting, data) do
    case data.current_issue do
      nil ->
        {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}

      issue ->
        case IssueSection.restore_section(issue["sections"], section_id) do
          {:ok, updated_sections} ->
            updated_issue = Map.put(issue, "sections", updated_sections)
            new_data = Map.put(data, :current_issue, updated_issue)
            broadcast_state_change(:voting, new_data)
            {:keep_state, new_data, [{:reply, from, :ok}]}

          {:error, reason} ->
            {:keep_state, data, [{:reply, from, {:error, reason}}]}
        end
    end
  end

  def handle_event({:call, from}, :save_and_back_to_lobby, _state, data)
      when not is_map_key(data, :current_issue) do
    {:keep_state, data, [{:reply, from, {:error, :no_current_issue}}]}
  end

  # Token refresh: accept fresher token from reconnecting LiveViews
  def handle_event(
        {:call, from},
        {:update_token, %TokenCredentials{} = new_token},
        _state,
        data
      ) do
    updated_data =
      if TokenCredentials.expires_soon?(data.token) and
           not TokenCredentials.expires_soon?(new_token) do
        require Logger
        Logger.info("PlanningSession #{data.id}: accepting fresher token from LiveView")

        if data[:token_refresh_timer], do: Process.cancel_timer(data.token_refresh_timer)
        timer_ref = schedule_token_refresh(new_token)

        %{data | token: new_token, token_refresh_timer: timer_ref}
      else
        data
      end

    {:keep_state, updated_data, [{:reply, from, :ok}]}
  end

  # Backward compat: ignore plain string tokens from old sessions
  def handle_event({:call, from}, {:update_token, _token}, _state, data) do
    {:keep_state, data, [{:reply, from, :ok}]}
  end

  # Manual (user-triggered) token refresh — synchronously triggers the async refresh
  # and replies with :ok/:noop/{:error, reason}. Actual token replacement happens
  # when the async task completes via the existing info handlers.
  def handle_event({:call, from}, :refresh_token_now, _state, data) do
    require Logger

    cond do
      Map.has_key?(data, :token_refresh_ref) ->
        Logger.debug("PlanningSession #{data.id}: manual refresh ignored (already in progress)")
        {:keep_state, data, [{:reply, from, :in_progress}]}

      not TokenCredentials.refreshable?(data.token) ->
        {:keep_state, data, [{:reply, from, {:error, :not_refreshable}}]}

      true ->
        Logger.info("PlanningSession #{data.id}: manual token refresh triggered")

        # Cancel the scheduled refresh — we're doing it now.
        if data[:token_refresh_timer], do: Process.cancel_timer(data.token_refresh_timer)

        task =
          Task.Supervisor.async_nolink(PlanningPoker.TaskSupervisor, fn ->
            TokenRefresh.refresh(data.token)
          end)

        new_data =
          data
          |> Map.put(:token_refresh_ref, task.ref)
          |> Map.delete(:token_refresh_timer)

        {:keep_state, new_data, [{:reply, from, :ok}]}
    end
  end

  # Return the current token info for display in the UI without exposing the token itself.
  def handle_event({:call, from}, :get_token_info, _state, data) do
    {:keep_state, data, [{:reply, from, token_info(data)}]}
  end

  # Synchronous "force refresh" requested by a worker after a 401 response.
  # Forces a refresh regardless of expiry (server and client clocks can disagree).
  def handle_event({:call, from}, {:force_refresh, stale_token}, _state, data) do
    require Logger

    cond do
      # Someone else already refreshed — return the current token
      data[:token] != stale_token and is_map_key(data, :token) ->
        {:keep_state, data, [{:reply, from, {:ok, data.token}}]}

      not TokenCredentials.refreshable?(data.token) ->
        {:keep_state, data, [{:reply, from, {:error, :not_refreshable}}]}

      true ->
        Logger.info("PlanningSession #{data.id}: force refresh after 401")

        case TokenRefresh.refresh(data.token) do
          {:ok, %TokenCredentials{} = new_creds} ->
            if data[:token_refresh_timer], do: Process.cancel_timer(data.token_refresh_timer)
            timer_ref = schedule_token_refresh(new_creds)

            new_data =
              data
              |> Map.put(:token, new_creds)
              |> Map.put(:token_refresh_timer, timer_ref)

            Phoenix.PubSub.broadcast(
              PlanningPoker.PubSub,
              Planning.planning_session_topic(data.id),
              {:token_refreshed, token_info(new_data)}
            )

            {:keep_state, new_data, [{:reply, from, {:ok, new_creds}}]}

          {:error, reason} = err ->
            Logger.warning("PlanningSession #{data.id}: force refresh failed: #{inspect(reason)}")

            if reason in [:token_revoked, :no_refresh_token] do
              Phoenix.PubSub.broadcast(
                PlanningPoker.PubSub,
                Planning.planning_session_topic(data.id),
                {:token_expired, :refresh_failed}
              )
            end

            {:keep_state, data, [{:reply, from, err}]}
        end
    end
  end

  # Synchronous "ensure fresh token" used by worker tasks that hit a 401.
  # Serializes all refresh attempts through the gen_statem so concurrent save
  # tasks can never race and produce two different tokens.
  # Returns `{:ok, %TokenCredentials{}}` with the (possibly refreshed) token, or
  # `{:error, reason}` if the token cannot be refreshed.
  def handle_event({:call, from}, :ensure_fresh_token, _state, data) do
    require Logger

    cond do
      # Mock / no-expiry tokens: nothing to do
      not is_map_key(data, :token) ->
        {:keep_state, data, [{:reply, from, {:error, :no_token}}]}

      not TokenCredentials.refreshable?(data.token) ->
        # Non-refreshable (mock tokens or missing refresh_token)
        {:keep_state, data, [{:reply, from, {:ok, data.token}}]}

      # Token is still fresh enough — return as-is
      not TokenCredentials.expires_soon?(data.token, 60) ->
        {:keep_state, data, [{:reply, from, {:ok, data.token}}]}

      true ->
        Logger.info("PlanningSession #{data.id}: forcing synchronous token refresh on demand")

        case TokenRefresh.refresh(data.token) do
          {:ok, %TokenCredentials{} = new_creds} ->
            if data[:token_refresh_timer], do: Process.cancel_timer(data.token_refresh_timer)
            timer_ref = schedule_token_refresh(new_creds)

            new_data =
              data
              |> Map.put(:token, new_creds)
              |> Map.put(:token_refresh_timer, timer_ref)

            Phoenix.PubSub.broadcast(
              PlanningPoker.PubSub,
              Planning.planning_session_topic(data.id),
              {:token_refreshed, token_info(new_data)}
            )

            {:keep_state, new_data, [{:reply, from, {:ok, new_creds}}]}

          {:error, reason} = err ->
            Logger.warning(
              "PlanningSession #{data.id}: on-demand refresh failed: #{inspect(reason)}"
            )

            if reason in [:token_revoked, :no_refresh_token] do
              Phoenix.PubSub.broadcast(
                PlanningPoker.PubSub,
                Planning.planning_session_topic(data.id),
                {:token_expired, :refresh_failed}
              )
            end

            {:keep_state, data, [{:reply, from, err}]}
        end
    end
  end

  def handle_event({:call, from}, _event, _content, data) do
    {:keep_state, data, [{:reply, from, {:error, "invalid transition"}}]}
  end

  def handle_event(
        :info,
        {fetch_issues_ref, result},
        state,
        %{fetch_issues_ref: fetch_issues_ref} = data
      ) do
    Process.demonitor(fetch_issues_ref, [:flush])

    new_data = data |> Map.delete(:fetch_issues_ref) |> Map.put(:issues, result)
    broadcast_state_change(state, new_data)

    {:keep_state, new_data}
  end

  def handle_event(
        :info,
        {fetch_issue_ref, result},
        state,
        %{fetch_issue_ref: fetch_issue_ref} = data
      ) do
    Process.demonitor(fetch_issue_ref, [:flush])

    new_data =
      case {data.current_issue, result} do
        {nil, _} ->
          data

        {_, nil} ->
          data

        {_, issue} ->
          # Parse description into editable sections
          sections = IssueSection.parse_into_sections(issue["description"])
          updated_issue = Map.put(issue, "sections", sections)
          data |> Map.put(:current_issue, updated_issue)
      end
      |> Map.delete(:fetch_issue_ref)

    broadcast_state_change(state, new_data)

    {:keep_state, new_data}
  end

  def handle_event(
        :info,
        {update_issue_ref, result},
        :voting,
        %{update_issue_ref: update_issue_ref} = data
      ) do
    Process.demonitor(update_issue_ref, [:flush])

    new_data = data |> Map.delete(:update_issue_ref)

    case result do
      {:ok, updated_issue} ->
        # Parse description into editable sections with original_content set
        sections = IssueSection.parse_into_sections(updated_issue["description"])
        refreshed_issue = Map.put(updated_issue, "sections", sections)
        final_data = Map.put(new_data, :current_issue, refreshed_issue)

        # Transition to lobby after successful save
        broadcast_state_change(:lobby, final_data)
        {:next_state, :lobby, final_data}

      {:error, _reason} ->
        # Stay in voting state on error, broadcast the error state
        broadcast_state_change(:voting, new_data)
        {:keep_state, new_data}
    end
  end

  # Handle weight update task completion
  def handle_event(
        :info,
        {task_ref, {issue_id, result}},
        :magic_estimation,
        %{weight_update_tasks: tasks} = data
      ) do
    # Check if this is one of our weight update tasks
    if task_ref in tasks do
      Process.demonitor(task_ref, [:flush])

      # Update progress
      completed = data.weight_update_completed + 1
      total = data.weight_update_total

      # Track failures
      failures =
        case result do
          {:ok, _} -> data.weight_update_failures
          {:error, reason} -> [{issue_id, reason} | data.weight_update_failures]
        end

      new_data =
        data
        |> Map.put(:weight_update_completed, completed)
        |> Map.put(:weight_update_failures, failures)

      # Check if all tasks are complete
      if completed >= total do
        # All tasks done, clean up and transition to lobby
        final_data =
          new_data
          |> Map.delete(:weight_update_tasks)
          |> Map.delete(:weight_update_total)
          |> Map.delete(:weight_update_completed)
          |> Map.delete(:weight_update_failures)

        # Broadcast the failures if any
        if length(failures) > 0 do
          Phoenix.PubSub.broadcast(
            PlanningPoker.PubSub,
            Planning.planning_session_topic(data.id),
            {:weight_update_errors, failures}
          )
        end

        broadcast_state_change(:lobby, final_data)
        {:next_state, :lobby, final_data}
      else
        # Still waiting for more tasks, broadcast progress
        broadcast_state_change(:magic_estimation, new_data)
        {:keep_state, new_data}
      end
    else
      # Not a weight update task, ignore
      {:keep_state, data}
    end
  end

  # Token refresh timer fired
  def handle_event(:info, :refresh_token, _state, data) do
    require Logger

    cond do
      # Already refreshing - skip
      Map.has_key?(data, :token_refresh_ref) ->
        Logger.debug("PlanningSession #{data.id}: refresh already in progress, skipping")
        {:keep_state, data}

      TokenCredentials.refreshable?(data.token) ->
        Logger.info("PlanningSession #{data.id}: refreshing token")

        task =
          Task.Supervisor.async_nolink(PlanningPoker.TaskSupervisor, fn ->
            TokenRefresh.refresh(data.token)
          end)

        {:keep_state, Map.put(data, :token_refresh_ref, task.ref)}

      true ->
        Logger.warning("PlanningSession #{data.id}: token not refreshable, skipping")
        {:keep_state, data}
    end
  end

  # Token refresh task succeeded
  def handle_event(
        :info,
        {ref, {:ok, %TokenCredentials{} = new_creds}},
        state,
        %{token_refresh_ref: ref} = data
      ) do
    require Logger
    Process.demonitor(ref, [:flush])
    Logger.info("PlanningSession #{data.id}: token refreshed successfully")

    timer_ref = schedule_token_refresh(new_creds)

    new_data =
      data
      |> Map.delete(:token_refresh_ref)
      |> Map.put(:token, new_creds)
      |> Map.put(:token_refresh_timer, timer_ref)

    Phoenix.PubSub.broadcast(
      PlanningPoker.PubSub,
      Planning.planning_session_topic(data.id),
      {:token_refreshed, token_info(new_data)}
    )

    broadcast_state_change(state, new_data)

    {:keep_state, new_data}
  end

  # Token refresh failed: unrecoverable (token revoked or no refresh token)
  def handle_event(
        :info,
        {ref, {:error, reason}},
        _state,
        %{token_refresh_ref: ref} = data
      )
      when reason in [:token_revoked, :no_refresh_token] do
    require Logger
    Process.demonitor(ref, [:flush])
    Logger.error("PlanningSession #{data.id}: token refresh failed permanently: #{reason}")

    Phoenix.PubSub.broadcast(
      PlanningPoker.PubSub,
      Planning.planning_session_topic(data.id),
      {:token_expired, :refresh_failed}
    )

    {:keep_state, Map.delete(data, :token_refresh_ref)}
  end

  # Token refresh failed: transient error (retry in 30s)
  def handle_event(:info, {ref, {:error, reason}}, _state, %{token_refresh_ref: ref} = data) do
    require Logger
    Process.demonitor(ref, [:flush])

    Logger.warning(
      "PlanningSession #{data.id}: token refresh failed (#{inspect(reason)}), retrying in 30s"
    )

    timer_ref = Process.send_after(self(), :refresh_token, 30_000)

    new_data =
      data
      |> Map.delete(:token_refresh_ref)
      |> Map.put(:token_refresh_timer, timer_ref)

    Phoenix.PubSub.broadcast(
      PlanningPoker.PubSub,
      Planning.planning_session_topic(data.id),
      {:token_refresh_failed, :transient}
    )

    {:keep_state, new_data}
  end

  # Handle task crashes/failures (from async_nolink tasks)
  def handle_event(:info, {:DOWN, ref, :process, _pid, reason}, state, data) do
    require Logger

    cond do
      # token refresh task crashed
      Map.get(data, :token_refresh_ref) == ref ->
        Logger.warning("""
        token_refresh task crashed in PlanningSession
        Session ID: #{inspect(data.id)}
        Reason: #{inspect(reason)}
        """)

        timer_ref = Process.send_after(self(), :refresh_token, 30_000)

        {:keep_state,
         data
         |> Map.delete(:token_refresh_ref)
         |> Map.put(:token_refresh_timer, timer_ref)}

      # fetch_issues task failed
      Map.get(data, :fetch_issues_ref) == ref ->
        Logger.error("""
        fetch_issues task failed in PlanningSession
        Session ID: #{inspect(data.id)}
        State: #{inspect(state)}
        Reason: #{inspect(reason)}
        """)

        new_data = data |> Map.delete(:fetch_issues_ref)
        broadcast_state_change(state, new_data)
        {:keep_state, new_data}

      # fetch_issue task failed
      Map.get(data, :fetch_issue_ref) == ref ->
        Logger.error("""
        fetch_issue task failed in PlanningSession
        Session ID: #{inspect(data.id)}
        State: #{inspect(state)}
        Reason: #{inspect(reason)}
        """)

        new_data = data |> Map.delete(:fetch_issue_ref)
        broadcast_state_change(state, new_data)
        {:keep_state, new_data}

      # update_issue task failed
      Map.get(data, :update_issue_ref) == ref ->
        Logger.error("""
        update_issue task failed in PlanningSession
        Session ID: #{inspect(data.id)}
        State: #{inspect(state)}
        Reason: #{inspect(reason)}
        """)

        new_data = data |> Map.delete(:update_issue_ref)
        broadcast_state_change(state, new_data)
        {:keep_state, new_data}

      # weight_update task failed
      ref in Map.get(data, :weight_update_tasks, []) ->
        Logger.error("""
        weight_update task failed in PlanningSession
        Session ID: #{inspect(data.id)}
        State: #{inspect(state)}
        Reason: #{inspect(reason)}
        """)

        # Treat this as a failed update
        completed = data.weight_update_completed + 1
        total = data.weight_update_total

        # Add to failures (we don't have issue_id here, so use ref)
        failures = [{ref, reason} | data.weight_update_failures]

        new_data =
          data
          |> Map.put(:weight_update_completed, completed)
          |> Map.put(:weight_update_failures, failures)

        # Check if all tasks are complete
        if completed >= total do
          # All tasks done, clean up and transition to lobby
          final_data =
            new_data
            |> Map.delete(:weight_update_tasks)
            |> Map.delete(:weight_update_total)
            |> Map.delete(:weight_update_completed)
            |> Map.delete(:weight_update_failures)

          # Broadcast the failures
          Phoenix.PubSub.broadcast(
            PlanningPoker.PubSub,
            Planning.planning_session_topic(data.id),
            {:weight_update_errors, failures}
          )

          broadcast_state_change(:lobby, final_data)
          {:next_state, :lobby, final_data}
        else
          # Still waiting for more tasks, broadcast progress
          broadcast_state_change(state, new_data)
          {:keep_state, new_data}
        end

      # Unknown DOWN message
      true ->
        Logger.warning("""
        Unknown DOWN message in PlanningSession
        Session ID: #{inspect(data.id)}
        State: #{inspect(state)}
        Ref: #{inspect(ref)}
        Reason: #{inspect(reason)}
        """)

        {:keep_state, data}
    end
  end

  # Catch-all for unhandled info messages to prevent crashes
  def handle_event(:info, msg, state, data) do
    require Logger

    Logger.warning("""
    Unhandled info message in PlanningSession
    Session ID: #{inspect(data.id)}
    State: #{inspect(state)}
    Message: #{inspect(msg)}
    """)

    {:keep_state, data}
  end

  defp get_user_from_presence(session_id, user_id) do
    session_id
    |> Planning.get_participants!()
    |> Enum.find(fn p ->
      (Map.get(p, :id) || Map.get(p, "id")) == user_id
    end)
    |> case do
      nil ->
        %{"id" => user_id, "name" => "Unknown", "email" => ""}

      user ->
        %{
          "id" => Map.get(user, :id) || Map.get(user, "id"),
          "name" => Map.get(user, :name) || Map.get(user, "name") || "Unknown",
          "email" => Map.get(user, :email) || Map.get(user, "email") || ""
        }
    end
  end

  defp to_payload(state, data) do
    issue_modified =
      case data[:current_issue] do
        nil -> false
        issue -> IssueSection.has_modifications?(issue["sections"] || [])
      end

    data
    |> Map.drop([
      :token,
      :token_refresh_ref,
      :token_refresh_timer,
      :fetch_issues_ref,
      :fetch_issue_ref,
      :update_issue_ref,
      :weight_update_tasks,
      :weight_update_failures,
      :current_turn_moves,
      :magic_hints
    ])
    |> Map.merge(%{
      state: state,
      fetching: Map.has_key?(data, :fetch_issues_ref),
      issue_modified: issue_modified,
      updating_weights: Map.has_key?(data, :weight_update_tasks),
      token_info: token_info(data),
      magic: magic_payload(data),
      current_issue:
        case data[:current_issue] do
          nil ->
            nil

          issue ->
            Map.merge(issue, %{
              fetching: Map.has_key?(data, :fetch_issue_ref),
              saving: Map.has_key?(data, :update_issue_ref)
            })
        end
    })
  end

  # Builds the `:magic` payload map — advisory consensus data for the UI.
  # Returns a stable shape regardless of whether magic-estimation has ever
  # been entered, so clients don't have to special-case `nil`.
  defp magic_payload(data) do
    applied = Map.get(data, :magic_applied, MapSet.new())
    consensus = compute_magic_consensus(data)
    total_unestimated = data |> non_marker_unestimated_issues() |> length()

    n_ready =
      Enum.count(consensus, fn {_id, entry} -> Map.get(entry, :status) == :ready end)

    %{
      enabled: Map.get(data, :magic_enabled, false),
      consensus: consensus,
      applied: MapSet.to_list(applied),
      progress: %{
        ready: n_ready,
        applied: MapSet.size(applied),
        total_unestimated: total_unestimated
      }
    }
  end

  # Walks `turn_order` for every non-marker issue still in the unestimated
  # column and builds a `%{issue_id => consensus_entry}` map.
  #
  # Each entry is either:
  #   * `%{status: :ready, value: float, target_marker: number, agreeing, total}`
  #     when more than half of the participants submitted a parseable
  #     `{:ok, value}` hint; the mean is taken over those hints only
  #   * `%{status: :pending, agreeing: count_of_ok, total: n_participants}`
  #     otherwise. Missing, abstained (`?`) and unparseable hints all count
  #     as "no value".
  #
  # A strict majority rather than unanimity, so one person who does not get
  # round to a hint does not hold the whole board up.
  defp compute_magic_consensus(data) do
    turn_order = Map.get(data, :turn_order, [])
    total = length(turn_order)
    hints = Map.get(data, :magic_hints, %{})
    markers = options_as_markers(Map.get(data, :options, []))

    data
    |> non_marker_unestimated_issues()
    |> Enum.reduce(%{}, fn issue, acc ->
      issue_id = issue["id"]
      ok_values = collect_hint_values(turn_order, hints, issue_id)
      agreeing = length(ok_values)

      entry =
        cond do
          total == 0 ->
            %{status: :pending, agreeing: 0, total: 0}

          majority?(agreeing, total) ->
            mean = Enum.sum(ok_values) / agreeing
            target = NoteParser.nearest_marker(mean, markers: markers)

            %{
              status: :ready,
              value: mean,
              target_marker: target,
              agreeing: agreeing,
              total: total
            }

          true ->
            %{status: :pending, agreeing: agreeing, total: total}
        end

      Map.put(acc, issue_id, entry)
    end)
  end

  # Returns the parseable hint values the participants in `turn_order` gave
  # for this issue. Missing, abstained and unparseable hints are left out.
  defp collect_hint_values(turn_order, hints, issue_id) do
    Enum.flat_map(turn_order, fn participant_id ->
      case hints |> Map.get(participant_id, %{}) |> Map.get(issue_id) do
        %{value: v} when is_number(v) -> [v]
        _ -> []
      end
    end)
  end

  # Strictly more than half: 2 of 3, 3 of 4, 4 of 6, but not 2 of 4.
  defp majority?(agreeing, total), do: agreeing * 2 > total

  defp non_marker_unestimated_issues(data) do
    data
    |> Map.get(:unestimated_issues, [])
    |> Enum.reject(&marker_issue?/1)
  end

  # Markers are synthetic items with either `"type" => "marker"` or an id that
  # matches the `marker/<n>` convention used by `:start_magic_estimation`.
  defp marker_issue?(%{"type" => "marker"}), do: true

  defp marker_issue?(%{"id" => id}) when is_binary(id) do
    String.starts_with?(id, "marker/")
  end

  defp marker_issue?(_), do: false

  # Converts `data.options` (strings, may include `"?"`) into a numeric marker
  # list suitable for `NoteParser.nearest_marker/2`.
  defp options_as_markers(options) do
    options
    |> Enum.reject(&(&1 == "?"))
    |> Enum.flat_map(fn opt ->
      cond do
        is_number(opt) ->
          [opt]

        is_binary(opt) ->
          case Integer.parse(opt) do
            {n, ""} ->
              [n]

            _ ->
              case Float.parse(opt) do
                {f, ""} -> [f]
                _ -> []
              end
          end

        true ->
          []
      end
    end)
  end

  # Compute a UI-safe snapshot of the current auth token's status.
  # Never exposes the actual token value.
  defp token_info(data) do
    case data[:token] do
      %TokenCredentials{} = token ->
        %{
          expires_at: token.expires_at,
          seconds_until_expiry: TokenCredentials.seconds_until_expiry(token),
          refreshable: TokenCredentials.refreshable?(token),
          refreshing: Map.has_key?(data, :token_refresh_ref),
          # nil expires_at == non-expiring (mock / dev)
          non_expiring: is_nil(token.expires_at)
        }

      _ ->
        %{
          expires_at: nil,
          seconds_until_expiry: nil,
          refreshable: false,
          refreshing: false,
          non_expiring: true
        }
    end
  end

  defp broadcast_state_change(state, data) do
    Phoenix.PubSub.broadcast(
      PlanningPoker.PubSub,
      Planning.planning_session_topic(data.id),
      {:state_change, to_payload(state, data)}
    )
  end

  defp fetch_issues(data) do
    task =
      Task.Supervisor.async_nolink(PlanningPoker.TaskSupervisor, fn ->
        client = IssueProvider.client(token: data.token.access_token)

        case IssueProvider.fetch_issues(client) do
          {:ok, issues} -> issues
          {:error, _reason} -> []
        end
      end)

    Map.put(data, :fetch_issues_ref, task.ref)
  end

  defp fetch_current_issue(data) do
    task =
      Task.Supervisor.async_nolink(PlanningPoker.TaskSupervisor, fn ->
        client = IssueProvider.client(token: data.token.access_token)

        case IssueProvider.fetch_issue(client, data.current_issue["id"]) do
          {:ok, issue} -> issue
          {:error, _reason} -> nil
        end
      end)

    Map.put(data, :fetch_issue_ref, task.ref)
  end

  defp update_current_issue(data) do
    issue = data.current_issue
    sections = issue["sections"] || []

    # Convert sections back to markdown
    updated_description = IssueSection.sections_to_markdown(sections)

    # Extract project_id and issue_iid from the issue
    {project_id, issue_iid} = extract_issue_identifiers(issue)

    session_pid = self()
    initial_token = data.token

    task =
      Task.Supervisor.async_nolink(PlanningPoker.TaskSupervisor, fn ->
        with_token_retry(session_pid, initial_token, fn token ->
          client = IssueProvider.client(token: token.access_token)

          IssueProvider.update_issue(client, project_id, issue_iid, %{
            description: updated_description
          })
        end)
      end)

    Map.put(data, :update_issue_ref, task.ref)
  end

  defp extract_issue_identifiers(issue) do
    # For GitLab: extract from referencePath (e.g., "1st8/planning_poker#42")
    # For Mock: use a dummy project_id and the iid field
    reference_path = issue["referencePath"]

    if reference_path && String.contains?(reference_path, "#") do
      [project_path, iid] = String.split(reference_path, "#", parts: 2)
      {project_path, iid}
    else
      # Fallback for mock or issues without proper reference path
      {"mock-project", issue["iid"]}
    end
  end

  defp calculate_weights_from_positions(estimated_issues) do
    # Iterate through the estimated issues list and assign weights based on marker positions
    # Issues before the first marker are left unweighted (nil)
    # Issues after a marker get that marker's weight value
    {weight_map, _current_weight} =
      Enum.reduce(estimated_issues, {%{}, nil}, fn item, {weights, current_weight} ->
        case item do
          # When we hit a marker, update the current weight
          %{"type" => "marker", "value" => value} ->
            {weight, _} = Integer.parse(value)
            {weights, weight}

          # When we hit an issue, assign the current weight (if we've passed a marker)
          %{"id" => issue_id} ->
            if current_weight do
              {Map.put(weights, issue_id, current_weight), current_weight}
            else
              # Issue is before the first marker, don't assign a weight
              {weights, current_weight}
            end

          # Unknown item type, skip it
          _ ->
            {weights, current_weight}
        end
      end)

    weight_map
  end

  defp update_issue_weights(data, weight_map) do
    require Logger

    # Find the full issue objects for the issues we need to update
    issues_to_update =
      data.issues
      |> Enum.filter(fn issue -> Map.has_key?(weight_map, issue["id"]) end)

    Logger.info("""
    Preparing weight updates
    Issues to update: #{length(issues_to_update)}
    Issue details: #{inspect(Enum.map(issues_to_update, fn i -> {i["id"], i["iid"], i["title"]} end))}
    """)

    session_pid = self()
    initial_token = data.token

    # Create async tasks for each issue update
    tasks =
      Enum.map(issues_to_update, fn issue ->
        weight = Map.get(weight_map, issue["id"])
        {project_id, issue_iid} = extract_issue_identifiers(issue)

        Logger.info(
          "Creating update task for issue ##{issue_iid} (#{issue["title"]}) with weight=#{weight}"
        )

        task =
          Task.Supervisor.async_nolink(PlanningPoker.TaskSupervisor, fn ->
            Logger.info("Executing update for issue ##{issue_iid} with weight=#{weight}")

            result =
              with_token_retry(session_pid, initial_token, fn token ->
                client = IssueProvider.client(token: token.access_token)

                IssueProvider.update_issue(client, project_id, issue_iid, %{
                  weight: weight
                })
              end)

            Logger.info("Update result for issue ##{issue_iid}: #{inspect(result)}")

            # Return the issue_id along with the result for tracking
            {issue["id"], result}
          end)

        task.ref
      end)

    Logger.info("Created #{length(tasks)} update tasks")

    # Store weight update state in data
    data
    |> Map.put(:weight_update_tasks, tasks)
    |> Map.put(:weight_update_total, length(tasks))
    |> Map.put(:weight_update_completed, 0)
    |> Map.put(:weight_update_failures, [])
  end

  # Runs `fun` with the current session token, retrying once with a forced
  # refresh if the provider reports `:unauthorized`. Used by worker tasks so
  # that expired-mid-save tokens still succeed on retry.
  #
  # Public so it can be invoked from tasks spawned under `Task.Supervisor`.
  @doc false
  def with_token_retry(session_pid, initial_token, fun) do
    token = ensure_fresh_token(session_pid, initial_token)

    case fun.(token) do
      {:error, :unauthorized} ->
        # One explicit refresh-and-retry on 401
        case force_refresh(session_pid, token) do
          {:ok, new_token} -> fun.(new_token)
          {:error, _} = err -> err
        end

      other ->
        other
    end
  end

  defp ensure_fresh_token(session_pid, fallback) do
    try do
      case :gen_statem.call(session_pid, :ensure_fresh_token, 30_000) do
        {:ok, token} -> token
        _ -> fallback
      end
    catch
      :exit, _ -> fallback
    end
  end

  defp force_refresh(session_pid, stale_token) do
    try do
      :gen_statem.call(session_pid, {:force_refresh, stale_token}, 30_000)
    catch
      :exit, _ -> {:error, :session_unavailable}
    end
  end

  # Apply a magic placement of `issue_id` at `target_marker`.
  #
  # 1. Ensure the marker card for `target_marker` lives in :estimated_issues.
  #    If it's still in :unestimated_issues it gets moved over.
  # 2. Re-order all markers in :estimated_issues ascending (idempotent — safe
  #    to run every time even if they're already ordered).
  # 3. Remove the issue from :unestimated_issues and insert it immediately
  #    after the target marker card in :estimated_issues. Issues bound to a
  #    marker live between it and the next-higher marker (this matches how
  #    `calculate_weights_from_positions/1` reads the column).
  # 4. Add the issue id to data.magic_applied.
  defp apply_magic_placement(data, issue_id, target_marker) do
    target_marker_id = "marker/#{format_marker_value(target_marker)}"
    options = Map.get(data, :options, [])

    # Step 1: ensure the marker is in estimated_issues.
    {unestimated_after_marker, estimated_with_marker} =
      ensure_marker_in_estimated(
        data.unestimated_issues,
        data.estimated_issues,
        target_marker_id,
        target_marker
      )

    # Step 2: ensure ascending marker order in estimated.
    estimated_ordered = ensure_markers_ordered(estimated_with_marker, options)

    # Step 3: pull the issue out of unestimated and insert after target marker.
    issue = Enum.find(unestimated_after_marker, fn i -> i["id"] == issue_id end)

    if is_nil(issue) do
      data
    else
      unestimated_final =
        Enum.reject(unestimated_after_marker, fn i -> i["id"] == issue_id end)

      target_index =
        Enum.find_index(estimated_ordered, fn i -> i["id"] == target_marker_id end)

      estimated_final =
        case target_index do
          nil ->
            estimated_ordered ++ [issue]

          idx ->
            {before_items, after_items} = Enum.split(estimated_ordered, idx + 1)
            before_items ++ [issue] ++ after_items
        end

      magic_applied =
        data
        |> Map.get(:magic_applied, MapSet.new())
        |> MapSet.put(issue_id)

      data
      |> Map.put(:unestimated_issues, unestimated_final)
      |> Map.put(:estimated_issues, estimated_final)
      |> Map.put(:magic_applied, magic_applied)
    end
  end

  # Markers may be ints (e.g. 5) or floats (e.g. 0.5). The id convention used
  # by `:start_magic_estimation` is `"marker/<integer>"` because the default
  # options list is integers. We mirror that exactly here, but tolerate floats
  # whose value is integer (e.g. 5.0 -> "5") so consensus values returned as
  # floats by NoteParser still produce a valid id.
  defp format_marker_value(value) when is_integer(value), do: Integer.to_string(value)

  defp format_marker_value(value) when is_float(value) do
    if value == Float.round(value) and value >= 0 do
      value |> trunc() |> Integer.to_string()
    else
      # e.g. 0.5
      Float.to_string(value)
    end
  end

  # Returns `{updated_unestimated, updated_estimated}` where the marker for
  # `target_marker_id` lives in estimated. If it was already there, both lists
  # are returned unchanged.
  defp ensure_marker_in_estimated(unestimated, estimated, target_marker_id, target_marker) do
    cond do
      Enum.any?(estimated, fn i -> i["id"] == target_marker_id end) ->
        {unestimated, estimated}

      marker = Enum.find(unestimated, fn i -> i["id"] == target_marker_id end) ->
        new_unestimated = Enum.reject(unestimated, fn i -> i["id"] == target_marker_id end)
        # Append; ensure_markers_ordered/2 will sort it into place.
        {new_unestimated, estimated ++ [marker]}

      true ->
        # Marker isn't anywhere — synthesize one. (Shouldn't happen in practice
        # since :start_magic_estimation seeds the unestimated column with all
        # markers, but defend against it.)
        synth = %{
          "id" => target_marker_id,
          "type" => "marker",
          "value" => format_marker_value(target_marker),
          "title" => "#{format_marker_value(target_marker)} Story Points"
        }

        {unestimated, estimated ++ [synth]}
    end
  end

  @doc """
  Returns `estimated_issues` with all marker cards reordered ascending by their
  numeric value. Non-marker issues are kept attached to the marker they
  currently follow (i.e. the chunk between marker A and the next marker stays
  glued to marker A even after A moves).

  The `options` argument is the session's card options list (e.g.
  `["1", "2", "3", "5", "8", "13", "21", "?"]`); the `"?"` option is ignored.
  It's currently used only as a hint that callers passed something sensible —
  marker numeric values come from the marker ids themselves so unknown
  markers still sort correctly.

  Idempotent: returns the input unchanged when markers are already ordered.

  ## Examples

      iex> PlanningPoker.PlanningSession.ensure_markers_ordered([], ["1", "2"])
      []

      iex> markers_ordered = [
      ...>   %{"id" => "marker/1", "type" => "marker", "value" => "1"},
      ...>   %{"id" => "issue-a"},
      ...>   %{"id" => "marker/2", "type" => "marker", "value" => "2"},
      ...>   %{"id" => "issue-b"}
      ...> ]
      iex> PlanningPoker.PlanningSession.ensure_markers_ordered(markers_ordered, ["1", "2"]) == markers_ordered
      true

      iex> mixed = [
      ...>   %{"id" => "marker/5", "type" => "marker", "value" => "5"},
      ...>   %{"id" => "issue-a"},
      ...>   %{"id" => "marker/2", "type" => "marker", "value" => "2"},
      ...>   %{"id" => "issue-b"}
      ...> ]
      iex> result = PlanningPoker.PlanningSession.ensure_markers_ordered(mixed, ["2", "5"])
      iex> Enum.map(result, & &1["id"])
      ["marker/2", "issue-b", "marker/5", "issue-a"]
  """
  @spec ensure_markers_ordered(list(map()), list(String.t() | number())) :: list(map())
  def ensure_markers_ordered(estimated_issues, _options) do
    # Chunk into [{marker_or_nil, [trailing_non_marker_items]}, ...]. The first
    # chunk has marker_or_nil == nil if there are non-marker items before any
    # marker.
    {leading_items, chunks} =
      Enum.reduce(estimated_issues, {[], []}, fn item, {leading, acc} ->
        if marker_issue?(item) do
          {leading, [{item, []} | acc]}
        else
          case acc do
            [] -> {[item | leading], acc}
            [{marker, trailing} | rest] -> {leading, [{marker, [item | trailing]} | rest]}
          end
        end
      end)

    chunks =
      chunks
      |> Enum.reverse()
      |> Enum.map(fn {marker, trailing} -> {marker, Enum.reverse(trailing)} end)

    leading_items = Enum.reverse(leading_items)

    sorted_chunks = Enum.sort_by(chunks, fn {marker, _} -> marker_numeric_value(marker) end)

    if sorted_chunks == chunks do
      estimated_issues
    else
      tail =
        Enum.flat_map(sorted_chunks, fn {marker, trailing} -> [marker | trailing] end)

      leading_items ++ tail
    end
  end

  defp marker_numeric_value(%{"value" => value}) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(value) do
          {f, ""} -> f
          _ -> :infinity
        end
    end
  end

  defp marker_numeric_value(%{"id" => "marker/" <> rest}) do
    case Integer.parse(rest) do
      {n, ""} ->
        n

      _ ->
        case Float.parse(rest) do
          {f, ""} -> f
          _ -> :infinity
        end
    end
  end

  defp marker_numeric_value(_), do: :infinity

  # Schedule token refresh 5 minutes before expiry.
  # Returns the timer ref or nil if no refresh is needed.
  defp schedule_token_refresh(%TokenCredentials{expires_at: nil}), do: nil

  defp schedule_token_refresh(%TokenCredentials{expires_at: expires_at}) do
    require Logger

    ms_until_refresh =
      max((expires_at - 300 - PlanningPoker.Clock.system_time(:second)) * 1000, 0)

    Logger.debug("Scheduling token refresh in #{div(ms_until_refresh, 1000)}s")
    Process.send_after(self(), :refresh_token, ms_until_refresh)
  end
end
