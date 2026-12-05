defmodule Mydia.Downloads.TorrentFetchTest do
  use ExUnit.Case, async: false

  alias Mydia.Downloads.TorrentFetch

  @nzb ~s(<?xml version="1.0"?><nzb xmlns="http://www.newzbin.com/DTD/2003/nzb"/>)

  setup do
    previous = Application.fetch_env(:mydia, :download_fetch_timeout_ms)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:mydia, :download_fetch_timeout_ms, value)
        :error -> Application.delete_env(:mydia, :download_fetch_timeout_ms)
      end
    end)

    {:ok, bypass: Bypass.open()}
  end

  test "a long Retry-After on HEAD returns without occupying the worker", %{bypass: bypass} do
    Bypass.expect_once(bypass, "HEAD", "/release", &rate_limited(&1, 429))

    assert {:error, {:download_failed, "Unexpected HTTP status: 429"}} =
             promptly(fn -> TorrentFetch.prepare_torrent_input(url(bypass, "/release"), nil) end)
  end

  test "a long Retry-After on the payload GET returns without retrying", %{bypass: bypass} do
    Bypass.expect_once(bypass, "HEAD", "/release", &Plug.Conn.resp(&1, 200, ""))
    Bypass.expect_once(bypass, "GET", "/release", &rate_limited(&1, 503))

    assert {:error, {:download_failed, message}} =
             promptly(fn -> TorrentFetch.prepare_torrent_input(url(bypass, "/release"), nil) end)

    assert message =~ "HTTP 503"
  end

  test "the GET fallback for unsupported HEAD does not sleep on Retry-After", %{bypass: bypass} do
    Bypass.expect_once(bypass, "HEAD", "/release", &Plug.Conn.resp(&1, 405, ""))
    Bypass.expect_once(bypass, "GET", "/release", &rate_limited(&1, 429))

    assert {:error, {:download_failed, "Unexpected HTTP status: 429"}} =
             promptly(fn -> TorrentFetch.prepare_torrent_input(url(bypass, "/release"), nil) end)
  end

  test "a slow preparation times out and the caller can immediately fetch another release", %{
    bypass: bypass
  } do
    Application.put_env(:mydia, :download_fetch_timeout_ms, 100)
    caller = self()

    Bypass.expect_once(bypass, "HEAD", "/slow", fn conn ->
      # Cowboy shuts down the handler when the timed-out client disconnects.
      # Let Bypass record this expected request before the handler exits.
      Process.flag(:trap_exit, true)
      send(caller, :slow_request_started)
      Process.sleep(400)
      Plug.Conn.resp(conn, 200, "")
    end)

    Bypass.stub(bypass, "GET", "/slow", fn conn ->
      send(caller, :timed_out_fetch_continued)
      Plug.Conn.resp(conn, 200, @nzb)
    end)

    Bypass.expect_once(bypass, "HEAD", "/healthy", &Plug.Conn.resp(&1, 200, ""))
    Bypass.expect_once(bypass, "GET", "/healthy", &Plug.Conn.resp(&1, 200, @nzb))

    assert {:error, {:download_failed, "Download fetch timed out"}} =
             promptly(fn -> TorrentFetch.prepare_torrent_input(url(bypass, "/slow"), nil) end)

    assert_receive :slow_request_started
    Application.put_env(:mydia, :download_fetch_timeout_ms, 1_000)

    assert {:ok, {:file, @nzb, :nzb}} =
             TorrentFetch.prepare_torrent_input(url(bypass, "/healthy"), nil)

    refute_receive :timed_out_fetch_continued, 500
  end

  test "successful redirects still produce a usable NZB", %{bypass: bypass} do
    Bypass.expect_once(bypass, "HEAD", "/redirect", fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", url(bypass, "/release"))
      |> Plug.Conn.resp(302, "")
    end)

    Bypass.expect_once(bypass, "HEAD", "/release", &Plug.Conn.resp(&1, 200, ""))
    Bypass.expect_once(bypass, "GET", "/release", &Plug.Conn.resp(&1, 200, @nzb))

    assert {:ok, {:file, @nzb, :nzb}} =
             TorrentFetch.prepare_torrent_input(url(bypass, "/redirect"), nil)
  end

  defp rate_limited(conn, status) do
    conn
    |> Plug.Conn.put_resp_header("retry-after", "86400")
    |> Plug.Conn.resp(status, "Try again later")
  end

  defp promptly(fun), do: fun |> Task.async() |> Task.await(2_000)
  defp url(bypass, path), do: "http://localhost:#{bypass.port}#{path}"
end
