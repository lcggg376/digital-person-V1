"""Background MiMo work for explicitly queued knowledge organization."""

import asyncio
import threading
from uuid import uuid4

from app.demo import DemoError
from app.knowledge.organization_generation import generate
from app.knowledge.repository import KnowledgeError

HEARTBEAT_SECONDS = 5
JOB_TIMEOUT_SECONDS = 3600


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

        async def heartbeat():
            await asyncio.to_thread(self.store.heartbeat, identity, self.owner)

        async def maintain_lease():
            while True:
                await asyncio.sleep(HEARTBEAT_SECONDS)
                await heartbeat()

        async def produce():
            data = await asyncio.to_thread(self.store.read_input, identity, self.owner)
            return await generate(self.mimo, data, before_call=heartbeat)

        generation = asyncio.create_task(produce())
        lease = asyncio.create_task(maintain_lease())
        try:
            async with asyncio.timeout(JOB_TIMEOUT_SECONDS):
                done, _ = await asyncio.wait(
                    (generation, lease), return_when=asyncio.FIRST_COMPLETED
                )
                if lease in done:
                    await lease
                suggestions = await generation
            await asyncio.to_thread(self.store.publish, identity, self.owner, suggestions)
        except Exception as error:
            if isinstance(error, DemoError):
                message = error.message
            elif isinstance(error, TimeoutError):
                message = "整理超时，请主动重试"
            else:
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
