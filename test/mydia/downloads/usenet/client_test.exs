defmodule Mydia.Downloads.Usenet.ClientTest do
  use ExUnit.Case, async: true
  alias Mydia.Downloads.Client.Usenet
  alias Mydia.Downloads.Structs.DownloadStatus

  setup do
    bypass = Bypass.open()
    {:ok, bypass: bypass, config: %{port: bypass.port, api_key: "private-test-key"}}
  end

  test "passes NZB content through authenticated private API", %{bypass: bypass, config: config} do
    Bypass.expect_once(bypass, "POST", "/downloads", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer private-test-key"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"name" => "Movie.2026", "nzb" => "<nzb/>"} = Jason.decode!(body)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, ~s({"id":"42"}))
    end)

    assert {:ok, "42"} = Usenet.add_torrent(config, {:file, "<nzb/>", :nzb}, title: "Movie.2026")
  end

  test "processing stages never publish an import path or terminal success" do
    for stage <- ~w(verifying repairing extracting) do
      assert %DownloadStatus{state: :checking, files: nil, processing_stage: ^stage} =
               Usenet.decode(%{
                 "id" => "1",
                 "name" => "Movie",
                 "state" => "processing",
                 "stage" => stage
               })
    end

    assert %DownloadStatus{
             state: :completed,
             files: ["/staging/incomplete/download_1/extracted"],
             progress: 100.0
           } =
             Usenet.decode(%{
               "id" => "1",
               "name" => "Movie",
               "state" => "complete",
               "path" => "/staging/incomplete/download_1/extracted"
             })
  end

  test "cleanup requests explicit file deletion", %{bypass: bypass, config: config} do
    Bypass.expect_once(bypass, "DELETE", "/downloads/42", fn conn ->
      assert conn.query_string == "delete_files=true"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, ~s({"ok":true}))
    end)

    assert :ok = Usenet.remove_torrent(config, "42", delete_files: true)
  end

  test "native Usenet uses the common registry and non-seeding import policy" do
    assert Usenet.supported_protocols() == [:nzb]
    assert Mydia.Downloads.ClientRemoval.non_seeding_type?(:usenet)
  end

  test "content failures are terminal while operational holds remain resumable" do
    for {state, expected} <- [{"failed", :error}, {"paused", :paused}] do
      reason = "fixture diagnostic"

      assert %DownloadStatus{state: ^expected, failure_detail: ^reason, files: nil} =
               Usenet.decode(%{
                 "id" => "1",
                 "name" => "Fixture",
                 "state" => state,
                 "error" => reason
               })
    end
  end
end
