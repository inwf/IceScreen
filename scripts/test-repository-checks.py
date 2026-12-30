import os
import subprocess
import tempfile
import unittest
from contextlib import chdir
from pathlib import Path
from unittest.mock import patch

import ci_github
import repository_checks
from repository_checks import check_changelog, check_notes, check_pairs, check_swift, ci_base, section_layout


def init_repository(source):
    def git(*args):
        return subprocess.check_output(
            ["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
            cwd=source, text=True,
        ).strip()

    git("init", "-q", "-b", "main")
    return git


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

    def test_dispatch_checks_selected_tag_before_build_or_reuse(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source"
            checkout = Path(tmp) / "checkout"
            output = Path(tmp) / "output"
            marker = Path(tmp) / "checked"
            scripts = source / "scripts"
            scripts.mkdir(parents=True)

            git = init_repository(source)
            record = (
                "import os, subprocess, sys\n"
                "with open(os.environ['CHECK_LOG'], 'a') as log:\n"
                "    print(subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),"
                " *sys.argv, file=log)\n"
            )
            (scripts / "release-notes.py").write_text(record)
            git("add", ".")
            git("commit", "-qm", "Legacy release")
            legacy = git("rev-parse", "HEAD")
            (scripts / "repository_checks.py").write_text(record)
            (scripts / "test-repository-checks.py").write_text(record)
            git("add", ".")
            git("commit", "-qm", "Tagged release")
            target = git("rev-parse", "HEAD")
            (scripts / "repository_checks.py").write_text("raise SystemExit(3)\n")
            git("commit", "-qam", "Broken release")
            broken = git("rev-parse", "HEAD")
            (scripts / "repository_checks.py").write_text("raise SystemExit(1)\n")
            git("commit", "-qam", "Unrelated branch failure")
            branch = git("rev-parse", "HEAD")
            git("clone", "-q", "--depth=1", source.as_uri(), str(checkout))
            with (
                chdir(checkout),
                patch.dict(os.environ, GITHUB_REPOSITORY="test/repo", GITHUB_EVENT_NAME="workflow_dispatch",
                           GITHUB_SHA=branch, RELEASE_TAG="v1.2.3", GITHUB_OUTPUT=str(output), CHECK_LOG=str(marker)),
                patch.object(ci_github, "api") as api,
                patch.object(ci_github, "reusable_run") as reuse,
            ):
                for sha, run in [(target, ""), (target, "42"), (legacy, "")]:
                    api.return_value = {"sha": sha}
                    reuse.return_value = run
                    marker.write_text("")
                    output.write_text("")
                    ci_github.prepare()
                    expected = [f"{sha} scripts/release-notes.py --tag v1.2.3"]
                    if sha == target:
                        expected[:0] = [f"{sha} scripts/repository_checks.py --ci",
                                        f"{sha} scripts/test-repository-checks.py"]
                    self.assertEqual(marker.read_text().splitlines(), expected)
                    self.assertEqual(output.read_text(), f"sha={sha}\nrun_id={run}\n")
                    self.assertEqual(subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(), branch)

                api.return_value = {"sha": broken}
                reuse.return_value = "42"
                output.write_text("")
                with self.assertRaises(subprocess.CalledProcessError) as failure:
                    ci_github.prepare()
                self.assertEqual(failure.exception.returncode, 3)
                self.assertEqual(output.read_text(), "")
                self.assertEqual(subprocess.check_output(["git", "worktree", "list"], text=True).count("\n"), 1)

    def test_main_push_includes_earlier_commits_beyond_shallow_checkout(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "source"
            checkout = Path(tmp) / "checkout"
            source.mkdir()

            git = init_repository(source)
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
