#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""http_security_check.html 의 내장 RPC 매니페스트를 rpc_manifest.json 과 동기화한다."""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
TOOLS = ROOT / "supabase" / "tools"
PANEL = TOOLS / "http_security_check.html"
MANIFEST = TOOLS / "rpc_manifest.json"
BEGIN = "/* RPC_MANIFEST:BEGIN */"
END = "/* RPC_MANIFEST:END */"


def main(argv: list[str]) -> int:
    manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
    block = BEGIN + "\n  var RPC_MANIFEST = " + json.dumps(manifest, ensure_ascii=False, indent=2) + ";\n  " + END
    html = PANEL.read_text(encoding="utf-8")
    if BEGIN not in html or END not in html:
        print("PANEL 에 RPC_MANIFEST 블록이 없습니다")
        return 1
    i = html.index(BEGIN)
    j = html.index(END, i) + len(END)
    new = html[:i] + block + html[j:]
    if "--check" in argv:
        if new != html:
            print("DRIFT: 패널의 내장 매니페스트가 rpc_manifest.json 과 다릅니다")
            return 1
        print(f"OK: 패널 내장 매니페스트 최신 (함수 {len(manifest['functions'])}개)")
        return 0
    PANEL.write_text(new, encoding="utf-8")
    print(f"synced {PANEL.relative_to(ROOT)} (함수 {len(manifest['functions'])}개)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
