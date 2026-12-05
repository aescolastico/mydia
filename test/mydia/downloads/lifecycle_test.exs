defmodule Mydia.Downloads.LifecycleTest do
  use Mydia.DataCase, async: false
  import Mydia.DownloadsFixtures
  alias Mydia.Downloads.{Download, ImportTracking, Lifecycle, Workspace}
  alias Mydia.Repo

  @moduletag :tmp_dir

  setup do
    engine = if Mydia.DB.postgres?(), do: Oban.Engines.Basic, else: Oban.Engines.Lite
    start_supervised!({Oban, repo: Repo, engine: engine, testing: :manual})
    :ok
  end

  test "completion and the unique full-import handoff commit or roll back together" do
    download = download_fixture()

    assert {:error, :interrupted} =
             Repo.transaction(fn ->
               assert {:ok, job} = Lifecycle.queue_import(download)
               assert job.queue == "media_import"
               assert Repo.get!(Download, download.id).processing_job_id == job.id
               Repo.rollback(:interrupted)
             end)

    assert Repo.reload!(download).completed_at == nil
    assert Repo.aggregate(Oban.Job, :count) == 0
    assert Lifecycle.events(download.id) == []

    assert {:ok, first} = Lifecycle.queue_import(download)
    assert {:ok, duplicate} = Lifecycle.queue_import(download)
    assert duplicate.conflict?
    assert duplicate.id == first.id
    assert Repo.aggregate(Oban.Job, :count) == 1
    assert Repo.reload!(download).processing_stage == "waiting_import"
  end

  test "a slow executing import is neither reset nor duplicated, even after a day" do
    download = download_fixture()
    {:ok, job} = Lifecycle.queue_import(download)
    old = DateTime.add(DateTime.utc_now(), -172_800, :second)

    job
    |> Ecto.Changeset.change(state: "executing", inserted_at: old, attempted_at: old)
    |> Repo.update!()

    {:ok, _} =
      Lifecycle.transition(download.id, "importing", "running", %{processing_job_id: job.id})

    {:ok, existing} = Lifecycle.queue_import(download)
    assert existing.id == job.id
    Lifecycle.reconcile()
    assert Repo.aggregate(Oban.Job, :count) == 1
    assert Repo.reload!(download).processing_stage == "importing"
    assert Repo.get!(Oban.Job, job.id).state == "executing"
  end

  test "restart recovery reuses the interrupted job and missing handoffs are repaired" do
    interrupted = download_fixture()
    {:ok, job} = Lifecycle.queue_import(interrupted)
    job |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
    {:ok, 1} = Mydia.Jobs.reset_interrupted_jobs()
    missing = download_fixture(completed_at: DateTime.utc_now())
    Lifecycle.reconcile()
    assert Repo.aggregate(Oban.Job, :count) == 2
    assert Repo.get!(Oban.Job, job.id).state == "available"
    assert Repo.reload!(missing).processing_job_id
  end

  test "blocked partial imports stay visible and do not spin in reconciliation" do
    download =
      download_fixture(
        completed_at: DateTime.utc_now(),
        match_status: "unresolved_files",
        processing_stage: "importing",
        processing_state: "blocked"
      )

    Lifecycle.reconcile()
    assert Repo.aggregate(Oban.Job, :count) == 0
    refute Lifecycle.complete?(download)
    assert Lifecycle.pending?(Map.put(download, :status, "completed"))
    {:ok, job} = Lifecycle.retry_import(download)
    assert job.queue == "media_import"
    assert Repo.reload!(download).processing_state == "queued"
  end

  test "a worker failure that could not update the download is recovered from Oban" do
    download = download_fixture()
    {:ok, job} = Lifecycle.queue_import(download)

    {:ok, _} =
      Lifecycle.transition(download.id, "importing", "running", %{processing_job_id: job.id})

    retry_at = DateTime.add(DateTime.utc_now(), 300, :second)

    job
    |> Ecto.Changeset.change(
      state: "retryable",
      attempt: 1,
      scheduled_at: retry_at,
      errors: [
        %{
          "error" => "database checkout timeout",
          "attempt" => 1,
          "at" => DateTime.to_iso8601(DateTime.utc_now())
        }
      ]
    )
    |> Repo.update!()

    Lifecycle.reconcile()

    assert %{processing_state: "retrying", processing_error: "database checkout timeout"} =
             Repo.reload!(download)

    assert Repo.aggregate(Oban.Job, :count) == 1
  end

  test "same-title acquisitions have separate persistent UUID workspaces", %{tmp_dir: root} do
    config = %{type: :usenet, download_directory: root}
    first = download_fixture(title: "Same release")
    second = download_fixture(title: "Same release")
    {:ok, one} = Workspace.prepare(config, first.id)
    {:ok, two} = Workspace.prepare(config, second.id)
    assert one == Path.join([root, first.id, "payload"])
    assert two == Path.join([root, second.id, "payload"])
    File.write!(Path.join(one, "video.mkv"), "one")
    File.write!(Path.join(two, "video.mkv"), "two")
    first = Repo.reload!(first)
    assert Workspace.owns?(first, Path.join(one, "video.mkv"))
    refute Workspace.owns?(first, Path.join(two, "video.mkv"))
    File.ln_s!(two, Path.join(one, "neighbor"))
    refute Workspace.owns?(first, Path.join(one, "neighbor/video.mkv"))

    assert {:ok, ^one} =
             Workspace.prepare(%{config | download_directory: root <> "-changed"}, first.id)

    refute File.exists?(Path.join(root, "incomplete"))
    refute File.exists?(Path.join(root, "complete"))
  end

  test "inventory is checkpointed before placement and a disappeared file blocks completion", %{
    tmp_dir: root
  } do
    download = download_fixture()
    {:ok, _} = Lifecycle.transition(download.id, "importing", "running")
    ImportTracking.start(download.id, nil, false)

    paths =
      Enum.map(["first.mkv", "second.mkv"], fn name ->
        path = Path.join(root, name)
        File.write!(path, "video")
        %{name: name, path: path, size: 5}
      end)

    ImportTracking.prepare(paths)
    assert length(ImportTracking.files(download.id)) == 2
    [first, second] = paths
    ImportTracking.with_file(download, first, fn -> {:skipped, :already_owned} end)
    File.rm!(second.path)
    assert {:error, :incomplete_import_inventory} = ImportTracking.check_inventory(download.id)
    assert is_nil(Repo.reload!(download).imported_at)
    ImportTracking.stop()
  end

  test "a failed file checkpoints its error, preserves its source, and retries the same identity",
       %{tmp_dir: root} do
    download = download_fixture()
    path = Path.join(root, "movie.mkv")
    File.write!(path, "source bytes")
    file = %{path: path, name: "movie.mkv", size: File.stat!(path).size}
    ImportTracking.start(download.id, nil, false)
    on_exit(&ImportTracking.stop/0)
    {:ok, _} = Lifecycle.transition(download.id, "importing", "running")
    ImportTracking.prepare([file])

    assert_raise DBConnection.ConnectionError, fn ->
      ImportTracking.with_file(download, file, fn ->
        raise DBConnection.ConnectionError, "injected checkout timeout"
      end)
    end

    assert File.read!(path) == "source bytes"
    [checkpoint] = ImportTracking.files(download.id)
    assert checkpoint.state == "failed"
    assert checkpoint.error =~ "checkout timeout"

    assert {:skipped, :already_owned} =
             ImportTracking.with_file(download, file, fn -> {:skipped, :already_owned} end)

    assert [%{id: id, state: "skipped"}] = ImportTracking.files(download.id)
    assert id == checkpoint.id
    assert Repo.reload!(download).processing_progress["completed_files"] == 1
  end
end
