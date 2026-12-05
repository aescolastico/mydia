defmodule Mydia.Downloads.Structs.ImportProgress do
  @moduledoc "Measured work for the current import attempt."
  @derive Jason.Encoder
  defstruct total_bytes: 0,
            completed_bytes: 0,
            total_files: 0,
            completed_files: 0,
            current_file: nil,
            current_bytes: 0,
            measurable: false

  def from_map(nil), do: %__MODULE__{}
  def from_map(%__MODULE__{} = progress), do: progress

  def from_map(data) do
    Enum.reduce(Map.from_struct(%__MODULE__{}), %__MODULE__{}, fn {key, default}, progress ->
      Map.put(progress, key, Map.get(data, Atom.to_string(key), Map.get(data, key, default)))
    end)
  end

  def percent(%__MODULE__{measurable: false}), do: nil

  def percent(%__MODULE__{total_bytes: total} = p) when total > 0,
    do: min(100.0, (p.completed_bytes + p.current_bytes) * 100.0 / total)

  def percent(%__MODULE__{total_files: total} = p) when total > 0,
    do: min(100.0, p.completed_files * 100.0 / total)

  def percent(_), do: nil
end
