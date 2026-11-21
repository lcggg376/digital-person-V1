from uuid import uuid4

import pytest
from pydantic import ValidationError

from app.knowledge.contracts import SourceBlock


def test_source_locator_preserves_document_and_parse_identity():
    document_id = uuid4()
    version_id = uuid4()
    block = SourceBlock(
        id=uuid4(),
        document_id=document_id,
        parse_version=version_id,
        ordinal=0,
        text="牛顿第二定律",
        locator={"kind": "pdf", "page": 2, "block": 1},
    )
    restored = SourceBlock.model_validate_json(block.model_dump_json())
    assert restored.document_id == document_id
    assert restored.locator.page == 2
    assert restored.parse_version == version_id
    assert "display_name" not in restored.model_dump()


def test_docx_cannot_claim_a_page_number():
    with pytest.raises(ValidationError):
        SourceBlock(
            id=uuid4(),
            document_id=uuid4(),
            parse_version=uuid4(),
            ordinal=0,
            text="正文",
            locator={"kind": "docx", "block": 1, "page": 3},
        )
