#!/usr/bin/env python3
"""Fails on a chart bar in Mac/Sources whose corners aren't the shared ones, Mac/Sources/BarShape.swift.

    scripts/bar_check.py [<file or folder> ...]    default: Mac/Sources and the public overlay's

Each chart chose its own corners until 2026-12-29, so square, 1 pt and 2 pt bars stood beside each other. Every `BarMark`,
and every `RectangleMark` drawn between two heights (`yStart:`), needs `.barCorners()` in its modifiers and no
`.cornerRadius(`. A Canvas's `Path(roundedRect:)` or `fill(Path(CGRect(...)))` fails too: a bar there is
`BarShape().path(in:)`. A mark that isn't a bar, such as a stripe that joins the next one, says so on its first line:
`// Not a bar: <why>`. Bars drawn with `RoundedRectangle`, `Rectangle` or `NSBezierPath` aren't checked.
scripts/mac.sh test runs it. Standard library only, Python 3.9.
"""

import re
import sys
from pathlib import Path
from typing import Iterator, List, Optional, Tuple

from palette_check import ROOT, code, swift_files

DEFAULT = [ROOT / "Mac" / "Sources", ROOT / "public" / "overlay" / "Mac" / "Sources"]
MARK = re.compile(r"\b(BarMark|RectangleMark)\s*\(")
MODIFIER = re.compile(r"\s*\.\s*(\w+)\s*(?=[({])")
BARE = re.compile(r"[ \t]*(?=\{)")
LABEL = re.compile(r"\s*\w+\s*:\s*(?=\{)")
PAIRS = {"(": 1, "{": 1, ")": -1, "}": -1}
CANVAS = re.compile(r"\bfill\s*\(\s*Path\s*\(\s*CGRect\b|\bPath\s*\(\s*roundedRect\s*:")
EXEMPT = re.compile(r"// Not a bar: \S")


def closing(source: str, at: int) -> int:
    """The place after the parenthesis or brace that closes the one at `at`."""
    depth = 0
    for i in range(at, len(source)):
        depth += PAIRS.get(source[i], 0)
        if depth == 0:
            return i + 1
    return len(source)


def findings(text: str) -> Iterator[Tuple[int, str]]:
    source, lines = code(text), text.split("\n")
    blanked = source.split("\n")

    def exempt(at: int) -> bool:
        # Only in a comment, which `code` blanks to the line's end. A string has its closing quote after it.
        n = source.count("\n", 0, at)
        found = EXEMPT.search(lines[n])
        return bool(found) and not blanked[n][found.start():].strip()

    out = []
    for m in MARK.finditer(source):
        end = closing(source, m.end() - 1)
        if m[1] == "RectangleMark" and not re.search(r"\byStart\s*:", source[m.end():end]):
            continue
        if exempt(m.start()):
            continue
        names = []
        while True:
            next_one = MODIFIER.match(source, end)
            if not next_one:
                break
            names.append(next_one[1])
            if next_one[1] == "cornerRadius":
                out.append((next_one.start(1), "`.cornerRadius(` gives a bar corners of its own"))
            end = closing(source, next_one.end())
            # A modifier's trailing closures, the first bare and any after it labeled.
            while True:
                more = BARE.match(source, end) or LABEL.match(source, end)
                if not more:
                    break
                end = closing(source, more.end())
        if "barCorners" not in names:
            out.append((m.start(), f"`{m[1]}` without `.barCorners()`"))
    for m in CANVAS.finditer(source):
        drawn = source[m.end():closing(source, source.index("(", m.start()))]
        if not re.search(r"\bcornerRadius\s*:\s*(BarShape|Self)\s*\.\s*corner\s*\(", drawn) and not exempt(m.start()):
            out.append((m.start(), "a Canvas bar that isn't `BarShape().path(in:)`"))
    for at, what in sorted(out):
        yield source.count("\n", 0, at) + 1, what


def check(paths: List[Path]) -> List[str]:
    out = []
    for f in swift_files(paths):
        for n, what in findings(f.read_text(encoding="utf-8")):
            shown = f.relative_to(ROOT) if ROOT in f.parents else f
            out.append(f"{shown}:{n}: {what}; every bar takes Mac/Sources/BarShape.swift's")
    return out


def main(argv: Optional[List[str]] = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    hits = check([Path(a).resolve() for a in args] or DEFAULT)
    for h in hits:
        print(h, file=sys.stderr)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main())
