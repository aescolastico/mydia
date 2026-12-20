defmodule Mydia.Config.FlareSolverrTest do
  use ExUnit.Case, async: true

  alias Mydia.Config.Schema.FlareSolverr

  test "built-in mode needs no external URL and retains it when switching modes" do
    attrs = %{enabled: true, built_in: true, built_in_port: 18_191}
    changeset = FlareSolverr.changeset(%FlareSolverr{}, attrs)
    assert changeset.valid?
    config = Ecto.Changeset.apply_changes(changeset)
    assert FlareSolverr.effective_url(config) == "http://127.0.0.1:18191"

    refute FlareSolverr.changeset(config, %{built_in: false}).valid?
    config = %{config | url: "http://external.test:8191"}
    assert FlareSolverr.effective_url(config) == "http://127.0.0.1:18191"
    assert FlareSolverr.effective_url(%{config | built_in: false}) == config.url
  end

  test "external mode still requires a URL and built-in ports must be valid" do
    refute FlareSolverr.changeset(%FlareSolverr{}, %{enabled: true}).valid?

    for port <- [nil, 0, -1, 65_536] do
      refute FlareSolverr.changeset(%FlareSolverr{}, %{built_in_port: port}).valid?
    end

    assert FlareSolverr.changeset(%FlareSolverr{}, %{built_in_port: 65_535}).valid?
  end
end
