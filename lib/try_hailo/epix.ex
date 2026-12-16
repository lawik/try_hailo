defmodule TryHailo.Epix do
  @moduledoc """
  Run the Epix agent harness on the local Hailo-10H LLM.

  `session_opts/2` builds the `Epix.Session` options that point epix at
  `TryHailo.Epix.Backend` instead of a remote req_llm provider:

      hef = "/data/bodge_hailo/models/Qwen3-1.7B-Instruct.hef"
      {:ok, s} = Epix.Session.start_link(TryHailo.Epix.session_opts(hef))
      Epix.Session.run(s, "What is the capital of France?")

  The model runs single-shot per call (device context cleared each generation),
  but the session is multi-turn: epix threads the conversation and tool results
  through `ReqLLM.Context`, and the backend re-renders the full history each turn.

  ## Embedded tuning

  Defaults are chosen for a small on-device model with a tight context window
  (e.g. Qwen3-1.7B at 2048 tokens):

    * a **lean system prompt** (`default_system_prompt/0`) instead of epix's full
      `Epix.SystemPrompt`, whose Lua API docs alone can eat the whole window. The
      tool *definitions* still reach the model via the backend's `<tools>` block,
      so the prompt only needs behavior guidance.
    * `context_window: 2048` so epix compacts before the device's real limit.
    * `max_steps: 6` so a small model that keeps calling tools eventually stops.
    * `max_tokens: 300` per reply, about a minute. Now and then the model gets stuck
      repeating itself, and only this ends it.

  Override any of them by passing the same key to `session_opts/2`.
  """

  alias TryHailo.Epix.{Backend, Model}

  @embedded_system_prompt """
  You are a helpful assistant running on a small, on-device language model. Answer \
  in one or two short sentences.

  For general knowledge — facts, definitions, capital cities, dates — answer \
  directly from what you know.

  When a question needs a calculation, use the `lua_eval` tool rather than working \
  it out yourself, since you are unreliable at arithmetic: write Lua that ends \
  with `return <value>` (the `string`, `table`, and `math` libraries are \
  available). After a tool result comes back, state the answer in one short \
  sentence.
  """

  @doc "The lean, embedded-tuned system prompt `session_opts/2` uses by default."
  @spec default_system_prompt() :: String.t()
  def default_system_prompt, do: @embedded_system_prompt

  @doc """
  The default tool set for the embedded case: just `lua_eval`.

  A 1.7B model handed all five Lua tools tends to fire the wrong one (e.g.
  `lua_list_tools` for a capital-city question), and the extra schemas eat the
  tight context. `lua_eval` alone covers the "offload arithmetic" story. Pass
  `tools:` to `session_opts/2` (e.g. `Epix.Tools.specs()`) for the full set.
  """
  @spec default_tools() :: [ReqLLM.Tool.t()]
  def default_tools, do: Enum.filter(Epix.Tools.specs(), &(&1.name == "lua_eval"))

  @doc """
  Builds `Epix.Session.start_link/1` options for the Hailo backend.

  `opts`: `:think` (default false), `:timeout` (per-token ms, default 30000),
  `:system_prompt` (default `default_system_prompt/0`), `:context_window`
  (default 2048), `:max_steps` (default 6), `:max_tokens` (default 300). Any other
  keys (`:temperature`, `:terminal_tools`, `:verbose`,
  `:persist`, `:store`, `:tools`, `:name`, ...) pass straight through to the
  session.
  """
  @spec session_opts(String.t(), keyword()) :: keyword()
  def session_opts(hef, opts \\ []) when is_binary(hef) do
    model = %Model{
      hef: hef,
      id: Path.basename(hef),
      # Default to NO empty-<think> prefill. This HEF never emits <think> blocks,
      # so the prefill gives nothing — and with a tool block present it makes the
      # model emit an immediate blank turn (verified: 4/4 blank vs 4/4 answer
      # without it). Pass `think: false` to force the prefill back on.
      think: Keyword.get(opts, :think, true),
      timeout: Keyword.get(opts, :timeout, 30_000)
    }

    base = [
      backend: Backend,
      model: model,
      system_prompt: Keyword.get(opts, :system_prompt, default_system_prompt()),
      tools: Keyword.get(opts, :tools, default_tools()),
      context_window: Keyword.get(opts, :context_window, 2048),
      max_steps: Keyword.get(opts, :max_steps, 6),
      max_tokens: Keyword.get(opts, :max_tokens, 300)
    ]

    base ++
      Keyword.drop(opts, [
        :think,
        :timeout,
        :system_prompt,
        :tools,
        :context_window,
        :max_steps,
        :max_tokens
      ])
  end
end
