defmodule KuiperCoordinator.RustImport.Value do
  @moduledoc "Reads column values the way the Rust coordinator stores them."

  @doc "A 0/1 or boolean column."
  def truthy(v), do: v in [1, true, "1", "true"]

  @doc "A label list: a JSON array, or comma-separated text in old rows."
  def labels(nil), do: []
  def labels(list) when is_list(list), do: list

  def labels(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, list} when is_list(list) -> list
      _ -> text |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end
  end

  @doc "A JSON object column. Returns an empty map for NULL or anything else."
  def json_map(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  def json_map(_), do: %{}

  @doc "A time column: chrono's to_rfc3339 text (nanoseconds, an offset). Raises on unreadable text."
  def time(nil), do: nil
  def time(""), do: nil

  def time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _} ->
        DateTime.truncate(dt, :microsecond) |> to_usec()

      _ ->
        raise ArgumentError, "the Rust database has a time Phoenix can't read: #{inspect(text)}"
    end
  end

  defp to_usec(%DateTime{microsecond: {us, _}} = dt), do: %{dt | microsecond: {us, 6}}

  @doc "A text column without NUL bytes: SQLite stores them, Postgres refuses the whole insert."
  def text(nil), do: nil
  def text(s) when is_binary(s), do: String.replace(s, <<0>>, "")
end
