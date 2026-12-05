defmodule Mydia.Downloads.ImportTracking do
  @moduledoc "Per-file import checkpoints and throttled, measured progress."
  import Ecto.Query, only: [from: 2]
  alias Mydia.Downloads.{ImportFile, Lifecycle}
  alias Mydia.Downloads.Structs.ImportProgress
  alias Mydia.Library.MediaFile
  alias Mydia.{Repo, Storage}

  @context {__MODULE__, :context}
  @interval 3_000

  def start(id, job_id, partial?) do
    Process.put(@context, {id, job_id, partial?, %ImportProgress{}, 0})
  end

  def stop, do: Process.delete(@context)

  def job_id do
    case Process.get(@context) do
      {_, job_id, _, _, _} -> job_id
      nil -> nil
    end
  end

  def prepare(files) do
    prepare_inventory(Process.get(@context), files)

    update(
      fn p ->
        %{
          p
          | total_files: length(files),
            total_bytes: Enum.reduce(files, 0, &(&1.size + &2)),
            measurable: true
        }
      end,
      true
    )
  end

  defp prepare_inventory(nil, _files), do: :ok

  defp prepare_inventory({id, _, _, _, _}, files) do
    Enum.each(files, fn
      %{path: _} = file ->
        case ensure_file(id, file) do
          {:ok, _} -> :ok
          {:error, reason} -> raise "Cannot checkpoint import source: #{inspect(reason)}"
        end

      _ ->
        :ok
    end)
  end

  @doc "A disappeared or failed required file cannot silently turn into success on retry."
  def check_inventory(id) do
    unfinished =
      from(f in ImportFile,
        where: f.download_id == ^id,
        where: f.state in ~w(pending placing placed failed)
      )
      |> Repo.exists?()

    if unfinished, do: {:error, :incomplete_import_inventory}, else: :ok
  end

  def blocked?(id),
    do: Repo.exists?(from(f in ImportFile, where: f.download_id == ^id and f.state == "blocked"))

  def files(download_id) do
    from(f in ImportFile, where: f.download_id == ^download_id, order_by: f.source_path)
    |> Repo.all()
  end

  def with_file(download, file, fun) do
    case Repo.get(Mydia.Downloads.Download, download.id) do
      %{removal_requested_at: nil} -> :ok
      _ -> throw(:import_cancelled)
    end

    with {:ok, checkpoint} <- ensure_file(download.id, file) do
      update(&%{&1 | current_file: file.name, current_bytes: 0}, true)

      result =
        case registered_file(checkpoint) do
          {:ok, media_file} -> {:ok, media_file}
          :missing -> fun.()
        end

      record_result(checkpoint, result)

      update(
        fn p ->
          done? = match?({:ok, _}, result) or match?({:skipped, _}, result)

          %{
            p
            | completed_files: p.completed_files + if(done?, do: 1, else: 0),
              completed_bytes: p.completed_bytes + if(done?, do: file.size, else: 0),
              current_file: nil,
              current_bytes: 0
          }
        end,
        true
      )

      result
    end
  rescue
    error ->
      record_exception(download.id, file.path, error)
      reraise error, __STACKTRACE__
  end

  defp ensure_file(id, file) do
    case Repo.get_by(ImportFile, download_id: id, source_path: file.path) do
      nil ->
        mtime =
          case File.stat(file.path, time: :posix) do
            {:ok, stat} -> stat.mtime
            _ -> nil
          end

        %ImportFile{}
        |> ImportFile.changeset(%{
          download_id: id,
          source_path: file.path,
          source_size: file.size,
          source_mtime: mtime
        })
        |> Repo.insert()

      %{source_size: size} = checkpoint when size == file.size ->
        {:ok, checkpoint}

      _ ->
        {:error, {:source_size_changed, file.path}}
    end
  end

  defp registered_file(%{state: "imported", media_file_id: id}) when is_binary(id) do
    with %MediaFile{} = file <- Repo.get(MediaFile, id) |> Repo.preload(:library_path),
         nil <- file.trashed_at,
         {:ok, source} <- Storage.source(file),
         {:ok, %{size: size}} when size == file.size <- Storage.stat(source) do
      {:ok, file}
    else
      _ -> :missing
    end
  end

  defp registered_file(_), do: :missing

  @doc "Record the exact destination before any bytes are placed."
  def placing(nil, _source, _destination), do: :ok

  def placing(download_id, source, destination) do
    case Repo.get_by(ImportFile, download_id: download_id, source_path: source) do
      nil ->
        :ok

      checkpoint ->
        checkpoint
        |> ImportFile.changeset(%{destination_path: destination, state: "placing", error: nil})
        |> Repo.update!()

        :ok
    end
  end

  def placed(nil, _source, _destination), do: :ok

  def placed(download_id, source, destination) do
    from(f in ImportFile, where: f.download_id == ^download_id and f.source_path == ^source)
    |> Repo.update_all(
      set: [state: "placed", destination_path: destination, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  defp record_result(checkpoint, {:ok, media_file}) do
    destination = media_file |> Repo.preload(:library_path) |> MediaFile.absolute_path()
    attrs = %{state: "imported", media_file_id: media_file.id, error: nil}
    attrs = if destination, do: Map.put(attrs, :destination_path, destination), else: attrs
    checkpoint |> ImportFile.changeset(attrs) |> Repo.update!()
  end

  defp record_result(checkpoint, {:skipped, _}), do: set_result(checkpoint, "skipped", nil)

  defp record_result(checkpoint, {:unresolved, _}),
    do: set_result(checkpoint, "blocked", "Needs matching")

  defp record_result(checkpoint, {:error, reason}),
    do: set_result(checkpoint, "failed", Storage.redact_text(inspect(reason)))

  defp set_result(checkpoint, state, error),
    do: checkpoint |> ImportFile.changeset(%{state: state, error: error}) |> Repo.update!()

  defp record_exception(id, path, error) do
    from(f in ImportFile, where: f.download_id == ^id and f.source_path == ^path)
    |> Repo.update_all(
      set: [
        state: "failed",
        error: Storage.redact_text(Exception.message(error)),
        updated_at: DateTime.utc_now()
      ]
    )
  rescue
    _ -> :ok
  end

  @doc "Called by the copy loop with the actual number of bytes written."
  def bytes_written(bytes), do: update(&%{&1 | current_bytes: bytes}, false)

  defp update(fun, force?) do
    case Process.get(@context) do
      {id, job_id, partial?, progress, last} ->
        progress = fun.(progress)
        now = System.monotonic_time(:millisecond)
        publish? = force? or now - last >= @interval

        publish(publish? and not partial?, id, job_id, progress)

        Process.put(@context, {id, job_id, partial?, progress, if(publish?, do: now, else: last)})
        :ok

      nil ->
        :ok
    end
  end

  defp publish(false, _, _, _), do: :ok

  defp publish(true, id, job_id, progress) do
    if Lifecycle.progress(id, job_id, progress) == :cancelled, do: throw(:import_cancelled)
  end
end
