defmodule KuiperCoordinatorWeb.Admin.AgentLiveTest do
  @moduledoc """
  Agent detail and agent logs pages (parity UI4, UI5): 404 for unknown agents, registration and
  live limits with split labels, only this agent's runners, revoke, the availability switch
  persisting, logs oldest first with a level filter, `before` paging at 500, and live tail.
  """
  use KuiperCoordinatorWeb.ConnCase, async: false
  @moduletag :capture_log
  import Phoenix.LiveViewTest

  alias Cirunner.Agent.{AgentStatus, CapacityLimit, LabelSet}
  alias KuiperCoordinator.{Admin, AgentRegistry, Agents, Repo, Runners}
  alias KuiperCoordinator.Agents.LogLine

  setup %{conn: conn} do
    old = Application.get_env(:kuiper_coordinator, :admin)

    Application.put_env(:kuiper_coordinator, :admin,
      session_timeout_secs: 3600,
      coordinator_url: "https://ci.example:9543"
    )

    on_exit(fn -> Application.put_env(:kuiper_coordinator, :admin, old || []) end)
    Admin.LoginThrottle.reset()
    {:ok, _} = Admin.create_user("alice", "correct horse", "correct horse")
    conn = post(conn, ~p"/admin/login", %{"username" => "alice", "password" => "correct horse"})
    %{conn: recycle(conn)}
  end

  defp agent!(id, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Agents.Agent{
          agent_id: id,
          hostname: "#{id}.local",
          agent_type: "tart",
          max_vms: 2,
          serial_number: id,
          expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
        },
        attrs
      )
    )
  end

  defp connect!(id, status) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok =
          AgentRegistry.register(id, %{
            hostname: id,
            agent_type: "tart",
            status: status,
            vm_names: []
          })

        send(test, :registered)
        receive do: (:stop -> :ok)
      end)

    assert_receive :registered
    on_exit(fn -> send(pid, :stop) end)
  end

  defp runner!(name, agent_id, attrs \\ %{}) do
    {:ok, _} =
      Runners.add_runner(
        Map.merge(
          %{
            runner_name: name,
            agent_id: agent_id,
            vm_name: name,
            runner_scope: {:org, "astro"},
            forge: "github"
          },
          attrs
        )
      )
  end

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

  describe "agent detail" do
    test "unknown agent is a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/agents/agent_nope") end
    end

    test "shows registration, live limits, split labels and only its runners", %{conn: conn} do
      agent!("agent_mac", %{agent_version: "0.9.1"})
      agent!("agent_other")

      connect!("agent_mac", %AgentStatus{
        labels: ["self-hosted", "macos"],
        label_sets: [
          %LabelSet{labels: ["self-hosted", "macos"], is_default: true},
          %LabelSet{labels: ["self-hosted", "macos", "sequoia"]}
        ],
        max_vms: 2,
        limits: [
          %CapacityLimit{name: "total", max: 5, external: 1, active: 1},
          %CapacityLimit{name: "macos", max: 2, external: 0, active: 1}
        ]
      })

      runner!("mac-0001", "agent_mac", %{
        job_name: "build",
        repository: "astro/luna",
        workflow_name: "CI"
      })

      runner!("other-0001", "agent_other")

      {:ok, view, html} = live(conn, ~p"/admin/agents/agent_mac")
      assert html =~ "agent_mac.local"
      assert html =~ "0.9.1"
      assert has_element?(view, "#agent-status", "Online")
      assert has_element?(view, "#agent-kind", "Tart")
      assert has_element?(view, "#agent-capacity", "/ 5 VMs")
      assert has_element?(view, "#agent-capacity", "/ 2 macOS")
      assert has_element?(view, "#agent-limits", "1 external")
      assert has_element?(view, "#agent-labels", "sequoia")
      assert has_element?(view, "#runners #runner-mac-0001", "luna / build")
      refute has_element?(view, "#runner-other-0001")
      assert has_element?(view, "#agent-runner-count", "1")

      # the tabs are pages of their own, and the agent's nav item is Agents
      for tab <- ["", "/runners", "/images", "/logs"] do
        assert has_element?(view, ~s|#agent-tabs a[href="/admin/agents/agent_mac#{tab}"]|)
      end

      assert has_element?(view, ~s|#agent-tabs a[aria-current="page"]|, "Overview")
      assert has_element?(view, ~s|#admin-nav a[aria-current="page"]|, "Agents")
    end

    test "the Runners tab lists every active runner with its phase", %{conn: conn} do
      agent!("agent_a")
      now = System.system_time(:millisecond)

      for {name, job, times} <- [
            {"r-job", "build",
             %{acked_at: now - 50_000, started_at: now - 40_000, job_started_at: now - 30_000}},
            {"r-boot", "test", %{acked_at: now - 5_000}},
            {"r-old", "lint", nil}
          ] do
        runner!(name, "agent_a", %{
          job_key: "github:#{name}",
          job_name: job,
          repository: "astro/app"
        })

        if times do
          KuiperCoordinator.RunHistory.insert_run!(
            Map.merge(
              %{
                runner_name: name,
                agent_id: "agent_a",
                hostname: "agent_a.local",
                agent_type: "tart",
                forge: "github",
                requested_at: now - 60_000,
                image: "tahoe"
              },
              times
            )
          )
        end
      end

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_a/runners")

      assert has_element?(view, "#stat-runners", "3")
      assert has_element?(view, ~s|#agent-tabs a[aria-current="page"]|, "Runners")
      assert has_element?(view, "#runner-r-job", "Running")
      assert has_element?(view, "#runner-r-job", "tahoe")
      assert has_element?(view, "#runner-r-job", "app / build")
      assert has_element?(view, "#runner-r-boot", "Starting")
      # a runner the history doesn't know
      assert has_element?(view, "#runner-r-old", "Active")

      # a runner's row opens its job in the drawer, and the drawer's URL closes it
      view |> element("#runner-r-job") |> render_click()
      assert_patch(view, ~p"/admin/agents/agent_a/runners?#{[job: "github:r-job"]}")
      assert has_element?(view, "#job-drawer")
    end

    test "range and percentile are in the URL, and an unknown one falls back", %{conn: conn} do
      agent!("agent_mac")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac?range=7d&pct=p95")
      assert has_element?(view, ~s|#agent-range option[value="7d"][selected]|)
      assert has_element?(view, ~s|#percentile a[aria-current="true"]|, "P95")

      view |> form("#agent-range", %{"range" => "1h"}) |> render_change()
      assert_patch(view, ~p"/admin/agents/agent_mac?#{[range: "1h", pct: "p95"]}")

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac?range=nope&pct=p12")
      assert has_element?(view, ~s|#agent-range option[value="24h"][selected]|)
      assert has_element?(view, ~s|#percentile a[aria-current="true"]|, "P50")
      # nothing finished: unknown, not zero
      assert has_element?(view, "#perf-queue [data-value]", "—")
    end

    test "dashboard links each agent to its page", %{conn: conn} do
      agent!("agent_mac")
      {:ok, view, _} = live(conn, ~p"/admin/dashboard")
      assert has_element?(view, ~s|#agent-agent_mac a[href="/admin/agents/agent_mac"]|)
    end

    test "availability switch persists across a reload", %{conn: conn} do
      agent!("agent_mac")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac")
      refute has_element?(view, "#agent-status", "paused")
      assert has_element?(view, "#available-agent_mac", "Pause agent")
      view |> element("#available-agent_mac") |> render_click()
      assert Agents.get_agent("agent_mac").unavailable_at
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac")
      # it isn't connected, and the pause is kept for when it is
      assert has_element?(view, "#agent-status", "Offline, paused")
      # the notices stay on every tab
      assert has_element?(view, "#agent-notice-paused")
      assert has_element?(view, "#agent-notice-offline")
      {:ok, logs, _} = live(conn, ~p"/admin/agents/agent_mac/logs")
      assert has_element?(logs, "#agent-notice-paused")

      # the logs tab resumes it too
      assert has_element?(logs, "#available-agent_mac", "Resume agent")
      logs |> element("#available-agent_mac") |> render_click()
      refute Agents.get_agent("agent_mac").unavailable_at
      refute has_element?(logs, "#agent-notice-paused")
    end

    test "revoke marks the agent revoked and goes back to the agents", %{conn: conn} do
      agent!("agent_mac")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac")

      assert {:error, {:live_redirect, %{to: "/admin/agents"}}} =
               view |> element("#revoke") |> render_click()

      assert Agents.get_agent("agent_mac").revoked_at
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac")
      assert has_element?(view, "#agent-status", "Revoked")
      refute has_element?(view, "#revoke")
    end
  end

  describe "agent logs" do
    test "unknown agent is a 404", %{conn: conn} do
      assert_error_sent 404, fn -> get(conn, ~p"/admin/agents/agent_nope/logs") end
    end

    test "oldest first, with a level filter", %{conn: conn} do
      agent!("agent_mac")
      log!("agent_mac", 1_000, 3, "first info")
      log!("agent_mac", 2_000, 1, "then an error")
      log!("agent_mac", 3_000, 3, "last info")

      {:ok, _view, html} = live(conn, ~p"/admin/agents/agent_mac/logs")
      [_, a, b, c] = Regex.run(~r/(first info).*(then an error).*(last info)/s, html)
      assert {a, b, c} == {"first info", "then an error", "last info"}

      {:ok, view, html} = live(conn, ~p"/admin/agents/agent_mac/logs?level=error")
      assert html =~ "then an error"
      refute html =~ "first info"
      assert has_element?(view, "#level input[checked][value=error]")
      assert has_element?(view, "#log-count", "1")
    end

    test "malformed level and before params are ignored (F15)", %{conn: conn} do
      agent!("agent_mac")
      log!("agent_mac", 1_000, 3, "first info")

      for query <- ["before=99999999999999999999999_1", "before[]=1_1", "level[]=x"] do
        {:ok, _view, html} = live(conn, "/admin/agents/agent_mac/logs?" <> query)
        assert html =~ "first info", query
      end
    end

    test "pages 500 at a time with a before cursor", %{conn: conn} do
      agent!("agent_mac")
      for i <- 1..501, do: log!("agent_mac", i * 10, 3, "line #{i}-end")

      {:ok, view, html} = live(conn, ~p"/admin/agents/agent_mac/logs")
      refute html =~ "line 1-end"
      assert html =~ "line 2-end"
      assert html =~ "line 501-end"

      href =
        view
        |> element("#older-logs")
        |> render()
        |> then(&Regex.run(~r/href="([^"]+)"/, &1))
        |> List.last()

      {:ok, view, html} = live(conn, String.replace(href, "&amp;", "&"))
      assert html =~ "line 1-end"
      refute html =~ "line 2-end"
      refute has_element?(view, "#older-logs")
      # live tail only on the newest page
      refute has_element?(view, "#live")
    end

    test "live tail picks up new lines", %{conn: conn} do
      agent!("agent_mac")
      log!("agent_mac", 1_000, 3, "old line")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs?live=1")
      log!("agent_mac", 2_000, 3, "new line")
      send(view.pid, :tail)
      assert render(view) =~ "new line"
    end

    test "lines sit in a following terminal box, every level colored and aligned, local times",
         %{conn: conn} do
      agent!("agent_mac")

      for level <- 1..5,
          do: log!("agent_mac", 1_763_840_000_000_000 + level, level, "msg #{level}")

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs")

      # a bounded dark box with the follow-tail hook, and a control to jump back to the newest line
      assert has_element?(view, "#log-view.log-view[phx-hook$='LogView']")
      assert has_element?(view, "#log-jump")

      for name <- ~w(error warn info debug trace) do
        assert has_element?(view, "#log-view .log-level.log-#{name}"), name
      end

      # the level column is padded to five characters, like the Rust page's {:>5}
      assert level_text(view, "info") == " INFO"
      assert level_text(view, "warn") == " WARN"
      assert level_text(view, "error") == "ERROR"

      # times carry the raw instant for the hook to show in local time, full UTC on hover
      assert has_element?(view, "#log-view time.log-time[data-us='1763840000000003']")
      assert has_element?(view, ~s|#log-view time[title="2025-11-22 19:33:20.000003 UTC"]|)
      assert has_element?(view, ".local-tz")
    end

    test "live tail appends lines as they're uploaded, at the chosen level", %{conn: conn} do
      agent!("agent_mac")
      log!("agent_mac", 1_000, 3, "old line")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs?live=1&level=info")

      record = fn ts, level, msg ->
        %{timestamp_micros: ts, seq: 1, level: level, target: "agent", message: msg}
      end

      :ok =
        Agents.insert_log_batch(
          "agent_mac",
          [record.(2_000, "INFO", "pushed line"), record.(2_001, "DEBUG", "too chatty")],
          0
        )

      # appended after what was there, and the DEBUG line is below the chosen level
      assert messages(view) == ["old line", "pushed line"]

      # not following: an upload doesn't touch a page that isn't live
      {:ok, still, _} = live(conn, ~p"/admin/agents/agent_mac/logs")
      :ok = Agents.insert_log_batch("agent_mac", [record.(3_000, "INFO", "later line")], 0)
      assert messages(still) == ["old line", "pushed line", "too chatty"]
      assert messages(view) == ["old line", "pushed line", "later line"]
    end

    test "jump, older and newest controls", %{conn: conn} do
      agent!("agent_mac")
      for i <- 1..501, do: log!("agent_mac", i, 3, "line #{i}")

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs")
      assert has_element?(view, "#log-jump")
      assert has_element?(view, "#older-logs")
      assert has_element?(view, "#log-count", "500")

      view |> element("#older-logs") |> render_click()
      assert has_element?(view, "#newest-logs")
      assert has_element?(view, "#log-count", "1")
    end

    test "search keeps lines whose message or target has the text, and stays in the URL",
         %{conn: conn} do
      agent!("agent_mac")
      log!("agent_mac", 1_000, 3, "Creating runner mac-1")
      log!("agent_mac", 2_000, 3, "heartbeat ok")
      log!("agent_mac", 3_000, 1, "100% of the disk is used")

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs")
      view |> form("#log-filter", %{"q" => "RUNNER", "level" => "trace"}) |> render_change()
      assert_patch(view, ~p"/admin/agents/agent_mac/logs?q=RUNNER")
      assert messages(view) == ["Creating runner mac-1"]

      # the text is matched as written: % is not a wildcard
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs?q=100%25")
      assert messages(view) == ["100% of the disk is used"]
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs?q=h%25k")
      assert messages(view) == []
      assert has_element?(view, "#log-empty", "No log lines match")

      # the live tail appends only what matches
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs?live=1&q=runner")
      log!("agent_mac", 4_000, 3, "heartbeat ok")
      log!("agent_mac", 5_000, 3, "Runner mac-1 registered")
      send(view.pid, :tail)
      assert messages(view) == ["Creating runner mac-1", "Runner mac-1 registered"]
    end

    test "a batch stored right after the live page's snapshot query still shows up",
         %{conn: conn} do
      agent!("agent_mac")
      log!("agent_mac", 1_000, 3, "old line")
      test_pid = self()
      once = :atomics.new(1, [])
      handler = "race-#{System.unique_integer()}"

      # runs in the LiveView process right after its snapshot query returns: the upload commits
      # (and broadcasts) after the snapshot was read but before the page would have subscribed
      :telemetry.attach(
        handler,
        [:kuiper_coordinator, :repo, :query],
        &__MODULE__.store_mid_load/4,
        %{test_pid: test_pid, once: once}
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_mac/logs?live=1")
      assert :atomics.get(once, 1) == 1
      assert messages(view) == ["old line", "racing line"]
    end
  end

  # the message column of each line on the page, top to bottom
  defp messages(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#log-view .log-line .log-message")
    |> Enum.map(&LazyHTML.text/1)
  end

  defp level_text(view, name) do
    view
    |> element("#log-view .log-level.log-#{name}")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  def store_mid_load(_event, _measure, %{source: "agent_logs", query: q}, cfg) do
    if self() != cfg.test_pid and q =~ "LIMIT" and q =~ "DESC" and
         :atomics.compare_exchange(cfg.once, 1, 0, 1) == :ok do
      :ok =
        Agents.insert_log_batch(
          "agent_mac",
          [
            %{
              timestamp_micros: 5_000,
              seq: 1,
              level: "INFO",
              target: "agent",
              message: "racing line"
            }
          ],
          0
        )
    end
  end

  def store_mid_load(_, _, _, _), do: :ok

  describe "images (#47)" do
    alias Cirunner.Agent.{CommandAck, ImageInfo, UpdateImagesCommand}
    alias KuiperCoordinator.ImageUpdates

    # a connected agent that answers commands with an accepted ack and tells the test
    defp image_agent!(id, status) do
      test = self()

      start_supervised!(
        {Task,
         fn ->
           :ok = AgentRegistry.register(id, %{hostname: id, agent_type: "tart", status: status})
           send(test, :registered)
           image_agent_loop(test)
         end},
        id: {:image_agent, id}
      )

      assert_receive :registered
    end

    defp image_agent_loop(test) do
      receive do
        {:send_command, caller, ref, cid, payload} ->
          send(test, {:command, payload})
          send(caller, {ref, {:ack, %CommandAck{command_id: cid, accepted: true}}})
          image_agent_loop(test)

        :stop ->
          :ok
      end
    end

    @images [
      %ImageInfo{
        name: "macos-15",
        source: "ghcr.io/astro/macos:15",
        updated_at: 1_796_000_000
      },
      %ImageInfo{name: "local-dev", last_error: "disk full"}
    ]

    test "lists the agent's images and sends Update all / Update one", %{conn: conn} do
      agent!("agent_img")

      image_agent!("agent_img", %AgentStatus{
        hostname: "agent_img",
        supports_image_updates: true,
        images: @images
      })

      {:ok, view, html} = live(conn, ~p"/admin/agents/agent_img/images")
      assert html =~ "macos-15"
      assert html =~ "ghcr.io/astro/macos:15"
      assert html =~ "2026-11-30 00:53 UTC"
      assert html =~ "disk full"
      # a local image with no source can't be updated
      refute has_element?(view, "#update-image-local-dev")

      assert view |> element("#update-images-all") |> render_click() =~ "Image update sent"
      assert_receive {:command, {:update_images, %UpdateImagesCommand{images: []}}}

      view |> element("#update-image-macos-15") |> render_click()
      assert_receive {:command, {:update_images, %UpdateImagesCommand{images: ["macos-15"]}}}
    end

    test "an UpdateImagesResult shows which images updated and which failed", %{conn: conn} do
      alias Cirunner.Agent.{CommandResult, ImageUpdate, UpdateImagesResult}
      agent!("agent_res")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_res/images")

      result = fn images, success, error ->
        {:agent_event, "agent_res",
         {:result,
          %CommandResult{
            command_id: "c1",
            success: success,
            error: error,
            result: {:update_images, %UpdateImagesResult{images: images}}
          }}}
      end

      send(view.pid, result.([%ImageUpdate{name: "macos-15", success: true}], true, ""))
      assert render(view) =~ "Images updated: macos-15"

      send(
        view.pid,
        result.(
          [
            %ImageUpdate{name: "macos-15", success: true},
            %ImageUpdate{name: "macos-14", success: false, error: "pull failed"}
          ],
          false,
          "macos-14: pull failed"
        )
      )

      assert render(view) =~ "macos-14: pull failed"
    end

    @digest_images [
      %ImageInfo{
        name: "macos-15",
        source: "ghcr.io/astro/macos:15",
        current_digest: "sha256:1111111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        latest_digest: "sha256:2222222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        update_available: true,
        checked_at: 1_796_000_000
      },
      %ImageInfo{
        name: "macos-14",
        source: "ghcr.io/astro/macos:14",
        current_digest: "sha256:3333333333cccccccccccccccccccccccccccccccccccccccccccccccccccccc",
        latest_digest: "sha256:3333333333cccccccccccccccccccccccccccccccccccccccccccccccccccccc",
        checked_at: 1_796_000_000
      },
      %ImageInfo{name: "macos-13", source: "ghcr.io/astro/macos:13"},
      %ImageInfo{
        name: "macos-12",
        source: "ghcr.io/astro/macos:12",
        checked_at: 1_796_000_000,
        check_error: "registry unreachable"
      },
      %ImageInfo{name: "local-dev"}
    ]

    test "digest check: shows Update available / Up to date / Not checked with short digests",
         %{conn: conn} do
      agent!("agent_dig")

      image_agent!("agent_dig", %AgentStatus{
        hostname: "agent_dig",
        supports_image_updates: true,
        images: @digest_images
      })

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_dig/images")

      check = fn name, state ->
        has_element?(view, "#image-#{name}-check[data-state=#{state}]")
      end

      assert check.("macos-15", "update-available")
      # 12-character digests, current -> latest; the full ones are in the hover title
      assert has_element?(view, "#image-macos-15-current-digest", "1111111111aa")
      assert has_element?(view, "#image-macos-15-latest-digest", "2222222222bb")
      assert has_element?(view, ~s(#image-macos-15-digest[title*="latest sha256:2222222222bb"]))
      assert check.("macos-14", "up-to-date")
      assert has_element?(view, "#image-macos-14-current-digest", "3333333333cc")
      refute has_element?(view, "#image-macos-14-latest-digest")
      assert check.("macos-13", "not-checked")
      assert check.("macos-12", "check-failed")
      assert has_element?(view, "#image-macos-12-check-error", "registry unreachable")
      # an image without a source has nothing to check
      refute has_element?(view, "#image-local-dev-check")
      assert has_element?(view, "#images-available", "1 update available")
    end

    test "Check now sends a check_only command and its result says what it found",
         %{conn: conn} do
      alias Cirunner.Agent.{CommandResult, ImageUpdate, UpdateImagesResult}
      agent!("agent_chk")

      image_agent!("agent_chk", %AgentStatus{
        hostname: "agent_chk",
        supports_image_updates: true,
        supports_image_checks: true,
        images: @digest_images
      })

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_chk/images")

      view |> element("#check-images") |> render_click()
      assert has_element?(view, "#flash-info", "Image check sent")

      assert_receive {:command,
                      {:update_images,
                       %UpdateImagesCommand{command_id: cid, images: [], check_only: true}}}

      send(
        view.pid,
        {:agent_event, "agent_chk",
         {:result,
          %CommandResult{
            command_id: cid,
            success: true,
            result:
              {:update_images,
               %UpdateImagesResult{
                 images: [
                   %ImageUpdate{name: "macos-15", success: true},
                   %ImageUpdate{name: "macos-14", success: true}
                 ]
               }}
          }}}
      )

      assert has_element?(view, "#flash-info", "Image check done")
      refute has_element?(view, "#flash-info", "Images updated")
    end

    test "a check's result on another open page isn't reported as images updated (F4)",
         %{conn: conn} do
      alias Cirunner.Agent.{CommandResult, ImageUpdate, UpdateImagesResult}
      agent!("agent_tabs")

      image_agent!("agent_tabs", %AgentStatus{
        hostname: "agent_tabs",
        supports_image_updates: true,
        supports_image_checks: true,
        images: @digest_images
      })

      {:ok, clicker, _} = live(conn, ~p"/admin/agents/agent_tabs/images")
      {:ok, watcher, _} = live(conn, ~p"/admin/agents/agent_tabs/images")

      clicker |> element("#check-images") |> render_click()

      assert_receive {:command,
                      {:update_images, %UpdateImagesCommand{command_id: cid, check_only: true}}}

      # the agent's answer reaches every subscribed page, as agent_server.ex broadcasts it
      AgentRegistry.broadcast(
        {:agent_event, "agent_tabs",
         {:result,
          %CommandResult{
            command_id: cid,
            success: true,
            result:
              {:update_images,
               %UpdateImagesResult{
                 images: [
                   %ImageUpdate{name: "macos-15", success: true},
                   %ImageUpdate{name: "macos-14", success: true}
                 ]
               }}
          }}}
      )

      assert has_element?(clicker, "#flash-info", "Image check done")
      # nothing was pulled, so the other page mustn't say images were updated
      assert has_element?(watcher, "#flash-info", "Image check done")
      refute has_element?(watcher, "#flash-info", "Images updated")
    end

    test "an update result shows skipped images as already current", %{conn: conn} do
      alias Cirunner.Agent.{CommandResult, ImageUpdate, UpdateImagesResult}
      agent!("agent_skip")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_skip/images")

      send(
        view.pid,
        {:agent_event, "agent_skip",
         {:result,
          %CommandResult{
            command_id: "c2",
            success: true,
            result:
              {:update_images,
               %UpdateImagesResult{
                 images: [
                   %ImageUpdate{name: "macos-15", success: true},
                   %ImageUpdate{name: "macos-14", success: true, skipped: true}
                 ]
               }}
          }}}
      )

      assert has_element?(
               view,
               "#flash-info",
               "Images updated: macos-15; already current: macos-14"
             )

      send(
        view.pid,
        {:agent_event, "agent_skip",
         {:result,
          %CommandResult{
            command_id: "c3",
            success: true,
            result:
              {:update_images,
               %UpdateImagesResult{
                 images: [%ImageUpdate{name: "macos-14", success: true, skipped: true}]
               }}
          }}}
      )

      assert has_element?(view, "#flash-info", "All images already current: macos-14")
    end

    test "an agent that predates image checks gets Update all but no Check now",
         %{conn: conn} do
      agent!("agent_prechk")

      image_agent!("agent_prechk", %AgentStatus{
        hostname: "agent_prechk",
        supports_image_updates: true,
        images: @digest_images
      })

      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_prechk/images")
      assert has_element?(view, "#update-images-all")
      refute has_element?(view, "#check-images")

      # a stale page or forged event still isn't sent as a check
      render_click(view, "check_images", %{})
      assert has_element?(view, "#flash-error", "Image check not sent")
      refute_receive {:command, _}, 50
    end

    test "an agent without image-update support says so and has no buttons", %{conn: conn} do
      agent!("agent_old")
      image_agent!("agent_old", %AgentStatus{hostname: "agent_old"})
      {:ok, view, html} = live(conn, ~p"/admin/agents/agent_old/images")
      assert html =~ "doesn&#39;t support image updates"
      refute has_element?(view, "#update-images-all")
    end

    test "the schedule form saves an interval, and can be switched off", %{conn: conn} do
      agent!("agent_sched")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_sched/images")

      html =
        view
        |> form("#image-schedule", schedule: %{enabled: "true", interval_hours: "12"})
        |> render_submit()

      assert html =~ "Schedule saved"

      assert %{enabled: true, interval_hours: 12, next_run_at: %DateTime{}} =
               ImageUpdates.get_schedule("agent_sched")

      view
      |> form("#image-schedule", schedule: %{enabled: "false", interval_hours: "12"})
      |> render_submit()

      assert %{enabled: false, next_run_at: nil} = ImageUpdates.get_schedule("agent_sched")

      html =
        view
        |> form("#image-schedule", schedule: %{enabled: "true", interval_hours: "0"})
        |> render_submit()

      assert html =~ "must be greater than or equal to 1"
    end

    test "an enabled schedule with an empty interval shows an error, not a crash", %{conn: conn} do
      agent!("agent_sched")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_sched/images")

      html =
        view
        |> form("#image-schedule", schedule: %{enabled: "true", interval_hours: ""})
        |> render_submit()

      assert html =~ "can&#39;t be blank"
      assert is_nil(ImageUpdates.get_schedule("agent_sched"))
    end

    test "the page's schedule times follow scheduled runs without a reload", %{conn: conn} do
      agent!("agent_sched")
      {:ok, s} = ImageUpdates.put_schedule("agent_sched", %{interval_hours: 1})
      {:ok, view, html} = live(conn, ~p"/admin/agents/agent_sched/images")
      refute html =~ "Last scheduled update"

      {:ok, _} = ImageUpdates.mark_run(s, ~U[2026-12-07 15:00:00.000000Z])
      send(view.pid, :refresh)
      html = render(view)
      assert html =~ "Last scheduled update 2026-12-07 15:00 UTC"
      assert html =~ "Next update 2026-12-07 16:00 UTC"
    end

    test "a save_schedule event without params is ignored, not a crash", %{conn: conn} do
      agent!("agent_sched")
      {:ok, view, _} = live(conn, ~p"/admin/agents/agent_sched/images")
      render_hook(view, "save_schedule", %{})
      assert render(view) =~ "image-schedule"
      assert is_nil(ImageUpdates.get_schedule("agent_sched"))
    end
  end
end
