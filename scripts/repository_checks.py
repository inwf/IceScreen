"""Checks shared by local development, CI and release note extraction."""
import argparse
import os
import re
import subprocess
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
VERSION = r"[0-9]+(?:\.[0-9]+){2}(?:[-+][0-9A-Za-z.-]+)?"
RELEASE_HEADING = re.compile(rf"({VERSION}) — ([0-9]{{4}}-[0-9]{{2}}-[0-9]{{2}})")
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
INTERPOLATION = re.compile(r'\\\((?:[^()"]|\([^()"]*\))*\)')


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
        # Strip expressions, including conversions like \(Int(value)), but keep the prose.
        # A nested string can end the literal match mid-expression. Only inspect
        # the known text before an interpolation we couldn't parse.
        static = INTERPOLATION.sub("", label).partition("\\(")[0].strip()
        if static in ("FPS", "s") and INTERPOLATION.match(label):
            continue
        if re.search("[A-Za-z一-鿿]", static):
            raise ValueError(f"use L10n for {match[0]}")


def check_pairs(changed):
    for stem in ("README", "CONTRIBUTING"):
        pair = {f"{stem}.md", f"{stem}.zh-CN.md"}
        if changed & pair and pair - changed:
            raise ValueError(f"missing companion edit: {sorted(pair - changed)}")


def check_changelog(markdown):
    sections = re.split(r"^##(?=\s|$)", markdown, flags=re.M)[1:]
    if not sections:
        raise ValueError("missing sections")
    versions = {}
    for section in sections:
        heading, _, notes = section.partition("\n")
        title = heading.removeprefix(" ")
        if title == "Unreleased":
            version = title
        else:
            match = RELEASE_HEADING.fullmatch(title)
            if not match:
                raise ValueError(f"invalid version heading: ##{heading}")
            version, released = match.groups()
            date.fromisoformat(released)
        if version in versions:
            raise ValueError(f"duplicate version {version}")
        versions[version] = notes.strip()
        if title == "Unreleased" and not notes.strip():
            continue
        try:
            check_notes(notes)
        except ValueError as error:
            raise ValueError(f"{title}: {error}") from error
    return versions


def ci_base():
    event = os.environ["GITHUB_EVENT_NAME"]
    if event == "pull_request":
        return "HEAD^1"
    if event != "push" or os.environ["GITHUB_REF"] != "refs/heads/main":
        return None
    before = os.environ.get("PUSH_BEFORE", "")
    if not re.fullmatch("[0-9a-f]{40}", before):
        raise ValueError("missing or invalid push base")
    if before == "0" * 40:  # Branch creation has no previous revision.
        return None
    # A push may span more commits than the two fetched by checkout.
    if subprocess.run(["git", "cat-file", "-e", before], cwd=ROOT).returncode:
        subprocess.run(["git", "fetch", "--no-tags", "--depth=1", "origin", before], cwd=ROOT, check=True)
    return before


def main():
    parser = argparse.ArgumentParser()
    comparison = parser.add_mutually_exclusive_group()
    comparison.add_argument("--base")
    comparison.add_argument("--ci", action="store_true")
    args = parser.parse_args()
    base = ci_base() if args.ci else args.base
    if base:
        changed = subprocess.check_output(
            ["git", "diff", "--name-only", "-z", base, "--"], cwd=ROOT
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
