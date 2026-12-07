defmodule KuiperCoordinator.ImageUpdates.Schedule do
  @moduledoc "An agent's image-update schedule: every `interval_hours`, while enabled."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:agent_id, :string, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "agent_image_schedules" do
    field :enabled, :boolean, default: true
    field :interval_hours, :integer, default: 24
    field :last_run_at, :utc_datetime_usec
    field :next_run_at, :utc_datetime_usec

    timestamps()
  end

  @doc false
  def changeset(schedule, attrs) do
    schedule
    |> cast(attrs, [:enabled, :interval_hours])
    |> validate_required([:enabled, :interval_hours])
    |> validate_number(:interval_hours,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 24 * 30
    )
  end
end
