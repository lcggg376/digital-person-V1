"""Shared, bounded ingestion budgets; surfaced by the capabilities API."""

from dataclasses import dataclass


@dataclass(frozen=True)
class ParseLimits:
    file_bytes: int = 20 * 1024 * 1024
    pdf_pages: int = 200
    pdf_stream_bytes: int = 32 * 1024 * 1024
    zip_entries: int = 2000
    unpacked_bytes: int = 100 * 1024 * 1024
    compression_ratio: int = 100
    characters: int = 1_000_000
    blocks: int = 5000
    staging_bytes: int = 12 * 1024 * 1024
    parse_seconds: int = 60
    parse_memory_bytes: int = 1024 * 1024 * 1024
    embedding_seconds: int = 180
    chunks: int = 5000


LIMITS = ParseLimits()
LIBRARY_FILE_BYTES = 5 * 1024 * 1024
