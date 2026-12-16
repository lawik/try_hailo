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

  There are 6 to 12 hand-written cases in each, so treat a score as a rough guide.

  `run_lua/1` tries epix's own Lua tools instead, with the code really running in
  its sandbox.

  ## Options

    * `:only` - which sets to run (default all)
    * `:temperature` - default `0`, which makes runs repeatable
    * `:sentence_first` - have the model write a sentence before it picks a tool
      (default `true`; it helped on events)
    * `:decide` - `fn system, tools, prompt -> {:ok, tool_name} | {:error, reason} end`
      to score some other model on the same cases. `tools` is `{name, description}` pairs.
  """

  @sentence " First write one short sentence saying what is going on and what it needs. Then call the tool."

  @doc "Runs the cases, prints each one, and returns `%{set => {right, total, median_ms}}`."
  @spec run(String.t() | nil, keyword()) :: map()
  def run(hef, opts \\ []) do
    decide = opts[:decide] || (&ask(hef, &1, &2, &3, opts))

    for set <- opts[:only] || [:events, :report_raw, :report_problems, :tasks], into: %{} do
      {system, tools, cases} = cases(set)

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

  # One decision: a fresh session that ends when the chosen tool has "run".
  defp ask(hef, system, tools, prompt, opts) do
    sentence = if Keyword.get(opts, :sentence_first, true), do: @sentence, else: ""

    {:ok, session} =
      Epix.Session.start_link(
        TryHailo.Epix.session_opts(hef,
          system_prompt: system <> sentence,
          tools: Enum.map(tools, &tool/1),
          tool_fun: fn call, _ctx -> "ran " <> call.function.name end,
          terminal_tools: :all,
          temperature: Keyword.get(opts, :temperature, 0),
          max_tokens: 120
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
