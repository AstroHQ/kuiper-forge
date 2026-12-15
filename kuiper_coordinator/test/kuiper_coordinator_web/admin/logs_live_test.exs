defmodule KuiperCoordinatorWeb.Admin.LogsLiveTest do
  @moduledoc """
  The Agent logs tab under Diagnostics: every agent's lines with the agent named, agent, level and text filters
  and paging in the URL, and a live tail that appends only new lines.
  """
  use KuiperCoordinatorWeb.AdminLiveCase

  alias KuiperCoordinator.{Agents, Repo}
  alias KuiperCoordinator.Agents.LogLine

  defp log!(agent_id, ts, level, message) do
    Repo.insert!(%LogLine{
      agent_id: agent_id,
      ts: ts,
      seq: 0,
      level: level,
      target: "agent",
      message: message
    })
  end

  defp seed do
    agent!("agent_a", %{hostname: "mac-studio-01"})
    agent!("agent_b", %{hostname: "linux-02"})
    t = 1_796_000_000_000_000
    log!("agent_a", t, 3, "runner mac-1 started")
    log!("agent_b", t + 1, 1, "image pull failed: no space left")
    log!("agent_a", t + 2, 4, "heartbeat")
  end

  test "no agents, or no lines yet, says which", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/admin/logs")
    assert has_element?(view, "#log-empty", "No agents registered")

    agent!("agent_a")
    {:ok, view, _} = live(conn, ~p"/admin/logs")
    assert has_element?(view, "#log-empty", "No logs yet")
    assert has_element?(view, ~s|#admin-nav a[aria-current="page"]|, "Diagnostics")
    assert has_element?(view, ~s|#diagnostics-tabs a[aria-current="page"]|, "Agent logs")
    assert has_element?(view, ~s|#diagnostics-tabs a[href="/admin/errors"]|, "Errors")
  end

  test "every agent's lines, oldest first, each naming its agent", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/logs")

    assert has_element?(view, "#log-count", "3")
    html = view |> element("#log-view") |> render()
    at = fn text -> html |> :binary.match(text) |> elem(0) end
    assert at.("runner mac-1 started") < at.("image pull failed")
    assert at.("image pull failed") < at.("heartbeat")

    assert has_element?(
             view,
             ~s|#log-view a.log-agent[href="/admin/agents/agent_b/logs"]|,
             "linux-02"
           )

    assert has_element?(view, "#log-view .log-error", "ERROR")
  end

  test "agent, level and text filters are in the URL", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/logs")

    view |> form("#log-filter", %{"agent" => "agent_b"}) |> render_change()
    assert_patch(view, ~p"/admin/logs?agent=agent_b")
    assert has_element?(view, "#log-view", "image pull failed")
    refute has_element?(view, "#log-view", "heartbeat")

    {:ok, view, _} = live(conn, ~p"/admin/logs?level=info")
    assert has_element?(view, "#log-count", "2")
    refute has_element?(view, "#log-view", "heartbeat")

    {:ok, view, _} = live(conn, ~p"/admin/logs?q=SPACE")
    assert has_element?(view, "#log-count", "1")
    assert has_element?(view, ~s|#log-search[value="SPACE"]|)

    {:ok, view, _} = live(conn, ~p"/admin/logs?q=nothing-like-this")
    assert has_element?(view, "#log-empty", "No log lines match")

    # an agent or cursor the page doesn't know is ignored
    {:ok, view, _} = live(conn, ~p"/admin/logs?agent=agent_nope&before=abc&level=loud")
    assert has_element?(view, "#log-count", "3")
  end

  test "pages back by row id, and an older page isn't live", %{conn: conn} do
    agent!("agent_a")
    t = 1_796_000_000_000_000

    rows =
      for i <- 1..501,
          do: %{
            agent_id: "agent_a",
            ts: t + i,
            seq: 0,
            level: 3,
            target: "t",
            message: "line #{i}",
            inserted_at: DateTime.utc_now()
          }

    Repo.insert_all(LogLine, rows)

    {:ok, view, _} = live(conn, ~p"/admin/logs")
    assert has_element?(view, "#log-count", "500")
    refute has_element?(view, "#log-view", "line 1 ")
    assert has_element?(view, "#live")

    # a new line pushes the oldest one off the live page, "Load older" then starts at that one
    {:ok, tail, _} = live(conn, ~p"/admin/logs?live=1")

    :ok =
      Agents.insert_log_batch(
        "agent_a",
        [%{timestamp_micros: t + 600, seq: 0, level: "INFO", target: "t", message: "line 502"}],
        0
      )

    _ = :sys.get_state(tail.pid)
    assert has_element?(tail, "#log-view", "line 502")
    refute has_element?(tail, "#log-view", "line 2 ")
    tail |> element("#older-logs") |> render_click()
    assert has_element?(tail, "#log-count", "2")
    assert has_element?(tail, "#log-view", "line 2")

    view |> element("#older-logs") |> render_click()
    assert has_element?(view, "#log-count", "1")
    assert has_element?(view, "#log-view .log-message", "line 1")
    assert has_element?(view, "#newest-logs")
    refute has_element?(view, "#live")
  end

  test "a short page offers the rows below its scan, except for one agent's lines" do
    seed()
    # nothing below the oldest row
    assert Agents.fleet_logs_below(nil) == nil

    far = Agents.last_fleet_log_id() + 1_000_000
    assert Agents.fleet_logs_below(far) < far
    assert Agents.fleet_logs_below(far, agent_id: "agent_a") == nil

    # one agent's lines are read however far down they are
    assert [_, _] = Agents.fleet_logs(5, far, 10, agent_id: "agent_a")
    assert [] = Agents.fleet_logs(5, far, 10)
  end

  test "live tail appends new lines from any agent, at the chosen filters", %{conn: conn} do
    seed()
    {:ok, view, _} = live(conn, ~p"/admin/logs?live=1&level=info")
    assert has_element?(view, "#log-count", "2")

    records = fn level, message ->
      ts = System.os_time(:microsecond)
      [%{timestamp_micros: ts, seq: 1, level: level, target: "agent", message: message}]
    end

    :ok = Agents.insert_log_batch("agent_b", records.("INFO", "disk freed"), 0)
    :ok = Agents.insert_log_batch("agent_a", records.("TRACE", "too quiet to show"), 0)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#log-view", "disk freed")
    refute has_element?(view, "#log-view", "too quiet to show")
    assert has_element?(view, "#log-count", "3")

    # two agents' uploads can commit out of id order: a row below one already shown still gets in, in place
    late = log!("agent_a", System.os_time(:microsecond), 3, "committed late")
    newer = log!("agent_b", System.os_time(:microsecond), 3, "committed first")
    Repo.delete!(late)
    send(view.pid, {:new_logs, newer.id, newer.id})
    assert has_element?(view, "#log-view", "committed first")

    Repo.insert!(%{late | __meta__: %Ecto.Schema.Metadata{state: :built, source: "agent_logs"}})
    send(view.pid, {:new_logs, late.id, late.id})
    html = view |> element("#log-view") |> render()
    assert html =~ "committed late"
    at = &(html |> :binary.match(&1) |> elem(0))
    assert at.("committed late") < at.("committed first")
    assert newer.id > late.id

    # the same batch heard twice adds nothing
    send(view.pid, {:new_logs, late.id, newer.id})
    assert has_element?(view, "#log-count", "5")

    # without live, an upload doesn't change the page
    {:ok, still, _} = live(conn, ~p"/admin/logs")
    :ok = Agents.insert_log_batch("agent_b", records.("INFO", "arrived later"), 0)
    _ = :sys.get_state(still.pid)
    refute has_element?(still, "#log-view", "arrived later")
  end
end
