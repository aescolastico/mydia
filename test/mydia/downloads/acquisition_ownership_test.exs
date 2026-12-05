defmodule Mydia.Downloads.AcquisitionOwnershipTest do
  use Mydia.DataCase, async: false
  use Oban.Testing, repo: Mydia.Repo

  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures

  alias Mydia.Config.Schema.BuiltInUsenet
  alias Mydia.Downloads.{AcquisitionOwnership, Client, Download, FailureRecovery, Usenet}
  alias Mydia.Downloads.Structs.Acquisition
  alias Mydia.Jobs.MovieSearch

  @moduletag :tmp_dir
  @now ~U[2026-12-05 18:00:00Z]

  setup ctx do
    previous_runtime = Mydia.Settings.get_runtime_config()
    previous_key = Usenet.key()
    bypass = Bypass.open()

    Application.put_env(:mydia, :runtime_config, %{
      previous_runtime
      | built_in_usenet: %BuiltInUsenet{
          enabled: true,
          api_port: bypass.port,
          download_path: ctx.tmp_dir
        }
    })

    Usenet.put_key("owner-test-key")

    on_exit(fn ->
      Application.put_env(:mydia, :runtime_config, previous_runtime)
      Usenet.put_key(previous_key)
    end)

    movie = media_item_fixture()
    download = failed_owner(ctx, movie)
    %{bypass: bypass, movie: movie, download: download}
  end

  test "exact accepted ownership restores the native link without submitting or replacing", ctx do
    expect_owner(ctx, existing(ctx.download, "downloading"))
    FailureRecovery.reconcile(@now)

    updated = Repo.get!(Download, ctx.download.id)
    assert updated.download_client == Usenet.name()
    assert updated.download_client_id == "111"
    assert updated.error_message == nil
    assert updated.processing_error == nil
    assert updated.metadata["acquisition_recovered"]["previous_error"] == "Submission failed"
    assert updated.workspace_path == ctx.download.workspace_path

    assert File.read!(Path.join(ctx.download.workspace_path, "payload/source")) ==
             "retained source"

    assert [] = all_enqueued(worker: MovieSearch)
  end

  for state <- ["failed", "complete"] do
    @state state
    test "restores #{@state} native jobs for ordinary monitor handling", ctx do
      expect_owner(ctx, existing(ctx.download, @state))
      FailureRecovery.reconcile(@now)

      updated = Repo.get!(Download, ctx.download.id)
      assert updated.download_client_id == "111"
      assert updated.error_message == nil
      assert updated.completed_at == nil
      assert updated.metadata["acquisition_recovered"]["state"] == @state
      assert [] = all_enqueued(worker: MovieSearch)
    end
  end

  test "verified absent older ownership permits one replacement for old and newer failures",
       ctx do
    old =
      Repo.update!(
        Ecto.Changeset.change(ctx.download, inserted_at: DateTime.add(@now, -86_400, :second))
      )

    newer =
      download_fixture(
        media_item_id: ctx.movie.id,
        download_client: nil,
        download_client_id: nil,
        error_message: "Another acquisition failed",
        metadata: %{"guid" => "newer", "download_protocol" => "nzb"}
      )

    expect_owner(ctx, %{id: nil, state: nil, workspace_path: nil})
    FailureRecovery.reconcile(@now)
    assert [job] = all_enqueued(worker: MovieSearch)

    for download <- [old, newer] do
      retained = Repo.get!(Download, download.id)
      assert retained.metadata["failure_recovery"]["job_id"] == job.id
      assert retained.error_message
      assert retained.download_client_id == nil
    end

    assert File.read!(Path.join(old.workspace_path, "payload/source")) == "retained source"

    expect_owner(ctx, %{id: nil, state: nil, workspace_path: nil})
    FailureRecovery.reconcile(DateTime.add(@now, 60, :second))
    assert [same] = all_enqueued(worker: MovieSearch)
    assert same.id == job.id
  end

  for status <- [404, 409, 503] do
    @status status
    test "HTTP #{@status} leaves ownership unresolved and never means absent", ctx do
      Bypass.expect_once(ctx.bypass, "GET", "/owners/#{ctx.download.id}", fn conn ->
        Plug.Conn.resp(conn, @status, "unavailable")
      end)

      FailureRecovery.reconcile(@now)
      updated = Repo.get!(Download, ctx.download.id)
      assert updated.download_client_id == nil
      assert updated.error_message == "Submission failed"
      refute updated.metadata["failure_recovery"]
      assert [] = all_enqueued(worker: MovieSearch)
    end
  end

  test "an owner response for a different workspace cannot restore a client link", ctx do
    response =
      Map.put(existing(ctx.download, "downloading"), :workspace_path, "/other/root/owner")

    expect_owner(ctx, response)
    FailureRecovery.reconcile(@now)

    assert Repo.get!(Download, ctx.download.id).download_client_id == nil
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "an existing tracked client link is never deleted to adopt an owner", ctx do
    other = download_fixture(download_client: Usenet.name(), download_client_id: "111")
    expect_owner(ctx, existing(ctx.download, "downloading"))
    FailureRecovery.reconcile(@now)

    assert Repo.get!(Download, other.id).download_client_id == "111"
    assert Repo.get!(Download, ctx.download.id).download_client_id == nil
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "malformed absence is not accepted as proof that a workspace has no job", ctx do
    expect_owner(ctx, %{id: nil, state: "failed", workspace_path: nil})
    FailureRecovery.reconcile(@now)
    assert Repo.get!(Download, ctx.download.id).download_client_id == nil
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "client returns a typed acquisition and authenticates the bounded owner request", ctx do
    expect_owner(ctx, existing(ctx.download, "queued"))

    assert {:ok, %Acquisition{id: "111", state: "queued", workspace_path: workspace}} =
             Client.Usenet.acquisition_for_owner(
               %{port: ctx.bypass.port, api_key: Usenet.key()},
               ctx.download.id
             )

    assert workspace == ctx.download.workspace_path
  end

  test "another managed protocol does not consult native ownership", ctx do
    download =
      Repo.update!(
        Ecto.Changeset.change(ctx.download,
          metadata: Map.put(ctx.download.metadata, "download_protocol", "torrent")
        )
      )

    parent = self()

    Bypass.stub(ctx.bypass, "GET", "/owners/#{download.id}", fn conn ->
      send(parent, :owner_requested)
      Plug.Conn.resp(conn, 500, "unexpected")
    end)

    FailureRecovery.reconcile(@now)
    refute_received :owner_requested
    assert Repo.get!(Download, download.id).download_client_id == nil
    assert [] = all_enqueued(worker: MovieSearch)
  end

  test "a workspace changed after lookup cannot use the stale ownership result", ctx do
    expect_owner(ctx, existing(ctx.download, "downloading"))
    lookups = AcquisitionOwnership.lookup([ctx.download])

    changed =
      Repo.update!(
        Ecto.Changeset.change(ctx.download,
          workspace_path: ctx.download.workspace_path <> "-changed"
        )
      )

    assert {:ok, {[retained], absent}} =
             Repo.transaction(fn -> AcquisitionOwnership.reconcile([changed], lookups) end)

    assert retained.id == changed.id
    assert MapSet.size(absent) == 0
    assert Repo.get!(Download, changed.id).download_client_id == nil
  end

  defp failed_owner(ctx, movie) do
    download =
      download_fixture(
        media_item_id: movie.id,
        download_client: nil,
        download_client_id: nil,
        error_message: "Submission failed",
        processing_state: "blocked",
        metadata: %{"guid" => "source", "download_protocol" => "nzb"}
      )

    workspace = Path.join(ctx.tmp_dir, download.id)
    File.mkdir_p!(Path.join(workspace, "payload"))
    File.write!(Path.join(workspace, "payload/source"), "retained source")
    Repo.update!(Ecto.Changeset.change(download, workspace_path: workspace))
  end

  defp existing(download, state),
    do: %{id: "111", state: state, workspace_path: download.workspace_path}

  defp expect_owner(ctx, body) do
    Bypass.expect_once(ctx.bypass, "GET", "/owners/#{ctx.download.id}", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer owner-test-key"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(body))
    end)
  end
end
