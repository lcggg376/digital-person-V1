"""Verify historical anchors against the currently published original blocks."""

from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, StrictInt

from app.knowledge.limits import LIMITS


class SourceAnchor(BaseModel):
    model_config = ConfigDict(extra="forbid")

    document_id: UUID
    parse_version: UUID
    block_id: UUID
    locator: dict | None = None
    start_offset: StrictInt | None = None
    end_offset: StrictInt | None = None
    quote: str | None = Field(default=None, max_length=1200)


def source_locators(blocks, file_format):
    """Project reliable paragraph positions in original document order."""
    paragraph = 0
    for block in blocks:
        position = dict(block["locator"])
        if file_format != "pdf" and block["kind"] == "paragraph":
            paragraph += 1
            position["paragraph"] = position.get("paragraph") or paragraph
        yield position


def _uuid(value):
    try:
        return UUID(str(value)) if value is not None else None
    except ValueError:
        return None


def _offset(value):
    if value is None:
        return None
    return value if type(value) is int and 0 <= value <= LIMITS.characters else -1


def _quote(value):
    if value is None:
        return None
    return value if isinstance(value, str) and value.strip() and "\x00" not in value else ""


def _locator_matches(actual, expected, paragraph):
    if expected is None:
        return True
    if not isinstance(expected, dict):
        return False
    actual = dict(actual)
    if paragraph is not None:
        actual["paragraph"] = paragraph
    return all(
        value is None
        or (key == "paragraph" and actual.get("kind") == "pdf")
        or (type(value) is type(actual.get(key)) and actual.get(key) == value)
        for key, value in expected.items()
    )


def source_statuses(connection, sources):
    """Return one status per submitted anchor with a single statement snapshot."""
    sources = list(sources)
    if not sources:
        return []
    columns = ("document_id", "parse_version", "block_id")
    rows = connection.execute(
        """SELECT d.display_name, b.locator,
        CASE WHEN d.id IS NULL THEN 'missing'
             WHEN d.deleted_at IS NOT NULL THEN 'deleted'
             WHEN d.status <> 'ready' OR d.active_parse_version IS NULL THEN 'not_ready'
             WHEN d.active_parse_version IS DISTINCT FROM q.parse_version THEN 'version_changed'
             WHEN b.id IS NULL THEN 'invalid_location'
             ELSE 'available' END AS status,
        EXISTS (SELECT 1 FROM documents other WHERE other.id <> d.id
            AND other.deleted_at IS NULL AND other.display_name = d.display_name)
            AS name_collision,
        CASE WHEN q.check_paragraph AND d.format <> 'pdf' AND b.kind = 'paragraph'
                  AND b.locator->>'paragraph' IS NULL
             THEN (SELECT count(*) FROM document_blocks p WHERE p.document_id=b.document_id
                   AND p.parse_version=b.parse_version AND p.ordinal<=b.ordinal
                   AND p.kind='paragraph') END AS paragraph,
        CASE WHEN q.start_offset IS NULL AND q.end_offset IS NULL
             THEN q.quote IS NULL OR (q.quote <> '' AND strpos(b.text, q.quote) > 0)
             WHEN q.start_offset >= 0 AND q.end_offset > q.start_offset
                  AND q.end_offset <= char_length(b.text)
             THEN q.quote IS NULL OR q.quote = substring(
                  b.text FROM q.start_offset + 1 FOR q.end_offset - q.start_offset)
             ELSE FALSE END AS offsets_match
        FROM unnest(%s::uuid[], %s::uuid[], %s::uuid[], %s::int[], %s::int[],
                    %s::text[], %s::boolean[]) WITH ORDINALITY
            AS q(document_id, parse_version, block_id, start_offset, end_offset,
                 quote, check_paragraph, ordinal)
        LEFT JOIN documents d ON d.id=q.document_id
        LEFT JOIN document_blocks b ON b.id=q.block_id AND b.document_id=d.id
            AND b.parse_version=d.active_parse_version AND b.parse_version=q.parse_version
        ORDER BY q.ordinal""",
        [
            *([_uuid(source.get(key)) for source in sources] for key in columns),
            [_offset(source.get("start_offset")) for source in sources],
            [_offset(source.get("end_offset")) for source in sources],
            [_quote(source.get("quote")) for source in sources],
            [
                isinstance(source.get("locator"), dict) and "paragraph" in source["locator"]
                for source in sources
            ],
        ],
    ).fetchall()
    items = []
    for source, row in zip(sources, rows, strict=True):
        status = row["status"]
        if status == "available" and (
            not row["offsets_match"]
            or not _locator_matches(row["locator"], source.get("locator"), row["paragraph"])
        ):
            status = "invalid_location"
        items.append(
            {
                **{key: source.get(key) for key in columns},
                "status": status,
                "display_name": row["display_name"],
                "name_collision": row["name_collision"] and status not in ("missing", "deleted"),
            }
        )
    return items
