defmodule KuiperCoordinator.Repo.Migrations.CreateAgentImageSchedules do
  use Ecto.Migration

  # one row per agent that has an image-update schedule; agents without a row are never
  # updated on a schedule, only by Update now
  def change do
    create table(:agent_image_schedules, primary_key: false) do
      add :agent_id, :string, primary_key: true
      add :enabled, :boolean, null: false, default: true
      add :interval_hours, :integer, null: false, default: 24
      add :last_run_at, :utc_datetime_usec
      add :next_run_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:agent_image_schedules, [:next_run_at], where: "enabled")
  end
end
