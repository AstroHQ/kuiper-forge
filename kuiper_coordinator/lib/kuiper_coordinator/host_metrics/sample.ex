defmodule KuiperCoordinator.HostMetrics.Sample do
  @moduledoc """
  One reading of an agent's host. `at` is unix millis on the coordinator, `sampled_at` the agent's
  own stamp. A figure the agent couldn't read is nil. `cpu_usage` is 0 to 1, sizes are bytes.
  """
  use Ecto.Schema

  @primary_key false
  schema "host_samples" do
    field :agent_id, :string, primary_key: true
    field :sampled_at, :integer, primary_key: true
    field :at, :integer
    field :cpu_usage, :float
    field :cpu_cores, :integer
    field :memory_used, :integer
    field :memory_total, :integer
    field :storage_used, :integer
    field :storage_total, :integer
  end
end
