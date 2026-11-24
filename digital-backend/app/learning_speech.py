"""Prepare teaching answers for speech while preserving the displayed text."""

import re

_FORMULA = re.compile(
    r"\$\$[\s\S]+?\$\$"
    r"|\\\[[\s\S]+?\\\]"
    r"|\\\([^\n]+?\\\)"
    r"|(?<!\\)\$(?!\s|\d)[^$\n]+?(?<!\s)\$"
    r"|`[^`\n]*(?:=|\\(?:frac|sqrt|sum)|[+*/^])[^`\n]*`"
    r"|(?<![\w])=[A-Za-z][A-Za-z0-9_.]*\([^\n]*?\)"
)


def spoken_learning_text(display_text: str) -> str:
    """Replace delimited math and spreadsheet formulas with a short screen cue."""
    return _FORMULA.sub("请按屏幕上的公式计算", display_text)
