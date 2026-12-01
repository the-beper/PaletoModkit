#!/usr/bin/env python3
"""Checks the relative links, images and anchors of the Markdown pages (*.md at the root and docs/*.md).

    python3 build/tests/docs-links-test.py [ROOT]

Prints every broken link as FILE:LINE: TARGET (reason) and exits 1 when there is one. Standard library only, Python 3.12 or later.
"""

import re
import sys
from pathlib import Path
from urllib.parse import unquote

FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
HEADING = re.compile(r"^ {0,3}#{1,6}[ \t]+(.*?)(?:[ \t]+#+)?[ \t]*$")
CODE_SPAN = re.compile(r"(`+)(?:(?!\n[ \t]*\n).)+?\1", re.DOTALL)
# [text](target "title") and ![alt](target): one level of parentheses in the target is allowed
INLINE_LINK = re.compile(r"\]\([ \t]*(<[^>\n]*>|(?:[^()\s]|\([^()\s]*\))*)")
REFERENCE_DEFINITION = re.compile(r"^ {0,3}\[[^\]\n]+\]:[ \t]*(<[^>\n]*>|\S+)", re.MULTILINE)
HTML_ATTRIBUTE = re.compile(r"""\b(src|srcset|href)[ \t]*=[ \t]*(?:"([^"]*)"|'([^']*)')""", re.IGNORECASE)
SCHEME = re.compile(r"^(?:[a-z][a-z0-9+.-]*:|//)", re.IGNORECASE)


def blank(match: re.Match[str]) -> str:
    return re.sub(r"[^\n]", " ", match.group())


def without_fences(text: str) -> str:
    """The text with fenced code blocks emptied, so that line numbers stay."""
    lines = text.split("\n")
    fence = ""
    for i, line in enumerate(lines):
        m = FENCE.match(line)
        if fence:
            if m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not line.strip(" `~"):
                fence = ""
            lines[i] = ""
        elif m:
            fence = m.group(1)
            lines[i] = ""
    return "\n".join(lines)


def github_anchor(heading: str) -> str:
    heading = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", heading)
    heading = re.sub(r"<[^>]+>", "", heading)
    heading = heading.replace("*", "").lower()
    kept = "".join(c for c in heading if c.isalnum() or c in "_- ")
    return kept.replace(" ", "-")


def heading_anchors(text: str) -> set[str]:
    anchors: set[str] = set()
    seen: dict[str, int] = {}
    for line in without_fences(text).split("\n"):
        m = HEADING.match(line)
        if not m:
            continue
        base = github_anchor(m.group(1))
        n = seen.get(base, 0)
        seen[base] = n + 1
        anchors.add(base if n == 0 else f"{base}-{n}")
    return anchors


def targets(text: str) -> list[tuple[int, str]]:
    """Every (line, target) of the links, images and HTML attributes outside code."""
    text = CODE_SPAN.sub(blank, without_fences(text))
    found: list[tuple[int, str]] = []
    for m in INLINE_LINK.finditer(text):
        found.append((m.start(1), m.group(1).strip("<>")))
    for m in REFERENCE_DEFINITION.finditer(text):
        found.append((m.start(1), m.group(1).strip("<>")))
    for m in HTML_ATTRIBUTE.finditer(text):
        value = m.group(2) if m.group(2) is not None else m.group(3)
        if m.group(1).lower() == "srcset":
            parts = [p.split()[0] for p in value.split(",") if p.split()]
        else:
            parts = [value]
        found.extend((m.start(), p) for p in parts)
    return [(text.count("\n", 0, pos) + 1, target) for pos, target in found]


def check(root: Path) -> list[str]:
    pages = sorted(root.glob("*.md")) + sorted((root / "docs").glob("*.md"))
    anchors: dict[Path, set[str]] = {}

    def anchors_of(page: Path) -> set[str]:
        if page not in anchors:
            anchors[page] = heading_anchors(page.read_text(encoding="utf-8"))
        return anchors[page]

    problems: list[str] = []
    for page in pages:
        rel = page.relative_to(root)
        for line, target in targets(page.read_text(encoding="utf-8")):
            if not target or SCHEME.match(target):
                continue
            path, _, fragment = target.partition("#")
            path = unquote(path.partition("?")[0])
            fragment = unquote(fragment)
            if not path:
                dest = page
            elif path.startswith("/"):
                dest = root / path.lstrip("/")
            else:
                dest = page.parent / path
            if not dest.exists():
                problems.append(f"{rel}:{line}: {target} (no such file or folder)")
            elif fragment and dest.is_file() and dest.suffix == ".md" and fragment not in anchors_of(dest):
                problems.append(f"{rel}:{line}: {target} (no such anchor in {dest.relative_to(root)})")
    return problems


def main() -> int:
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
    problems = check(root)
    for problem in problems:
        print(problem)
    if problems:
        print(f"{len(problems)} broken link(s)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
