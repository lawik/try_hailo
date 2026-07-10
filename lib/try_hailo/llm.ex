defmodule TryHailo.LLM do
  @moduledoc """
  Keeps one LLM model resident on the Hailo-10H.

  The expensive part of `BodgeHailo.LLM.load/1` — pushing the HEF onto the
  accelerator — happens **once**; the `%BodgeHailo.LLM{}` handle is held here and
  every prompt reuses it (each generation only spins up a lightweight generator).
  Generation is serialized through this GenServer: a single accelerator runs one
  generation at a time.

      TryHailo.LLM.ensure_loaded("/data/bodge_hailo/models/qwen2-1_5b.hef")
      TryHailo.LLM.generate("Say hello in one sentence.")   # streams to stdout
      TryHailo.LLM.generate("Now in French.")               # same resident model
  """

  use GenServer
  require Logger

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Loads `hef_path` onto the device once; a no-op if it's already resident."
  def ensure_loaded(hef_path) when is_binary(hef_path),
    do: GenServer.call(__MODULE__, {:ensure_loaded, hef_path}, :infinity)

  @doc "Path of the currently resident model, or nil."
  def loaded, do: GenServer.call(__MODULE__, :loaded)

  @doc """
  The resident `%BodgeHailo.LLM{}` handle, or nil. Used to share the GenAI
  vdevice with other models on the same accelerator (e.g. `TryHailo.Whisper`);
  don't unload it from outside this server.
  """
  def resident, do: GenServer.call(__MODULE__, :resident)

  @doc """
  Token count of `text` under the resident model's tokenizer. Serialized
  through this server, so it never races an in-flight generation. Use before
  sending a prompt to keep it inside the context budget (see `context/0`).
  """
  def count_tokens(text) when is_binary(text),
    do: GenServer.call(__MODULE__, {:count_tokens, text}, :infinity)

  @doc """
  The resident model's context budget:
  `{:ok, %{used: n, capacity: n, remaining: n}}`. `used` accumulates across
  generations until the context is cleared (chat/3 clears per call).
  """
  def context, do: GenServer.call(__MODULE__, :context, :infinity)

  @doc """
  Generates a completion for `prompt` with the resident model, streaming tokens
  to `on_token` (default: write to stdout) as they arrive. Returns
  `{:ok, text, usage}` where `usage` is the turn's token accounting, measured
  with the model's own tokenizer and also logged:

      %{input_tokens: 22, output_tokens: 41, total_tokens: 63,
        context: %{used: 63, capacity: 2048, remaining: 1985}}

  (`%{}` if measurement failed; never fails the generation.) Load a model
  first with `ensure_loaded/1`. Accepts `BodgeHailo.LLM` opts (`:params`,
  `:timeout`).
  """
  def generate(prompt, opts \\ []) when is_binary(prompt) do
    {on_token, gen_opts} = Keyword.pop(opts, :on_token, &IO.write/1)
    ref = make_ref()
    :ok = GenServer.cast(__MODULE__, {:generate, prompt, gen_opts, self(), ref})
    collect(ref, on_token, [])
  end

  defp collect(ref, on_token, acc) do
    receive do
      {^ref, {:token, t}} ->
        on_token.(t)
        collect(ref, on_token, [t | acc])

      {^ref, {:done, usage}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), usage}

      {^ref, {:error, reason}} ->
        {:error, reason}
    end
  end

  # --- server ---

  @impl true
  def init(opts) do
    # LLM inference needs the Hailo-10H. Detection normally routes there on its
    # own; only pin the backend when several chips are present and the 10H is
    # one of them (never force it on a board that doesn't have one).
    if BodgeHailo.backend() != :hailo10 and :hailo10 in BodgeHailo.detected_chips() do
      BodgeHailo.put_backend(:hailo10)
    end

    {:ok, %{path: nil, llm: nil}, {:continue, {:maybe_load, Keyword.get(opts, :hef)}}}
  end

  @impl true
  def handle_continue({:maybe_load, nil}, state), do: {:noreply, state}
  def handle_continue({:maybe_load, path}, state), do: {:noreply, do_load(state, path)}

  @impl true
  def handle_call({:ensure_loaded, path}, _from, state) do
    state = do_load(state, path)
    {:reply, if(state.llm, do: :ok, else: {:error, :load_failed}), state}
  end

  def handle_call(:loaded, _from, state), do: {:reply, state.path, state}

  def handle_call(:resident, _from, state), do: {:reply, state.llm, state}

  def handle_call({:count_tokens, _text}, _from, %{llm: nil} = state),
    do: {:reply, {:error, :no_model_loaded}, state}

  def handle_call({:count_tokens, text}, _from, %{llm: llm} = state),
    do: {:reply, BodgeHailo.LLM.count_tokens(llm, text), state}

  def handle_call(:context, _from, %{llm: nil} = state),
    do: {:reply, {:error, :no_model_loaded}, state}

  def handle_call(:context, _from, %{llm: llm} = state),
    do: {:reply, BodgeHailo.LLM.context(llm), state}

  @impl true
  def handle_cast({:generate, _prompt, _opts, caller, ref}, %{llm: nil} = state) do
    send(caller, {ref, {:error, :no_model_loaded}})
    {:noreply, state}
  end

  def handle_cast({:generate, prompt, opts, caller, ref}, %{llm: llm} = state) do
    # Blocks the server for the whole generation — intended: one generation at a
    # time on the single accelerator.
    try do
      raw =
        llm
        |> BodgeHailo.LLM.stream(prompt, opts)
        |> Enum.map(fn token ->
          send(caller, {ref, {:token, token}})
          token
        end)
        |> IO.iodata_to_binary()

      send(caller, {ref, {:done, measure_usage(llm, prompt, raw)}})
    rescue
      e -> send(caller, {ref, {:error, Exception.message(e)}})
    end

    {:noreply, state}
  end

  # Token accounting for one turn, from the model's own tokenizer. Logged so
  # every generation's cost is visible regardless of caller. Measurement is
  # best-effort: an empty map, never a failed generation.
  defp measure_usage(llm, prompt, raw) do
    with {:ok, input} <- BodgeHailo.LLM.count_tokens(llm, prompt),
         {:ok, output} <- count_output(llm, raw),
         {:ok, ctx} <- BodgeHailo.LLM.context(llm) do
      usage = %{
        input_tokens: input,
        output_tokens: output,
        total_tokens: input + output,
        context: ctx
      }

      Logger.info(
        "TryHailo.LLM: usage input=#{input} output=#{output} total=#{input + output} " <>
          "context=#{ctx.used}/#{ctx.capacity}"
      )

      usage
    else
      _ -> %{}
    end
  end

  defp count_output(_llm, ""), do: {:ok, 0}
  defp count_output(llm, raw), do: BodgeHailo.LLM.count_tokens(llm, raw)

  # Reuse the resident model if the path is unchanged; (re)load otherwise.
  defp do_load(%{path: path} = state, path) when is_binary(path), do: state

  defp do_load(state, path) do
    # One physical accelerator: explicitly release the resident model before
    # loading another. Dropping the handle and waiting for GC keeps the device
    # acquired, and the new load fails with OUT_OF_PHYSICAL_DEVICES.
    if state.llm, do: BodgeHailo.LLM.unload(state.llm)
    state = %{state | path: nil, llm: nil}

    case load_with_retry(path) do
      {:ok, llm} ->
        %{state | path: path, llm: llm}

      {:error, reason} ->
        Logger.error("TryHailo.LLM: failed to load #{path}: #{inspect(reason)}")
        state
    end
  end

  # HailoRT 5.3.0 quirk: the on-device GenAI server rejects the very first
  # LLM create after boot ("Failed to de-serialize LLM_Create_Request"); the
  # immediate retry succeeds. BodgeHailo.LLM.load releases its vdevice on failure,
  # so retrying is safe. One retry only - a second consecutive failure is real.
  defp load_with_retry(path) do
    case BodgeHailo.LLM.load(path) do
      {:error, reason} ->
        Logger.warning(
          "TryHailo.LLM: first load attempt failed (#{inspect(reason)}), retrying once"
        )

        BodgeHailo.LLM.load(path)

      ok ->
        ok
    end
  end
end
