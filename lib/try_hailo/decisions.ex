defmodule TryHailo.Decisions do
  @moduledoc """
  Can a small on-device model choose the right tool for an event?

  Runs a fixed set of cases through epix with headless settings and prints a score.
  The tools are simulated: nothing is restarted or deleted.

      {:ok, hef} = BodgeHailo.Models.download(BodgeHailo.Models.genai_url("Qwen3-1.7B-Instruct"))
      TryHailo.Decisions.run(hef)
      TryHailo.Decisions.run(hef, only: [:events], temperature: 0.2, sentence_first: false)

  The sets:

    * `:events` - one line about something that happened, "Disk ran out of space."
    * `:report_raw` - a device report as numbers, with the limits in the prompt
    * `:report_problems` - the same report after code has checked the limits
    * `:tasks` - a task and its current state: what should happen next?
    * `:event_state` - an event and the device's status, where the status decides the
      action: "the application stopped" right after a firmware update, for the first
      time in 60 days, or because an operator stopped it

  There are 6 to 12 hand-written cases in each, so treat a score as a rough guide.

  `run_lua/1` tries epix's own Lua tools instead, with the code really running in
  its sandbox.

  ## Options

    * `:only` - which sets to run (default all)
    * `:temperature` - default `0`, which makes runs repeatable
    * `:sentence_first` - have the model write a sentence before it picks a tool
      (default `true`; it helped on events). It is added to the system prompt, also
      for `:decide`.
    * `:decide` - `fn system, tools, prompt -> {:ok, tool_name} | {:error, reason} end`
      to score some other model on the same cases. `tools` is `{name, description}` pairs.
  """

  # The wording matters more than it looks. On :event_state, asking for "what is going
  # on and what it needs" made Qwen3 1.7B describe CPU and disk use and pick a wrong
  # tool (2 of 11 right); asking for the likely cause got 9 of 11.
  @sentence " First write one short sentence saying what is going on and what it needs. Then call the tool."
  @cause_sentence " First write one short sentence about the most likely cause according to the status. Then call exactly one tool."

  @doc "Runs the cases, prints each one, and returns `%{set => {right, total, median_ms}}`."
  @spec run(String.t() | nil, keyword()) :: map()
  def run(hef, opts \\ []) do
    decide = opts[:decide] || (&ask(hef, &1, &2, &3, opts))

    sets = [:events, :report_raw, :report_problems, :tasks, :event_state]

    for set <- opts[:only] || sets, into: %{} do
      {system, tools, cases} = cases(set)

      system =
        if Keyword.get(opts, :sentence_first, true), do: system <> sentence(set), else: system

      results =
        for {prompt, want} <- cases do
          {us, answer} = :timer.tc(fn -> decide.(system, tools, prompt) end)
          right? = answer == {:ok, want}
          mark = if right?, do: "ok  ", else: "MISS"
          line = String.replace(prompt, "\n", " / ")
          IO.puts("#{mark} #{want} <- #{inspect(answer)} #{div(us, 1000)} ms | #{line}")
          {right?, div(us, 1000)}
        end

      right = Enum.count(results, &elem(&1, 0))

      median =
        results |> Enum.map(&elem(&1, 1)) |> Enum.sort() |> Enum.at(div(length(results), 2))

      IO.puts("== #{set}: #{right}/#{length(results)}, median #{median} ms\n")
      {set, {right, length(results), median}}
    end
  end

  @lua_cases [
    {"What is 4817 * 2963?", "14272771"},
    {"How many letters are in the word 'accelerator'? Use Lua.", "11"},
    {"What is the sum of all whole numbers from 1 to 250 that are divisible by 7?", "4410"},
    {"How many seconds are there in 17 days and 5 hours?", "1486800"}
  ]

  @doc """
  Asks questions the model should answer with `lua_eval`. A case is right only if the
  code it ran returned the answer, so a lucky guess does not count.
  """
  @spec run_lua(String.t()) :: {non_neg_integer(), pos_integer()}
  def run_lua(hef) do
    right =
      Enum.count(@lua_cases, fn {prompt, want} ->
        me = self()
        ref = make_ref()

        emit = fn
          {:lua_result, %{code: code, result: result}} -> send(me, {ref, code, result})
          _event -> :ok
        end

        {:ok, session} =
          Epix.Session.start_link(
            TryHailo.Epix.session_opts(hef, temperature: 0, terminal_tools: :all)
          )

        {us, _} = :timer.tc(fn -> Epix.Session.run(session, prompt, emit: emit) end)
        GenServer.stop(session)

        {code, result} =
          receive do
            {^ref, code, result} -> {code, result}
          after
            0 -> {nil, nil}
          end

        mark = if result == want, do: "ok  ", else: "MISS"
        IO.puts("#{mark} #{want} <- #{inspect(result)} #{div(us, 1000)} ms | #{prompt}")
        IO.puts("     #{inspect(code)}")
        result == want
      end)

    IO.puts("== lua: #{right}/#{length(@lua_cases)}")
    {right, length(@lua_cases)}
  end

  defp sentence(:event_state), do: @cause_sentence
  defp sentence(_set), do: @sentence

  # One decision: a fresh session that ends when the chosen tool has "run".
  defp ask(hef, system, tools, prompt, opts) do
    {:ok, session} =
      Epix.Session.start_link(
        TryHailo.Epix.session_opts(hef,
          system_prompt: system,
          tools: Enum.map(tools, &tool/1),
          tool_fun: fn call, _ctx -> "ran " <> call.function.name end,
          terminal_tools: :all,
          temperature: Keyword.get(opts, :temperature, 0),
          max_tokens: 150
        )
      )

    result = Epix.Session.run(session, prompt)
    GenServer.stop(session)

    case result do
      {:ok, "ran " <> name} -> {:ok, name}
      {:ok, text} -> {:error, {:no_tool_call, text}}
      error -> error
    end
  end

  defp tool({name, description}) do
    ReqLLM.Tool.new!(
      name: name,
      description: description,
      parameter_schema: %{"type" => "object", "properties" => %{}},
      callback: fn _ -> {:error, "dispatched by the session"} end
    )
  end

  @doc "The system prompt, `{name, description}` tools and `{prompt, right_tool}` cases of a set."
  @spec cases(atom()) :: {String.t(), [{String.t(), String.t()}], [{String.t(), String.t()}]}
  def cases(:events) do
    {"You look after a device. For each event, call exactly one tool. Use do_nothing for routine events.",
     [
       {"free_disk", "Delete old logs and caches when the disk is full"},
       {"restart_app", "Restart an application that crashed, stopped or hangs"},
       {"rollback", "Go back to the previous firmware when a new version is broken"},
       {"reconnect", "Reset the network when the connection is lost"},
       {"call_human", "Call an engineer for hardware faults or unknown problems"},
       {"do_nothing", "Normal event, no action needed"}
     ],
     [
       {"Event: Disk ran out of space.", "free_disk"},
       {"Event: Write failed: no space left on device.", "free_disk"},
       {"Event: The video application stopped responding.", "restart_app"},
       {"Event: Process recorder crashed with a segmentation fault.", "restart_app"},
       {"Event: The application has crashed repeatedly since the firmware update.", "rollback"},
       {"Event: Ethernet link went down.", "reconnect"},
       {"Event: Lost connection to the server, DNS lookups fail.", "reconnect"},
       {"Event: The SD card reports unrecoverable read errors.", "call_human"},
       {"Event: The fan has stopped spinning and the CPU is overheating.", "call_human"},
       {"Event: Scheduled backup completed.", "do_nothing"},
       {"Event: User logged in over SSH.", "do_nothing"},
       {"Event: Time synchronised with NTP server.", "do_nothing"}
     ]}
  end

  def cases(:report_raw) do
    ask = fn report -> "Device report: #{report}. Does anything need addressing?" end

    {"You check device reports. Limits: disk above 90% is a problem, memory above 90% is a problem, " <>
       "cpu temp above 80 C is a problem, a stopped application is a problem, a network that is down " <>
       "is a problem. Anything else is normal. Call exactly one tool: the fix for the problem, or " <>
       "do_nothing if there is no problem.", report_tools(),
     [
       {ask.("disk 41%, memory 38%, cpu temp 52 C, app running, network up"), "do_nothing"},
       {ask.("disk 98%, memory 38%, cpu temp 52 C, app running, network up"), "free_disk"},
       {ask.("disk 41%, memory 35%, cpu temp 91 C, app running, network up"), "cool_down"},
       {ask.("disk 44%, memory 39%, cpu temp 50 C, app stopped, network up"), "restart_app"},
       {ask.("disk 22%, memory 96%, cpu temp 55 C, app running, network up"), "free_memory"},
       {ask.("disk 63%, memory 51%, cpu temp 60 C, app running, network up"), "do_nothing"},
       {ask.("disk 35%, memory 40%, cpu temp 49 C, app running, network down for 2 h"),
        "reconnect"},
       {ask.("disk 12%, memory 20%, cpu temp 41 C, app running, network up"), "do_nothing"}
     ]}
  end

  def cases(:report_problems) do
    {"You look after a device. You get the problems found in its report. Call exactly one tool: " <>
       "the fix for the problem, or do_nothing if no problems were found.", report_tools(),
     [
       {"Problems found: none", "do_nothing"},
       {"Problems found: disk 98% full (limit 90%)", "free_disk"},
       {"Problems found: cpu temperature 91 C (limit 80 C)", "cool_down"},
       {"Problems found: application is stopped", "restart_app"},
       {"Problems found: memory 96% used (limit 90%)", "free_memory"},
       {"Problems found: network down for 2 hours", "reconnect"}
     ]}
  end

  def cases(:tasks) do
    at = fn task, state -> "Task: #{task}\nCurrent state: #{state}" end
    update = "Update device 12 to firmware 2.4."
    meeting = "Book a meeting with Anna next week."
    release = "Build the release and publish it."

    {"You keep tasks moving. Read the task and its current state, then call exactly one tool for " <>
       "what should happen next.",
     [
       {"finish", "The task is complete, nothing more to do"},
       {"wait", "Work is still running, check again later"},
       {"retry", "The last step failed, try it again"},
       {"next_step", "The last step succeeded but the task is not complete, do the next step"},
       {"ask_user", "A choice or approval from the user is missing"}
     ],
     [
       {at.(update, "Device 12 runs firmware 2.4 and reports healthy."), "finish"},
       {at.(update, "Upload is running, 60% sent."), "wait"},
       {at.(update, "Upload aborted: connection reset."), "retry"},
       {at.(update, "Upload finished. The device has not been rebooted yet."), "next_step"},
       {at.(meeting, "Anna is free Tuesday and Thursday. The user has not said which day."),
        "ask_user"},
       {at.(meeting, "Meeting booked for Tuesday 10:00. Anna accepted."), "finish"},
       {at.(release, "The build succeeded. It is not published."), "next_step"},
       {at.(release, "The build is compiling."), "wait"},
       {at.(release, "Download of a dependency timed out."), "retry"},
       {at.(
          "Delete old backups.",
          "Found 14 old backups. Deleting needs the user's approval."
        ), "ask_user"}
     ]}
  end

  def cases(:event_state) do
    at = fn event, status -> "Event: #{event}\nDevice status: #{status}" end
    usual = "Cameras: 4 online. CPU: 22%. Temperature: 54 C. Disk: 61% used. "
    stopped = "The recorder application stopped."
    camera = "Camera 3 went offline."
    write = "Write failed."
    reboot = "The device rebooted."
    lost = "The connection to the server was lost."

    {"You look after a video recorder. Decide what to do about the event, given the device " <>
       "status. The status matters: the same event can need different actions.",
     [
       {"restart_app", "Start the stopped application again"},
       {"rollback", "Go back to the previous firmware because the new one is broken"},
       {"free_disk", "Delete old logs"},
       {"reconnect", "Reset this device's network connection"},
       {"call_technician", "Send a person: hardware, power or site problem software cannot fix"},
       {"wait", "Something is already in progress and will finish by itself, check again later"},
       {"do_nothing", "Expected or planned, no action needed"}
     ],
     [
       {at.(
          stopped,
          usual <>
            "Firmware 2.4.1 was installed 10 minutes ago. The application " <>
            "has stopped 5 times since. It ran 60 days without a stop on 2.4.0."
        ), "rollback"},
       {at.(
          stopped,
          usual <>
            "Firmware 2.4.0 has been installed for 60 days. This is the " <>
            "first stop in 60 days."
        ), "restart_app"},
       {at.(
          stopped,
          usual <>
            "Operator anna stopped it 2 minutes ago for planned " <>
            "maintenance until 14:00."
        ), "do_nothing"},
       {at.(
          camera,
          "Cameras: 0 of 4 online. All four went offline in the same second. They " <>
            "share switch B, which does not answer. Disk: 61% used."
        ), "call_technician"},
       {at.(
          camera,
          "Cameras: 3 of 4 online. Camera 3 started a firmware update 1 minute ago. " <>
            "Such updates take 5 minutes. Disk: 61% used."
        ), "wait"},
       {at.(
          write,
          "Cameras: 4 online. Disk: 100% used, of which 80% is old logs. " <>
            "Disk health: passed."
        ), "free_disk"},
       {at.(
          write,
          "Cameras: 4 online. Disk: 40% used. Disk health: failing, 212 bad " <>
            "sectors, switched to read-only."
        ), "call_technician"},
       {at.(
          reboot,
          usual <>
            "The reboot was scheduled for tonight's update. The update " <>
            "succeeded. The application is running."
        ), "do_nothing"},
       {at.(
          reboot,
          usual <>
            "This is the ninth unplanned reboot today. The supply voltage " <>
            "dropped before each one."
        ), "call_technician"},
       {at.(
          lost,
          usual <>
            "The server is being upgraded between 02:00 and 03:00. The time " <>
            "is 02:10."
        ), "wait"},
       {at.(
          lost,
          usual <>
            "Other devices at the site are connected. This device's address " <>
            "lease expired 2 hours ago and was not renewed."
        ), "reconnect"}
     ]}
  end

  defp report_tools do
    [
      {"free_disk", "Delete old logs and caches"},
      {"cool_down", "Reduce load because of overheating"},
      {"restart_app", "Start the stopped application"},
      {"free_memory", "Free up memory"},
      {"reconnect", "Restore the network connection"},
      {"do_nothing", "Everything is normal"}
    ]
  end
end
