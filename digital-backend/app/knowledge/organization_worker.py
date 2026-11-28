"""Generate knowledge organization suggestions for explicitly queued documents."""

import asyncio
import logging
import threading
from uuid import uuid4

from app.demo import DemoError
from app.knowledge.organization_generation import (
    FULL_BATCH_TIMEOUT_SECONDS,
    generate,
    generate_full_document,
    plan_full_document,
)
from app.knowledge.repository import KnowledgeError

HEARTBEAT_SECONDS = 5
JOB_TIMEOUT_SECONDS = 3600
_logger = logging.getLogger(__name__)


class OrganizationWorker:
    def __init__(self, store, mimo):
        self.store = store
        self.mimo = mimo
        self.owner = uuid4()

    async def run_once(self):
        job = await asyncio.to_thread(self.store.claim, self.owner)
        if job is None:
            return False
        identity = job["id"]
        deadline = asyncio.timeout(JOB_TIMEOUT_SECONDS)

        async def heartbeat():
            await asyncio.to_thread(self.store.heartbeat, identity, self.owner)

        async def maintain_lease():
            while True:
                await asyncio.sleep(HEARTBEAT_SECONDS)
                await heartbeat()

        async def produce():
            data = await asyncio.to_thread(self.store.read_input, identity, self.owner)
            if data["chapter_id"] is not None:
                return await generate(self.mimo, data, before_call=heartbeat), None

            batches = plan_full_document(data)
            total = len(batches)
            duration = max(JOB_TIMEOUT_SECONDS, total * (FULL_BATCH_TIMEOUT_SECONDS + 20) + 60)
            deadline.reschedule(asyncio.get_running_loop().time() + duration)

            async def record_batch(batch):
                await asyncio.to_thread(
                    self.store.record_batch, identity, self.owner, batch, total_batches=total
                )

            await record_batch(None)
            suggestions = await generate_full_document(
                self.mimo, data, batches, before_call=heartbeat, on_batch=record_batch
            )
            return suggestions, {"total_batches": total}

        generation = asyncio.create_task(produce())
        lease = asyncio.create_task(maintain_lease())
        try:
            async with deadline:
                done, _ = await asyncio.wait(
                    (generation, lease), return_when=asyncio.FIRST_COMPLETED
                )
                if lease in done:
                    await lease
                suggestions, batch_report = await generation
            if batch_report is None:
                await asyncio.to_thread(self.store.publish, identity, self.owner, suggestions)
            else:
                await asyncio.to_thread(
                    self.store.publish, identity, self.owner, suggestions, batch_report=batch_report
                )
        except Exception as error:
            if isinstance(error, KnowledgeError) and error.code == "ORGANIZATION_JOB_INACTIVE":
                return True
            if isinstance(error, DemoError):
                message = error.message
            elif isinstance(error, TimeoutError):
                message = "整理超时，请主动重试"
            else:
                _logger.warning(
                    "organization_job_failed id=%s error_type=%s", identity, type(error).__name__
                )
                message = "整理未能完成，请主动重试"
            try:
                await asyncio.to_thread(self.store.fail, identity, self.owner, message)
            except KnowledgeError:
                pass  # Revoked leases and deleted documents cannot be changed here.
        finally:
            for task in (generation, lease):
                task.cancel()
            await asyncio.gather(generation, lease, return_exceptions=True)
        return True

    async def run(self, stop: threading.Event):
        while not stop.is_set():
            try:
                if await self.run_once():
                    continue
            except KnowledgeError as error:
                print(error.message, flush=True)
            await asyncio.sleep(1)
