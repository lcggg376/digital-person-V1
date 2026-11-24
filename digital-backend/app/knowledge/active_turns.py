"""Coordinate document deletion with publication of active scoped turns."""

import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass
from uuid import UUID

from app.demo import DemoError


@dataclass(eq=False)
class ActiveTurn:
    documents: frozenset[UUID]
    task: asyncio.Task | None = None
    invalid: bool = False
    on_invalidate: object = None
    learning_id: UUID | None = None
    learning_deleted: bool = False


class ActiveTurns:
    def __init__(self):
        self.lock = asyncio.Lock()
        self._turns = set()

    def register(self, scope, task=None, *, learning_id=None):
        token = ActiveTurn(
            frozenset(UUID(str(item["document_id"])) for item in scope["documents"]),
            task,
            learning_id=learning_id,
        )
        self._turns.add(token)
        return token

    def unregister(self, token):
        self._turns.discard(token)

    def invalidate(self, document_id):
        """Call under lock, after the deletion transaction commits."""
        for token in tuple(self._turns):
            if document_id in token.documents:
                self._invalidate(token)

    def invalidate_learning(self, record_id):
        """Call under lock when a learning record has been deleted."""
        for token in tuple(self._turns):
            if token.learning_id == record_id:
                token.learning_deleted = True
                self._invalidate(token)

    @staticmethod
    def _invalidate(token):
        if token.invalid:
            return
        token.invalid = True
        if token.on_invalidate is not None:
            token.on_invalidate()
        if token.task is not None and not token.task.done():
            token.task.cancel()

    @asynccontextmanager
    async def guard(self, token):
        async with self.lock:
            if token.invalid:
                if token.learning_deleted:
                    raise DemoError("LEARNING_NOT_FOUND", "学习记录已删除", 404)
                raise DemoError("SCOPE_INVALID", "所选资料已删除，请重新选择", 409)
            yield
