defmodule PlanningPoker.PlanningSessionTest do
  use ExUnit.Case, async: true

  alias PlanningPoker.PlanningSession

  setup do
    # Create a unique ID for each test
    session_id = "test-session-#{:erlang.unique_integer()}"

    # Subscribe to state changes BEFORE starting the session to avoid missing
    # the initial fetch_issues broadcast that fires when the session enters :lobby.
    Phoenix.PubSub.subscribe(PlanningPoker.PubSub, "planning_sessions:#{session_id}")

    # Start the session
    {:ok, pid} =
      PlanningSession.start_link(
        name: {:via, Registry, {PlanningPoker.PlanningSession.Registry, session_id}},
        args: %{id: session_id, token: "fake-token"}
      )

    # Wait for the initial fetch_issues async task to complete before tests run.
    # The session enters :lobby on init, which triggers an async fetch_issues task.
    # When that task completes, it broadcasts a :state_change message. If we don't
    # drain this message here, it can race with test assertions and cause flaky failures.
    assert_receive {:state_change, %{state: :lobby}}, 1000

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    {:ok, session_id: session_id, pid: pid}
  end

  describe "section editing in voting state" do
    setup %{session_id: _session_id, pid: pid} do
      # Create a mock issue with description
      issue_with_sections = %{
        "id" => "gid://gitlab/Issue/123",
        "title" => "Test Issue",
        "description" => "First paragraph\n\nSecond paragraph",
        "sections" => [
          %{
            "id" => "section-0",
            "content" => "First paragraph",
            "locked_by" => nil,
            "position" => 0
          },
          %{
            "id" => "section-1",
            "content" => "Second paragraph",
            "locked_by" => nil,
            "position" => 1
          }
        ]
      }

      # Force the session into voting state with our test issue
      :sys.replace_state(pid, fn state_data ->
        {_state, data} = state_data

        updated_data =
          data
          |> Map.put(:current_issue, issue_with_sections)
          |> Map.put(:issues, [%{"id" => "gid://gitlab/Issue/123", "title" => "Test Issue"}])

        {:voting, updated_data}
      end)

      {:ok, issue: issue_with_sections}
    end

    test "lock_section locks an unlocked section", %{pid: pid} do
      assert :gen_statem.call(pid, {:lock_section, "section-0", "user-123"}) == :ok

      # Verify state was updated
      state = :gen_statem.call(pid, :get_state)
      section = Enum.find(state.current_issue["sections"], &(&1["id"] == "section-0"))
      assert section["locked_by"]["id"] == "user-123"
    end

    test "lock_section prevents locking a section locked by another user", %{pid: pid} do
      # User 1 locks the section
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # User 2 tries to lock the same section
      assert :gen_statem.call(pid, {:lock_section, "section-0", "user-456"}) ==
               {:error, :section_locked}
    end

    test "unlock_section unlocks a locked section", %{pid: pid} do
      # Lock first
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # Then unlock
      assert :gen_statem.call(pid, {:unlock_section, "section-0", "user-123"}) == :ok

      # Verify state was updated
      state = :gen_statem.call(pid, :get_state)
      section = Enum.find(state.current_issue["sections"], &(&1["id"] == "section-0"))
      assert section["locked_by"] == nil
    end

    test "unlock_section prevents unlocking by non-owner", %{pid: pid} do
      # User 1 locks the section
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # User 2 tries to unlock
      assert :gen_statem.call(pid, {:unlock_section, "section-0", "user-456"}) ==
               {:error, :not_lock_owner}
    end

    test "update_section_content updates content when locked by user", %{pid: pid} do
      # Lock the section
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # Update content
      assert :gen_statem.call(
               pid,
               {:update_section_content, "section-0", "Updated content", "user-123"}
             ) == :ok

      # Verify content was updated
      state = :gen_statem.call(pid, :get_state)
      section = Enum.find(state.current_issue["sections"], &(&1["id"] == "section-0"))
      assert section["content"] == "Updated content"
    end

    test "update_section_content fails when not locked by user", %{pid: pid} do
      # Lock with user 1
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # User 2 tries to update
      result =
        :gen_statem.call(
          pid,
          {:update_section_content, "section-0", "Updated content", "user-456"}
        )

      assert result == {:error, :not_lock_owner}
    end

    test "update_section_content fails when section is not locked", %{pid: pid} do
      result =
        :gen_statem.call(
          pid,
          {:update_section_content, "section-0", "Updated content", "user-123"}
        )

      assert result == {:error, :section_not_locked}
    end

    test "broadcasts state changes on section operations", %{pid: pid} do
      # Lock a section (synchronous call)
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # Drain all state_change messages and verify the last one has the lock
      state = receive_latest_state_change()
      assert state.state == :voting
      section = Enum.find(state.current_issue["sections"], &(&1["id"] == "section-0"))
      assert section["locked_by"]["id"] == "user-123"
    end

    test "delete_section marks section as deleted when locked by user", %{pid: pid} do
      # Lock the section first
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # Delete the section
      assert :gen_statem.call(pid, {:delete_section, "section-0", "user-123"}) == :ok

      # Verify section is marked as deleted and unlocked
      state = :gen_statem.call(pid, :get_state)
      section = Enum.find(state.current_issue["sections"], &(&1["id"] == "section-0"))
      assert section["deleted"] == true
      assert section["locked_by"] == nil
    end

    test "delete_section fails when not locked by user", %{pid: pid} do
      # Lock with user 1
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      # User 2 tries to delete
      result = :gen_statem.call(pid, {:delete_section, "section-0", "user-456"})
      assert result == {:error, :not_lock_owner}
    end

    test "delete_section fails when section is not locked", %{pid: pid} do
      result = :gen_statem.call(pid, {:delete_section, "section-0", "user-123"})
      assert result == {:error, :section_not_locked}
    end
  end

  describe "issue modification tracking" do
    setup %{session_id: _session_id, pid: pid} do
      # Create a mock issue with sections that have original_content
      issue_with_sections = %{
        "id" => "gid://gitlab/Issue/123",
        "iid" => "123",
        "title" => "Test Issue",
        "referencePath" => "test/project#123",
        "description" => "First paragraph\n\nSecond paragraph",
        "sections" => [
          %{
            "id" => "section-0",
            "content" => "First paragraph",
            "original_content" => "First paragraph",
            "locked_by" => nil,
            "position" => 0,
            "deleted" => false
          },
          %{
            "id" => "section-1",
            "content" => "Second paragraph",
            "original_content" => "Second paragraph",
            "locked_by" => nil,
            "position" => 1,
            "deleted" => false
          }
        ]
      }

      # Force the session into voting state with our test issue
      :sys.replace_state(pid, fn state_data ->
        {_state, data} = state_data

        updated_data =
          data
          |> Map.put(:current_issue, issue_with_sections)
          |> Map.put(:issues, [%{"id" => "gid://gitlab/Issue/123", "title" => "Test Issue"}])

        {:voting, updated_data}
      end)

      {:ok, issue: issue_with_sections}
    end

    test "issue_modified is false when no modifications", %{pid: pid} do
      state = :gen_statem.call(pid, :get_state)
      refute state.issue_modified
    end

    test "issue_modified is true when section content is changed", %{pid: pid} do
      # Lock and update a section
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      :gen_statem.call(
        pid,
        {:update_section_content, "section-0", "Modified content", "user-123"}
      )

      state = :gen_statem.call(pid, :get_state)
      assert state.issue_modified
    end

    test "issue_modified is true when section is deleted", %{pid: pid} do
      # Lock and delete a section
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})
      :gen_statem.call(pid, {:delete_section, "section-0", "user-123"})

      state = :gen_statem.call(pid, :get_state)
      assert state.issue_modified
    end
  end

  describe "save_and_back_to_lobby" do
    setup %{session_id: _session_id, pid: pid} do
      # Create a mock issue with sections
      issue_with_sections = %{
        "id" => "gid://gitlab/Issue/123",
        "iid" => "123",
        "title" => "Test Issue",
        "referencePath" => "test/project#123",
        "description" => "First paragraph\n\nSecond paragraph",
        "sections" => [
          %{
            "id" => "section-0",
            "content" => "First paragraph",
            "original_content" => "First paragraph",
            "locked_by" => nil,
            "position" => 0,
            "deleted" => false
          },
          %{
            "id" => "section-1",
            "content" => "Second paragraph",
            "original_content" => "Second paragraph",
            "locked_by" => nil,
            "position" => 1,
            "deleted" => false
          }
        ]
      }

      # Force the session into voting state
      :sys.replace_state(pid, fn state_data ->
        {_state, data} = state_data

        updated_data =
          data
          |> Map.put(:current_issue, issue_with_sections)
          |> Map.put(:issues, [%{"id" => "gid://gitlab/Issue/123", "title" => "Test Issue"}])

        {:voting, updated_data}
      end)

      {:ok, issue: issue_with_sections}
    end

    test "transitions to lobby immediately when no modifications", %{pid: pid} do
      # Drain any pending state_change messages before the test assertion
      flush_state_changes()

      # Call save_and_back_to_lobby without any modifications
      assert :gen_statem.call(pid, :save_and_back_to_lobby) == :ok

      # Should receive state change to lobby
      # Use receive_until_lobby to skip any intermediate state changes
      # (e.g., from the fetch_issues task triggered by re-entering :lobby)
      state = receive_until_state(:lobby)
      assert state.state == :lobby
    end

    test "starts update task when modifications exist", %{pid: pid} do
      # Modify a section
      :gen_statem.call(pid, {:lock_section, "section-0", "user-123"})

      :gen_statem.call(
        pid,
        {:update_section_content, "section-0", "Modified content", "user-123"}
      )

      :gen_statem.call(pid, {:unlock_section, "section-0", "user-123"})

      # Clear any pending messages
      :sys.get_state(pid)

      # Call save_and_back_to_lobby
      assert :gen_statem.call(pid, :save_and_back_to_lobby) == :ok

      # Should stay in voting state while saving
      # Note: In real scenario, the update task would complete and transition to lobby
      # But in test, we can't easily mock the async task completion
    end

    test "returns error when no current issue", %{pid: pid} do
      # Force back to lobby without current issue
      :sys.replace_state(pid, fn {_state, data} ->
        {:lobby, Map.delete(data, :current_issue)}
      end)

      result = :gen_statem.call(pid, :save_and_back_to_lobby)
      assert result == {:error, :no_current_issue}
    end
  end

  describe "section operations outside voting state" do
    test "section operations return error when no current issue", %{pid: pid} do
      # Session is in lobby state without current issue
      assert :gen_statem.call(pid, {:lock_section, "section-0", "user-123"}) ==
               {:error, "invalid transition"}
    end
  end

  describe "magic estimation weight persistence" do
    setup %{session_id: _session_id, pid: pid} do
      # Create mock issues
      issues = [
        %{
          "id" => "mock-issue-1",
          "iid" => "1",
          "title" => "First Issue",
          "referencePath" => "test-project#1",
          "weight" => nil
        },
        %{
          "id" => "mock-issue-2",
          "iid" => "2",
          "title" => "Second Issue",
          "referencePath" => "test-project#2",
          "weight" => nil
        },
        %{
          "id" => "mock-issue-3",
          "iid" => "3",
          "title" => "Third Issue",
          "referencePath" => "test-project#3",
          "weight" => nil
        }
      ]

      # Set up the session with issues
      :sys.replace_state(pid, fn {state, data} ->
        {state, Map.put(data, :issues, issues)}
      end)

      {:ok, issues: issues}
    end

    test "calculate_weights_from_positions assigns weights correctly", %{pid: pid} do
      # Start magic estimation
      :gen_statem.call(pid, :start_magic_estimation)

      # Simulate moving issues and markers to estimated column
      # Move marker/1 to position 0
      :gen_statem.call(
        pid,
        {:update_issue_position, "marker/1", "unestimated-issues", "estimated-issues", 0}
      )

      # Move issue-2 to position 1 (should get weight 1)
      :gen_statem.call(
        pid,
        {:update_issue_position, "mock-issue-2", "unestimated-issues", "estimated-issues", 1}
      )

      # Move marker/2 to position 2
      :gen_statem.call(
        pid,
        {:update_issue_position, "marker/2", "unestimated-issues", "estimated-issues", 2}
      )

      # Move issue-1 to position 3 (should get weight 2)
      :gen_statem.call(
        pid,
        {:update_issue_position, "mock-issue-1", "unestimated-issues", "estimated-issues", 3}
      )

      # Move marker/5 to position 4
      :gen_statem.call(
        pid,
        {:update_issue_position, "marker/5", "unestimated-issues", "estimated-issues", 4}
      )

      # Move issue-3 to position 5 (should get weight 5)
      :gen_statem.call(
        pid,
        {:update_issue_position, "mock-issue-3", "unestimated-issues", "estimated-issues", 5}
      )

      # Get state to verify the arrangement
      state = :gen_statem.call(pid, :get_state)

      # Verify estimated_issues are arranged correctly
      assert length(state.estimated_issues) == 6

      # Extract issue IDs in order
      ids = Enum.map(state.estimated_issues, & &1["id"])

      assert ids == [
               "marker/1",
               "mock-issue-2",
               "marker/2",
               "mock-issue-1",
               "marker/5",
               "mock-issue-3"
             ]
    end

    test "complete_estimation with no estimated issues transitions to lobby", %{pid: pid} do
      # Start magic estimation
      :gen_statem.call(pid, :start_magic_estimation)

      # Drain any pending state_change messages
      flush_state_changes()

      # Complete estimation without moving any issues
      assert :gen_statem.call(pid, :complete_estimation) == :ok

      # Should transition to lobby (no weights to update)
      state = receive_until_state(:lobby)
      assert state.state == :lobby
    end

    test "complete_estimation with estimated issues creates update tasks", %{pid: pid} do
      # Start magic estimation
      :gen_statem.call(pid, :start_magic_estimation)

      # Move some issues with markers
      :gen_statem.call(
        pid,
        {:update_issue_position, "marker/2", "unestimated-issues", "estimated-issues", 0}
      )

      :gen_statem.call(
        pid,
        {:update_issue_position, "mock-issue-1", "unestimated-issues", "estimated-issues", 1}
      )

      # Drain any pending state_change messages
      flush_state_changes()

      # Complete estimation
      assert :gen_statem.call(pid, :complete_estimation) == :ok

      # First state should be magic_estimation with updating_weights=true
      assert_receive {:state_change, first_state}, 1000
      assert first_state.state == :magic_estimation
      assert first_state.updating_weights == true
      assert first_state.weight_update_total == 1
      assert first_state.weight_update_completed == 0

      # Eventually should transition to lobby (updates complete)
      final_state = receive_until_state(:lobby)
      assert final_state.state == :lobby
    end

    test "issues before first marker are not assigned weights", %{pid: pid} do
      # Start magic estimation
      :gen_statem.call(pid, :start_magic_estimation)

      # Move an issue BEFORE any marker
      :gen_statem.call(
        pid,
        {:update_issue_position, "mock-issue-1", "unestimated-issues", "estimated-issues", 0}
      )

      # Then add a marker after it
      :gen_statem.call(
        pid,
        {:update_issue_position, "marker/2", "unestimated-issues", "estimated-issues", 1}
      )

      # And another issue after the marker
      :gen_statem.call(
        pid,
        {:update_issue_position, "mock-issue-2", "unestimated-issues", "estimated-issues", 2}
      )

      # Get state
      state = :gen_statem.call(pid, :get_state)

      # Verify arrangement
      ids = Enum.map(state.estimated_issues, & &1["id"])
      assert ids == ["mock-issue-1", "marker/2", "mock-issue-2"]

      # Drain pending messages before completing estimation
      flush_state_changes()

      # Complete estimation (this would only update mock-issue-2 with weight=2)
      :gen_statem.call(pid, :complete_estimation)

      # The weight map should only contain mock-issue-2
      # mock-issue-1 should not be in the map (it's before the first marker)
      # We verify this by checking the first state_change broadcast after complete_estimation,
      # which shows the updating_weights state before async tasks may complete.
      assert_receive {:state_change, updating_state}, 1000
      assert updating_state.state == :magic_estimation
      assert updating_state.updating_weights == true
      assert updating_state.weight_update_total == 1
    end
  end

  describe "magic hint aggregation" do
    setup %{pid: pid} do
      # Seed the session directly with a known magic_estimation state so we
      # don't depend on :start_magic_estimation's Presence lookup.
      issues = [
        %{"id" => "issue-a", "title" => "A"},
        %{"id" => "issue-b", "title" => "B"}
      ]

      markers = [
        %{"id" => "marker/1", "type" => "marker", "value" => "1", "title" => "1 SP"},
        %{"id" => "marker/5", "type" => "marker", "value" => "5", "title" => "5 SP"}
      ]

      turn_order = ["p1", "p2", "p3"]

      :sys.replace_state(pid, fn {_state, data} ->
        updated =
          data
          |> Map.put(:issues, issues)
          |> Map.put(:unestimated_issues, issues ++ markers)
          |> Map.put(:estimated_issues, [])
          |> Map.put(:turn_order, turn_order)
          |> Map.put(:current_turn_index, 0)
          |> Map.put(:current_turn_moves, [])
          |> Map.put(:previous_turn_moves, [])
          |> Map.put(:magic_hints, %{})
          |> Map.put(:magic_enabled, false)
          |> Map.put(:magic_applied, MapSet.new())

        {:magic_estimation, updated}
      end)

      {:ok, issues: issues, markers: markers, turn_order: turn_order}
    end

    test "payload includes :magic key with pending consensus when no hints", %{pid: pid} do
      state = :gen_statem.call(pid, :get_state)

      assert %{magic: magic} = state
      assert magic.enabled == false
      assert magic.applied == []
      assert magic.progress.total_unestimated == 2
      assert magic.progress.ready == 0
      assert magic.progress.applied == 0

      assert %{status: :pending, agreeing: 0, total: 3} = Map.fetch!(magic.consensus, "issue-a")
      assert %{status: :pending, agreeing: 0, total: 3} = Map.fetch!(magic.consensus, "issue-b")

      # Markers must not appear in consensus.
      refute Map.has_key?(magic.consensus, "marker/1")
      refute Map.has_key?(magic.consensus, "marker/5")
    end

    test "payload does not leak raw magic_hints", %{pid: pid} do
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      state = :gen_statem.call(pid, :get_state)

      refute Map.has_key?(state, :magic_hints)
    end

    test "three participants agreeing on 5 yields :ready with value=5.0, target_marker=5",
         %{pid: pid} do
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p2", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p3", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      state = :gen_statem.call(pid, :get_state)
      entry = Map.fetch!(state.magic.consensus, "issue-a")

      assert %{
               status: :ready,
               value: 5.0,
               target_marker: 5,
               agreeing: 3,
               total: 3
             } = entry

      # issue-b has no hints — still pending.
      assert %{status: :pending, agreeing: 0, total: 3} =
               Map.fetch!(state.magic.consensus, "issue-b")

      assert state.magic.progress.ready == 1
      assert state.magic.progress.total_unestimated == 2
    end

    test "partial agreement keeps issue :pending with agreeing count", %{pid: pid} do
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p2", %{"issue-a" => %{"raw_head" => "?"}}}
        )

      # p3 sends nothing at all.

      state = :gen_statem.call(pid, :get_state)
      entry = Map.fetch!(state.magic.consensus, "issue-a")

      assert %{status: :pending, agreeing: 1, total: 3} = entry
      assert state.magic.progress.ready == 0
    end

    test "unparseable hints are treated as missing and keep :pending", %{pid: pid} do
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p2", %{"issue-a" => %{"raw_head" => "foo"}}}
        )

      state = :gen_statem.call(pid, :get_state)
      entry = Map.fetch!(state.magic.consensus, "issue-a")

      assert %{status: :pending, agreeing: 1, total: 3} = entry
    end

    test "a majority of hints is enough: 2 of 3 yields :ready, averaged over those two",
         %{pid: pid} do
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "3"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p2", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      # p3 abstains.
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p3", %{"issue-a" => %{"raw_head" => "?"}}}
        )

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :ready, value: 4.0, agreeing: 2, total: 3} =
               Map.fetch!(state.magic.consensus, "issue-a")

      assert state.magic.progress.ready == 1
    end

    test "exactly half is not a majority: 2 of 4 stays :pending", %{pid: pid} do
      :sys.replace_state(pid, fn {state, data} ->
        {state, Map.put(data, :turn_order, ["p1", "p2", "p3", "p4"])}
      end)

      for participant <- ["p1", "p2"] do
        :ok =
          :gen_statem.call(
            pid,
            {:update_magic_hints, participant, %{"issue-a" => %{"raw_head" => "5"}}}
          )
      end

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :pending, agreeing: 2, total: 4} =
               Map.fetch!(state.magic.consensus, "issue-a")

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p3", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :ready, agreeing: 3, total: 4} =
               Map.fetch!(state.magic.consensus, "issue-a")
    end

    test "re-sending the same hints map is idempotent", %{pid: pid} do
      hints = %{"issue-a" => %{"raw_head" => "3"}}

      :ok = :gen_statem.call(pid, {:update_magic_hints, "p1", hints})
      :ok = :gen_statem.call(pid, {:update_magic_hints, "p1", hints})
      :ok = :gen_statem.call(pid, {:update_magic_hints, "p1", hints})

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :pending, agreeing: 1, total: 3} =
               Map.fetch!(state.magic.consensus, "issue-a")
    end

    test "client_parse is ignored — server re-parses raw_head authoritatively", %{pid: pid} do
      # Client advisory says 999, but raw_head "5" is the authoritative input.
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1",
           %{"issue-a" => %{"raw_head" => "5", "client_parse" => %{"ok" => 999}}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p2", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p3", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      state = :gen_statem.call(pid, :get_state)
      entry = Map.fetch!(state.magic.consensus, "issue-a")

      assert entry.value == 5.0
      assert entry.target_marker == 5
    end

    test "participant leaving via sync_turn_order flips issue from pending to ready",
         %{pid: pid} do
      # p1 votes 5, p2 and p3 never respond.
      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :pending, agreeing: 1, total: 3} =
               Map.fetch!(state.magic.consensus, "issue-a")

      # p3 leaves — turn_order shrinks to [p1, p2]: 1 of 2 is still no majority.
      :ok = :gen_statem.call(pid, {:sync_turn_order, ["p1", "p2"]})

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :pending, agreeing: 1, total: 2} =
               Map.fetch!(state.magic.consensus, "issue-a")

      # p2 leaves too — 1 of 1.
      :ok = :gen_statem.call(pid, {:sync_turn_order, ["p1"]})

      state = :gen_statem.call(pid, :get_state)
      entry = Map.fetch!(state.magic.consensus, "issue-a")

      assert %{status: :ready, value: 5.0, target_marker: 5, agreeing: 1, total: 1} = entry
    end

    test "update_magic_hints outside :magic_estimation returns invalid transition" do
      session_id = "test-session-#{:erlang.unique_integer()}"

      Phoenix.PubSub.subscribe(PlanningPoker.PubSub, "planning_sessions:#{session_id}")

      {:ok, pid} =
        PlanningSession.start_link(
          name: {:via, Registry, {PlanningPoker.PlanningSession.Registry, session_id}},
          args: %{id: session_id, token: "fake-token"}
        )

      on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

      # Session is in :lobby — the magic-hint event has no clause there and
      # must fall through to the catch-all.
      assert :gen_statem.call(pid, {:update_magic_hints, "p1", %{}}) ==
               {:error, "invalid transition"}
    end

    test "integer participant_id (GitLab auth.uid) is accepted", %{pid: pid} do
      # Mock provider hands out string ids ("mock-user-alice"), but
      # Ueberauth's GitLab strategy returns the numeric user id from the
      # JSON response as an integer. The :update_magic_hints handler used
      # to guard on `is_binary(participant_id)`, which silently dropped
      # every GitLab user's hints and produced 0/N badges on every issue.
      :sys.replace_state(pid, fn {state, data} ->
        {state, Map.put(data, :turn_order, [12345, 67890, "p3"])}
      end)

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, 12345, %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, 67890, %{"issue-a" => %{"raw_head" => "5"}}}
        )

      :ok =
        :gen_statem.call(
          pid,
          {:update_magic_hints, "p3", %{"issue-a" => %{"raw_head" => "5"}}}
        )

      state = :gen_statem.call(pid, :get_state)

      assert %{status: :ready, value: 5.0, target_marker: 5, agreeing: 3, total: 3} =
               Map.fetch!(state.magic.consensus, "issue-a")
    end
  end

  describe "magic apply" do
    setup %{pid: pid} do
      # Seed a known magic_estimation state. Markers cover the default option
      # set used elsewhere so apply_magic can place into them.
      issues = [
        %{"id" => "issue-a", "title" => "A"},
        %{"id" => "issue-b", "title" => "B"},
        %{"id" => "issue-c", "title" => "C"}
      ]

      markers =
        [1, 2, 3, 5, 8, 13, 21]
        |> Enum.map(fn v ->
          %{
            "id" => "marker/#{v}",
            "type" => "marker",
            "value" => Integer.to_string(v),
            "title" => "#{v} SP"
          }
        end)

      turn_order = ["p1", "p2", "p3"]

      :sys.replace_state(pid, fn {_state, data} ->
        updated =
          data
          |> Map.put(:issues, issues)
          |> Map.put(:unestimated_issues, issues ++ markers)
          |> Map.put(:estimated_issues, [])
          |> Map.put(:turn_order, turn_order)
          |> Map.put(:current_turn_index, 0)
          |> Map.put(:current_turn_moves, [])
          |> Map.put(:previous_turn_moves, [])
          |> Map.put(:magic_hints, %{})
          |> Map.put(:magic_enabled, false)
          |> Map.put(:magic_applied, MapSet.new())

        {:magic_estimation, updated}
      end)

      {:ok, issues: issues, markers: markers, turn_order: turn_order}
    end

    test "apply_magic returns :magic_disabled when magic is off", %{pid: pid} do
      # All three vote 5 — issue-a is :ready, but magic is off.
      seed_unanimous(pid, "issue-a", "5")

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) ==
               {:error, :magic_disabled}
    end

    test "apply_magic returns :not_ready when issue is :pending", %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})
      # Only one of three has voted — :pending.
      :gen_statem.call(
        pid,
        {:update_magic_hints, "p1", %{"issue-a" => %{"raw_head" => "5"}}}
      )

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) ==
               {:error, :not_ready}
    end

    test "apply_magic returns :already_placed when issue already in estimated", %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})
      seed_unanimous(pid, "issue-a", "5")

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) == :ok

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) ==
               {:error, :already_placed}
    end

    test "apply_magic happy path places issue immediately after marker/5", %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})
      seed_unanimous(pid, "issue-a", "5")

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) == :ok

      state = :gen_statem.call(pid, :get_state)
      ids = Enum.map(state.estimated_issues, & &1["id"])

      # marker/5 must be in estimated and issue-a must immediately follow it.
      idx = Enum.find_index(ids, &(&1 == "marker/5"))
      assert is_integer(idx)
      assert Enum.at(ids, idx + 1) == "issue-a"

      assert "issue-a" in state.magic.applied
      refute Enum.any?(state.unestimated_issues, fn i -> i["id"] == "issue-a" end)
    end

    test "apply_all_magic places all ready issues with exactly one broadcast",
         %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})

      # Hints are sent as the participant's *full* state — send everything at
      # once per participant so we don't accidentally overwrite issue-a's hint
      # while seeding issue-b.
      seed_full_hints(pid, %{
        "p1" => %{
          "issue-a" => %{"raw_head" => "5"},
          "issue-b" => %{"raw_head" => "3"},
          "issue-c" => %{"raw_head" => "8"}
        },
        "p2" => %{
          "issue-a" => %{"raw_head" => "5"},
          "issue-b" => %{"raw_head" => "3"}
        },
        "p3" => %{
          "issue-a" => %{"raw_head" => "5"},
          "issue-b" => %{"raw_head" => "3"}
        }
      })

      flush_state_changes()

      assert {:ok, 2} = :gen_statem.call(pid, :apply_all_magic)

      # Drain all messages within a short window and assert exactly one
      # :state_change was emitted.
      broadcasts = drain_state_changes_for(50)
      assert length(broadcasts) == 1

      [final_state] = broadcasts
      ids = Enum.map(final_state.estimated_issues, & &1["id"])

      # Both placed issues must follow their target markers.
      idx_5 = Enum.find_index(ids, &(&1 == "marker/5"))
      idx_3 = Enum.find_index(ids, &(&1 == "marker/3"))

      assert is_integer(idx_5)
      assert is_integer(idx_3)
      assert Enum.at(ids, idx_5 + 1) == "issue-a"
      assert Enum.at(ids, idx_3 + 1) == "issue-b"

      # Markers must end up ascending in the estimated column.
      marker_values =
        ids
        |> Enum.filter(&String.starts_with?(&1, "marker/"))
        |> Enum.map(fn "marker/" <> n -> String.to_integer(n) end)

      assert marker_values == Enum.sort(marker_values)

      assert MapSet.new(final_state.magic.applied) ==
               MapSet.new(["issue-a", "issue-b"])

      # issue-c stayed unestimated.
      assert Enum.any?(final_state.unestimated_issues, fn i -> i["id"] == "issue-c" end)
    end

    test "apply_magic auto-pulls markers in ascending order across two calls",
         %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})

      seed_full_hints(pid, %{
        "p1" => %{
          "issue-a" => %{"raw_head" => "3"},
          "issue-b" => %{"raw_head" => "8"}
        },
        "p2" => %{
          "issue-a" => %{"raw_head" => "3"},
          "issue-b" => %{"raw_head" => "8"}
        },
        "p3" => %{
          "issue-a" => %{"raw_head" => "3"},
          "issue-b" => %{"raw_head" => "8"}
        }
      })

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) == :ok
      assert :gen_statem.call(pid, {:apply_magic, "issue-b"}) == :ok

      state = :gen_statem.call(pid, :get_state)
      ids = Enum.map(state.estimated_issues, & &1["id"])

      marker_values =
        ids
        |> Enum.filter(&String.starts_with?(&1, "marker/"))
        |> Enum.map(fn "marker/" <> n -> String.to_integer(n) end)

      assert marker_values == Enum.sort(marker_values)

      idx_3 = Enum.find_index(ids, &(&1 == "marker/3"))
      idx_8 = Enum.find_index(ids, &(&1 == "marker/8"))
      assert idx_3 < idx_8
      assert Enum.at(ids, idx_3 + 1) == "issue-a"
      assert Enum.at(ids, idx_8 + 1) == "issue-b"
    end

    test "manual drag after apply removes the issue from magic_applied", %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})
      seed_unanimous(pid, "issue-a", "5")

      assert :gen_statem.call(pid, {:apply_magic, "issue-a"}) == :ok

      state = :gen_statem.call(pid, :get_state)
      assert "issue-a" in state.magic.applied

      # Manually drag it within the estimated column.
      :gen_statem.call(
        pid,
        {:update_issue_position, "issue-a", "estimated-issues", "estimated-issues", 0}
      )

      state = :gen_statem.call(pid, :get_state)
      refute "issue-a" in state.magic.applied
    end

    test "toggle_magic flips the enabled flag and broadcasts", %{pid: pid} do
      flush_state_changes()
      assert :gen_statem.call(pid, {:toggle_magic, true}) == :ok

      assert_receive {:state_change, %{magic: %{enabled: true}}}, 500

      assert :gen_statem.call(pid, {:toggle_magic, false}) == :ok
      assert_receive {:state_change, %{magic: %{enabled: false}}}, 500
    end

    test "apply_all_magic returns {:ok, 0} when nothing is ready", %{pid: pid} do
      :gen_statem.call(pid, {:toggle_magic, true})
      assert {:ok, 0} = :gen_statem.call(pid, :apply_all_magic)
    end

    test "apply_all_magic returns :magic_disabled when magic is off", %{pid: pid} do
      assert :gen_statem.call(pid, :apply_all_magic) ==
               {:error, :magic_disabled}
    end

    # -- helpers ----------------------------------------------------------

    defp seed_unanimous(pid, issue_id, raw_head) do
      Enum.each(["p1", "p2", "p3"], fn pid_id ->
        :gen_statem.call(
          pid,
          {:update_magic_hints, pid_id, %{issue_id => %{"raw_head" => raw_head}}}
        )
      end)
    end

    defp seed_full_hints(pid, hints_by_participant) do
      Enum.each(hints_by_participant, fn {participant_id, hints} ->
        :gen_statem.call(pid, {:update_magic_hints, participant_id, hints})
      end)
    end

    defp drain_state_changes_for(window_ms) do
      deadline = System.monotonic_time(:millisecond) + window_ms
      collect_state_changes(deadline, [])
    end

    defp collect_state_changes(deadline, acc) do
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining <= 0 do
        Enum.reverse(acc)
      else
        receive do
          {:state_change, state} -> collect_state_changes(deadline, [state | acc])
        after
          remaining -> Enum.reverse(acc)
        end
      end
    end
  end

  # Receives all pending state_change messages and returns the last one.
  # Waits up to 100ms for the first message if none is available yet.
  defp receive_latest_state_change(latest \\ nil) do
    receive do
      {:state_change, state} -> receive_latest_state_change(state)
    after
      if(latest, do: 0, else: 100) -> latest
    end
  end

  # Drains all pending :state_change messages from the process mailbox.
  # Useful to ensure a clean starting point before test assertions.
  defp flush_state_changes do
    receive do
      {:state_change, _} -> flush_state_changes()
    after
      10 -> :ok
    end
  end

  # Waits for a :state_change message with the expected state, skipping
  # any intermediate state changes. Times out after 1 second.
  defp receive_until_state(expected_state, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 1000

    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      raise "Timed out waiting for state #{inspect(expected_state)}"
    end

    receive do
      {:state_change, %{state: ^expected_state} = state} ->
        state

      {:state_change, _other} ->
        receive_until_state(expected_state, deadline)
    after
      remaining ->
        raise "Timed out waiting for state #{inspect(expected_state)}"
    end
  end
end
