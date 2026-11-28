"""Verify completed browser-held exchanges without storing chat on the server."""

import base64
import json
from collections import OrderedDict
from hashlib import sha256
from hmac import compare_digest, digest
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field


class HistoryPair(BaseModel):
    model_config = ConfigDict(extra="forbid")

    question: str = Field(min_length=1, max_length=4000)
    answer: str = Field(min_length=1, max_length=4000)
    proof: str = Field(min_length=1, max_length=8192)


def _encode(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()


def _binding(conversation_id, scope, learning_id):
    if conversation_id is None:
        return None
    documents = sorted(
        (str(item["document_id"]), str(item["parse_version"]), str(item.get("chapter_id") or ""))
        for item in scope["documents"]
    )
    return [str(UUID(str(conversation_id))), documents, str(learning_id or "")]


class DeliveredProofs:
    """Recover issued proofs for clients that send only ordinary chat history."""

    def __init__(self, key):
        self.key = key
        self.proofs = OrderedDict()

    def _id(self, conversation_id, scope, question, answer):
        binding = _binding(conversation_id, scope, None)
        return digest(self.key, _encode([binding, question, answer]), sha256)

    def remember(self, conversation_id, scope, question, result):
        if proof := result.get("history_proof"):
            identity = self._id(conversation_id, scope, question.strip(), result["assistant_text"])
            self.proofs[identity] = proof
            self.proofs.move_to_end(identity)
            if len(self.proofs) > 1024:
                self.proofs.popitem(last=False)

    def recover(self, conversation_id, scope, messages):
        pairs = []
        for user, reply in zip(messages, messages[1:]):
            if user.role != "user" or reply.role != "assistant":
                continue
            question, answer = user.content.strip(), reply.content
            proof = self.proofs.get(self._id(conversation_id, scope, question, answer))
            if proof:
                pairs.append(HistoryPair(question=question, answer=answer, proof=proof))
        return pairs[-3:]


def _signature(key, binding, question, answer, body):
    return digest(key, _encode([binding, question, answer]) + b"\x00" + body, sha256).hex()


def issue(key, turn, scope, question, answer, citations):
    binding = _binding(turn.conversation_id, scope, turn.learning_id)
    if binding is None:
        return None
    anchors = [
        {
            name: source[name]
            for name in (
                "document_id",
                "parse_version",
                "block_id",
                "locator",
                "start_offset",
                "end_offset",
            )
            if name in source
        }
        for source in citations[:6]
    ]
    body = _encode(anchors)
    payload = base64.urlsafe_b64encode(body).decode()
    proof = payload + "." + _signature(key, binding, question, answer, body)
    return proof if len(proof) <= 8192 else None


def select(key, turn, scope):
    binding = _binding(turn.conversation_id, scope, turn.learning_id)
    if binding is None:
        return [], []
    accepted = []
    for item in turn.history:
        try:
            payload, received = item.proof.rsplit(".", 1)
            body = base64.b64decode(payload, altchars=b"-_", validate=True)
            if compare_digest(received, _signature(key, binding, item.question, item.answer, body)):
                accepted.append((item, json.loads(body)))
        except (ValueError, TypeError):
            continue
    accepted = accepted[-3:]
    while sum(len(item.question) + len(item.answer) for item, _ in accepted) > 6000:
        accepted.pop(0)
    return (
        [{"question": item.question, "answer": item.answer} for item, _ in accepted],
        [anchor for _, anchors in reversed(accepted) for anchor in anchors],
    )
