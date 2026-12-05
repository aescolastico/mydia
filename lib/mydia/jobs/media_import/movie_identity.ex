defmodule Mydia.Jobs.MediaImport.MovieIdentity do
  @moduledoc """
  Confirms an otherwise unknown embedded movie title against official translations
  for the already selected movie. A failed lookup never establishes identity.
  """

  alias Mydia.Library.Text
  alias Mydia.Media.MediaItem
  alias Mydia.Metadata
  alias Mydia.Metadata.Provider.HTTP

  @enforce_keys [:id, :year, :titles]
  defstruct [:id, :year, :titles]

  @lookup_timeout_ms 5_000

  @doc false
  def confirmed_translation?(%MediaItem{type: "movie", tmdb_id: id, year: year}, title, year)
      when is_integer(id) and id > 0 and is_integer(year) and is_binary(title) do
    task = Task.async(fn -> fetch(id) end)

    case Task.yield(task, @lookup_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, %__MODULE__{id: ^id, year: ^year, titles: titles}}} ->
        Enum.any?(titles, &(Text.normalize_title(&1) == Text.normalize_title(title)))

      _ ->
        false
    end
  end

  def confirmed_translation?(_item, _title, _year), do: false

  defp fetch(id) do
    request = Metadata.default_relay_config() |> HTTP.new_request()

    with {:ok, %{status: 200, body: body}} <-
           HTTP.get(request, "/tmdb/movies/#{id}",
             params: [language: "en-US", append_to_response: "translations"],
             retry: false,
             redirect: false,
             receive_timeout: 3_000,
             connect_options: [timeout: 1_000]
           ) do
      from_response(body)
    else
      _ -> {:error, :unconfirmed}
    end
  rescue
    _ -> {:error, :unconfirmed}
  end

  defp from_response(%{
         "id" => id,
         "title" => title,
         "release_date" => date,
         "translations" => %{"translations" => translations}
       })
       when is_integer(id) and is_binary(title) and is_binary(date) and is_list(translations) do
    with {:ok, date} <- Date.from_iso8601(date) do
      titles =
        Enum.flat_map(translations, fn
          %{"data" => %{"title" => title}} when is_binary(title) and title != "" -> [title]
          _ -> []
        end)

      {:ok, %__MODULE__{id: id, year: date.year, titles: titles}}
    end
  end

  defp from_response(_), do: {:error, :unconfirmed}
end
