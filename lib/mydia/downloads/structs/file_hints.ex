defmodule Mydia.Downloads.Structs.FileHints do
  @moduledoc "Original filename hints reported by a native download's owned workspace."

  alias Mydia.Downloads.Structs.FileHint

  @enforce_keys [:workspace_path, :files]
  defstruct [:workspace_path, :files]

  def from_response(%{"workspace_path" => workspace, "files" => files})
      when (is_binary(workspace) or is_nil(workspace)) and is_list(files) do
    Enum.reduce_while(files, {:ok, []}, fn
      %{"path" => path, "name_hint" => name}, {:ok, hints}
      when is_binary(path) and is_binary(name) ->
        {:cont, {:ok, [%FileHint{path: path, name_hint: name} | hints]}}

      _, _ ->
        {:halt, {:error, :invalid_file_hints}}
    end)
    |> case do
      {:ok, hints} -> {:ok, %__MODULE__{workspace_path: workspace, files: Enum.reverse(hints)}}
      error -> error
    end
  end

  def from_response(_), do: {:error, :invalid_file_hints}
end
