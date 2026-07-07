defmodule TryHailo.Epix do
  @moduledoc """
  Run the Epix agent harness on the local Hailo-10H LLM.

  `session_opts/2` builds the `Epix.Session` options that point epix at
  `TryHailo.Epix.Backend` instead of a remote req_llm provider:

      hef = "/data/nx_hailo/models/Qwen3-1.7B-Instruct.hef"
      {:ok, s} = Epix.Session.start_link(TryHailo.Epix.session_opts(hef))
      Epix.Session.run(s, "What is the capital of France?")

  The model runs single-shot per call (device context cleared each generation),
  but the session is multi-turn: epix threads the conversation and tool results
  through `ReqLLM.Context`, and the backend re-renders the full history each turn.
  """

  alias TryHailo.Epix.{Backend, Model}

  @doc """
  Builds `Epix.Session.start_link/1` options for the Hailo backend.

  `opts`: `:think` (default false), `:timeout` (per-token ms, default 30000),
  `:context_window` (token budget before epix compacts, default 2048 to match the
  model). Any other keys (`:verbose`, `:persist`, `:store`, `:system_prompt`,
  `:max_steps`, `:name`, ...) pass straight through to the session.
  """
  @spec session_opts(String.t(), keyword()) :: keyword()
  def session_opts(hef, opts \\ []) when is_binary(hef) do
    model = %Model{
      hef: hef,
      id: Path.basename(hef),
      think: Keyword.get(opts, :think, false),
      timeout: Keyword.get(opts, :timeout, 30_000)
    }

    passthrough = Keyword.drop(opts, [:think, :timeout, :context_window])

    [
      backend: Backend,
      model: model,
      context_window: Keyword.get(opts, :context_window, 2048)
    ] ++ passthrough
  end
end
