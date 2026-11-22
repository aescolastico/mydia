defmodule Mydia.JobsTest do
  use Mydia.DataCase

  alias Mydia.Jobs

  describe "interrupted job recovery" do
    test "requeues a recently executing job without touching completed jobs" do
      now = DateTime.utc_now()

      interrupted =
        %{}
        |> Mydia.Jobs.BlacklistCleanup.new()
        |> Ecto.Changeset.change(%{
          state: "executing",
          attempted_at: now,
          attempted_by: ["previous@pod"]
        })
        |> Repo.insert!()

      completed =
        %{}
        |> Mydia.Jobs.BlacklistCleanup.new()
        |> Ecto.Changeset.change(%{state: "completed", completed_at: now})
        |> Repo.insert!()

      assert {:ok, 1} = Jobs.reset_interrupted_jobs()

      assert %{state: "available", attempted_at: nil, attempted_by: nil} =
               Repo.reload!(interrupted)

      assert Repo.reload!(completed).state == "completed"
    end

    test "discards exhausted jobs instead of leaving them available forever" do
      exhausted =
        %{}
        |> Mydia.Jobs.LibraryScanner.new()
        |> Ecto.Changeset.change(%{state: "available", attempt: 3, max_attempts: 3})
        |> Repo.insert!()

      assert {:ok, 0} = Jobs.reset_interrupted_jobs()
      assert %{state: "discarded", discarded_at: %DateTime{}} = Repo.reload!(exhausted)
    end

    test "reconciles after import-specific jobs and before Oban starts" do
      children = Mydia.Application.children(queues: [default: 1])

      import_queue = Enum.find_index(children, &(&1 == Mydia.Jobs.ImportQueueReconciler))
      interrupted = Enum.find_index(children, &(&1 == Mydia.Jobs.InterruptedJobReconciler))
      oban = Enum.find_index(children, &match?({Oban, _}, &1))

      assert import_queue < interrupted
      assert interrupted < oban
    end

    test "moves pending full imports from the default queue" do
      import_job =
        %{"download_id" => Ecto.UUID.generate()}
        |> Mydia.Jobs.MediaImport.new()
        |> Ecto.Changeset.change(queue: "default")
        |> Repo.insert!()

      other_job = %{} |> Mydia.Jobs.DownloadMonitor.new() |> Repo.insert!()

      assert {:ok, 1} = Jobs.move_pending_media_import_jobs()
      assert Repo.reload!(import_job).queue == "media_import"
      assert Repo.reload!(other_job).queue == "default"
    end
  end

  # Oban is disabled in the test environment (config/test.exs sets
  # plugins: false, engine: false, queues: false, deliberately, to keep its
  # pool off the SQL Sandbox), so the real, running production crontab can
  # never be read from a test. These tests therefore cover cron_args_from/2,
  # the pure lookup every caller goes through, against explicit crontab
  # fixtures instead.
  describe "cron_args_from/2" do
    test "returns the args a matching three-tuple entry declares" do
      crontab = [
        {"*/30 * * * *", Mydia.Jobs.MediaServerWatchedSync, args: %{"mode" => "all_enabled"}}
      ]

      assert Jobs.cron_args_from(crontab, Mydia.Jobs.MediaServerWatchedSync) ==
               %{"mode" => "all_enabled"}
    end

    test "returns an empty map for a matching two-tuple entry with no args" do
      crontab = [{"0 5 * * *", Mydia.Jobs.TrashCleanup}]

      assert Jobs.cron_args_from(crontab, Mydia.Jobs.TrashCleanup) == %{}
    end

    test "returns an empty map for a worker absent from the crontab" do
      crontab = [{"0 5 * * *", Mydia.Jobs.TrashCleanup}]

      assert Jobs.cron_args_from(crontab, Mydia.Jobs.NotScheduledAnywhere) == %{}
    end

    test "returns an empty map for an empty crontab" do
      assert Jobs.cron_args_from([], Mydia.Jobs.MediaServerWatchedSync) == %{}
    end
  end

  # trigger_job/1 is the exact pipe that carried the original bug (enqueueing
  # every worker with %{}, discarding whatever args its crontab entry
  # declared) and Oban.insert/1 cannot run without a live Oban. build_job/2 is
  # everything trigger_job/1 does except the insert, so asserting on the
  # changeset it returns is the regression guard for the real fix: if
  # trigger_job/1 ever regresses to building the job from raw %{} again,
  # these tests catch it directly, unlike perform_job(MediaServerWatchedSync,
  # %{}), which would still pass since that worker's catch-all maps an empty
  # map to the same "all_enabled" its crontab entry already declares.
  describe "build_job/2" do
    test "a worker whose crontab entry declares args produces a changeset with those args" do
      crontab = [
        {"*/30 * * * *", Mydia.Jobs.MediaServerWatchedSync, args: %{"mode" => "all_enabled"}}
      ]

      changeset = Jobs.build_job(crontab, Mydia.Jobs.MediaServerWatchedSync)

      assert Ecto.Changeset.get_field(changeset, :args) == %{"mode" => "all_enabled"}
    end

    test "a worker with a two-tuple entry and no args produces an empty args map" do
      crontab = [{"0 5 * * *", Mydia.Jobs.TrashCleanup}]

      changeset = Jobs.build_job(crontab, Mydia.Jobs.TrashCleanup)

      assert Ecto.Changeset.get_field(changeset, :args) == %{}
    end

    test "a worker absent from the crontab produces an empty args map" do
      crontab = [{"0 5 * * *", Mydia.Jobs.TrashCleanup}]

      changeset = Jobs.build_job(crontab, Mydia.Jobs.MediaServerWatchedSync)

      assert Ecto.Changeset.get_field(changeset, :args) == %{}
    end

    test "the changeset's worker is the module asked for" do
      changeset = Jobs.build_job([], Mydia.Jobs.TrashCleanup)

      assert Ecto.Changeset.get_field(changeset, :worker) == inspect(Mydia.Jobs.TrashCleanup)
    end
  end

  # build_job/2's tests above cover the args-threading logic, but nothing yet
  # exercises trigger_job/1 itself: the line the original bug lived on
  # (`worker.new(%{}) |> Oban.insert()`) and the only remaining untested
  # composition. This crontab is a fixture invented for this test, not a copy
  # of config/config.exs's real schedule: production crontab coverage is
  # impossible here because config/test.exs deliberately disables Oban's
  # plugins to keep its pool off the SQL Sandbox, so nothing can read the real
  # crontab from a test. Every entry uses "0 0 1 1 *" (midnight
  # on January 1st) so it cannot fire and insert a stray job row during a
  # test run.
  describe "trigger_job/1" do
    setup do
      start_fixture_oban!()
      :ok
    end

    test "enqueues a job whose args equal the fixture crontab's declared args" do
      assert {:ok, job} = Jobs.trigger_job(Mydia.Jobs.BlacklistCleanup)

      assert job.args == %{"fixture" => "trigger_job_test"}
    end

    test "enqueues a job with an empty args map for a worker with no declared args" do
      assert {:ok, job} = Jobs.trigger_job(Mydia.Jobs.EventCleanup)

      assert job.args == %{}
    end
  end

  describe "list_cron_jobs/0" do
    setup do
      start_fixture_oban!()
      :ok
    end

    test "lists the running crontab's entries" do
      jobs = Jobs.list_cron_jobs()

      assert %{worker: Mydia.Jobs.BlacklistCleanup, schedule: "0 0 1 1 *"} =
               Enum.find(jobs, &(&1.worker == Mydia.Jobs.BlacklistCleanup))

      assert %{worker: Mydia.Jobs.EventCleanup, schedule: "0 0 1 1 *"} =
               Enum.find(jobs, &(&1.worker == Mydia.Jobs.EventCleanup))
    end
  end

  describe "get_job_stats/1" do
    test "returns an integer avg_duration_ms for completed jobs" do
      now = DateTime.utc_now()

      for seconds <- [2, 4] do
        %{}
        |> Mydia.Jobs.BlacklistCleanup.new()
        |> Ecto.Changeset.change(%{
          state: "completed",
          attempted_at: DateTime.add(now, -seconds, :second),
          completed_at: now
        })
        |> Repo.insert!()
      end

      stats = Jobs.get_job_stats(Mydia.Jobs.BlacklistCleanup)

      assert stats.completed_count == 2
      assert is_integer(stats.avg_duration_ms)
      assert_in_delta stats.avg_duration_ms, 3000, 50
    end

    test "returns zero avg_duration_ms when no job completed" do
      assert Jobs.get_job_stats(Mydia.Jobs.BlacklistCleanup).avg_duration_ms == 0
    end
  end

  # Both callers read the crontab out of the *running* Oban's normalized
  # config, so the fixture declares the legacy `Oban.Plugins.Cron` module name
  # exactly as config/config.exs does. Oban rewrites it to `Oban.Cron` on
  # start; a lookup keyed on the legacy name finds nothing and silently yields
  # an empty crontab, which is the regression these tests exist to catch.
  defp start_fixture_oban! do
    engine = if Mydia.DB.postgres?(), do: Oban.Engines.Basic, else: Oban.Engines.Lite

    start_supervised!(
      {Oban,
       repo: Mydia.Repo,
       engine: engine,
       queues: [],
       plugins: [
         {Oban.Plugins.Cron,
          crontab: [
            {"0 0 1 1 *", Mydia.Jobs.BlacklistCleanup, args: %{"fixture" => "trigger_job_test"}},
            {"0 0 1 1 *", Mydia.Jobs.EventCleanup}
          ]}
       ]}
    )
  end
end
