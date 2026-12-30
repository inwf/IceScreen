# /// script
# requires-python = ">=3.11"
# ///
import argparse
import re
from pathlib import Path
from repository_checks import check_notes

parser = argparse.ArgumentParser()
parser.add_argument("--tag", required=True)
args = parser.parse_args()

if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+){2}(?:[-+][0-9A-Za-z.-]+)?", args.tag):
    raise ValueError("版本标签必须使用 vX.Y.Z 格式")
version = args.tag[1:]
lines = (Path(__file__).resolve().parent.parent / "CHANGELOG.md").read_text(encoding="utf-8").splitlines()
heading = f"## {version} —"
matches = [index for index, line in enumerate(lines) if line.startswith(heading)]
if not matches:
    raise ValueError(f"CHANGELOG.md 缺少版本 {version} 的章节")
if len(matches) != 1:
    raise ValueError(f"CHANGELOG.md 的版本 {version} 重复")
start = matches[0]
end = next((index for index in range(start + 1, len(lines)) if lines[index].startswith("## ")), len(lines))
notes = "\n".join(lines[start + 1:end]).strip()
if not notes:
    raise ValueError(f"CHANGELOG.md 的版本 {version} 章节为空")
check_notes(notes)
print(notes)
