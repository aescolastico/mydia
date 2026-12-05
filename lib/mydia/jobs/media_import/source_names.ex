defmodule Mydia.Jobs.MediaImport.SourceNames do
  @moduledoc "Validates native filename hints against the import's discovered, owned payload files."

  alias Mydia.Downloads.{Client, Usenet, Workspace}
  alias Mydia.Downloads.Structs.FileHints

  @lookup_timeout_ms 5_000

  def for_download([], _download), do: %{}

  def for_download(files, %{workspace_path: workspace, download_client_id: id} = download)
      when is_binary(workspace) and workspace != "" and is_binary(id) and id != "" do
    owned_paths =
      files |> Enum.filter(&owned_payload?(download, &1.path)) |> MapSet.new(& &1.path)

    if download.download_client == Usenet.name() and MapSet.size(owned_paths) > 0 do
      task = Task.async(fn -> fetch(id) end)

      case Task.yield(task, @lookup_timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, %FileHints{workspace_path: ^workspace, files: hints}}} ->
          validated_hints(hints, owned_paths)

        _ ->
          %{}
      end
    else
      %{}
    end
  end

  def for_download(_files, _download), do: %{}

  defp fetch(id) do
    case Usenet.client_configs() do
      [config] -> Client.Usenet.file_hints(config, id)
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp validated_hints(hints, owned_paths) do
    hints
    |> Enum.filter(&MapSet.member?(owned_paths, &1.path))
    |> Enum.group_by(& &1.path, & &1.name_hint)
    |> Enum.reduce(%{}, fn {path, names}, accepted ->
      put_hint(accepted, path, Enum.uniq(names))
    end)
  end

  defp put_hint(accepted, path, [name]) do
    if safe_basename?(name), do: Map.put(accepted, path, name), else: accepted
  end

  defp put_hint(accepted, path, _conflicting) do
    # A conflict must remain distinct from absence so fallback cannot choose.
    Map.put(accepted, path, :conflict)
  end

  defp owned_payload?(download, path) do
    payload = Workspace.payload(download.workspace_path)

    Path.type(path) == :absolute and Path.expand(path) == path and
      String.starts_with?(path, payload <> "/") and Workspace.owns?(download, path)
  end

  defp safe_basename?(name) do
    byte_size(name) in 1..255 and String.valid?(name) and name not in [".", ".."] and
      String.trim(name) != "" and not String.contains?(name, ["/", "\\"]) and
      not Regex.match?(~r/[\x00-\x1F\x7F]/, name)
  end
end
