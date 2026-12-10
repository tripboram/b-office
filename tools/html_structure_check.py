#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office — HTML 구조·참조 정합성 검사 (브라우저 없이)

  python3 tools/html_structure_check.py index.html

확인하는 것
  1) id 중복 없음
  2) 스크립트가 $("…")/getElementById("…") 로 찾는 id 가 HTML 에 실제로 있다
  3) 데스크 탭↔패널 연결(버튼 aria-controls, panel-desk, switchTab 훅)
  4) 인라인 이벤트 핸들러(onclick=) · javascript: 링크 없음
  5) <script src> 로 외부 스크립트를 새로 넣지 않았다(CSP script-src 'self' 'unsafe-inline')
"""
from __future__ import annotations

import pathlib
import re
import sys
from html.parser import HTMLParser
from collections import Counter

USED_ID_RE = re.compile(r'(?:\$\(|getElementById\()"([A-Za-z][A-Za-z0-9_-]{1,60})"')
DYNAMIC_IDS: set[str] = set()
# 화면에서 createElement 로 만드는 요소의 id 는 여기 없다(정적 id 만 검사).


class Collector(HTMLParser):
    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.ids: list[str] = []
        self.inline_handlers: list[str] = []
        self.script_srcs: list[str] = []
        self.hrefs: list[str] = []
        self._in_script = False

    def handle_starttag(self, tag, attrs):
        d = dict(attrs)
        if d.get("id"):
            self.ids.append(d["id"])
        for k in d:
            if k.startswith("on"):
                self.inline_handlers.append(f"<{tag} {k}>")
        if tag == "script" and d.get("src"):
            self.script_srcs.append(d["src"])
        if tag == "a" and d.get("href", "").lower().startswith("javascript:"):
            self.hrefs.append(d["href"][:40])


def main(argv: list[str]) -> int:
    target = pathlib.Path(argv[0] if argv else "index.html")
    html = target.read_text(encoding="utf-8")
    c = Collector()
    c.feed(html)

    fails: list[str] = []

    dup = [i for i, n in Counter(c.ids).items() if n > 1]
    if dup:
        fails.append("id 중복: " + ", ".join(sorted(dup)))

    used = set(USED_ID_RE.findall(html)) - DYNAMIC_IDS
    missing = sorted(i for i in used if i not in set(c.ids))
    if missing:
        fails.append("스크립트가 찾지만 HTML 에 없는 id: " + ", ".join(missing))

    if 'id="panel-desk"' not in html:
        fails.append("panel-desk 가 없습니다")
    if not re.search(r'data-tab="desk"[^>]*aria-controls="panel-desk"|aria-controls="panel-desk"[^>]*data-tab="desk"', html):
        fails.append("데스크 탭 버튼과 패널 연결(aria-controls)이 없습니다")
    if 'if (name === "desk") renderDesk();' not in html:
        fails.append("switchTab 의 desk 렌더 훅이 없습니다")

    if c.inline_handlers:
        fails.append("인라인 이벤트 핸들러: " + ", ".join(c.inline_handlers[:5]))
    if c.hrefs:
        fails.append("javascript: 링크: " + ", ".join(c.hrefs[:3]))

    allowed_script = [s for s in c.script_srcs if not s.startswith("data:")]
    if allowed_script:
        fails.append("외부 스크립트 src: " + ", ".join(allowed_script))

    print(f"— {target}: id {len(c.ids)}개 · script src {len(c.script_srcs)}개 · 스크립트 참조 id {len(used)}개")
    if fails:
        print("\nFAIL HTML 구조 검사")
        for f in fails:
            print("  ✗ " + f)
        return 1
    print("\nOK HTML 구조 검사 통과")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
