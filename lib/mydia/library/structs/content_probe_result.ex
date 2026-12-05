defmodule Mydia.Library.Structs.ContentProbeResult do
  @moduledoc """
  Container and embedded identity discovered from a file's contents.

  `extension` is a conservative destination suffix, never the source suffix.
  The shared Matroska/WebM demuxer uses `.mkv`, which supports both sets of
  streams. Identity tags are optional hints that the importer must validate
  against the download's media item before using them. Malformed or conflicting
  supplied identity tags set `identity_conflict?`, so they cannot silently
  disappear and enable a fallback to a different identity.
  """

  @title_tags ~w(title)
  @show_tags ~w(show tv_show tvshow)
  @season_tags ~w(season_number season tvseason)
  @episode_tags ~w(episode_sort episode_number episode tvepisode)

  defstruct [
    :container,
    :extension,
    :title,
    :show,
    :season,
    :episode,
    :duration,
    :codec,
    video?: false,
    audio?: false,
    identity_conflict?: false
  ]

  @type t :: %__MODULE__{
          container: String.t(),
          extension: String.t() | nil,
          title: String.t() | nil,
          show: String.t() | nil,
          season: non_neg_integer() | nil,
          episode: non_neg_integer() | nil,
          duration: number() | nil,
          codec: String.t() | nil,
          video?: boolean(),
          audio?: boolean(),
          identity_conflict?: boolean()
        }

  @doc false
  @spec from_probe(map()) :: {:ok, t()} | {:error, :invalid_probe | {:not_media, String.t()}}
  def from_probe(%{"format" => %{"format_name" => container} = format, "streams" => streams})
      when is_binary(container) and container != "" and is_list(streams) do
    streams = Enum.filter(streams, &is_map/1)
    video = Enum.find(streams, &video_stream?/1)
    audio = Enum.find(streams, &(&1["codec_type"] == "audio"))
    tags = normalize_tags(format["tags"])

    if video || audio do
      {:ok,
       %__MODULE__{
         container: container,
         extension: extension(container, tags),
         title: text_tag(tags, @title_tags),
         show: text_tag(tags, @show_tags),
         season: integer_tag(tags, @season_tags),
         episode: integer_tag(tags, @episode_tags),
         duration: duration(format["duration"]),
         codec: codec(video || audio),
         video?: not is_nil(video),
         audio?: not is_nil(audio),
         identity_conflict?: identity_conflict?(tags)
       }}
    else
      {:error, {:not_media, "no audio or video stream"}}
    end
  end

  def from_probe(_data), do: {:error, :invalid_probe}

  defp video_stream?(%{"codec_type" => "video"} = stream) do
    disposition = if is_map(stream["disposition"]), do: stream["disposition"], else: %{}

    disposition["attached_pic"] not in [1, true] and
      disposition["timed_thumbnails"] not in [1, true]
  end

  defp video_stream?(_stream), do: false

  defp codec(%{"codec_name" => codec}) when is_binary(codec), do: codec
  defp codec(_stream), do: nil

  defp normalize_tags(tags) when is_map(tags) do
    Enum.reduce(tags, %{}, fn
      {key, value}, acc when is_binary(key) ->
        Map.update(acc, String.downcase(key), [value], &[value | &1])

      _, acc ->
        acc
    end)
  end

  defp normalize_tags(_tags), do: %{}

  defp text_tag(tags, keys) do
    tag_value(tags, keys, &parse_text/1)
  end

  defp integer_tag(tags, keys) do
    tag_value(tags, keys, &parse_integer/1)
  end

  defp tag_value(tags, keys, parse) do
    tags
    |> tag_values(keys)
    |> Enum.map(parse)
    |> Enum.uniq()
    |> case do
      [value] -> value
      _ -> nil
    end
  end

  defp tag_values(tags, keys), do: Enum.flat_map(keys, &Map.get(tags, &1, []))

  defp identity_conflict?(tags) do
    Enum.any?(
      [
        {@title_tags, &parse_text/1},
        {@show_tags, &parse_text/1},
        {@season_tags, &parse_integer/1},
        {@episode_tags, &parse_integer/1}
      ],
      fn {keys, parse} ->
        tag_values(tags, keys) != [] and is_nil(tag_value(tags, keys, parse))
      end
    )
  end

  defp parse_text(value) when is_binary(value) and byte_size(value) <= 1024 do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp parse_text(_value), do: nil

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} when number >= 0 and number < 10_000 -> number
      _ -> nil
    end
  end

  defp parse_integer(_value), do: nil

  defp duration(value) when is_number(value) and value > 0, do: value

  defp duration(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  defp duration(_value), do: nil

  defp extension(container, tags) do
    formats = String.split(container, ",")

    cond do
      Enum.any?(formats, &(&1 in ["matroska", "webm"])) ->
        ".mkv"

      Enum.any?(formats, &(&1 in ["mov", "mp4", "m4a", "3gp", "3g2", "mj2"])) ->
        iso_extension(tags)

      "avi" in formats ->
        ".avi"

      "asf" in formats ->
        ".wmv"

      "flv" in formats ->
        ".flv"

      "mpeg" in formats ->
        ".mpeg"

      "mpegts" in formats ->
        ".m2ts"

      true ->
        nil
    end
  end

  defp iso_extension(tags) do
    if text_tag(tags, ["major_brand"]) == "qt", do: ".mov", else: ".mp4"
  end
end
