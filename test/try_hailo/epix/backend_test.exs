defmodule TryHailo.Epix.BackendTest do
  use ExUnit.Case, async: true

  alias Epix.Loop.Config
  alias TryHailo.Epix.Backend

  @json ~s({"name": "step", "arguments": {"to": "a } b", "n": {"x": 1}}})

  defp parse(raw) do
    tool = ReqLLM.Tool.new!(name: "step", description: "d", callback: fn _ -> {:ok, ""} end)
    turn = Backend.parse(raw, [tool])
    calls = Enum.map(turn.tool_calls, &{&1.function.name, Jason.decode!(&1.function.arguments)})
    {calls, turn.text}
  end

  test "finds a tool call whichever tags the model left out" do
    call = {"step", %{"to" => "a } b", "n" => %{"x" => 1}}}

    for raw <- [
          "<tool_call>\n#{@json}\n</tool_call><|im_end|>",
          "#{@json}\n</tool_call><|im_end|>",
          "<tool_call>\n#{@json}<|im_end|>",
          "<tool_call></tool_call> #{@json} </tool_call><|im_end|>",
          "#{@json}\n}",
          "#{@json}<|im_end|>"
        ] do
      assert {raw, parse(raw)} == {raw, {[call], nil}}
    end
  end

  test "repairs Lua code the model put in the JSON as is" do
    tool = ReqLLM.Tool.new!(name: "lua_eval", description: "d", callback: fn _ -> {:ok, ""} end)
    # A raw newline, unescaped quotes and a Lua pattern's backslash, all inside a JSON string.
    code = ~S|print("hi")| <> "\n" <> ~S|return ('%d+\.')|
    json = ~S|{"name": "lua_eval", "arguments": {"code": "| <> code <> ~S|"}}|

    for raw <- ["<tool_call>\n#{json}\n</tool_call><|im_end|>", "#{json}<|im_end|>"] do
      assert %{tool_calls: [call], text: nil} = Backend.parse(raw, [tool])
      assert Jason.decode!(call.function.arguments) == %{"code" => code}
    end
  end

  test "keeps the text around a call, and finds several calls" do
    assert {[{"step", _}], "The disk is full."} =
             parse("The disk is full.\n<tool_call>\n#{@json}\n</tool_call><|im_end|>")

    both = "<tool_call>\n#{@json}\n</tool_call>\n<tool_call>\n#{@json}\n</tool_call>"
    assert {[{"step", _}, {"step", _}], nil} = parse(both)
  end

  test "an unknown tool is a call only when tagged as one" do
    other = ~s({"name": "Anna", "arguments": {}})
    assert {[{"Anna", %{}}], nil} = parse("<tool_call>#{other}</tool_call>")
    assert {[], "Try " <> _} = parse("Try #{other} as JSON")
  end

  test "broken JSON and plain answers stay text" do
    assert {[], "Stockholm."} = parse("Stockholm.<|im_end|>")
    assert {[], ~s({"name": "step", "argu)} = parse(~s({"name": "step", "argu))
  end

  test "sampling follows the session, and temperature 0 turns it off" do
    assert %{do_sample: true, temperature: 0.2} = Backend.sampling(%Config{temperature: 0.2})

    off = Backend.sampling(%Config{temperature: 0, max_tokens: 50})
    assert off == %{do_sample: false, max_generated_tokens: 50}
  end
end
