"""Source identity is independent of display names and chat conversations."""

from datetime import datetime
from typing import Annotated, Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field

LearningStatus = Literal["not_started", "in_progress", "completed"]


class Contract(BaseModel):
    model_config = ConfigDict(extra="forbid", frozen=True)


class PdfLocator(Contract):
    kind: Literal["pdf"]
    page: int = Field(ge=1)
    block: int = Field(ge=1)
    page_paragraph: int | None = Field(default=None, ge=1)


class TextLocator(Contract):
    kind: Literal["docx", "markdown", "html"]
    block: int = Field(ge=1)
    heading_path: tuple[str, ...] = ()
    paragraph: int | None = Field(default=None, ge=1)
    table: int | None = Field(default=None, ge=1)
    row: int | None = Field(default=None, ge=1)
    line: int | None = Field(default=None, ge=1)


class SourceBlock(Contract):
    id: UUID
    document_id: UUID
    parse_version: UUID
    ordinal: int = Field(ge=0)
    text: str = Field(min_length=1)
    kind: Literal["paragraph", "heading", "table", "code", "list"] = "paragraph"
    heading_level: int | None = Field(default=None, ge=1, le=6)
    locator: Annotated[PdfLocator | TextLocator, Field(discriminator="kind")]


class DocumentRecord(Contract):
    id: UUID
    original_name: str
    display_name: str = Field(min_length=1, max_length=255)
    format: Literal["pdf", "docx", "markdown", "html"]
    file_size: int = Field(ge=0)
    subject: str
    course: str
    topic: str
    tags: list[str] = Field(default_factory=list)
    learning_status: LearningStatus = "not_started"
    chunk_count: int = Field(default=0, ge=0)
    generation: int = Field(default=1, ge=1)
    status: Literal["queued", "running", "ready", "failed"] = "queued"
    active_parse_version: UUID | None = None
    quality: Literal["reliable", "partial", "failed"] | None = None
    warnings: list[str]
    error: str | None
    created_at: datetime
    updated_at: datetime
    job_id: UUID | None = None
    stage: str | None = None


class JobRecord(Contract):
    id: UUID
    document_id: UUID
    generation: int = Field(ge=1)
    attempt: int = Field(ge=1)
    status: Literal["queued", "running", "ready", "failed", "cancelled", "interrupted"]
    stage: str
    stage_started_at: datetime | None = None
    stage_ms: dict[str, int] = Field(default_factory=dict)
    block_count: int | None = None
    chunk_count: int | None = None
    warning_count: int | None = None
    warnings: list[str] = Field(default_factory=list)
    diagnostic_code: str | None = None
    owner: UUID | None = None
    error: str | None = None
    lease_until: datetime | None
    started_at: datetime | None
    finished_at: datetime | None
    created_at: datetime
