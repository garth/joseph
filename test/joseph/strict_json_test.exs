defmodule Joseph.StrictJsonTest do
  use ExUnit.Case, async: true

  alias Joseph.StrictJson

  test "decodes as Jason does when every name in an object is its own" do
    for text <- [~s({"a":{"b":[1,{"b":2}]},"b":null}), "[]", "3", ~s("text")] do
      assert StrictJson.decode(text) == Jason.decode(text)

      assert StrictJson.decode(text, objects: :ordered_objects) ==
               Jason.decode(text, objects: :ordered_objects)
    end
  end

  test "refuses a name that is twice in one object, at any depth and however it is written" do
    for text <- [
          ~s({"a":1,"a":2}),
          ~s({"a":1,"a":1}),
          ~s({"a":1,"\\u0061":2}),
          ~s({"x":{"y":[0,{"a":1,"b":2,"a":3}]}}),
          ~s([[{"a":null,"a":null}]])
        ] do
      assert StrictJson.decode(text) == {:error, :repeated_name}
      assert StrictJson.decode(text, objects: :ordered_objects) == {:error, :repeated_name}
    end
  end

  test "refuses what is not JSON" do
    for text <- ["", "{broken", ~s({"a":1} more)],
        do: assert(StrictJson.decode(text) == {:error, :not_json})
  end
end
