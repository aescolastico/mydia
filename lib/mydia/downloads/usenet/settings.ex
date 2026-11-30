defmodule Mydia.Downloads.Usenet.Settings do
  @moduledoc "Validated, layered settings. Blank provider passwords preserve saved credentials."
  alias Mydia.Config.Schema.BuiltInUsenet
  alias Mydia.Downloads.Usenet
  alias Mydia.{Repo, Settings}
  import Ecto.Changeset

  def locked?(field),
    do: System.get_env(Keyword.fetch!(BuiltInUsenet.env_vars(), field)) not in [nil, ""]

  def changeset(params, current \\ Usenet.config()) do
    locked = for {field, _} <- BuiltInUsenet.env_vars(), locked?(field), do: to_string(field)
    params = Map.drop(params, locked)

    params = normalize_providers(params, current)

    BuiltInUsenet.changeset(current, params)
  end

  def save(params) do
    cs = changeset(params)

    with {:ok, section} <- apply_action(cs, :update),
         :ok <- test_if_enabling(section),
         {:ok, :ok} <- Repo.transaction(fn -> persist(section) end),
         {:ok, _} <- Mydia.Config.Loader.reload() do
      {:ok, :ok}
    end
  end

  defp normalize_providers(params, current) do
    if Map.has_key?(params, "providers") do
      Map.update!(params, "providers", fn providers ->
        providers |> provider_list() |> Enum.map(&preserve_password(&1, current.providers))
      end)
    else
      params
    end
  end

  defp provider_list(providers) when is_map(providers),
    do: providers |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))

  defp provider_list(providers), do: providers

  defp preserve_password(provider, saved_providers) do
    saved = Enum.find(saved_providers, &(&1.id == provider["id"]))

    if provider["password"] in [nil, ""] and saved,
      do: Map.put(provider, "password", saved.password),
      else: provider
  end

  defp persist(section) do
    (BuiltInUsenet.fields() ++ [:providers])
    |> Enum.reject(&locked?/1)
    |> Enum.each(&persist_field(&1, section))

    :ok
  end

  defp persist_field(field, section) do
    attrs = %{
      key: "built_in_usenet.#{field}",
      value: serialize(field, Map.fetch!(section, field)),
      category: :built_in_usenet
    }

    case persist_value(attrs) do
      {:ok, _} -> :ok
      {:error, error} -> Repo.rollback(error)
    end
  end

  # Provider JSON contains credentials: suppress Ecto's SQL parameter logging.
  defp persist_value(%{key: "built_in_usenet.providers"} = attrs) do
    setting = Settings.get_config_setting_by_key(attrs.key) || %Mydia.Settings.ConfigSetting{}

    setting
    |> Mydia.Settings.ConfigSetting.changeset(attrs)
    |> Repo.insert_or_update(log: false)
  end

  defp persist_value(attrs), do: Settings.upsert_config_setting(attrs)

  defp serialize(:providers, value), do: Jason.encode!(value)
  defp serialize(_, nil), do: ""
  defp serialize(_, value), do: to_string(value)

  defp test_if_enabling(%{enabled: true} = section), do: Usenet.test_providers(section)
  defp test_if_enabling(_), do: :ok
end
