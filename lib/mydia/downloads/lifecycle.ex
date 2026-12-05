defmodule Mydia.Downloads.Lifecycle do
  @moduledoc "Durable ownership of download processing, scheduling and stage history."
  import Ecto.Query
  alias Mydia.Downloads.{Download, History, StageEvent}
  alias Mydia.Downloads.Structs.ImportProgress
  alias Mydia.Jobs.MediaImport
  alias Mydia.Repo

  @fields [
    :cleanup_error,
    :workspace_path,
    :processing_stage,
    :processing_state,
    :processing_progress,
    :processing_started_at,
    :processing_updated_at,
    :processing_job_id,
    :processing_error
  ]

  def fields, do: @fields
  def state(download), do: Map.take(download, @fields)

  def pending?(download) do
    not complete?(download) and
      (Map.get(download, :processing_state) in ~w(queued running retrying blocked) or
         (is_nil(download.imported_at) and
            download.status in ~w(downloading seeding completed checking paused queued grabbing)) or
         download.match_status == "unresolved_files")
  end

  def complete?(download),
    do:
      (Map.get(download, :processing_state) == "complete" and not is_nil(download.imported_at)) or
        (is_nil(Map.get(download, :processing_state)) and not is_nil(download.imported_at) and
           download.match_status != "unresolved_files")

  @doc "Records the transport milestone and schedules its import in the same transaction."
  def queue_import(%Download{id: id}, args \\ %{}) do
    result = Repo.transaction(fn -> enqueue(Repo.get!(Download, id), args) end)
    if match?({:ok, _}, result), do: History.broadcast_download_update(id)
    result
  end

  defp enqueue(download, args) do
    if download.removal_requested_at || complete?(download) do
      nil
    else
      job =
        MediaImport.new(Map.merge(%{"download_id" => download.id}, args))
        |> Mydia.Jobs.insert()
        |> unwrap!()

      record_handoff(download, job)
      job
    end
  end

  defp record_handoff(_download, %{state: "executing"}), do: :ok

  defp record_handoff(download, job) do
    transition!(download, "waiting_import", "queued", %{
      completed_at: download.completed_at || DateTime.truncate(DateTime.utc_now(), :second),
      processing_job_id: job.id,
      processing_error: nil
    })
  end

  defp unwrap!({:ok, value}), do: value
  defp unwrap!({:error, error}), do: Repo.rollback(error)

  @doc "Retry the import in place, preserving its workspace and successful file checkpoints."
  def retry_import(%Download{id: id}) do
    result = Repo.transaction(fn -> retry_current(Repo.get!(Download, id)) end)
    if match?({:ok, _}, result), do: History.broadcast_download_update(id)
    result
  end

  defp retry_current(download) do
    if download.removal_requested_at, do: Repo.rollback(:removal_pending)
    if complete?(download), do: Repo.rollback(:already_imported)
    attrs = Map.put(Download.cleared_import_failure_attrs(), :imported_at, nil)
    updated = History.update_download(download, attrs) |> unwrap!()
    job = enqueue(updated, %{})
    if job.state in ~w(scheduled retryable suspended), do: Oban.retry_job(job.id)
    job
  end

  @doc "Persist transport stages without overwriting an import already in progress."
  def observe(%{db_completed_at: completed}) when not is_nil(completed), do: :ok

  def observe(download) do
    stage = transport_stage(download.processing_stage)
    state = transport_state(download.status)
    observe_current(Repo.get(Download, download.id), stage, state, download)
    :ok
  end

  defp transport_stage(stage) when stage in ~w(verifying repairing extracting grabbing), do: stage
  defp transport_stage(_), do: "downloading"
  defp transport_state(state) when state in ~w(failed missing), do: "blocked"
  defp transport_state(state) when state in ~w(queued paused grabbing), do: "queued"
  defp transport_state(_), do: "running"

  defp observe_current(%{completed_at: nil} = stored, stage, state, download) do
    if stored.processing_stage != stage || stored.processing_state != state do
      transition(download.id, stage, state, %{
        processing_error: download.error_message || download.client_error_detail
      })
    end
  end

  defp observe_current(_, _, _, _), do: :ok

  def with_details(download) do
    %{
      download
      | stage_events: events(download.id),
        import_files: Mydia.Downloads.ImportTracking.files(download.id)
    }
  end

  def transition(id, stage, state, attrs \\ %{}) do
    result =
      Repo.transaction(fn -> change_current(Repo.get(Download, id), stage, state, attrs) end)

    if match?({:ok, _}, result), do: History.broadcast_download_update(id)
    result
  end

  defp change_current(nil, _, _, _), do: Repo.rollback(:download_not_found)

  defp change_current(download, stage, state, attrs) do
    cond do
      download.removal_requested_at && state == "complete" -> Repo.rollback(:removal_pending)
      complete?(download) && state != "complete" -> download
      true -> transition!(download, stage, state, attrs)
    end
  end

  defp transition!(download, stage, state, attrs) do
    now = DateTime.utc_now()
    changed? = download.processing_stage != stage or download.processing_state != state

    attrs =
      Map.merge(attrs, %{
        processing_stage: stage,
        processing_state: state,
        processing_updated_at: now,
        processing_started_at: if(changed?, do: now, else: download.processing_started_at)
      })

    updated =
      case download |> Download.changeset(attrs) |> Repo.update() do
        {:ok, updated} -> updated
        {:error, error} -> Repo.rollback(error)
      end

    if changed? do
      Repo.insert!(%StageEvent{
        download_id: download.id,
        stage: stage,
        state: state,
        detail: Map.get(attrs, :processing_error)
      })
    end

    updated
  end

  @doc "Keeps high-frequency progress separate from stage transition history."
  def progress(id, job_id, %ImportProgress{} = progress) do
    query =
      from d in Download,
        where:
          d.id == ^id and d.processing_stage == "importing" and d.processing_state == "running",
        where: is_nil(d.removal_requested_at)

    query = if job_id, do: where(query, [d], d.processing_job_id == ^job_id), else: query

    {count, _} =
      Repo.update_all(query,
        set: [
          processing_progress: Map.from_struct(progress),
          processing_updated_at: DateTime.utc_now()
        ]
      )

    if count > 0 do
      History.broadcast_download_update(id)
      :ok
    else
      :cancelled
    end
  end

  def events(id) do
    from(e in StageEvent, where: e.download_id == ^id, order_by: [desc: e.inserted_at], limit: 30)
    |> Repo.all()
    |> Enum.reverse()
  end

  @doc "Retries missing handoffs without considering a healthy slow copy abandoned."
  def reconcile do
    sync_failed_attempts()
    active = Mydia.Jobs.active_full_media_import_download_ids()

    downloads =
      from(d in Download,
        where: not is_nil(d.completed_at) and is_nil(d.imported_at),
        where: is_nil(d.removal_requested_at),
        where: is_nil(d.processing_state) or d.processing_state != "blocked",
        where: is_nil(d.import_failed_at) or not is_nil(d.import_next_retry_at)
      )
      |> Repo.all()

    for download <- downloads,
        not MapSet.member?(active, download.id),
        is_nil(download.import_next_retry_at) or
          DateTime.compare(download.import_next_retry_at, DateTime.utc_now()) != :gt do
      queue_import(download)
    end

    :ok
  end

  # If the import worker could not write its own error (for example during a
  # database outage), Oban's recorded attempt becomes the recovery evidence.
  defp sync_failed_attempts do
    from(d in Download,
      join: j in Oban.Job,
      on: d.processing_job_id == j.id,
      where: is_nil(d.imported_at) and is_nil(d.removal_requested_at),
      where: d.processing_state in ["running", "queued"],
      where: j.state in ["retryable", "discarded", "cancelled"],
      select: {d, j}
    )
    |> Repo.all()
    |> Enum.each(&record_job_failure/1)
  end

  defp record_job_failure({download, job}) do
    error = List.last(job.errors || []) || %{}

    message =
      Mydia.Storage.redact_text(error["error"] || "Import worker stopped before completion")
      |> String.slice(0, 1000)

    retry? = job.state == "retryable"

    transition(download.id, "importing", if(retry?, do: "retrying", else: "blocked"), %{
      processing_error: message,
      import_last_error: message,
      import_failed_at: download.import_failed_at || DateTime.utc_now(),
      import_next_retry_at: if(retry?, do: job.scheduled_at),
      import_retry_count: job.attempt
    })
  end
end
