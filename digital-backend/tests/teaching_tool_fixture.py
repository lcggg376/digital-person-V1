import json

import httpx2 as httpx


def material_tool_reply(body):
    if "tools" not in body:
        return None
    assert body["tool_choice"] == "required"
    assert body["thinking"] == {"type": "disabled"}
    assert [tool["function"]["name"] for tool in body["tools"]] == ["read_learning_material"]
    assert {"material", "evidence"}.isdisjoint(json.loads(body["messages"][1]["content"]))
    call = {
        "type": "function",
        "id": "read-1",
        "function": {"name": "read_learning_material", "arguments": "{}"},
    }
    return httpx.Response(
        200,
        json={
            "choices": [
                {
                    "finish_reason": "tool_calls",
                    "message": {"role": "assistant", "tool_calls": [call]},
                }
            ]
        },
    )


def teaching_input(body):
    system, question, *extra = body["messages"]
    payload = json.loads(question["content"])
    if extra:
        selection, result = extra
        assert result["role"] == "tool"
        assert selection["tool_calls"][0]["id"] == result["tool_call_id"] == "read-1"
        payload.update(json.loads(result["content"]))
    return system, payload
