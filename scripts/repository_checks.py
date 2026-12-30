"""Checks shared by local development, CI and release note extraction."""
import argparse
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CATEGORIES = {
    "Added": "新增", "Changed": "变更", "Fixed": "修复", "Removed": "移除",
    "Build and release": "构建与发布", "Deprecated": "弃用", "Security": "安全",
}


def categories(section, chinese):
    result = []
    for line in map(str.strip, section.splitlines()):
        if not line:
            continue
        if line.startswith("### "):
            name = line[4:].strip()
            if name not in (CATEGORIES.values() if chinese else CATEGORIES):
                raise ValueError(f"unexpected category {name!r}")
            if any(previous == name for previous, _ in result):
                raise ValueError(f"duplicate category {name}")
            result.append((name, 0))
        elif result and line.startswith("- "):
            name, count = result[-1]
            if not re.search("[一-鿿]" if chinese else "[A-Za-z]", line):
                raise ValueError(f"check language in {name}: {line}")
            result[-1] = (name, count + 1)
        else:
            raise ValueError(f"expected a category or bullet, got {line!r}")
    if not result or any(count == 0 for _, count in result):
        raise ValueError("empty language section or category")
    return result


def check_notes(notes):
    parts = re.split(r"^---[ \t]*$", notes, flags=re.M)
    if len(parts) != 2:
        raise ValueError("expected one --- between English and Chinese notes")
    expected = [(CATEGORIES[name], n) for name, n in categories(parts[0], False)]
    if expected != categories(parts[1], True):
        raise ValueError(f"expected Chinese categories and bullet counts {expected}")


def section_layout(markdown):
    layout = []
    fenced = False
    for line in markdown.splitlines():
        if line.startswith("```"):
            fenced = not fenced
        elif fenced:
            continue
        elif match := re.match(r"^(#+)\s+\S", line):
            layout.append([len(match[1]), 0, 0])
        elif layout:
            layout[-1][1] += line.startswith("|")
            layout[-1][2] += line.startswith("- ")
    if fenced or not layout:
        raise ValueError("unclosed code block or missing headings")
    return layout


# Direct literal calls only. Interpolated strings can include nested Swift code.
LITERAL = r'"([^"\\]*(?:\\.[^"\\]*)*)"'
PAIR = re.compile(r'\bL10n\.text\(\s*' + LITERAL + r'\s*,\s*' + LITERAL)
UI = re.compile(
    r'\b(?:(?:Text|Button|Toggle|Menu|Label|accessibilityLabel|setAccessibilityLabel|'
    r'accessibilityValue|setAccessibilityValue|help)\(\s*|NSMenuItem\(title:\s*|'
    r'(?:messageText|informativeText|toolTip|content\.body|content\.title)\s*=\s*)' + LITERAL
)
PLACEHOLDER = re.compile(r'\\\(([\w.]+)\)')


def check_swift(source, core):
    source = re.sub(r"(?m)^[ \t]*//.*$", "", source)
    if core and re.search(r'\bimport\s+(?:AppKit|SwiftUI|ScreenCaptureKit)\b', source):
        raise ValueError("platform UI and capture frameworks belong outside IceCore")
    for match in PAIR.finditer(source):
        zh, en = match.groups()
        if sorted(PLACEHOLDER.findall(zh)) != sorted(PLACEHOLDER.findall(en)):
            raise ValueError(f"mismatched interpolated values: {match[0]}")
        if not re.search("[一-鿿]", zh) or not en.strip() or re.search("[一-鿿]", en):
            raise ValueError(f"check Chinese and English arguments at line {source.count(chr(10), 0, match.start()) + 1}")
    for match in UI.finditer(source):
        label = match[1]
        if label in ("IceScreen", "GPL-3.0-or-later"):
            continue
        if re.search("[一-鿿]", label) or ("\\(" not in label and re.search("[A-Za-z]", label)):
            raise ValueError(f"use L10n for {match[0]}")


def check_pairs(changed):
    for stem in ("README", "CONTRIBUTING"):
        pair = {f"{stem}.md", f"{stem}.zh-CN.md"}
        if changed & pair and pair - changed:
            raise ValueError(f"missing companion edit: {sorted(pair - changed)}")


def check_changelog(markdown):
    sections = re.split("^## ", markdown, flags=re.M)[1:]
    if not sections:
        raise ValueError("missing sections")
    versions = set()
    for section in sections:
        title, _, notes = section.partition("\n")
        version = title.split(" — ")[0]
        if version in versions:
            raise ValueError(f"duplicate version {version}")
        versions.add(version)
        if title == "Unreleased" and not notes.strip():
            continue
        try:
            check_notes(notes)
        except ValueError as error:
            raise ValueError(f"{title}: {error}") from error


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base")
    args = parser.parse_args()
    if args.base:
        changed = subprocess.check_output(
            ["git", "diff", "--name-only", "-z", args.base, "--"], cwd=ROOT
        ).decode().split("\0")
        check_pairs(set(changed))
    names = subprocess.check_output(["git", "ls-files", "-z"], cwd=ROOT).decode().split("\0")
    for name in names:
        if name.startswith((".local/", ".agents/", "work/", "docs/", "dist/", ".build/")):
            raise ValueError(f"local file tracked: {name}")
        if name.startswith("Sources/") and name.endswith(".swift"):
            try:
                check_swift((ROOT / name).read_text(), name.startswith("Sources/IceCore/"))
            except ValueError as error:
                raise SystemExit(f"{name}: {error}") from error
    for stem in ("README", "CONTRIBUTING"):
        if section_layout((ROOT / f"{stem}.md").read_text()) != section_layout((ROOT / f"{stem}.zh-CN.md").read_text()):
            raise SystemExit(f"{stem}: align heading levels, list and table lengths in both languages")
    check_changelog((ROOT / "CHANGELOG.md").read_text())


if __name__ == "__main__":
    try:
        main()
    except ValueError as error:
        raise SystemExit(str(error)) from error
