#!/usr/bin/env python3
"""Validate a release tag against pubspec and extract its user-facing notes."""
from __future__ import annotations

import argparse
from pathlib import Path
import re


def _accepts_tag(tag: str, name: str, build: int) -> bool:
    if tag in {f"v{name}", f"v{name}+{build}"}:
        return True
    return re.fullmatch(rf"v{re.escape(name)}-linovelib\.\d+", tag) is not None


def format_release_body(name: str, build: int, notes: str) -> str:
    return (
        f"基於 [mikufoxxx/Wenku8_Flutter](https://github.com/mikufoxxx/Wenku8_Flutter) "
        f"(`v0.5.1`) 的輕小說閱讀器分支，版本號升級至 `{name}+{build}`"
        f"（可直接覆蓋升級前版，亦支援透過應用程式內更新器檢查安裝）。\n\n"
        f"---\n\n"
        f"## ✨ 本版變更 / What's New in {name}\n\n"
        f"{notes.strip()}\n\n"
        f"---\n\n"
        f"## 📦 APK 下載選擇建議 / Which APK Should I Download?\n\n"
        f"| 檔案名稱 | 適用裝置 / Architecture |\n"
        f"| --- | --- |\n"
        f"| `LinoBunko-v{name}-linovelib-arm64-v8a.apk` | 絕大多數現代 Android 手機與平板（ARM64，最推薦） |\n"
        f"| `LinoBunko-v{name}-linovelib-armeabi-v7a.apk` | 較舊型 32 位元 ARM 裝置 |\n"
        f"| `LinoBunko-v{name}-linovelib-x86_64.apk` | x86_64 Android 模擬器與部分 x86 平板 |\n"
        f"| `LinoBunko-v{name}-linovelib-universal.apk` | 通用萬用包（包含上述所有 ABI） |\n\n"
        f"---\n\n"
        f"## 🙏 致謝 / Credits\n\n"
        f"- 上游 Flutter 專案：https://github.com/mikufoxxx/Wenku8_Flutter (`v0.5.1`)\n"
        f"- 原始 Android 版本靈感：https://github.com/MewX/light-novel-library_Wenku8_Android\n"
        f"- 語音朗讀引擎參考：https://github.com/rany2/edge-tts\n"
    )


def metadata(root: Path, tag: str | None = None) -> tuple[str, int, str]:
    version = re.search(r"^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$",
                        (root / "pubspec.yaml").read_text(), re.M)
    if version is None or not 0 < int(version[2]) < 2100000000:
        raise ValueError("pubspec.yaml needs a semantic version and a positive Android build number")
    name, build = version[1], int(version[2])
    dart = (root / "lib/updates/app_updates.dart").read_text()
    app_version = re.search(r"const currentAppVersion\s*=\s*'([^']+)'", dart)
    app_build = re.search(r"const currentAppBuild\s*=\s*(\d+)", dart)
    if app_version is None or app_build is None or app_version[1] != name or int(app_build[1]) != build:
        raise ValueError("Update the app's version constants together with pubspec.yaml")
    if tag is not None and not _accepts_tag(tag, name, build):
        raise ValueError(f"Tag {tag!r} does not match pubspec version {name}+{build}")
    changelog = (root / "CHANGELOG.md").read_text()
    notes = re.search(rf"^## {re.escape(name)}(?:[ \t-][^\n]*)?\n(.*?)(?=^## |\Z)",
                      changelog, re.M | re.S)
    if notes is None or not notes[1].strip():
        raise ValueError(f"CHANGELOG.md needs release notes for {name}")
    return name, build, notes[1].strip() + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag")
    parser.add_argument("--github-output", type=Path)
    parser.add_argument("--notes", type=Path, required=True)
    parser.add_argument("--release-body", type=Path)
    args = parser.parse_args()
    version, build, notes = metadata(Path(__file__).resolve().parents[1], args.tag)
    args.notes.parent.mkdir(parents=True, exist_ok=True)
    args.notes.write_text(notes)
    if args.release_body:
        args.release_body.parent.mkdir(parents=True, exist_ok=True)
        args.release_body.write_text(format_release_body(version, build, notes))
    if args.github_output:
        with args.github_output.open("a") as output:
            output.write(f"version={version}\nbuild={build}\n")
    print(f"Release {version}+{build}; notes: {args.notes}")


if __name__ == "__main__":
    main()
