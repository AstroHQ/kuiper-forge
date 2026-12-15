defmodule KuiperCoordinator.Repo.Migrations.CreateHostSamples do
  use Ecto.Migration

  # what each agent's host was doing (AgentStatus.host), one row per sample. Kept for
  # [metrics] host_retention_days, so there is no link to the agent's row to clean up
  def change do
    create table(:host_samples, primary_key: false) do
      add :agent_id, :string, null: false, primary_key: true
      # the agent's own stamp: it tells one sample from the next and nothing else
      add :sampled_at, :bigint, null: false, primary_key: true
      # unix millis here when the sample arrived, which is what the charts go by
      add :at, :bigint, null: false
      add :cpu_usage, :float
      add :cpu_cores, :integer
      add :memory_used, :bigint
      add :memory_total, :bigint
      add :storage_used, :bigint
      add :storage_total, :bigint
    end

    create index(:host_samples, [:at])

    # the last the agent said about its hardware, kept for when it's offline
    alter table(:agents) do
      add :cpu_model, :string
      add :arch, :string
    end
  end
end
