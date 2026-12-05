defmodule Mydia.Library.ContentProbeTest do
  # Tests override ffprobe's executable and timeout through application config.
  use ExUnit.Case, async: false

  alias Mydia.Library.ContentProbe

  @moduletag :tmp_dir

  setup do
    keys = [:ffprobe_path, :content_probe_timeout_ms]
    previous = Map.new(keys, &{&1, Application.fetch_env(:mydia, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:mydia, key, value)
        {key, :error} -> Application.delete_env(:mydia, key)
      end)
    end)

    :ok
  end

  test "reports not_media for a file ffprobe cannot parse", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "fake.exe")
    File.write!(path, "MZ" <> :binary.copy(<<0>>, 4096))

    assert %{"status" => "not_media", "detail" => detail} = ContentProbe.probe(path)
    assert is_binary(detail)
  end

  test "reports unknown for a file that does not exist", %{tmp_dir: tmp_dir} do
    assert %{"status" => "unknown"} = ContentProbe.probe(Path.join(tmp_dir, "gone.mkv"))
  end

  @tag :requires_ffmpeg
  test "reports media for a real video file", %{tmp_dir: tmp_dir} do
    if System.find_executable("ffmpeg") do
      video_path = create_test_video(tmp_dir)

      assert %{"status" => "media", "detail" => detail} = ContentProbe.probe(video_path)
      assert is_binary(detail) and detail != ""

      for name <- ["obfuscated", "obfuscated.bin"] do
        path = Path.join(tmp_dir, name)
        File.cp!(video_path, path)

        assert {:ok, result} = ContentProbe.inspect_file(path)
        assert result.video?
        assert result.extension == ".mp4"
        assert result.title == "Dynasties S01E02 Emperor"
      end
    else
      IO.puts("Skipping test: ffmpeg not available")
      assert true
    end
  end

  test "captures identity with bounded local-only probing", %{tmp_dir: tmp_dir} do
    path = target_file(tmp_dir)
    args_path = Path.join(tmp_dir, "args")

    stub_ffprobe(tmp_dir, """
    printf '%s\\n' "$@" > "#{args_path}"
    cat <<'JSON'
    {"streams":[{"codec_type":"video","codec_name":"hevc"}],"format":{"format_name":"matroska,webm","tags":{"title":"Dynasties S01E02 Emperor"}}}
    JSON
    """)

    assert {:ok, %{title: "Dynasties S01E02 Emperor", extension: ".mkv", video?: true}} =
             ContentProbe.inspect_file(path)

    args = args_path |> File.read!() |> String.split("\n", trim: true)

    assert Enum.take(args, 8) == [
             "-v",
             "quiet",
             "-protocol_whitelist",
             "file",
             "-probesize",
             "5242880",
             "-analyzeduration",
             "5000000"
           ]

    assert List.last(args) == path
  end

  test "invalid data is non-media but operational and malformed responses stay unknown", %{
    tmp_dir: tmp_dir
  } do
    path = target_file(tmp_dir)

    for {body, status} <- [
          {~s(printf '%s' '{"error":{"code":-1094995529}}'; exit 1), "not_media"},
          {~s(printf '%s' '{"error":{"code":-13}}'; exit 1), "unknown"},
          {~s(printf '%s' 'not JSON'; exit 0), "unknown"},
          {~s(printf '%s' '{}'; exit 0), "unknown"}
        ] do
      stub_ffprobe(tmp_dir, body)
      assert %{"status" => ^status} = ContentProbe.probe(path)
    end

    Application.put_env(:mydia, :ffprobe_path, Path.join(tmp_dir, "unavailable"))
    assert {:error, :ffprobe_not_found} = ContentProbe.inspect_file(path)
    assert %{"status" => "unknown"} = ContentProbe.probe(path)
  end

  test "audio remains diagnostic media without becoming a video candidate", %{tmp_dir: tmp_dir} do
    path = target_file(tmp_dir)

    stub_ffprobe(tmp_dir, """
    printf '%s' '{"streams":[{"codec_type":"audio","codec_name":"flac"}],"format":{"format_name":"flac","duration":"60"}}'
    """)

    assert {:ok, %{video?: false, audio?: true, extension: nil}} = ContentProbe.inspect_file(path)
    assert %{"status" => "media"} = ContentProbe.probe(path)
  end

  test "a continuously writing process cannot extend the total timeout", %{tmp_dir: tmp_dir} do
    path = target_file(tmp_dir)
    Application.put_env(:mydia, :content_probe_timeout_ms, 100)
    stub_ffprobe(tmp_dir, "while :; do printf ' '; sleep 0.02; done")
    started = System.monotonic_time(:millisecond)

    assert {:error, :probe_timeout} = ContentProbe.inspect_file(path)
    assert System.monotonic_time(:millisecond) - started < 1500
  end

  test "bounds metadata output", %{tmp_dir: tmp_dir} do
    path = target_file(tmp_dir)
    stub_ffprobe(tmp_dir, "head -c 1048577 /dev/zero")
    assert {:error, :probe_output_too_large} = ContentProbe.inspect_file(path)
  end

  test "caller shutdown remains immediate and also terminates its probe", %{tmp_dir: tmp_dir} do
    path = target_file(tmp_dir)
    pid_path = Path.join(tmp_dir, "probe-pid")
    stub_ffprobe(tmp_dir, "printf '%s' \"$$\" > \"#{pid_path}\"\nexec sleep 30")
    {caller, caller_monitor} = spawn_monitor(fn -> ContentProbe.inspect_file(path) end)

    try do
      os_pid = wait_for_pid(pid_path, 100)
      assert Process.info(caller, :trap_exit) == {:trap_exit, false}
      assert {:monitors, [{:process, worker}]} = Process.info(caller, :monitors)
      worker_monitor = Process.monitor(worker)

      Process.exit(caller, :shutdown)
      assert_receive {:DOWN, ^caller_monitor, :process, ^caller, :shutdown}, 1000
      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}, 1000

      refute_process_alive(os_pid, 50)
    after
      Process.exit(caller, :kill)
    end
  end

  test "a caller that already traps exits retains its flag and unrelated exit messages", %{
    tmp_dir: tmp_dir
  } do
    path = target_file(tmp_dir)
    pid_path = Path.join(tmp_dir, "probe-pid")
    parent = self()
    marker = make_ref()
    stub_ffprobe(tmp_dir, "printf '%s' \"$$\" > \"#{pid_path}\"\nsleep 0.3\nprintf '%s' '{}'")

    {caller, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        result = ContentProbe.inspect_file(path)
        send(parent, {marker, result, Process.info(self(), :trap_exit)})

        receive do
          {:EXIT, ^parent, :shutdown} -> send(parent, {marker, :exit_preserved})
        after
          1000 -> :ok
        end
      end)

    wait_for_pid(pid_path, 100)
    Process.exit(caller, :shutdown)
    assert_receive {^marker, {:error, :invalid_probe}, {:trap_exit, true}}, 1500
    assert_receive {^marker, :exit_preserved}, 1000
    assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 1000
  end

  defp wait_for_pid(_path, 0), do: flunk("probe process did not start")

  defp wait_for_pid(path, attempts) do
    case File.read(path) do
      {:ok, pid} when pid != "" ->
        pid

      _ ->
        Process.sleep(20)
        wait_for_pid(path, attempts - 1)
    end
  end

  defp refute_process_alive(_os_pid, 0), do: flunk("probe process survived caller shutdown")

  defp refute_process_alive(os_pid, attempts) do
    case System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true) do
      {_output, 0} ->
        Process.sleep(20)
        refute_process_alive(os_pid, attempts - 1)

      _ ->
        :ok
    end
  end

  defp target_file(tmp_dir) do
    path = Path.join(tmp_dir, "file_72fc98dbd7bf84dd")
    File.write!(path, "fake media for stub")
    path
  end

  defp stub_ffprobe(tmp_dir, body) do
    script_path = Path.join(tmp_dir, "ffprobe")
    File.write!(script_path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(script_path, 0o755)
    Application.put_env(:mydia, :ffprobe_path, script_path)
  end

  # A tiny real video exercises the metadata parser independently of the
  # ffprobe stubs, including detection through a misleading or absent suffix.
  defp create_test_video(tmp_dir) do
    video_path = Path.join(tmp_dir, "test_video.mp4")

    args = [
      "-f",
      "lavfi",
      "-i",
      "color=c=blue:s=320x240:d=1",
      "-c:v",
      "libx264",
      "-t",
      "1",
      "-metadata",
      "title=Dynasties S01E02 Emperor",
      "-y",
      video_path
    ]

    case System.cmd("ffmpeg", args, stderr_to_stdout: true) do
      {_, 0} -> video_path
      {output, _} -> raise "Failed to create test video: #{output}"
    end
  end
end
