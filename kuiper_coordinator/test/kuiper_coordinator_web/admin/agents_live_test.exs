defmodule KuiperCoordinatorWeb.Admin.AgentsLiveTest do
  @moduledoc """
  The Agents page: every agent with search, provider and state filters in the URL, cards or a
  list, and Register agent, whose dialog shows a kfr1_ bundle once that decodes to the token and
  URL, and lists and deletes the pending tokens.
  """
  use KuiperCoordinatorWeb.ConnCase, async: false
  @moduletag :capture_log
  import Phoenix.LiveViewTest

  alias Cirunner.Agent.AgentStatus
  alias KuiperCoordinator.{Admin, AgentRegistry, Agents, Repo}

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

  # a live connection owned by a process that stays up for the test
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

  test "search, provider and state filter the agents, and stay in the URL", %{conn: conn} do
    agent!("agent_mac")
    agent!("agent_pve", %{agent_type: "proxmox", hostname: "pve"})
    agent!("agent_gone", %{revoked_at: DateTime.utc_now()})
    connect!("agent_mac", %AgentStatus{labels: ["self-hosted", "macos", "arm64"], max_vms: 2})

    {:ok, view, _} = live(conn, ~p"/admin/agents")
    assert has_element?(view, "#agent-count", "3")
    assert has_element?(view, "#agent-agent_mac", "Tart · arm64")
    assert has_element?(view, "#agent-agent_pve", "Offline")
    assert has_element?(view, "#agent-agent_gone", "Revoked")
    assert has_element?(view, ~s|#admin-nav a[aria-current="page"]|, "Agents")

    view |> form("#agent-filter", %{"provider" => "proxmox", "q" => "pv"}) |> render_change()
    assert_patch(view, ~p"/admin/agents?#{[q: "pv", provider: "proxmox"]}")
    assert has_element?(view, "#agent-agent_pve")
    refute has_element?(view, "#agent-agent_mac")

    # labels are searched too
    view |> form("#agent-filter", %{"provider" => "", "q" => "ARM64"}) |> render_change()
    assert has_element?(view, "#agent-agent_mac")
    refute has_element?(view, "#agent-agent_pve")

    view |> form("#agent-filter", %{"q" => "nothing-like-this"}) |> render_change()
    assert has_element?(view, "#agents-empty", "No agents match")

    {:ok, view, _} = live(conn, ~p"/admin/agents?state=revoked&view=list")
    assert has_element?(view, "#agents[data-view=list] #agent-agent_gone")
    refute has_element?(view, "#agent-agent_mac")
    # a revoked agent can't be paused
    refute has_element?(view, "#available-agent_gone")
  end

  test "the menu pauses an agent without leaving the page", %{conn: conn} do
    agent!("agent_a")
    {:ok, view, _} = live(conn, ~p"/admin/agents?q=agent")

    assert has_element?(view, "#agent-menu-agent_a #available-agent_a", "Pause agent")
    view |> element("#available-agent_a") |> render_click()
    assert Agents.get_agent("agent_a").unavailable_at
    assert has_element?(view, "#available-agent_a", "Resume agent")
    # still the same filtered page
    assert has_element?(view, ~s|#agent-filter input[name=q][value="agent"]|)
  end

  test "an unreadable CA shows the reason inside the modal and keeps the page alive", %{
    conn: conn
  } do
    old = Application.get_env(:kuiper_coordinator, :agent_grpc)

    missing =
      Path.join(System.tmp_dir!(), "kc-no-ca-#{System.unique_integer([:positive])}/ca.crt")

    Application.put_env(:kuiper_coordinator, :agent_grpc,
      ca_cert: missing,
      server_trust_mode: "ca"
    )

    on_exit(fn -> Application.put_env(:kuiper_coordinator, :agent_grpc, old || []) end)

    {:ok, view, _} = live(conn, ~p"/admin/agents")
    view |> element("#register-agent") |> render_click()

    error = view |> element("#register-modal #register-error") |> render()
    assert error =~ "Couldn&#39;t build the registration bundle"
    assert error =~ "cannot read server CA certificate"
    refute has_element?(view, "#register-modal #register-token")
    assert Process.alive?(view.pid)
    assert render(view) =~ "No pending tokens"
    assert Agents.list_registration_tokens() == []

    view |> element("#register-close") |> render_click()
    refute has_element?(view, "#register-modal")
  end

  test "Register agent opens a modal with just the kfr1_ bundle to copy", %{conn: conn} do
    {ca_cert, ca_key} = KuiperCoordinator.AgentGrpcCase.fixture_ca()
    KuiperCoordinator.CA.install!(ca_cert, ca_key)
    {:ok, view, _html} = live(conn, ~p"/admin/agents")
    refute has_element?(view, "#pending-tokens")
    refute has_element?(view, "#register-modal")

    view |> element("#register-agent") |> render_click()
    assert has_element?(view, "#register-modal.modal.modal-open")
    assert has_element?(view, "#register-modal", "Copy it now, it won't be shown again")
    # keyboard users land in the dialog and Tab stays there
    assert has_element?(view, "#register-modal #register-box.modal-box[phx-mounted]")
    assert has_element?(view, "#register-box #register-box-start[tabindex]")

    shown = view |> element("#register-modal #register-token") |> render()

    # the bundle alone is what Copy takes: no command around it, no agent assumed
    [_, bundle] = Regex.run(~r/>\s*(kfr1_[A-Za-z0-9_-]+)\s*</, shown)

    # wraps inside the modal instead of squeezing into a column or running off the edge
    assert shown =~ ~r/class="[^"]*break-all/
    assert shown =~ ~r/class="[^"]*whitespace-pre-wrap/
    assert has_element?(view, "#register-copy[phx-hook][data-copy-target='#register-token']")

    # the command for the chosen kind of agent, with the bundle in it
    assert has_element?(view, "#register-kind-tart[aria-checked=true]")
    assert view |> element("#register-command") |> render() =~ "kuiper-tart-agent register"

    for agent <- ~w(proxmox libvirt) do
      view |> element("#register-kind-#{agent}") |> render_click()
      assert has_element?(view, "#register-kind-#{agent}[aria-checked=true]")
      command = view |> element("#register-command") |> render()
      assert command =~ "kuiper-#{agent}-agent register &#39;#{bundle}&#39;"
    end

    # the hook owns the label, so a refresh patch can't undo "Copied"
    assert has_element?(view, "#register-copy #register-copy-label[phx-update='ignore']", "Copy")

    [%{token: token, created_by: "alice"}] = Agents.list_registration_tokens()

    json =
      bundle
      |> String.trim_leading("kfr1_")
      |> Base.url_decode64!(padding: false)
      |> Jason.decode!()

    assert json["t"] == token
    assert json["u"] == "https://ci.example:9543"
    assert json["m"] == "ca"

    # the new token is listed as pending, by its prefix only
    assert has_element?(view, "#tokens #token-#{Agents.token_handle(token)}")
    refute view |> element("#registration") |> render() =~ bundle
  end

  test "closing the modal drops the bundle; the token stays pending until deleted", %{conn: conn} do
    {ca_cert, ca_key} = KuiperCoordinator.AgentGrpcCase.fixture_ca()
    KuiperCoordinator.CA.install!(ca_cert, ca_key)
    {:ok, view, _} = live(conn, ~p"/admin/agents")

    view |> element("#register-agent") |> render_click()
    shown = view |> element("#register-token") |> render()
    [_, bundle] = Regex.run(~r/(kfr1_[A-Za-z0-9_-]+)/, shown)

    html = view |> element("#register-close") |> render_click()
    refute has_element?(view, "#register-modal")
    refute html =~ bundle
    assert :sys.get_state(view.pid).socket.assigns.new_bundle == nil

    [%{token: token}] = Agents.list_registration_tokens()
    handle = Agents.token_handle(token)

    # the pending count opens the list without making a token or showing a bundle
    assert has_element?(view, "#pending-tokens", "1 pending")
    view |> element("#pending-tokens") |> render_click()
    assert has_element?(view, "#register-modal #token-#{handle}")
    refute has_element?(view, "#register-token")
    assert [_] = Agents.list_registration_tokens()

    # Create token makes a fresh one; the old bundle never comes back
    view |> element("#register-another") |> render_click()
    refute view |> element("#register-token") |> render() =~ bundle
    assert [_, _] = Agents.list_registration_tokens()

    view |> element("#register-modal") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(view, "#register-modal")

    view |> element("#pending-tokens") |> render_click()
    view |> element("#token-#{handle} button") |> render_click()
    refute has_element?(view, "#token-#{handle}")
  end
end
