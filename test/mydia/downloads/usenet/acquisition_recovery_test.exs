defmodule Mydia.Downloads.Usenet.AcquisitionRecoveryTest do
  use Mydia.DataCase, async: false

  alias Mydia.Downloads.{Download, Usenet}
  alias Mydia.Downloads.Client

  setup do
    bypass = Bypass.open()
    {:ok, bypass: bypass, config: %{port: bypass.port, api_key: "private-test-key"}}
  end

  test "replaces an untracked failed job once, including a job without a workspace", ctx do
    for owner <- [nil, Ecto.UUID.generate()] do
      pid = self()
      conflict = conflict(owner)

      Bypass.expect(ctx.bypass, "POST", "/downloads", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)
        send(pid, {:submitted, payload})

        if payload["replace_failed_id"] do
          assert payload["replace_failed_id"] == "65"
          json(conn, 200, %{id: "66"})
        else
          json(conn, 409, conflict)
        end
      end)

      id = Ecto.UUID.generate()

      assert {:ok, "66"} =
               Client.Usenet.add_torrent(ctx.config, {:file, "<nzb/>"}, download_id: id)

      assert_receive {:submitted, %{"download_id" => ^id} = original}
      refute Map.has_key?(original, "replace_failed_id")
      assert_receive {:submitted, %{"download_id" => ^id, "replace_failed_id" => "65"}}
      refute_receive {:submitted, _}
    end
  end

  test "does not replace a tracked native job or an owner still waiting for client assignment",
       ctx do
    for assigned <- [true, false] do
      owner =
        Repo.insert!(%Download{
          title: "Tracked acquisition",
          download_client: if(assigned, do: Usenet.name()),
          download_client_id: if(assigned, do: "65")
        })

      Bypass.expect_once(ctx.bypass, "POST", "/downloads", fn conn ->
        # A legacy job has no workspace owner, so the native-ID check matters too.
        json(conn, 409, conflict(if(assigned, do: nil, else: owner.id)))
      end)

      assert {:error, %Client.Error{details: %{"code" => "acquisition_conflict"}}} =
               Client.Usenet.add_torrent(ctx.config, {:file, "<nzb/>"},
                 download_id: Ecto.UUID.generate()
               )

      Repo.delete!(owner)
    end
  end

  test "never retries active conflicts and stops if the conditional replacement is refused",
       ctx do
    for state <- ["queued", "failed"] do
      pid = self()

      Bypass.expect(ctx.bypass, "POST", "/downloads", fn conn ->
        send(pid, :submitted)
        json(conn, 409, Map.put(conflict(nil), :state, state))
      end)

      assert {:error, %Client.Error{details: %{"code" => "acquisition_conflict"}}} =
               Client.Usenet.add_torrent(ctx.config, {:file, "<nzb/>"},
                 download_id: Ecto.UUID.generate()
               )

      assert_receive :submitted
      if state == "failed", do: assert_receive(:submitted)
      refute_receive :submitted
    end
  end

  defp conflict(owner) do
    %{
      code: "acquisition_conflict",
      error: "This NZB already belongs to another download",
      existing_id: "65",
      owner_download_id: owner,
      state: "failed"
    }
  end

  defp json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end
end
