"""Shared conservative checks for PDF outline positions."""


def pdf_heading_reliable(blocks, heading, following):
    headings = [item for item in blocks if item["kind"] == "heading"]
    page = heading["locator"]["page"]
    on_page = [item for item in headings if item["locator"]["page"] == page]
    body = [
        item for item in blocks if item["kind"] != "heading" and item["locator"]["page"] == page
    ]
    reliable = (
        len(on_page) == 1
        and bool(body)
        and body[0]["text"].strip().startswith(heading["text"].strip())
    )
    if following:
        next_page = following["locator"]["page"]
        next_body = [
            item
            for item in blocks
            if item["kind"] != "heading" and item["locator"]["page"] == next_page
        ]
        reliable = (
            reliable
            and next_page > page
            and bool(next_body)
            and next_body[0]["text"].strip().startswith(following["text"].strip())
        )
    return reliable
