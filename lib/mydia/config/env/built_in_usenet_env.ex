defmodule Mydia.Config.Env.BuiltInUsenetEnv do
  @moduledoc false
  def load do
    for {field, name} <- Mydia.Config.Schema.BuiltInUsenet.env_vars(),
        value = System.get_env(name),
        value not in [nil, ""],
        into: %{} do
      {field, if(field == :providers, do: decode_providers(value), else: value)}
    end
  end

  defp decode_providers(value) do
    case Jason.decode(value) do
      {:ok, providers} when is_list(providers) -> providers
      _ -> raise ArgumentError, "MYDIA_USENET_PROVIDERS must be a JSON array"
    end
  end
end
