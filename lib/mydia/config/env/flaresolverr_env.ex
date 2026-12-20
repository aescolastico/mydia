defmodule Mydia.Config.Env.FlareSolverrEnv do
  @moduledoc "Reads the FlareSolverr section from FLARESOLVERR_* environment variables."

  alias Mydia.Config.Loader

  def load(getenv \\ &System.get_env/1) do
    specs = [
      enabled: {"FLARESOLVERR_ENABLED", &Loader.parse_boolean/1},
      built_in: {"FLARESOLVERR_BUILT_IN", &parse_mode/1},
      built_in_port: {"FLARESOLVERR_BUILT_IN_PORT", &Loader.parse_integer/1},
      url: {"FLARESOLVERR_URL", &{:ok, &1}},
      timeout: {"FLARESOLVERR_TIMEOUT", &Loader.parse_integer/1},
      max_timeout: {"FLARESOLVERR_MAX_TIMEOUT", &Loader.parse_integer/1},
      max_concurrent_requests: {"FLARESOLVERR_MAX_CONCURRENT_REQUESTS", &Loader.parse_integer/1}
    ]

    Enum.reduce(specs, %{}, fn {key, {var, parser}}, acc ->
      Loader.put_if_present(acc, key, getenv.(var), parser)
    end)
  end

  # Reject a typo instead of silently choosing the external service.
  defp parse_mode(raw) do
    case Loader.parse_boolean(raw) do
      :error -> {:ok, :invalid}
      parsed -> parsed
    end
  end
end
