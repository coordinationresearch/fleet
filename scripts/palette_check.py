#!/usr/bin/env python3
"""Fails on a color written anywhere but the palette, Mac/Sources/Theme.swift.

    scripts/palette_check.py [<file or folder> ...]    default: Mac/Sources, the public overlay's and the iPhone's shared package

Mac/Sources builds the Mac app and FleetKit, the iPhone's copy of its views, so one check covers both. A view names a
meaning (`Theme.working`, `Theme.attention`, `PlatformColor.barAmber`), and only the palette says which color that is.
Outside it, these fail: a stock color (`.blue`, `Color.gray`, `NSColor.systemRed`, `.white`), a color built from numbers,
an asset or an appearance (`Color(red:…)`, `NSColor(name:…)`, `.init(white:…)`), a color literal, and a host color
picked by a name in the code (`hostColor("blue")`) instead of the one hosts.json or projects.json gives. The system's label,
background and separator colors, `.primary`, `.secondary` and `.clear` pass. No file or line is exempt: a color
that's missing gets a name in the palette. An enum case named for a hue (`.green`) fails too, so name it for
what it says. Comments and strings don't count; code inside a string's `\\(…)` does.
scripts/mac.sh test runs it. Standard library only, Python 3.9.
"""

import re
import sys
from pathlib import Path
from typing import Iterator, List, Optional, Tuple

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Mac" / "Sources"
# A folder that isn't there, as in the public release, has nothing to check.
DEFAULT = [SOURCES, ROOT / "public" / "overlay" / "Mac" / "Sources", ROOT / "Mac" / "FleetPhone" / "FleetPhoneKit" / "Sources"]
PALETTE = SOURCES / "Theme.swift"

HUE = r"(?:red|orange|yellow|green|mint|teal|cyan|blue|indigo|purple|pink|brown|magenta|gray|grey|white|black)"
SYSTEM = r"system(?:Red|Orange|Yellow|Green|Mint|Teal|Cyan|Blue|Indigo|Purple|Pink|Brown|Gray[2-6]?)"
STOCK = rf"(?:{HUE}|{SYSTEM}|(?:dark|light)Gray|accentColor|controlAccentColor)\b"
TYPE = r"\b(?:Color|NSColor|UIColor|PlatformColor|CGColor|CIColor)"
# The first argument of an initializer that makes a color instead of wrapping one (`Color(nsColor: .barAmber)`).
MAKES = (r"(?:(?:red|white|hue|srgbRed|displayP3Red|genericGrayGamma\w*|genericCMYK\w*|gray|calibrated\w+|device\w+|colorSpace|"
         r"cgColor|ciColor|color|hex|name|named|dynamicProvider|light|patternImage|catalogName|space)\s*:"
         r"|\.(?:sRGB|sRGBLinear|displayP3)\b|\")")
RULES = [
    ("stock color", re.compile(rf"{TYPE}\s*\.\s*{STOCK}")),
    ("stock color", re.compile(rf"(?<![\w.)\]}}?!>\"`])\.{STOCK}")),
    ("color literal", re.compile(rf"{TYPE}(?:\s*\.\s*init)?\s*\(\s*{MAKES}")),
    ("color literal", re.compile(r"\bUIColor\s*\{")),
    ("color literal", re.compile(rf"{TYPE}?\s*\.\s*dynamic\s*\(")),
    ("color literal", re.compile(r"(?<![\w.)\]}?!>\"`])\.init\s*\(\s*(?:red|white|hue|srgbRed|displayP3Red|calibrated\w+|device\w+)\s*:")),
    # A binding, a computed property or a function can provide the type of an implicit asset initializer.
    ("color literal", re.compile(rf"(?:->|:)\s*{TYPE}\??\s*(?:=|\{{\s*(?:return\b)?)\s*\.init\s*\(\s*{MAKES}")),
    ("host color by name", re.compile(r"\b(?:hostColor|named)\s*\(\s*\"")),
    ("color literal", re.compile(r"#colorLiteral\b|\b_colorLiteral")),
]

OPEN = re.compile(r'(#*)("""|")')
# Where the scan next has something to do: outside a string, and inside one's text. It jumps between them, since a
# character at a time took 6 seconds over Mac/Sources.
# Skip extended regex literals (including multiline ones) and bare ones at the start of an expression.
# Restrict bare delimiters to avoid swallowing division or a comment.
OUTSIDE = re.compile(r'//|/\*|#*"|[()]|(?P<regex>(?P<hashes>#+)/[\s\S]*?/(?P=hashes)'
                     r'|(?<![\w.)\]])/(?![/*\s])(?:\\[^\n]|[^/\\\n])+(?<!\s)/)')
INSIDE = re.compile(r'[\\"\n]')


def code(text: str) -> str:
    """The text with comments and strings' insides blanked, each character in its place. Code in a string's `\\(…)` stays."""
    out = list(text)
    i, n = 0, len(text)
    # Open strings and the parentheses open in each one's interpolation: [closing mark, escape mark, depth].
    # depth is -1 inside the string's own text.
    stack: List[List] = []

    def blank(a: int, b: int) -> None:
        b = min(b, n)
        out[a:b] = ["\n" if c == "\n" else " " for c in text[a:b]]

    while i < n:
        if stack and stack[-1][2] < 0:
            close, escape, _ = stack[-1]
            m = INSIDE.search(text, i)
            blank(i, m.start() if m else n)
            i = m.start() if m else n
            if i == n:
                break
            if text.startswith(close, i):
                stack.pop()
                i += len(close)
            elif text.startswith(escape + "(", i):
                blank(i, i + len(escape))
                stack[-1][2] = 1
                i += len(escape) + 1
            elif text.startswith(escape, i):
                blank(i, i + len(escape) + 1)
                i += len(escape) + 1
            elif text[i] == "\n" and '"""' not in close:
                stack.pop()  # a one-line string never crosses a line
            else:
                blank(i, i + 1)
                i += 1
            continue
        m = OUTSIDE.search(text, i)
        if not m:
            break
        i = m.start()
        if m["regex"]:
            blank(i, m.end())
            i = m.end()
            continue
        if text.startswith("//", i):
            end = text.find("\n", i)
            end = n if end < 0 else end
            blank(i, end)
            i = end
            continue
        if text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            blank(i, j)
            i = j
            continue
        m = OPEN.match(text, i)
        if m:
            stack.append([m[2] + m[1], "\\" + m[1], -1])
            i = m.end()
            continue
        if stack:
            if text[i] == "(":
                stack[-1][2] += 1
            elif text[i] == ")":
                stack[-1][2] -= 1
                if stack[-1][2] == 0:
                    stack[-1][2] = -1
        i += 1
    return "".join(out)


def findings(text: str) -> Iterator[Tuple[int, str, str]]:
    """(line, kind, what was written) for each color, in order, once however many rules it breaks."""
    source = code(text)
    found = sorted(((m.start(), m.end(), kind) for kind, pattern in RULES for m in pattern.finditer(source)),
                   key=lambda f: (f[0], -f[1]))
    past = 0
    for start, end, kind in found:
        if start >= past:
            yield source.count("\n", 0, start) + 1, kind, " ".join(source[start:end].split())
            past = end


def swift_files(paths: List[Path]) -> Iterator[Path]:
    for p in paths:
        if p.is_dir():
            yield from sorted(q for q in p.rglob("*.swift") if q.is_file())
        elif p.exists():
            yield p


def check(paths: List[Path]) -> List[str]:
    out = []
    for f in swift_files(paths):
        if f == PALETTE:
            continue
        for n, kind, written in findings(f.read_text(encoding="utf-8")):
            shown = f.relative_to(ROOT) if ROOT in f.parents else f
            out.append(f"{shown}:{n}: {kind} `{written}`; use a meaning from Mac/Sources/Theme.swift, or name one there")
    return out


def main(argv: Optional[List[str]] = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    hits = check([Path(a).resolve() for a in args] or DEFAULT)
    for h in hits:
        print(h, file=sys.stderr)
    if hits:
        print(f"palette_check: {len(hits)} color{'s' if len(hits) != 1 else ''} outside the palette", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
