defmodule Mydia.Repo.Migrations.TrackDownloadLifecycle do
  use Ecto.Migration

  def change do
    alter table(:downloads) do
      add :cleanup_error, :text
      add :workspace_path, :text
      add :processing_stage, :text
      add :processing_state, :text
      add :processing_progress, :map
      add :processing_started_at, :utc_datetime_usec
      add :processing_updated_at, :utc_datetime_usec
      add :processing_job_id, :bigint
      add :processing_error, :text
    end

    # Existing acquisitions keep their paths. Surface their unfinished imports
    # immediately, including older partial imports that stamped imported_at.
    execute(
      """
      UPDATE downloads
      SET processing_stage = CASE WHEN import_failed_at IS NULL AND
          (match_status IS NULL OR match_status <> 'unresolved_files')
          THEN 'waiting_import' ELSE 'importing' END,
        processing_state = CASE
          WHEN match_status = 'unresolved_files' THEN 'blocked'
          WHEN import_next_retry_at IS NOT NULL THEN 'retrying'
          WHEN import_failed_at IS NOT NULL THEN 'blocked'
          ELSE 'queued' END,
        processing_error = import_last_error,
        processing_started_at = CURRENT_TIMESTAMP,
        processing_updated_at = CURRENT_TIMESTAMP
      WHERE (completed_at IS NOT NULL AND imported_at IS NULL)
        OR match_status = 'unresolved_files'
      """,
      "SELECT 1"
    )

    create table(:download_import_files, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :download_id, references(:downloads, type: :binary_id, on_delete: :delete_all),
        null: false

      add :source_path, :text, null: false
      add :source_size, :bigint, null: false
      add :source_mtime, :bigint
      add :destination_path, :text
      add :state, :text, null: false, default: "pending"
      add :error, :text
      add :media_file_id, references(:media_files, type: :binary_id, on_delete: :nilify_all)
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:download_import_files, [:download_id, :source_path])

    create table(:download_stage_events, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :download_id, references(:downloads, type: :binary_id, on_delete: :delete_all),
        null: false

      add :stage, :text, null: false
      add :state, :text, null: false
      add :detail, :text
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:download_stage_events, [:download_id, :inserted_at])
    create index(:downloads, [:processing_state, :processing_updated_at])
  end
end
