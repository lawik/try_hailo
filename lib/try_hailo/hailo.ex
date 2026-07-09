defmodule TryHailo.Hailo do
  @moduledoc """
  Thin helpers to exercise the Hailo stack on the Raspberry Pi 5, from an IEx
  session on the device.

  Both chips are built into this firmware; pick one at runtime:

      iex> TryHailo.Hailo.available_backends()   # what got built into priv
      [:hailo8, :hailo10]

      iex> TryHailo.Hailo.use_hailo10()
      iex> TryHailo.Hailo.version()              # proves libhailort loaded
      iex> TryHailo.Hailo.driver_loaded?()       # PCIe kmod present?
      iex> TryHailo.Hailo.pci()                  # accelerator on the bus?

  LLM (Hailo-10H) end to end — download a HEF, then chat:

      iex> TryHailo.Hailo.use_hailo10()
      iex> {:ok, path} = BodgeHailo.Models.download("https://.../some-llm.hef")
      iex> TryHailo.Hailo.chat(path, "Say hello in one sentence.")

  `chat/3` wraps the prompt in the Qwen3 ChatML template so the model answers a
  chat turn instead of free-running a completion (a bare prompt rambles and
  echoes the question). Thinking is **disabled by default** by prefilling an
  empty `<think></think>` block; pass `think: true` to let the model reason.

  > #### Isolated per call {: .info}
  >
  > HailoRT keeps conversation context on the device across generations, so
  > `BodgeHailo.LLM` clears it before each generation: every `chat/3` call is a
  > single shot with a blank context (no bleed from a previous answer or tool
  > call). For a deliberate multi-turn conversation, drive `BodgeHailo.LLM.stream/3`
  > with `clear: false`.
  """

  # Vocabulary control tokens we never want to print or return.
  @control_tokens ["<|im_end|>", "<|im_start|>", "<|endoftext|>"]

  @doc "The active backend (`:hailo8` or `:hailo10`)."
  def backend, do: BodgeHailo.backend()

  @doc "Switch the active backend to the Hailo-8/8L runtime."
  def use_hailo8, do: BodgeHailo.put_backend(:hailo8)

  @doc "Switch the active backend to the Hailo-10H runtime."
  def use_hailo10, do: BodgeHailo.put_backend(:hailo10)

  @doc "Backends whose NIF shared object was actually built into this firmware."
  def available_backends, do: BodgeHailo.available_backends()

  @doc """
  HailoRT library version/identity reported by the NIF for the active backend.
  Proves `libhailort` loaded and links against the right runtime.
  """
  def version, do: BodgeHailo.NIF.hailo_version()

  @doc "Returns true if the active backend's PCIe kernel module is loaded."
  def driver_loaded? do
    module =
      case backend() do
        :hailo10 -> "hailo1x_pci"
        _ -> "hailo_pci"
      end

    case File.read("/proc/modules") do
      {:ok, contents} -> String.contains?(contents, module)
      _ -> false
    end
  end

  @doc "Raw `lspci` output — the Hailo accelerator should enumerate over PCIe."
  def pci do
    {out, _status} = System.cmd("lspci", [], stderr_to_stdout: true)
    out
  rescue
    e -> "lspci unavailable: #{Exception.message(e)}"
  end

  @doc """
  Chats with a HEF LLM, printing tokens as they stream and returning `{:ok, text}`.

  The prompt is wrapped in the Qwen3 ChatML template (see `build_prompt/2`) and
  the generation is run through `TryHailo.LLM`, which keeps the model resident
  and serializes access to the single accelerator.

  Options:

    * `:think`   - `false` (default) suppresses reasoning by prefilling an empty
      `<think></think>` block; `true` opens the assistant turn so the model may
      think first.
    * `:system`  - optional system prompt string.
    * `:tools`   - optional list of tool definitions (maps, or pre-encoded JSON
      strings) to expose Qwen3 tool calling; the model replies with a
      `<tool_call>...</tool_call>` block.
    * `:params`  - `BodgeHailo.LLM` sampling params map. Omit to use the model's
      default generator (explicit params can be rejected by some HEFs).
    * `:timeout` - per-token read timeout in ms (default 30000).
    * `:raw`     - `true` sends `prompt` verbatim, skipping all templating.

  Returns `{:ok, text}` with control/stop tokens stripped, or `{:error, reason}`.
  """
  def chat(hef_path, prompt, opts \\ []) when is_binary(hef_path) and is_binary(prompt) do
    with :ok <- TryHailo.LLM.ensure_loaded(hef_path) do
      full = if opts[:raw], do: prompt, else: build_prompt(prompt, opts)

      gen_opts =
        opts
        |> Keyword.take([:params, :timeout])
        |> Keyword.put_new(:timeout, 30_000)
        |> Keyword.put(:on_token, &emit_token/1)

      case TryHailo.LLM.generate(full, gen_opts) do
        {:ok, text, _usage} ->
          # Per-turn token usage is logged by TryHailo.LLM.
          IO.write("\n")
          {:ok, clean(text)}

        other ->
          other
      end
    end
  end

  @doc """
  Builds the full Qwen3 ChatML prompt string that `chat/3` would send. Handy for
  inspecting exactly what reaches the model.

  See `chat/3` for the `:think`, `:system` and `:tools` options.
  """
  def build_prompt(prompt, opts \\ []) when is_binary(prompt) do
    system = build_system(Keyword.get(opts, :system), Keyword.get(opts, :tools))

    sys_block = if system, do: "<|im_start|>system\n#{system}<|im_end|>\n", else: ""

    assistant_open =
      if Keyword.get(opts, :think, false) do
        # Thinking on: leave the turn open, let the model emit its own <think>.
        "<|im_start|>assistant\n"
      else
        # Thinking off: prefill an empty think block (== enable_thinking=false).
        "<|im_start|>assistant\n<think>\n\n</think>\n\n"
      end

    sys_block <> "<|im_start|>user\n" <> prompt <> "<|im_end|>\n" <> assistant_open
  end

  # --- prompt helpers ---

  defp build_system(nil, nil), do: nil
  defp build_system(system, nil), do: system

  defp build_system(system, tools) do
    base = system || "You are a helpful assistant."
    tool_json = tools |> List.wrap() |> Enum.map_join("\n", &tool_to_json/1)

    base <>
      "\n\n# Tools\n\n" <>
      "You may call one or more functions to assist with the user query.\n\n" <>
      "You are provided with function signatures within <tools></tools> XML tags:\n" <>
      "<tools>\n" <>
      tool_json <>
      "\n</tools>\n\n" <>
      "For each function call, return a json object with function name and arguments " <>
      "within <tool_call></tool_call> XML tags:\n" <>
      "<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>"
  end

  defp tool_to_json(t) when is_binary(t), do: t
  defp tool_to_json(t), do: Jason.encode!(t)

  # --- output ---

  # Stream tokens to stdout, but never print raw control/stop tokens.
  defp emit_token(token) do
    unless token in @control_tokens, do: IO.write(token)
  end

  defp clean(text) do
    text
    |> strip_leading_think()
    |> String.replace(~r/<\|im_(start|end)\|>.*/s, "")
    |> String.replace("<|endoftext|>", "")
    |> String.trim()
  end

  # Safety net: drop a leading <think>...</think> if a HEF emits one anyway.
  defp strip_leading_think(text) do
    String.replace(text, ~r/^\s*<think>.*?<\/think>\s*/s, "")
  end
end
