defmodule TryHailo.Whisper do
  @moduledoc """
  Keeps one Whisper (Speech2Text) model resident on the Hailo-10H, alongside
  the LLM held by `TryHailo.LLM`.

  Co-residency: when an LLM is resident, its GenAI vdevice is shared (loading
  a second vdevice on the single accelerator fails), so both models live on
  the device at once.

      TryHailo.Whisper.ensure_loaded("/data/bodge_hailo/models/whisper-base.hef")
      TryHailo.Whisper.transcribe_wav("/data/jfk.wav")
      # or with raw audio (PCM f32 mono 16 kHz little-endian):
      TryHailo.Whisper.transcribe(audio_binary)
  """

  use GenServer
  require Logger

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Loads `hef_path` onto the device once; a no-op if already resident."
  def ensure_loaded(hef_path) when is_binary(hef_path),
    do: GenServer.call(__MODULE__, {:ensure_loaded, hef_path}, :infinity)

  @doc "Path of the currently resident model, or nil."
  def loaded, do: GenServer.call(__MODULE__, :loaded)

  @doc """
  Transcribes raw audio (PCM float32 `[-1.0, 1.0)`, mono, 16 kHz,
  little-endian) with the resident model. Accepts `BodgeHailo.Speech2Text`
  options (`:language`, `:repetition_penalty`, `:timeout`, and for
  `segments: true` a segment list is returned instead of one string).
  """
  def transcribe(audio, opts \\ []) when is_binary(audio),
    do: GenServer.call(__MODULE__, {:transcribe, audio, opts}, :infinity)

  @doc "Reads a PCM16 mono 16 kHz WAV file and transcribes it. See `transcribe/2`."
  def transcribe_wav(path, opts \\ []) when is_binary(path) do
    with {:ok, audio} <- load_wav(path), do: transcribe(audio, opts)
  end

  @doc """
  Reads a WAV file and returns the audio as PCM float32 mono 16 kHz binary
  (the format the model wants). Only uncompressed PCM16, mono, 16 kHz WAVs
  are accepted — resample anything else before it reaches the device.
  """
  def load_wav(path) do
    with {:ok, <<"RIFF", _size::32-little, "WAVE", chunks::binary>>} <- File.read(path),
         %{fmt: <<1::16-little, 1::16-little, 16_000::32-little, _::binary>>, data: pcm16} <-
           wav_chunks(chunks, %{}) do
      {:ok, for(<<s::signed-16-little <- pcm16>>, into: <<>>, do: <<s / 32768::float-32-little>>)}
    else
      %{fmt: _fmt} -> {:error, :not_pcm16_mono_16khz}
      {:ok, _other} -> {:error, :not_a_wav}
      other -> other
    end
  end

  # --- server ---

  @impl true
  def init(_opts), do: {:ok, %{path: nil, s2t: nil}}

  @impl true
  def handle_call({:ensure_loaded, path}, _from, state) do
    state = do_load(state, path)
    {:reply, if(state.s2t, do: :ok, else: {:error, :load_failed}), state}
  end

  def handle_call(:loaded, _from, state), do: {:reply, state.path, state}

  def handle_call({:transcribe, _audio, _opts}, _from, %{s2t: nil} = state),
    do: {:reply, {:error, :no_model_loaded}, state}

  def handle_call({:transcribe, audio, opts}, _from, %{s2t: s2t} = state) do
    {want_segments, opts} = Keyword.pop(opts, :segments, false)

    result =
      if want_segments,
        do: BodgeHailo.Speech2Text.segments(s2t, audio, opts),
        else: BodgeHailo.Speech2Text.transcribe(s2t, audio, opts)

    {:reply, result, state}
  end

  defp do_load(%{path: path} = state, path) when is_binary(path), do: state

  defp do_load(state, path) do
    if state.s2t, do: BodgeHailo.Speech2Text.unload(state.s2t)
    state = %{state | path: nil, s2t: nil}

    # Share the LLM's vdevice when one is resident — required for both models
    # to co-reside on the single accelerator.
    opts =
      case TryHailo.LLM.resident() do
        nil -> []
        llm -> [share: llm]
      end

    case load_with_retry(path, opts) do
      {:ok, s2t} ->
        %{state | path: path, s2t: s2t}

      {:error, reason} ->
        Logger.error("TryHailo.Whisper: failed to load #{path}: #{inspect(reason)}")
        state
    end
  end

  # Same HailoRT 5.3.0 boot quirk workaround as TryHailo.LLM: the first GenAI
  # create after boot can fail; the immediate retry succeeds.
  defp load_with_retry(path, opts) do
    case BodgeHailo.Speech2Text.load(path, opts) do
      {:error, reason} ->
        Logger.warning(
          "TryHailo.Whisper: first load attempt failed (#{inspect(reason)}), retrying once"
        )

        BodgeHailo.Speech2Text.load(path, opts)

      ok ->
        ok
    end
  end

  # Walks RIFF chunks collecting fmt/data; chunks are word-aligned (odd sizes
  # are padded with one byte).
  defp wav_chunks(<<id::binary-size(4), size::32-little, rest::binary>>, acc) do
    pad = rem(size, 2)

    case rest do
      <<body::binary-size(size), _pad::binary-size(pad), tail::binary>> ->
        acc =
          case id do
            "fmt " -> Map.put(acc, :fmt, body)
            "data" -> Map.put(acc, :data, body)
            _ -> acc
          end

        if Map.has_key?(acc, :fmt) and Map.has_key?(acc, :data),
          do: acc,
          else: wav_chunks(tail, acc)

      _ ->
        {:error, :truncated_wav}
    end
  end

  defp wav_chunks(_rest, _acc), do: {:error, :not_a_wav}
end
