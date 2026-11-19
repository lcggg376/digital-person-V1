from uuid import uuid4

import pytest
from fastapi.testclient import TestClient
from test_realtime import command

from app import voice
from app.core.config import Settings
from app.main import create_app


@pytest.mark.parametrize("previous_turn", [False, True])
def test_missing_vad_error_targets_requested_turn_and_allows_retry(previous_turn, monkeypatch):
    app = create_app(Settings(_env_file=None))
    conversation = str(uuid4())
    sequence = 1
    model = voice.MODEL
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation, seq=sequence))
        session = socket.receive_json()["session_id"]
        if previous_turn:
            old_turn = str(uuid4())
            sequence += 1
            socket.send_json(command("voice.start", conversation, session, old_turn, sequence))
            assert socket.receive_json()["event"] == "capture.resume"
            sequence += 1
            socket.send_json(command("voice.stop", conversation, session, old_turn, sequence))
            assert socket.receive_json()["event"] == "turn.completed"
            assert socket.receive_json()["event"] == "command.ack"
        monkeypatch.setattr(voice, "MODEL", model.with_name(f"missing-{uuid4()}.onnx"))
        failed_turn = str(uuid4())
        sequence += 1
        socket.send_json(command("voice.start", conversation, session, failed_turn, sequence))
        error = socket.receive_json()
        assert error["event"] == "turn.error"
        assert error["turn_id"] == failed_turn
        assert error["payload"]["code"] == "VAD_MISSING"
        sequence += 1
        socket.send_json(command("turn.cancel", conversation, session, failed_turn, sequence))
        assert socket.receive_json()["event"] == "turn.completed"
        monkeypatch.setattr(voice, "MODEL", model)
        retry_turn = str(uuid4())
        sequence += 1
        socket.send_json(command("voice.start", conversation, session, retry_turn, sequence))
        resumed = socket.receive_json()
        assert resumed["event"] == "capture.resume"
        assert resumed["turn_id"] == retry_turn


def test_rejected_start_preserves_active_turn_and_invalid_history_targets_new_turn():
    app = create_app(Settings(_env_file=None))
    conversation, active_turn, next_turn = (str(uuid4()) for _ in range(3))
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        socket.send_json(command("voice.start", conversation, session, active_turn, 2))
        assert socket.receive_json()["event"] == "capture.resume"
        invalid_start = command(
            "voice.start",
            conversation,
            session,
            next_turn,
            3,
            history=[{"role": "system", "content": "invalid history"}],
        )
        socket.send_json(invalid_start)
        rejected = socket.receive_json()
        assert rejected["event"] == "command.rejected"
        assert rejected["turn_id"] == active_turn
        socket.send_json(command("turn.cancel", conversation, session, active_turn, 4))
        assert socket.receive_json()["event"] == "turn.completed"
        socket.send_json({**invalid_start, "seq": 5, "command_id": str(uuid4())})
        error = socket.receive_json()
        assert error["event"] == "turn.error"
        assert error["turn_id"] == next_turn
        assert error["payload"]["code"] == "INVALID_PROTOCOL"


@pytest.mark.parametrize(
    "field,value",
    [
        ("command_id", 123),
        ("command_id", []),
        ("command_id", None),
        ("conversation_id", 123),
        ("conversation_id", []),
        ("turn_id", 123),
        ("turn_id", []),
        ("payload", None),
        ("payload", []),
    ],
)
def test_invalid_command_field_types_report_protocol_error_and_connection_recovers(field, value):
    app = create_app(Settings(_env_file=None))
    conversation = str(uuid4())
    with TestClient(app) as client, client.websocket_connect("/api/v1/realtime") as socket:
        socket.send_json(command("session.init", conversation))
        session = socket.receive_json()["session_id"]
        invalid = command("voice.start", conversation, session, str(uuid4()), 2)
        invalid[field] = value
        socket.send_json(invalid)
        error = socket.receive_json()
        assert error["event"] == "turn.error"
        assert error["payload"]["code"] == "INVALID_PROTOCOL"
        retry_turn = str(uuid4())
        socket.send_json(command("voice.start", conversation, session, retry_turn, 3))
        resumed = socket.receive_json()
        assert resumed["event"] == "capture.resume"
        assert resumed["turn_id"] == retry_turn
