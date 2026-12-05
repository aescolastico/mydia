defmodule Mydia.Downloads.Workspace do
  @moduledoc "Stable, UUID-owned download directories. Existing downloads retain their layout."
  alias Mydia.Downloads.{BuiltIn, Download, History}

  def managed?(config), do: config.type in [:usenet, :debrid] or BuiltIn.managed?(config)

  def prepare(config, id) when is_binary(id) do
    if managed?(config) do
      with {:ok, _uuid} <- Ecto.UUID.cast(id),
           %Download{} = download <- History.get_download(id),
           root <- download.workspace_path || Path.join(download_root(config), id),
           {:ok, _} <- History.update_download(download, %{workspace_path: root}),
           :ok <- File.mkdir_p(payload(root)) do
        {:ok, payload(root)}
      else
        nil -> {:error, :download_not_found}
        :error -> {:error, :invalid_download_id}
        {:error, _} = error -> error
      end
    else
      {:ok, nil}
    end
  end

  def prepare(_config, _id), do: {:ok, nil}

  def download_root(config) do
    case Map.get(config, :download_directory) do
      path when is_binary(path) and path != "" ->
        Path.expand(path)

      _ ->
        if File.dir?("/data"),
          do: "/data/downloads",
          else: Path.join(System.tmp_dir!(), "mydia-downloads")
    end
  end

  def payload(root), do: Path.join(root, "payload")
  def extracted(root), do: Path.join(root, "extracted")

  @doc "A source must stay inside its recorded workspace, including through symlinks."
  def owns?(%{workspace_path: nil}, _path), do: true

  def owns?(%{workspace_path: root}, path) do
    root = Path.expand(root)
    path = Path.expand(path)
    relative = Path.relative_to(path, root)

    not match?({:ok, %{type: :symlink}}, File.lstat(root)) and
      relative != path and relative != "." and
      not Enum.any?(Path.split(relative), &(&1 == "..")) and
      regular_ancestors?(root, Path.split(relative))
  end

  defp regular_ancestors?(_root, []), do: true

  defp regular_ancestors?(root, [part | rest]) do
    path = Path.join(root, part)

    case File.lstat(path) do
      {:ok, %{type: :symlink}} -> false
      {:ok, _} -> regular_ancestors?(path, rest)
      _ -> false
    end
  end
end
