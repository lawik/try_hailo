defmodule TryHailo.Epix.Backend do
  @moduledoc """
  An `Epix.Backend` that runs inference on the local Hailo-10H LLM.

  Drop it into a session with `TryHailo.Epix.session_opts/2` (or pass
  `backend: TryHailo.Epix.Backend` and a `TryHailo.Epix.Model` as `:model`). Each
  model call renders the whole `ReqLLM.Context` — system, tools, user/assistant
  turns and tool results — into a single Qwen3 ChatML prompt, generates on the
  device, and parses the reply (text and/or `<tool_call>` blocks) back into an
  `Epix.Loop.Turn`.

  Multi-turn works because the driver appends each turn (and tool results) to the
  context and calls again; we re-render the full history every time. The device's
  own conversation cache is cleared per generation (see `BodgeHailo.LLM`), so state
  lives only in the epix context — no bleed between calls.

  Thinking is disabled by default (empty `<think></think>` prefill) for clean,
  parseable output; set `think: true` on the `TryHailo.Epix.Model`.
  """

  @behaviour Epix.Backend

  alias Epix.Abort
  alias Epix.Loop.{Config, Turn}
  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias TryHailo.Epix.Model

  @control_tokens ["<|im_end|>", "<|im_start|>", "<|endoftext|>"]
  # The 1.7B model reliably emits the closing </tool_call> but often omits the
  # opening <tool_call>, so the opening tag is optional and the close anchors it.
  @tool_call_re ~r/(?:<tool_call>)?\s*(\{.*?\})\s*<\/tool_call>/s

  # Resample up to this many extra times when a generation comes back as a
  # degenerate empty turn (no tool call, no text). Cheap insurance against the
  # small model's occasional blank output, since sampling can't be turned off.
  @empty_retries 2

  @impl Epix.Backend
  def call(%Context{} = context, %Config{} = config, ctx) do
    if Abort.cancelled?(ctx.abort) do
      {:error, :cancelled}
    else
      generate(context, config, ctx, 0)
    end
  end

  defp generate(%Context{messages: messages} = context, %Config{} = config, ctx, attempt) do
    model = Model.new(config.model)
    prompt = render(messages, config.tools, model.think)

    with :ok <- TryHailo.LLM.ensure_loaded(model.hef) do
      opts = [timeout: model.timeout, on_token: &emit_token(&1, ctx.emit)]

      case TryHailo.LLM.generate(prompt, opts) do
        {:ok, raw, usage} ->
          # Every generation attempt is real device cost, so usage is emitted
          # per attempt; the Turn carries the final attempt's numbers (epix's
          # runner re-emits total_tokens in its {:response, ...} event).
          if usage != %{}, do: ctx.emit.({:usage, usage})
          turn = %{build_turn(raw) | usage: usage}

          if empty_turn?(turn) and attempt < @empty_retries and not Abort.cancelled?(ctx.abort) do
            generate(context, config, ctx, attempt + 1)
          else
            {:ok, turn}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp empty_turn?(%Turn{tool_calls: [], text: text}), do: text in [nil, ""]
  defp empty_turn?(%Turn{}), do: false

  # --- rendering ReqLLM.Context -> Qwen3 ChatML ---

  @doc false
  # Exposed for inspecting exactly what gets sent to the device.
  @spec render([ReqLLM.Message.t()], [ReqLLM.Tool.t()], boolean()) :: String.t()
  def render(messages, tools, think?) do
    {system_msgs, rest} = Enum.split_with(messages, &(&1.role == :system))
    system_text = Enum.map_join(system_msgs, "\n", &message_text/1)

    render_system(system_text, tools) <>
      Enum.map_join(rest, "", &render_message/1) <>
      assistant_open(think?)
  end

  defp render_system("", []), do: ""

  defp render_system(system_text, tools) do
    "<|im_start|>system\n" <> system_text <> tools_block(tools) <> "<|im_end|>\n"
  end

  defp render_message(%{role: :user} = m),
    do: "<|im_start|>user\n" <> message_text(m) <> "<|im_end|>\n"

  defp render_message(%{role: :tool} = m),
    do:
      "<|im_start|>user\n<tool_response>\n" <>
        message_text(m) <> "\n</tool_response><|im_end|>\n"

  defp render_message(%{role: :assistant} = m) do
    calls = Enum.map_join(m.tool_calls || [], "\n", &render_tool_call/1)

    inner =
      [message_text(m), calls]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    "<|im_start|>assistant\n" <> inner <> "<|im_end|>\n"
  end

  defp render_message(_other), do: ""

  defp assistant_open(true), do: "<|im_start|>assistant\n"
  # Thinking off: prefill an empty think block (== enable_thinking=false).
  defp assistant_open(false), do: "<|im_start|>assistant\n<think>\n\n</think>\n\n"

  defp tools_block([]), do: ""

  defp tools_block(tools) do
    json = Enum.map_join(tools, "\n", &tool_json/1)

    "\n\n# Tools\n\n" <>
      "You may call one or more functions to assist with the user query.\n\n" <>
      "You are provided with function signatures within <tools></tools> XML tags:\n" <>
      "<tools>\n" <>
      json <>
      "\n</tools>\n\n" <>
      "For each function call, return a json object with function name and arguments " <>
      "within <tool_call></tool_call> XML tags:\n" <>
      "<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>"
  end

  defp tool_json(%ReqLLM.Tool{} = t) do
    params = if is_map(t.parameter_schema), do: t.parameter_schema, else: %{"type" => "object"}

    Jason.encode!(%{
      "type" => "function",
      "function" => %{"name" => t.name, "description" => t.description, "parameters" => params}
    })
  end

  defp render_tool_call(%ReqLLM.ToolCall{function: f}) do
    args =
      case Jason.decode(Map.get(f, :arguments) || "{}") do
        {:ok, map} -> map
        _ -> %{}
      end

    "<tool_call>\n" <>
      Jason.encode!(%{"name" => Map.get(f, :name), "arguments" => args}) <> "\n</tool_call>"
  end

  defp message_text(%{content: content}) when is_list(content) do
    content
    |> Enum.map(fn
      %{text: text} when is_binary(text) -> text
      _ -> ""
    end)
    |> Enum.join("")
  end

  defp message_text(_message), do: ""

  # --- parsing the completion -> Turn ---

  defp build_turn(raw) do
    tool_calls = parse_tool_calls(raw)
    text = visible_text(raw)

    # Guard against a degenerate empty turn: if nothing parsed as a tool call and
    # the visible text came out blank (e.g. a malformed <tool_call> that got
    # stripped), fall back to the control-cleaned raw so the loop gets something
    # rather than a silent {:ok, nil}.
    text =
      if text == "" and tool_calls == [], do: raw |> strip_control() |> String.trim(), else: text

    message = %ReqLLM.Message{
      role: :assistant,
      content: if(text in [nil, ""], do: [], else: [ContentPart.text(text)]),
      tool_calls: if(tool_calls == [], do: nil, else: tool_calls),
      metadata: %{}
    }

    %Turn{
      message: message,
      tool_calls: tool_calls,
      text: blank_to_nil(text),
      finish_reason: if(tool_calls == [], do: :stop, else: :tool_calls),
      usage: %{}
    }
  end

  defp parse_tool_calls(raw) do
    @tool_call_re
    |> Regex.scan(raw, capture: :all_but_first)
    |> Enum.flat_map(fn [json] ->
      case Jason.decode(json) do
        {:ok, %{"name" => name} = call} ->
          args = Map.get(call, "arguments", %{})
          [ReqLLM.ToolCall.new(nil, name, Jason.encode!(args))]

        _ ->
          []
      end
    end)
  end

  defp visible_text(raw) do
    raw
    |> String.replace(@tool_call_re, "")
    |> strip_control()
    |> String.trim()
  end

  defp strip_control(text) do
    text
    |> String.replace(~r/^\s*<think>.*?<\/think>\s*/s, "")
    |> String.replace(~r/<\|im_(start|end)\|>.*/s, "")
    |> String.replace(~r/<\/?tool_call>/, "")
    |> String.replace("<|endoftext|>", "")
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  # Stream visible tokens to epix as text deltas; never the control tokens.
  defp emit_token(token, emit) do
    unless token in @control_tokens, do: emit.({:text_delta, token})
    :ok
  end
end
