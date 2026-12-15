defmodule KuiperCoordinator.ProtoTest do
  # The generated modules must speak the same wire format as the Rust agents.
  # The golden bytes below come from protoc itself (the canonical encoder), e.g.
  #
  #     printf 'registration_token: "tok-123" ...' |
  #       protoc --encode=cirunner.agent.RegisterRequest \
  #         -I ../kuiper-agent-proto/proto agent.proto | od -An -tx1
  #
  # so a wrong field number or type in the generated code fails here.
  use ExUnit.Case, async: true

  alias Cirunner.Agent.{
    AgentMessage,
    AgentStatus,
    CapacityLimit,
    CoordinatorMessage,
    CreateRunnerCommand,
    HostMetrics,
    LabelSet,
    RegisterRequest,
    VmInfo
  }

  @register_request_hex "0a07746f6b2d313233120a6d61632d6d696e692d311a0474617274"

  @agent_status_hex "0a8401080110031a230a04766d2d31120872756e6e65722d311a0772756e6e696e67220831302e302e302e352a0a6d61632d6d696e692d3132047461727440044a280a0b73656c662d686f737465640a056d61636f7312056d61636f7318022207736571756f696128015205302e392e305a0b0a056d61636f73100220016207666f7267656a6f"

  # hostname: "mac-studio-02" host { sampled_at_ms: 1700000000000 cpu_cores: 24 cpu_usage: 0.5 ... }
  @host_status_hex "2a0d6d61632d73747564696f2d30328201410880d095ffbc3110181d0000003f20808080808803288080808080043080a8abdad82d3880c0a8ca9a3a420e4170706c65204d3220556c7472614a0561726d3634"

  # hostname: "pve-01" host { sampled_at_ms: 5 storage_used_bytes: 40 storage_total_bytes: 100 }
  @partial_host_status_hex "2a067076652d3031820106080530283864"

  defp status do
    %AgentStatus{
      active_vms: 1,
      available_slots: 3,
      vms: [
        %VmInfo{vm_id: "vm-1", name: "runner-1", state: "running", ip_address: "10.0.0.5"}
      ],
      hostname: "mac-mini-1",
      agent_type: "tart",
      max_vms: 4,
      label_sets: [
        %LabelSet{
          labels: ["self-hosted", "macos"],
          limits: ["macos"],
          pool_size: 2,
          id: "sequoia",
          is_default: true
        }
      ],
      agent_version: "0.9.0",
      limits: [%CapacityLimit{name: "macos", max: 2, active: 1}],
      runner_kinds: ["forgejo"]
    }
  end

  test "RegisterRequest decodes protoc's bytes and encodes back to them" do
    bytes = Base.decode16!(@register_request_hex, case: :lower)

    request = RegisterRequest.decode(bytes)

    assert request == %RegisterRequest{
             registration_token: "tok-123",
             hostname: "mac-mini-1",
             agent_type: "tart"
           }

    assert RegisterRequest.encode(request) == bytes
  end

  test "AgentMessage with a status payload round-trips through the wire format" do
    bytes = Base.decode16!(@agent_status_hex, case: :lower)
    message = %AgentMessage{payload: {:status, status()}}

    assert AgentMessage.decode(bytes) == message
    assert message |> AgentMessage.encode() |> AgentMessage.decode() == message
  end

  test "unset optional pool_size stays distinct from zero" do
    unset = %LabelSet{labels: ["linux"]} |> LabelSet.encode() |> LabelSet.decode()
    zero = %LabelSet{labels: ["linux"], pool_size: 0} |> LabelSet.encode() |> LabelSet.decode()

    assert unset.pool_size == nil
    assert zero.pool_size == 0
  end

  test "AgentStatus.host decodes protoc's bytes and encodes back to them" do
    bytes = Base.decode16!(@host_status_hex, case: :lower)

    status = %AgentStatus{
      hostname: "mac-studio-02",
      host: %HostMetrics{
        sampled_at_ms: 1_700_000_000_000,
        cpu_cores: 24,
        cpu_usage: 0.5,
        memory_used_bytes: 105_226_698_752,
        memory_total_bytes: 137_438_953_472,
        storage_used_bytes: 1_570_000_000_000,
        storage_total_bytes: 2_000_000_000_000,
        cpu_model: "Apple M2 Ultra",
        arch: "arm64"
      }
    }

    assert AgentStatus.decode(bytes) == status
    assert AgentStatus.encode(status) == bytes
  end

  test "a host sample without a CPU reading has none, and a status without a host has no host" do
    partial = @partial_host_status_hex |> Base.decode16!(case: :lower) |> AgentStatus.decode()
    assert partial.host.cpu_usage == nil
    assert {partial.host.storage_used_bytes, partial.host.storage_total_bytes} == {40, 100}

    idle = %HostMetrics{cpu_usage: 0.0} |> HostMetrics.encode() |> HostMetrics.decode()
    assert idle.cpu_usage == 0.0

    # an agent from before the field
    {:status, old} = AgentMessage.decode(Base.decode16!(@agent_status_hex, case: :lower)).payload
    assert old.host == nil
  end

  test "a coordinator from before AgentStatus.host reads a status that has one" do
    old =
      KuiperCoordinator.ProtoTest.StatusBeforeHost.decode(
        Base.decode16!(@host_status_hex, case: :lower)
      )

    assert old.hostname == "mac-studio-02"
    assert old.supports_image_checks == false
  end

  test "CoordinatorMessage oneof round-trips" do
    message = %CoordinatorMessage{
      payload: {:create_runner, %CreateRunnerCommand{command_id: "cmd-1", vm_name: "r-1"}}
    }

    assert message |> CoordinatorMessage.encode() |> CoordinatorMessage.decode() == message
  end

  test "generated gRPC services expose the proto's rpcs" do
    assert Cirunner.Agent.RegistrationService.Service.__meta__(:name) ==
             "cirunner.agent.RegistrationService"

    rpcs = Cirunner.Agent.AgentService.Service.__rpc_calls__() |> Enum.map(&elem(&1, 0))
    assert :AgentStream in rpcs
    assert :UploadLogs in rpcs

    assert Cirunner.Management.ManagementService.Service.__meta__(:name) ==
             "cirunner.management.ManagementService"
  end
end
