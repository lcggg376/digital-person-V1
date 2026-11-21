"""Server-generated file paths, constrained to this project's data directory."""

import shutil
import time
from contextlib import suppress
from pathlib import Path
from uuid import UUID, uuid4

from app.knowledge.repository import PROJECT_ROOT

EXTENSIONS = {"pdf": "pdf", "docx": "docx", "markdown": "md", "html": "html"}


class KnowledgeFiles:
    def __init__(self, root: Path = PROJECT_ROOT / ".data/knowledge"):
        self.root = root.resolve()
        if not self.root.is_relative_to(PROJECT_ROOT) or self.root == PROJECT_ROOT:
            raise ValueError("Knowledge files must stay in a project subdirectory")
        for folder in ("originals", "staging", "uploads"):
            self.path(folder).mkdir(parents=True, exist_ok=True)

    def path(self, *parts):
        path = self.root.joinpath(*map(str, parts)).resolve()
        if not path.is_relative_to(self.root) or path == self.root:
            raise ValueError("Unsafe knowledge file path")
        return path

    def upload_path(self):
        return self.path("uploads", f"{uuid4()}.part")

    def original(self, document_id, format):
        return self.path("originals", str(UUID(str(document_id))), "source." + EXTENSIONS[format])

    def commit(self, temporary, document_id, format):
        destination = self.original(document_id, format)
        destination.parent.mkdir(parents=True, exist_ok=True)
        temporary.replace(destination)

    def stage_root(self, document_id):
        return self.path("staging", str(UUID(str(document_id))))

    def stage(self, document_id, job_id):
        return self.path("staging", str(UUID(str(document_id))), str(UUID(str(job_id))))

    def remove_document(self, document_id):
        for path in (
            self.path("originals", str(UUID(str(document_id)))),
            self.stage_root(document_id),
        ):
            if path.exists():
                shutil.rmtree(path)

    @staticmethod
    def _directory_entries(directory):
        # Another operation can remove a staging directory during enumeration.
        with suppress(OSError):
            yield from directory.iterdir()

    def recover(self, document_ids, live_jobs):
        # A failed database commit can leave a moved original; the repository holds
        # the same advisory lock used by import until this inspection completes.
        candidates = [
            path
            for path in self._directory_entries(self.path("originals"))
            if path.name not in document_ids
        ]
        for document in self._directory_entries(self.path("staging")):
            candidates.extend(
                job
                for job in self._directory_entries(document)
                if (document.name, job.name) not in live_jobs
            )
        # Uploads have a 120 s receive deadline. Recent files are never swept.
        stale_before = time.time() - 3600
        for path in self._directory_entries(self.path("uploads")):
            with suppress(OSError):
                if path.stat().st_mtime < stale_before:
                    candidates.append(path)
        for candidate in candidates:
            try:
                path = self.path(*candidate.relative_to(self.root).parts)
                if path.is_dir():
                    shutil.rmtree(path)
                else:
                    path.unlink(missing_ok=True)
            except OSError:
                continue  # Retry next sweep; never affect visible document state.
