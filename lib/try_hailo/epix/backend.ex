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

  Sampling follows the session's `:temperature` and `:max_tokens`. A temperature of
  `0` turns sampling off, so the same conversation always gets the same reply.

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
  # Where a tool call's JSON may start. The 1.7B model drops either <tool_call> tag
  # now and then, so calls are found by their JSON rather than by the tags.
  @call_start_re ~r/\{\s*"(?:name|arguments)"\s*:/

  # Resample up to this many extra times when a generation comes back as a
  # degenerate empty turn (no tool call, no text). Cheap insurance against the
  # small model's occasional blank output. Pointless with sampling off.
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
      opts = [
        timeout: model.timeout,
        on_token: &emit_token(&1, ctx.emit),
        params: sampling(config)
      ]

      case TryHailo.LLM.generate(prompt, opts) do
        {:ok, raw, usage} ->
          # Every generation attempt is real device cost, so usage is emitted
          # per attempt; the Turn carries the final attempt's numbers (epix's
          # runner re-emits total_tokens in its {:response, ...} event).
          if usage != %{}, do: ctx.emit.({:usage, usage})
          turn = %{parse(raw, config.tools) | usage: usage}

          if empty_turn?(turn) and attempt < @empty_retries and opts[:params].do_sample and
               not Abort.cancelled?(ctx.abort) do
            generate(context, config, ctx, attempt + 1)
          else
            {:ok, turn}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc false
  @spec sampling(Config.t()) :: map()
  def sampling(%Config{temperature: t, max_tokens: max}) when t > 0,
    do: %{do_sample: true, temperature: t, max_generated_tokens: max}

  # HailoRT rejects a temperature of 0, so leave it out.
  def sampling(%Config{max_tokens: max}), do: %{do_sample: false, max_generated_tokens: max}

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
      case decode(Map.get(f, :arguments) || "{}") do
        {:ok, %{} = map} -> map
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

  @doc false
  @spec parse(String.t(), [ReqLLM.Tool.t()]) :: Turn.t()
  def parse(raw, tools) do
    {tool_calls, rest} = extract_calls(raw, Enum.map(tools, & &1.name))
    text = rest |> strip_control() |> String.trim()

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

  # Pulls tool calls out of the reply; returns them and the remaining text. JSON
  # counts as a call if it names one of the tools, or is closed by </tool_call> (an
  # unknown name then goes back to the model as an error). Anything else is text.
  defp extract_calls(raw, names, from \\ 0) do
    with [{start, _}] <- Regex.run(@call_start_re, raw, return: :index, offset: from),
         <<before::binary-size(^start), json_on::binary>> = raw,
         {:ok, json, rest} <- take_object(json_on),
         {:ok, %{"name" => name} = call} when is_binary(name) <- decode(json),
         true <- name in names or rest =~ ~r/^\s*<\/tool_call>/ do
      {calls, rest} = extract_calls(rest, names)
      # A stray closing brace after the call is the model's, not text for the user.
      rest = String.replace(rest, ~r/^[\s}]+(?=<|$)/, "")

      {[ReqLLM.ToolCall.new(nil, name, Jason.encode!(call["arguments"] || %{})) | calls],
       before <> rest}
    else
      nil -> {[], raw}
      _ -> skip_start(raw, names, from)
    end
  end

  defp skip_start(raw, names, from) do
    [{start, _}] = Regex.run(@call_start_re, raw, return: :index, offset: from)
    extract_calls(raw, names, start + 1)
  end

  # Small models write almost-JSON, most often a raw newline or an unescaped quote in
  # Lua code. Epix's repair handles both.
  defp decode(json) do
    case Epix.JsonRepair.decode(json) do
      {:ok, value, :repaired} -> {:ok, value}
      result -> result
    end
  end

  # Splits off the JSON object `text` starts with, by matching braces outside strings.
  # A quote ends a string only where JSON allows, as in `Epix.JsonRepair`, so an
  # unescaped quote in Lua code does not end the object early.
  defp take_object(text), do: take_object(text, text, 0, 0, false)

  defp take_object(_text, "", _size, _depth, _string?), do: :error

  defp take_object(text, <<?\\, _, rest::binary>>, size, depth, true),
    do: take_object(text, rest, size + 2, depth, true)

  defp take_object(text, <<?", rest::binary>>, size, depth, false),
    do: take_object(text, rest, size + 1, depth, true)

  defp take_object(text, <<?", rest::binary>>, size, depth, true),
    do: take_object(text, rest, size + 1, depth, not ends_string?(rest))

  defp take_object(text, <<?{, rest::binary>>, size, depth, false),
    do: take_object(text, rest, size + 1, depth + 1, false)

  defp take_object(text, <<?}, rest::binary>>, size, 1, false),
    do: {:ok, binary_part(text, 0, size + 1), rest}

  defp take_object(text, <<?}, rest::binary>>, size, depth, false),
    do: take_object(text, rest, size + 1, depth - 1, false)

  defp take_object(text, <<_, rest::binary>>, size, depth, string?),
    do: take_object(text, rest, size + 1, depth, string?)

  defp ends_string?(rest) do
    case String.trim_leading(rest) do
      "" -> true
      <<c, _::binary>> -> c in ~c(,:}])
    end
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
