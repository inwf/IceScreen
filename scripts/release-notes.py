# /// script
# requires-python = ">=3.11"
# ///
import argparse
import re

from repository_checks import ROOT, VERSION, check_changelog

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
args = parser.parse_args()

if not re.fullmatch("v" + VERSION, args.tag):
    raise ValueError("版本标签必须使用 vX.Y.Z 格式")
version = args.tag[1:]
versions = check_changelog((ROOT / "CHANGELOG.md").read_text(encoding="utf-8"))
if version not in versions:
    raise ValueError(f"CHANGELOG.md 缺少版本 {version} 的章节")
print(versions[version])
