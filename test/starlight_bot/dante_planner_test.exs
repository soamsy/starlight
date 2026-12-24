defmodule StarlightBot.DantePlannerTest do
  use ExUnit.Case, async: true

  alias StarlightBot.DantePlanner

  test "parse_json_module decodes a JSON.parse template literal and unescapes it" do
    js = ~S|var e=JSON.parse(`{"9001":{"descs":["a\\nb","say \\"hi\\""]}}`);export{e as default};|

    assert DantePlanner.parse_json_module(js) == %{"9001" => %{"descs" => ["a\nb", ~S|say "hi"|]}}
  end

  test "parse_json_module raises when the chunk has no payload" do
    assert_raise RuntimeError, ~r/JSON payload/, fn -> DantePlanner.parse_json_module("export{}") end
  end
end
