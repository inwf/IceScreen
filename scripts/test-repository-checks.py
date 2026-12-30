import unittest

from repository_checks import check_changelog, check_notes, check_pairs, check_swift, section_layout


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
        check_changelog("## Unreleased\n" + section)
        with self.assertRaises(ValueError):
            check_changelog(section * 2)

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

    def test_core_has_no_ui_dependency(self):
        check_swift("import AppKit", False)
        with self.assertRaises(ValueError):
            check_swift("import AppKit", True)


if __name__ == "__main__":
    unittest.main()
