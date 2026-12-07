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
    |> reject_blank_interval(attrs)
    |> validate_number(:interval_hours,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 24 * 30
    )
  end

  # Ecto casts a blank field to its default (24), which would save a schedule the admin didn't
  # pick; a blank interval in the form is an error instead.
  defp reject_blank_interval(changeset, attrs) do
    value = Map.get(attrs, "interval_hours", Map.get(attrs, :interval_hours, :absent))

    if is_binary(value) and String.trim(value) == "" do
      add_error(changeset, :interval_hours, "can't be blank", validation: :required)
    else
      changeset
    end
  end
end
