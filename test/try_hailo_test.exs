defmodule TryHailoTest do
  use ExUnit.Case
  doctest TryHailo

  test "greets the world" do
    assert TryHailo.hello() == :world
  end
end
