defmodule Mydia.Library.Structs.ContentProbeResultTest do
  use ExUnit.Case, async: true

  alias Mydia.Library.Structs.ContentProbeResult

  defp probe(format, streams \\ [%{"codec_type" => "video", "codec_name" => "hevc"}]) do
    %{"format" => format, "streams" => streams}
  end

  test "captures embedded identity without any filename" do
    data =
      probe(%{
        "format_name" => "matroska,webm",
        "duration" => "2981.960000",
        "tags" => %{
          "TITLE" => "Dynasties S01E02 Emperor",
          "SHOW" => "Dynasties",
          "SEASON_NUMBER" => "1",
          "EPISODE_SORT" => "2"
        }
      })

    assert {:ok, result} = ContentProbeResult.from_probe(data)
    assert result.video?
    refute result.audio?
    assert result.container == "matroska,webm"
    assert result.extension == ".mkv"
    assert result.title == "Dynasties S01E02 Emperor"
    assert result.show == "Dynasties"
    assert result.season == 1
    assert result.episode == 2
    assert result.duration == 2981.96
    assert result.codec == "hevc"
    refute result.identity_conflict?
  end

  test "does not classify attached cover art or timed thumbnails as a video" do
    for disposition <- ["attached_pic", "timed_thumbnails"] do
      data =
        probe(%{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2"}, [
          %{
            "codec_type" => "video",
            "codec_name" => "mjpeg",
            "disposition" => %{disposition => 1}
          },
          %{"codec_type" => "audio", "codec_name" => "aac"}
        ])

      assert {:ok, result} = ContentProbeResult.from_probe(data)
      refute result.video?
      assert result.audio?
      assert result.codec == "aac"
    end
  end

  test "requires audio or actual video streams" do
    for streams <- [
          [],
          [%{"codec_type" => "subtitle"}],
          [nil, false],
          [%{"codec_type" => "video", "disposition" => %{"attached_pic" => 1}}]
        ] do
      assert {:error, {:not_media, _}} =
               ContentProbeResult.from_probe(probe(%{"format_name" => "matroska"}, streams))
    end
  end

  test "uses container data for destination extensions and rejects unsupported formats" do
    for {container, extension} <- [
          {"matroska,webm", ".mkv"},
          {"webm", ".mkv"},
          {"mov,mp4,m4a,3gp,3g2,mj2", ".mp4"},
          {"avi", ".avi"},
          {"mpegts", ".m2ts"},
          {"mpeg", ".mpeg"},
          {"asf", ".wmv"},
          {"flv", ".flv"},
          {"ogg", nil},
          {"image2", nil},
          {"h264", nil}
        ] do
      assert {:ok, result} = ContentProbeResult.from_probe(probe(%{"format_name" => container}))
      assert result.extension == extension
    end

    assert {:ok, %{extension: ".mov"}} =
             ContentProbeResult.from_probe(
               probe(%{
                 "format_name" => "mov,mp4,m4a,3gp,3g2,mj2",
                 "tags" => %{"major_brand" => "qt  "}
               })
             )
  end

  test "preserves invalid and conflicting numeric identity as a conflict" do
    for tags <- [
          %{"season_number" => "one", "episode_sort" => "2/4"},
          %{"season_number" => "-1", "episode_sort" => "10000"},
          %{"season_number" => "1", "season" => "2", "episode_sort" => "2", "episode" => "3"}
        ] do
      assert {:ok, result} =
               ContentProbeResult.from_probe(
                 probe(%{"format_name" => "matroska", "tags" => tags})
               )

      assert result.season == nil
      assert result.episode == nil
      assert result.identity_conflict?
    end
  end

  test "preserves empty oversized and conflicting text tags as a conflict" do
    assert {:ok, result} =
             ContentProbeResult.from_probe(
               probe(%{
                 "format_name" => "matroska",
                 "tags" => %{
                   "title" => String.duplicate("x", 1025),
                   "show" => "Dynasties",
                   "tv_show" => "Other Show"
                 }
               })
             )

    assert result.title == nil
    assert result.show == nil
    assert result.identity_conflict?

    assert {:ok, %{title: nil, identity_conflict?: true}} =
             ContentProbeResult.from_probe(
               probe(%{"format_name" => "matroska", "tags" => %{"title" => "  "}})
             )
  end

  test "does not invent an identity when tags are absent" do
    assert {:ok, result} = ContentProbeResult.from_probe(probe(%{"format_name" => "matroska"}))
    assert result.title == nil
    assert result.show == nil
    assert result.season == nil
    assert result.episode == nil
    refute result.identity_conflict?
  end

  test "a usable title cannot hide contradictory or malformed supplied identity tags" do
    for tags <- [
          %{"season_number" => "1", "season" => "2"},
          %{"show" => "Dynasties", "tv_show" => "Other Show"},
          %{"episode_sort" => "two"},
          %{"season_number" => nil},
          %{"episode" => [2]},
          %{"show" => 123},
          %{"TITLE" => "Other Show S01E02"}
        ] do
      tags = Map.put(tags, "title", "Dynasties S01E02 Emperor")

      assert {:ok, %{identity_conflict?: true}} =
               ContentProbeResult.from_probe(
                 probe(%{"format_name" => "matroska", "tags" => tags})
               )
    end
  end

  test "equivalent numeric aliases do not conflict" do
    assert {:ok, %{season: 1, episode: 2, identity_conflict?: false}} =
             ContentProbeResult.from_probe(
               probe(%{
                 "format_name" => "matroska",
                 "tags" => %{
                   "season_number" => "01",
                   "season" => "1",
                   "episode_sort" => "2",
                   "EPISODE_SORT" => "02"
                 }
               })
             )
  end

  test "malformed probe data stays unknown rather than proving a file is non-media" do
    for data <- [
          nil,
          [],
          %{},
          %{"format" => %{}, "streams" => []},
          %{"format" => %{"format_name" => "matroska"}, "streams" => nil}
        ] do
      assert {:error, :invalid_probe} = ContentProbeResult.from_probe(data)
    end
  end
end
