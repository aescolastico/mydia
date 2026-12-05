defmodule MydiaWeb.DownloadsLive.ProcessingTest do
  use ExUnit.Case, async: true
  alias Mydia.Downloads.{Lifecycle, StatusFilter}
  alias Mydia.Downloads.Structs.EnrichedDownload
  alias MydiaWeb.DownloadsLive.ListView

  defp download(attrs) do
    struct!(
      %EnrichedDownload{
        id: "tracked",
        title: "Release",
        download_client: "client",
        status: "completed",
        progress: 100.0
      },
      attrs
    )
  end

  test "import progress replaces transfer progress and remains in Active" do
    row =
      download(
        processing_stage: "importing",
        processing_state: "running",
        processing_progress: %{
          "measurable" => true,
          "total_bytes" => 400,
          "completed_bytes" => 100,
          "current_bytes" => 50
        }
      )

    assert ListView.stage_percent(row) == 37.5
    assert StatusFilter.filter([row], :active) == [row]
    assert StatusFilter.filter([row], :imported) == []
    assert ListView.row_kind(row) == :queue
    assert {_, "Importing"} = ListView.status_badge(row)
  end

  test "unknown phase progress stays indeterminate instead of showing a completed transfer" do
    row = download(processing_stage: "waiting_import", processing_state: "queued")
    assert ListView.progress_indeterminate?(row)
    checking = download(status: "checking", processing_stage: "verifying")
    assert ListView.progress_indeterminate?(checking)
    extraction = %{checking | processing_stage: "extracting", stage_percent: 40.0}
    assert ListView.stage_percent(extraction) == 40.0
  end

  test "blocked imports and legacy unresolved imports stay active" do
    for row <- [
          download(processing_stage: "importing", processing_state: "blocked"),
          download(imported_at: DateTime.utc_now(), match_status: "unresolved_files")
        ] do
      refute Lifecycle.complete?(row)
      assert StatusFilter.filter([row], :active) == [row]
      assert StatusFilter.filter([row], :imported) == []
    end
  end

  test "successful import belongs only to Imported while its client keeps seeding" do
    row =
      download(
        status: "seeding",
        processing_stage: "complete",
        processing_state: "complete",
        imported_at: DateTime.utc_now()
      )

    assert StatusFilter.filter([row], :active) == []
    assert StatusFilter.filter([row], :imported) == [row]
  end
end
