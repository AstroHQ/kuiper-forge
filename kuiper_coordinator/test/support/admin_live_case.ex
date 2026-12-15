defmodule KuiperCoordinatorWeb.AdminLiveCase do
  @moduledoc """
  Setup the admin page tests share: a signed-in admin, and helpers for an agent row and for a
  live connection that reports a status.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      use KuiperCoordinatorWeb.ConnCase, async: false
      @moduletag :capture_log
      import Phoenix.LiveViewTest
      import KuiperCoordinatorWeb.AdminLiveCase

      # after ConnCase's own setup, which makes the conn
      setup :sign_in
    end
  end

  @doc "Makes an admin and signs the test's conn in as them."
  def sign_in(%{conn: conn}) do
    old = Application.get_env(:kuiper_coordinator, :admin)
    Application.put_env(:kuiper_coordinator, :admin, session_timeout_secs: 3600)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:kuiper_coordinator, :admin, old || [])
    end)

    KuiperCoordinator.Admin.LoginThrottle.reset()
    {:ok, _} = KuiperCoordinator.Admin.create_user("alice", "correct horse", "correct horse")

    conn =
      Phoenix.ConnTest.dispatch(conn, KuiperCoordinatorWeb.Endpoint, :post, "/admin/login", %{
        "username" => "alice",
        "password" => "correct horse"
      })

    %{conn: Phoenix.ConnTest.recycle(conn)}
  end

  def agent!(id, attrs \\ %{}) do
    KuiperCoordinator.Repo.insert!(
      struct(
        %KuiperCoordinator.Agents.Agent{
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

  @doc """
  A live connection for `id` reporting `status`. It accepts every command and sends the test
  `{:command, id, payload}`, so a test sees what an agent was told to do.
  """
  def connect!(id, status) do
    test = self()

    ExUnit.Callbacks.start_supervised!(
      {Task,
       fn ->
         :ok =
           KuiperCoordinator.AgentRegistry.register(id, %{
             hostname: id,
             agent_type: "tart",
             status: status,
             vm_names: []
           })

         send(test, {:registered, id})
         command_loop(test, id)
       end},
      id: {:agent, id}
    )

    receive do
      {:registered, ^id} -> :ok
    after
      1_000 -> raise "agent #{id} didn't register"
    end
  end

  defp command_loop(test, id) do
    receive do
      {:send_command, caller, ref, cid, payload} ->
        send(test, {:command, id, payload})
        ack = %Cirunner.Agent.CommandAck{command_id: cid, accepted: true}
        send(caller, {ref, {:ack, ack}})
        command_loop(test, id)
    end
  end
end
