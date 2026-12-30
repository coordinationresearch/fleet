#!/usr/bin/env python3
"""Fails on a chart bar in Mac/Sources whose corners aren't the shared ones, Mac/Sources/BarShape.swift.

    scripts/bar_check.py [<file or folder> ...]    default: Mac/Sources and the public overlay's

Each chart chose its own corners until 2026-12-29, so square, 1 pt and 2 pt bars stood beside each other. Every `BarMark`,
and every `RectangleMark` drawn between two heights (`yStart:`), needs `.barCorners()` in its modifiers and no
`.cornerRadius(`. A stack is one bar, so its colors go in a group with `.stackCorners { }` and have no corners of their
own: a color in that group fails with `.barCorners()`, and so does a `BarMark` with only `y:` and
`foregroundStyle(by:)`, which Charts stacks, unless its first line says `// Not stacked: <why>`. A Canvas's
`Path(roundedRect:)` or `fill(Path(CGRect(...)))` fails too: a bar there is `BarShape().path(in:)`. A part of a stack
that is cut elsewhere says so on its first line, `// In a stack: <what cuts it>`, and a mark that isn't a bar, such as a
stripe that joins the next one, says `// Not a bar: <why>`. Bars drawn with `RoundedRectangle`, `Rectangle` or
`NSBezierPath` aren't checked.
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
EXEMPT = re.compile(r"// (Not a bar|In a stack|Not stacked): \S")
STACK = re.compile(r"\}\s*\.\s*stackCorners\s*\{")


def closing(source: str, at: int) -> int:
    """The place after the parenthesis or brace that closes the one at `at`."""
    depth = 0
    for i in range(at, len(source)):
        depth += PAIRS.get(source[i], 0)
        if depth == 0:
            return i + 1
    return len(source)


def opening(source: str, at: int) -> int:
    """The place of the brace that the one at `at` closes."""
    depth = 0
    for i in range(at, -1, -1):
        depth += PAIRS.get(source[i], 0)
        if depth == 0:
            return i
    return 0


def findings(text: str) -> Iterator[Tuple[int, str]]:
    source, lines = code(text), text.split("\n")
    blanked = source.split("\n")

    def exempt(at: int) -> str:
        """What the line's comment says, "Not a bar", "In a stack" or "Not stacked", or nothing."""
        # Only in a comment, which `code` blanks to the line's end. A string has its closing quote after it.
        n = source.count("\n", 0, at)
        found = EXEMPT.search(lines[n])
        return found[1] if found and not blanked[n][found.start():].strip() else ""

    stacks = [(opening(source, m.start()), m.start()) for m in STACK.finditer(source)]
    out = []
    for m in MARK.finditer(source):
        end = closing(source, m.end() - 1)
        if m[1] == "RectangleMark" and not re.search(r"\byStart\s*:", source[m.end():end]):
            continue
        said = exempt(m.start())
        if said == "Not a bar":
            continue
        grouped = said == "In a stack" or any(a < m.start() < b for a, b in stacks)
        heights = re.search(r"\byStart\s*:", source[m.end():end])
        stacked, names = grouped, []
        while True:
            next_one = MODIFIER.match(source, end)
            if not next_one:
                break
            names.append(next_one[1])
            if next_one[1] == "foregroundStyle" and re.match(r"\(\s*by\s*:", source[next_one.end():]):
                stacked = stacked or not heights and said != "Not stacked"
            if next_one[1] == "cornerRadius":
                out.append((next_one.start(1), "`.cornerRadius(` gives a bar corners of its own"))
            end = closing(source, next_one.end())
            # A modifier's trailing closures, the first bare and any after it labeled.
            while True:
                more = BARE.match(source, end) or LABEL.match(source, end)
                if not more:
                    break
                end = closing(source, more.end())
        if stacked and "barCorners" in names:
            out.append((m.start(), "a stack's color with corners of its own; put them on the whole stack with `.stackCorners`"))
        elif "barCorners" not in names and not grouped:
            out.append((m.start(), f"`{m[1]}` without `.barCorners()`"))
    for m in CANVAS.finditer(source):
        drawn = source[m.end():closing(source, source.index("(", m.start()))]
        if not re.search(r"\bcornerRadius\s*:\s*(BarShape|Self)\s*\.\s*corner\s*\(", drawn) and exempt(m.start()) not in ("Not a bar", "In a stack"):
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
