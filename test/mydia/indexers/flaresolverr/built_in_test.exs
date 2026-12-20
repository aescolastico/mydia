defmodule Mydia.Indexers.FlareSolverr.BuiltInTest do
  use ExUnit.Case, async: true

  alias Mydia.Config.Schema.FlareSolverr
  alias Mydia.Indexers.FlareSolverr.BuiltIn

  @tag :tmp_dir
  test "config reloads own exactly one process and stop it in external mode", %{tmp_dir: dir} do
    executable = Path.join(dir, "fake-flaresolverr")
    File.write!(executable, "#!/bin/sh\nread -r command\n")
    File.chmod!(executable, 0o755)
    runtime = start_supervised!({Agent, fn -> %FlareSolverr{} end})

    manager =
      start_supervised!(
        {BuiltIn,
         name: __MODULE__, executable: executable, runtime_fun: fn -> Agent.get(runtime, & &1) end}
      )

    assert :sys.get_state(manager).port == nil
    config = %FlareSolverr{enabled: true, built_in: true, built_in_port: 18_191}
    reload(manager, runtime, config)
    port = :sys.get_state(manager).port
    assert is_port(port)

    reload(manager, runtime, %{config | timeout: 90_000})
    assert :sys.get_state(manager).port == port

    reload(manager, runtime, %{config | built_in_port: 18_192})
    next = :sys.get_state(manager).port
    assert is_port(next) and next != port
    assert Port.info(port) == nil

    reload(manager, runtime, %{config | built_in: false, url: "http://external.test:8191"})
    assert :sys.get_state(manager).port == nil
    assert Port.info(next) == nil

    reload(manager, runtime, %{config | enabled: false})
    assert :sys.get_state(manager).port == nil
  end

  test "a missing executable retries, and disabling cancels stale retries" do
    config = %FlareSolverr{enabled: true, built_in: true}
    runtime = start_supervised!({Agent, fn -> config end})

    manager =
      start_supervised!(
        {BuiltIn,
         name: __MODULE__,
         executable: "/nonexistent/mydia-flaresolverr",
         retry_ms: 60_000,
         runtime_fun: fn -> Agent.get(runtime, & &1) end}
      )

    state = :sys.get_state(manager)
    assert state.port == nil
    assert is_reference(state.retry)

    send(manager, {:retry, state.retry})
    assert :sys.get_state(manager).retry != state.retry

    reload(manager, runtime, %{config | enabled: false})
    send(manager, {:retry, state.retry})
    assert :sys.get_state(manager).retry == nil
    assert Process.alive?(manager)
  end

  test "the child does not inherit secrets, proxy settings or Mydia's HTTP host and port" do
    env =
      BuiltIn.child_env(8191, %{
        "PORT" => "4000",
        "HOST" => "mydia.test",
        "SECRET_KEY_BASE" => "secret",
        "HTTP_PROXY" => "http://user:password@proxy.test",
        "PATH" => "/usr/bin"
      })
      |> Map.new()

    assert env[~c"PORT"] == ~c"8191"
    assert env[~c"HOST"] == false
    assert env[~c"SECRET_KEY_BASE"] == false
    assert env[~c"HTTP_PROXY"] == false
    refute Map.has_key?(env, ~c"PATH")
  end

  defp reload(manager, runtime, config) do
    Agent.update(runtime, fn _ -> config end)
    send(manager, {:runtime_config_reloaded, nil})
    :sys.get_state(manager)
  end
end
