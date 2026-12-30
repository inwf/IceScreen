import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import repository_checks
from repository_checks import check_changelog, check_notes, check_pairs, check_swift, ci_base, section_layout


class RepositoryTests(unittest.TestCase):
    notes = "### Fixed\n- Display ‘好朋友’.\n---\n### 修复\n- 显示‘好朋友’。"

    def test_preserve_quoted_user_content(self):
        check_notes(self.notes)

    def test_invalid_notes(self):
        for bad in [
            self.notes.replace("---", ""), self.notes.replace("修复", "新增"),
            self.notes + "\n### 变更", self.notes + "\n- 多出一项",
            self.notes.replace("### Fixed", "### 修复"), self.notes.replace("---", "---\n---"),
            self.notes.replace("---", "### Fixed\n- Duplicate.\n---"),
            self.notes.replace("显示‘好朋友’。", "English only"),
        ]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check_notes(bad)

    def test_duplicate_version(self):
        section = f"## 1.2.3 — 2026-01-01\n{self.notes}\n"
        versions = check_changelog("## Unreleased\n" + section)
        self.assertEqual(versions["1.2.3"], self.notes)
        for heading in ["1.2.3 — 2026-01-02", "1.2.3 —2026-01-01", "1.2.4 — 2026-02-30"]:
            with self.subTest(heading=heading), self.assertRaises(ValueError):
                check_changelog(section + f"## {heading}\n{self.notes}\n")

    def test_ci_comparison_modes(self):
        with patch.dict(os.environ, GITHUB_EVENT_NAME="pull_request"):
            self.assertEqual(ci_base(), "HEAD^1")
        for event, ref in [("workflow_dispatch", "refs/heads/main"), ("push", "refs/tags/v1.2.3")]:
            with patch.dict(os.environ, GITHUB_EVENT_NAME=event, GITHUB_REF=ref, PUSH_BEFORE=""):
                self.assertIsNone(ci_base())
        with patch.dict(os.environ, GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main"):
            os.environ["PUSH_BEFORE"] = "0" * 40
            self.assertIsNone(ci_base())
            os.environ["PUSH_BEFORE"] = ""
            with self.assertRaises(ValueError):
                ci_base()

    def test_main_push_includes_earlier_commits_beyond_shallow_checkout(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source"
            checkout = Path(tmp) / "checkout"
            source.mkdir()

            def git(*args):
                return subprocess.check_output(
                    ["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
                    cwd=source, text=True,
                ).strip()

            git("init", "-q", "-b", "main")
            git("commit", "-qm", "Base", "--allow-empty")
            before = git("rev-parse", "HEAD")
            (source / "README.md").write_text("English paragraph\n")
            git("add", "README.md")
            git("commit", "-qm", "Edit English only")
            git("commit", "-qm", "Later change", "--allow-empty")
            git("clone", "-q", "--depth=2", source.as_uri(), str(checkout))

            with (
                patch.object(repository_checks, "ROOT", checkout),
                patch.dict(os.environ, GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/main", PUSH_BEFORE=before),
                patch("sys.argv", ["repository_checks.py", "--ci"]),
            ):
                with self.assertRaisesRegex(ValueError, "README.zh-CN.md"):
                    repository_checks.main()

    def test_single_language_edits(self):
        check_pairs({"README.md", "README.zh-CN.md"})
        check_pairs({"Sources/IceCore/Viewport.swift"})
        for single in ["README.md", "CONTRIBUTING.zh-CN.md"]:
            with self.assertRaises(ValueError):
                check_pairs({single})

    def test_layout_excludes_fenced_examples(self):
        left = "# Guide\n## Setup\n```sh\n# Example\n```\n| A |\n- One"
        right = "# 指南\n## 安装\n| 甲 |\n- 一"
        self.assertEqual(section_layout(left), section_layout(right))
        for extra in ("\n## More", "\n| B |", "\n- Two"):
            self.assertNotEqual(section_layout(left + extra), section_layout(right))

    def test_localized_literals(self):
        check_swift('Text(L10n.text("设置",\n "Settings"))', False)
        check_swift(r'L10n.text("来源：\(title)", "Source: \(title)")', False)
        check_swift('// Text("Example")', False)
        for bad in [r'L10n.text("来源：\(title)", "Source: \(app)")',
                    'NSMenuItem(title: "About")', 'content.body = "Error"',
                    'L10n.text("设置", "")', 'L10n.text("Settings", "设置")',
                    'Text("设置")', 'view.setAccessibilityLabel("Settings")']:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check_swift(bad, False)

    def test_interpolated_ui_prose_and_units(self):
        for label in [r'Text("\(title)")', r'Text("\($0) FPS")', r'Text("\(Int(state.value.threshold))s")',
                      r'Text("\(String(format: "%.0f", time))")',
                      r'Text("\(store.value.appFrameRates[app]!) FPS")',
                      r'Text(L10n.text("捕获失败：\(error)", "Capture failed: \(error)"))']:
            with self.subTest(label=label):
                check_swift(label, False)
        for label in [r'Text("Capture failed: \(error)")', r'Button("Delete \(count) files") {}',
                      r'Text("\(name) has \(count) files")', r'Text("\(rate) FPS remaining")']:
            with self.subTest(label=label), self.assertRaises(ValueError):
                check_swift(label, False)

    def test_core_has_no_ui_dependency(self):
        check_swift("import AppKit", False)
        with self.assertRaises(ValueError):
            check_swift("import AppKit", True)


if __name__ == "__main__":
    unittest.main()
