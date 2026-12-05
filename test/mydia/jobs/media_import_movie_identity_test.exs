defmodule Mydia.Jobs.MediaImportMovieIdentityTest do
  use Mydia.DataCase, async: false

  import Mydia.DownloadsFixtures
  import Mydia.MediaFixtures

  alias Mydia.Jobs.MediaImport.{FileImport, Identification}
  alias Mydia.Metadata.Structs.MediaMetadata

  @moduletag :tmp_dir
  @movie_id 318_846

  setup do
    previous =
      Map.new([:ffprobe_path, :metadata_relay_url], &{&1, Application.fetch_env(:mydia, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mydia, key, value)
        {key, :error} -> Application.delete_env(:mydia, key)
      end)
    end)

    bypass = Bypass.open()
    Application.put_env(:mydia, :metadata_relay_url, "http://localhost:#{bypass.port}")
    parent = self()

    Bypass.stub(bypass, "GET", "/tmdb/movies/#{@movie_id}", fn conn ->
      send(parent, :relay_called)
      Plug.Conn.resp(conn, 503, "unavailable")
    end)

    %{bypass: bypass}
  end

  test "an official translation of the selected movie recovers an opaque file", ctx do
    expect_movie(ctx, response())
    candidate = identify(ctx, "A Grande Aposta (2015)")

    refute candidate.unresolved?
    assert candidate.import_name == "payload.bin.mkv"
    assert candidate.name == "payload.bin"
    assert File.read!(candidate.path) == "source remains untouched"
  end

  test "a different embedded title is not confirmed by another translation", ctx do
    expect_movie(ctx, response())
    assert identify(ctx, "Unrelated Movie (2015)").unresolved?
  end

  test "a matching translation from another movie ID cannot establish identity", ctx do
    expect_movie(ctx, Map.put(response(), "id", @movie_id + 1))
    assert identify(ctx, "A Grande Aposta (2015)").unresolved?
  end

  test "a matching title from a conflicting canonical release year remains unresolved", ctx do
    expect_movie(ctx, Map.put(response(), "release_date", "2016-12-11"))
    assert identify(ctx, "A Grande Aposta (2015)").unresolved?
  end

  test "a conflicting embedded year does not query the relay", ctx do
    assert identify(ctx, "A Grande Aposta (2016)").unresolved?
    refute_received :relay_called
  end

  test "a movie without a provider ID remains unresolved without searching by title", ctx do
    assert identify(ctx, "A Grande Aposta (2015)", tmdb_id: nil).unresolved?
    refute_received :relay_called
  end

  test "an unavailable relay leaves the source unresolved and performs no retry", ctx do
    parent = self()

    Bypass.expect_once(ctx.bypass, "GET", "/tmdb/movies/#{@movie_id}", fn conn ->
      send(parent, :lookup_failed)
      Plug.Conn.resp(conn, 503, "unavailable")
    end)

    assert identify(ctx, "A Grande Aposta (2015)").unresolved?
    assert_received :lookup_failed
  end

  test "malformed translation data remains unresolved", ctx do
    expect_movie(ctx, Map.put(response(), "translations", %{"translations" => nil}))
    assert identify(ctx, "A Grande Aposta (2015)").unresolved?
  end

  test "a TV-shaped response cannot confirm a movie even with a matching numeric ID", ctx do
    expect_movie(ctx, %{
      "id" => @movie_id,
      "name" => "The Big Short",
      "first_air_date" => "2015-12-11",
      "translations" => response()["translations"]
    })

    assert identify(ctx, "A Grande Aposta (2015)").unresolved?
  end

  test "normal filenames and matching embedded titles do not request translations", ctx do
    refute identify(ctx, "A Grande Aposta (2015)", filename: "The.Big.Short.2015.mkv").unresolved?
    refute identify(ctx, "The Big Short (2015)", tmdb_id: @movie_id + 1).unresolved?
    refute_received :relay_called
  end

  test "an already stored official alias does not request translations", ctx do
    metadata = %MediaMetadata{
      provider: :tmdb,
      provider_id: to_string(@movie_id),
      media_type: :movie,
      alternative_titles: ["A Grande Aposta"]
    }

    refute identify(ctx, "A Grande Aposta (2015)", metadata: metadata).unresolved?
    refute_received :relay_called
  end

  defp identify(ctx, embedded_title, opts \\ []) do
    filename = Keyword.get(opts, :filename, "payload.bin")

    movie =
      opts
      |> Keyword.delete(:filename)
      |> Enum.into(%{type: "movie", title: "The Big Short", year: 2015, tmdb_id: @movie_id})
      |> media_item_fixture()

    download =
      download_fixture(media_item_id: movie.id)
      |> Repo.preload([:episode, media_item: :episodes])

    path = Path.join(ctx.tmp_dir, filename)
    File.write!(path, "source remains untouched")
    stub_probe(ctx, embedded_title)
    file = %{path: path, name: filename, size: File.stat!(path).size}

    assert [candidate] =
             Identification.prepare(
               [file],
               download,
               :movies,
               FileImport.parser_opts_for(download)
             )

    candidate
  end

  defp stub_probe(ctx, title) do
    probe = %{
      "streams" => [%{"codec_type" => "video", "codec_name" => "h264"}],
      "format" => %{
        "format_name" => "matroska,webm",
        "duration" => "7971.264000",
        "tags" => %{"title" => title}
      }
    }

    path = Path.join(ctx.tmp_dir, "ffprobe")
    json = Jason.encode!(probe) |> String.replace("'", "'\\''")
    File.write!(path, "#!/bin/sh\nprintf '%s' '#{json}'\n")
    File.chmod!(path, 0o755)
    Application.put_env(:mydia, :ffprobe_path, path)
  end

  defp expect_movie(ctx, body) do
    Bypass.expect_once(ctx.bypass, "GET", "/tmdb/movies/#{@movie_id}", fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      assert conn.query_params["append_to_response"] == "translations"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(body))
    end)
  end

  defp response do
    %{
      "id" => @movie_id,
      "title" => "The Big Short",
      "release_date" => "2015-12-11",
      "translations" => %{
        "translations" => [
          %{
            "iso_3166_1" => "BR",
            "iso_639_1" => "pt",
            "data" => %{"title" => "A Grande Aposta"}
          }
        ]
      }
    }
  end
end
