#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office — 자바스크립트 문법 검사(브라우저 없이)

  python3 tools/js_parse_check.py src/v13-core.js src/v13-ui.js --html index.html

esprima 로 모든 <script> 블록(인라인 포함)과 지정한 .js 파일을 파싱한다.
브라우저가 없는 환경에서도 "문법 오류로 앱 전체가 죽는" 사고를 배포 전에 막는다.
"""
from __future__ import annotations

import argparse
import pathlib
import re
import sys

import esprima


def check_source(name: str, src: str) -> list[str]:
    try:
        esprima.parseScript(src, {"tolerant": False})
        return []
    except Exception as e:  # esprima.Error
        line = getattr(e, "lineNumber", "?")
        col = getattr(e, "index", "?")
        return [f"{name}: 문법 오류 line {line} ({col}) — {e}"]


def check_html(name: str, html: str) -> tuple[list[str], int]:
    errs: list[str] = []
    blocks = re.findall(r"<script(?:\s[^>]*)?>(.*?)</script>", html, re.S | re.I)
    n = 0
    for i, body in enumerate(blocks, 1):
        if not body.strip():
            continue
        n += 1
        errs += check_source(f"{name} <script #{i}>", body)
    return errs, n


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="*", help=".js 파일")
    ap.add_argument("--html", action="append", default=[], help="HTML 산출물")
    args = ap.parse_args(argv)

    errs: list[str] = []
    total = 0
    for f in args.files:
        p = pathlib.Path(f)
        if not p.exists():
            errs.append(f"{f}: 파일이 없습니다")
            continue
        e = check_source(f, p.read_text(encoding="utf-8"))
        errs += e
        total += 1
        print(("OK   " if not e else "FAIL ") + f)
    for h in args.html:
        p = pathlib.Path(h)
        if not p.exists():
            errs.append(f"{h}: 파일이 없습니다")
            continue
        e, n = check_html(h, p.read_text(encoding="utf-8"))
        errs += e
        total += n
        print(("OK   " if not e else "FAIL ") + f"{h} ({n} script blocks)")

    if errs:
        print("\nFAIL 자바스크립트 문법 검사")
        for e in errs:
            print("  ✗ " + e)
        return 1
    print(f"\nOK 자바스크립트 문법 검사 통과 ({total}개 블록)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
