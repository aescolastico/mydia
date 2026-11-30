defmodule Mydia.Mdns do
  @moduledoc """
  LAN hostname advertising for the web endpoint, independent of iroh remote access.

  `MDNS_ENABLED` and `MDNS_HOSTNAME` are boot-time environment settings. The
  responder is an included application so it cannot advertise before Mydia
  decides whether the web server is running. CLI commands never advertise.
  """
  use Supervisor

  defstruct enabled: true, hostname: "mydia.local"

  @type t :: %__MODULE__{enabled: boolean(), hostname: String.t()}

  @doc "Parses the boot settings; accepts a bare label or a .local hostname."
  @spec from_env!((String.t() -> String.t() | nil)) :: t()
  def from_env!(getenv \\ &System.get_env/1) do
    %__MODULE__{
      enabled: parse_enabled!(getenv.("MDNS_ENABLED")),
      hostname: parse_hostname!(getenv.("MDNS_HOSTNAME"))
    }
  end

  defp parse_enabled!(value) when value in [nil, "", "true", "1"], do: true
  defp parse_enabled!(value) when value in ["false", "0"], do: false

  defp parse_enabled!(_value) do
    raise ArgumentError, "MDNS_ENABLED must be true, false, 1 or 0"
  end

  defp parse_hostname!(value) when value in [nil, ""], do: "mydia.local"

  defp parse_hostname!(value) do
    label = value |> String.trim() |> String.downcase() |> String.replace_suffix(".local", "")

    if Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/, label) do
      label <> ".local"
    else
      raise ArgumentError,
            "MDNS_HOSTNAME must be a DNS label of 1–63 letters, digits or hyphens " <>
              "(no leading/trailing hyphen), optionally followed by .local"
    end
  end

  @doc "Adds the LAN name to default origins, preserving explicit origin policy."
  @spec check_origin(String.t() | nil, String.t(), t()) :: false | [String.t()]
  def check_origin("false", _host, _config), do: false

  def check_origin(nil, host, %__MODULE__{enabled: true, hostname: hostname}),
    do: Enum.uniq(["//#{host}", "//#{hostname}"])

  def check_origin(nil, host, %__MODULE__{enabled: false}), do: ["//#{host}"]
  def check_origin(origins, _host, _config), do: String.split(origins, ",", trim: true)

  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    config = Application.get_env(:mydia, __MODULE__, %__MODULE__{})

    if config.enabled and System.get_env("MYDIA_CLI_MODE") != "true" and
         Phoenix.Endpoint.server?(:mydia, MydiaWeb.Endpoint) do
      # mdns_lite appends .local itself. Keep the full hostname in our config
      # so the origin allowlist and advertised name have one source of truth.
      Application.put_env(:mdns_lite, :hosts, [
        String.replace_suffix(config.hostname, ".local", "")
      ])

      Supervisor.init(
        [
          %{
            id: MdnsLite.Supervisor,
            start: {MdnsLite.Application, :start, [:normal, []]},
            type: :supervisor
          }
        ],
        strategy: :one_for_one
      )
    else
      :ignore
    end
  end
end
