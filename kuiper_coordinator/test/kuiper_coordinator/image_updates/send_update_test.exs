defmodule KuiperCoordinator.ImageUpdates.SendUpdateTest do
  @moduledoc """
  Sending an UpdateImagesCommand (#47): only to connected agents that report
  supports_image_updates; an accepted ack is :ok, a "busy" ack is {:error, :busy}; the images
  shown are the ones in the agent's last AgentStatus.
  """
  use KuiperCoordinator.DataCase, async: false
  @moduletag :capture_log

  alias Cirunner.Agent.{AgentStatus, CommandAck, ImageInfo, UpdateImagesCommand}
  alias KuiperCoordinator.{AgentRegistry, ImageUpdates}

  defp fake_agent(id, status, reply) do
    parent = self()

    start_supervised!(
      {Task,
       fn ->
         :ok = AgentRegistry.register(id, %{hostname: id, agent_type: "tart", status: status})
         send(parent, {:up, id})
         loop(parent, reply)
       end},
      id: id
    )

    assert_receive {:up, ^id}
  end

  defp loop(parent, reply) do
    receive do
      {:send_command, caller, ref, cid, payload} ->
        send(parent, {:command, cid, payload})
        send(caller, {ref, {:ack, reply.(cid)}})
        loop(parent, reply)
    end
  end

  defp accept(cid), do: %CommandAck{command_id: cid, accepted: true}

  test "an agent that isn't connected isn't sent anything" do
    assert ImageUpdates.send_update("nobody") == {:error, :not_connected}
    assert ImageUpdates.images("nobody") == []
  end

  test "an agent that doesn't report supports_image_updates isn't sent anything" do
    fake_agent("old", %AgentStatus{hostname: "old"}, &accept/1)
    assert ImageUpdates.send_update("old") == {:error, :unsupported}
    refute_received {:command, _, _}
    refute ImageUpdates.supported?("old")
  end

  test "sends UpdateImagesCommand with the names and returns :ok on an accepted ack" do
    images = [%ImageInfo{name: "macos-15", source: "ghcr.io/astro/macos:15"}]

    fake_agent(
      "new",
      %AgentStatus{hostname: "new", supports_image_updates: true, images: images},
      &accept/1
    )

    assert ImageUpdates.supported?("new")
    assert ImageUpdates.images("new") == images
    assert ImageUpdates.send_update("new") == :ok

    assert_received {:command, cid,
                     {:update_images, %UpdateImagesCommand{command_id: cid, images: []}}}

    assert ImageUpdates.send_update("new", ["macos-15"]) == :ok
    assert_received {:command, _, {:update_images, %UpdateImagesCommand{images: ["macos-15"]}}}
  end

  test "a busy agent is {:error, :busy}; other refusals carry the agent's error" do
    fake_agent(
      "busy",
      %AgentStatus{hostname: "busy", supports_image_updates: true},
      &%CommandAck{command_id: &1, accepted: false, error: "image update already running"}
    )

    fake_agent(
      "broken",
      %AgentStatus{hostname: "broken", supports_image_updates: true},
      &%CommandAck{command_id: &1, accepted: false, error: "tart not found"}
    )

    assert ImageUpdates.send_update("busy") == {:error, :busy}
    assert ImageUpdates.send_update("broken") == {:error, "tart not found"}
  end

  test "a refusal without an error is {:error, :refused}, not an empty reason" do
    fake_agent(
      "silent",
      %AgentStatus{hostname: "silent", supports_image_updates: true},
      &%CommandAck{command_id: &1, accepted: false, error: ""}
    )

    assert ImageUpdates.send_update("silent") == {:error, :refused}
  end
end
