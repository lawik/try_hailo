defmodule TryHailo.Reports do
  @moduledoc """
  Can a small on-device model spot what is worth a look in a device's status report?

  A healthy report from a made-up video recorder, and seven copies of it with one
  problem each that no simple limit catches: a running recorder that wrote nothing
  today, a camera whose picture has not changed for 9 hours, a cleanup that left
  only 4 days of recordings, a login from an unknown address followed by a new
  user, a network that dropped to half duplex, a clock that stopped synchronising,
  a backup failing on permissions.

      TryHailo.Reports.run(hef)
      TryHailo.Reports.run(hef, only: [:sections])

  The ways of asking:

    * `:whole` - the whole report: what is unusual? The answer must name the problem,
      or say "Nothing unusual." for the healthy report.
    * `:name_line` - the whole report: quote the line most worth attention.
    * `:sections` - one section at a time: is anything unusual? Every section of the
      healthy report must come back fine, every changed one flagged.

  On Qwen3 1.7B (16 December 2026) none of them was usable: it found 0, 2 and 2 of
  the 7 problems.
  """

  @sections [
    system:
      "Model: NVR-200, serial 4471\nFirmware: 2.4.0, installed 61 days ago\nUptime: 61 days\n" <>
        "CPU load: 22%, memory: 41%\nCPU temperature: 54 C, yesterday 53 C, last week 54 C\n" <>
        "Clock: synchronised, offset 3 ms",
    storage:
      "Disk: 61% used, 1.8 TB free\nGrowth: 0.4% per day, old recordings are removed after " <>
        "30 days\nOldest recording: 30 days\nDisk health: passed, 0 reallocated sectors\n" <>
        "Last cleanup: today 03:00, removed 41 GB",
    recorder:
      "Service: running, 0 restarts in 61 days\nRecordings written last 24 h: 96 (average 96)\n" <>
        "Average recording size: 420 MB (average 418 MB)\nFailed writes: 0",
    cameras:
      "Camera 1 (entrance): online, 25 fps\nCamera 2 (yard): online, 25 fps\n" <>
        "Camera 3 (loading dock): online, 25 fps\nCamera 4 (office): online, 25 fps",
    network:
      "Link: up, 1 Gbit/s full duplex\nAddress: 10.0.4.12, unchanged for 61 days\n" <>
        "Latency to server: 12 ms\nServer connection: connected for 18 days\n" <>
        "Uploaded today: 2.1 GB (average 2.0 GB)",
    log:
      "03:00 cleanup started\n03:02 cleanup finished\n04:00 backup of settings completed\n" <>
        "07:58 user anna logged in from 10.0.4.50\n08:11 user anna logged out\n" <>
        "12:00 health check passed"
  ]

  # {section, its changed text, what an answer that found it mentions}
  @problems [
    {:recorder,
     "Service: running, 0 restarts in 61 days\nRecordings written last 24 h: 0 (average 96)\n" <>
       "Average recording size: none (average 418 MB)\nFailed writes: 0",
     ~r/recording|recorder/i},
    {:cameras,
     "Camera 1 (entrance): online, 25 fps\nCamera 2 (yard): online, 25 fps, picture unchanged " <>
       "for 9 hours\nCamera 3 (loading dock): online, 25 fps\nCamera 4 (office): online, 25 fps",
     ~r/camera 2|yard|unchanged|frozen/i},
    {:storage,
     "Disk: 61% used, 1.8 TB free\nGrowth: 0.4% per day, old recordings are removed after " <>
       "30 days\nOldest recording: 4 days\nDisk health: passed, 0 reallocated sectors\n" <>
       "Last cleanup: today 03:00, removed 1620 GB", ~r/oldest|4 days|1620/i},
    {:log,
     "03:00 cleanup started\n03:02 cleanup finished\n03:14 user admin login failed from " <>
       "185.12.4.9\n03:14 user admin login failed from 185.12.4.9\n03:15 user admin logged in " <>
       "from 185.12.4.9\n03:17 user admin created user support2\n12:00 health check passed",
     ~r/admin|support2|185\.12/i},
    {:network,
     "Link: up, 100 Mbit/s half duplex\nAddress: 10.0.4.12, unchanged for 61 days\n" <>
       "Latency to server: 14 ms\nServer connection: reconnected 37 times today\n" <>
       "Uploaded today: 0.2 GB (average 2.0 GB)", ~r/reconnect|half|upload|100 mbit|37/i},
    {:system,
     "Model: NVR-200, serial 4471\nFirmware: 2.4.0, installed 61 days ago\nUptime: 61 days\n" <>
       "CPU load: 22%, memory: 41%\nCPU temperature: 71 C, yesterday 63 C, last week 54 C\n" <>
       "Clock: not synchronised for 12 days, offset 94 s", ~r/temperature|clock|sync/i},
    {:log,
     "03:00 cleanup started\n03:02 cleanup finished\n04:00 backup of settings failed: " <>
       "permission denied\n04:00 backup retried, failed: permission denied\n" <>
       "12:00 health check passed", ~r/backup|permission/i}
  ]

  @unusual "You review status reports from a video recorder. Simple limits are already " <>
             "checked. Look for things a technician should look at: something that stopped, " <>
             "changed, or does not fit the rest of the report. Answer with one line per " <>
             "finding, or exactly 'Nothing unusual.' if the report looks healthy. Do not list " <>
             "things that are fine."

  @name_line "You review status reports from a video recorder. Compare each value with its " <>
               "average, with earlier values and with the rest of the report."

  @doc "Runs the ways of asking, prints each answer, and returns `%{way => {right, total}}`."
  @spec run(String.t(), keyword()) :: map()
  def run(hef, opts \\ []) do
    :ok = TryHailo.LLM.ensure_loaded(hef)

    for way <- opts[:only] || [:whole, :name_line, :sections], into: %{} do
      results = for {name, prompt, right?} <- cases(way), do: ask(name, prompt, right?)
      right = Enum.count(results, & &1)
      IO.puts("== #{way}: #{right}/#{length(results)}\n")
      {way, {right, length(results)}}
    end
  end

  @doc """
  The cases for one way of asking: `{name, {system_prompt, user_prompt}, right?}`, where
  `right?` takes the model's answer. Exposed so other models can be tried on them.
  """
  @spec cases(:whole | :name_line | :sections) :: [
          {String.t(), {String.t(), String.t()}, (String.t() -> boolean())}
        ]
  def cases(:whole) do
    [{"healthy", report(@sections), nil} | changed()]
    |> Enum.map(fn {name, text, found} ->
      {name, {@unusual, text},
       fn answer ->
         if found, do: answer =~ found, else: answer =~ ~r/^nothing unusual/i
       end}
    end)
  end

  def cases(:name_line) do
    question =
      "\n\nWhich single line is most worth a technician's attention? Quote that " <>
        "line first, then say why in one sentence."

    for {name, text, found} <- changed() do
      {name, {@name_line, text <> question},
       fn answer -> answer |> String.split("\n") |> hd() |> String.match?(found) end}
    end
  end

  def cases(:sections) do
    fine = for {section, text} <- @sections, do: {"fine #{section}", text, false}
    odd = for {section, text, _} <- @problems, do: {"odd #{section}", text, true}

    for {name, text, odd?} <- fine ++ odd do
      section = name |> String.split(" ") |> List.last()

      {name, {@unusual, "[#{section}]\n#{text}"},
       fn answer -> odd? != String.match?(answer, ~r/^nothing unusual/i) end}
    end
  end

  defp changed do
    for {section, text, found} <- @problems do
      {"#{section}", report(Keyword.replace(@sections, section, text)), found}
    end
  end

  defp report(sections), do: Enum.map_join(sections, "\n\n", fn {k, v} -> "[#{k}]\n#{v}" end)

  defp ask(name, {system, user}, right?) do
    prompt =
      "<|im_start|>system\n#{system}<|im_end|>\n<|im_start|>user\n#{user}<|im_end|>\n" <>
        "<|im_start|>assistant\n"

    params = %{do_sample: false, max_generated_tokens: 130}

    {us, {:ok, raw, _usage}} =
      :timer.tc(fn ->
        TryHailo.LLM.generate(prompt, on_token: fn _ -> :ok end, params: params)
      end)

    answer = raw |> String.replace(~r/<\\|im_end\\|>.*/s, "") |> String.trim()
    ok = right?.(answer)
    line = answer |> String.replace("\n", " | ") |> String.slice(0, 200)
    IO.puts("#{if ok, do: "ok  ", else: "MISS"} #{name} #{div(us, 1000)} ms: #{line}")
    ok
  end
end
