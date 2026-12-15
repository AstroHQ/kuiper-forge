defmodule KuiperCoordinator.ProtoTest.StatusBeforeHost do
  @moduledoc """
  `cirunner.agent.AgentStatus` as a coordinator built before the `host` field decodes it, cut
  down to two fields. For the wire-compatibility test in `proto_test.exs`.
  """
  use Protobuf, syntax: :proto3

  field :hostname, 5, type: :string
  field :supports_image_checks, 15, type: :bool, json_name: "supportsImageChecks"
end
