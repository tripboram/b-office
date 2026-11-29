#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
RPC 서명·권한 매니페스트 생성기 (G4 근거 자료)

SQL 원문에서 `create or replace function …` 의 **스키마·이름·인자 이름·반환·EXECUTE 권한**을 뽑아
JSON 으로 만든다. 검사 패널(http_security_check.html)은 이 매니페스트를 내장해,
404 PGRST202 같은 응답을 "함수 미배포"와 "인자 이름 불일치"로 구분하고
V1.4 RPC 가 정말 실행 권한 0 인지 근거와 함께 판정한다.

사용법
  python3 supabase/tools/build_rpc_manifest.py            # 생성
  python3 supabase/tools/build_rpc_manifest.py --check    # SQL 과 어긋나면 종료코드 1
"""
from __future__ import annotations

import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
SUPABASE = ROOT / "supabase"
FILES = ["01_schema.sql", "02_rpc.sql", "04_v12_import_concurrency_protection.sql"]
OUT = SUPABASE / "tools" / "rpc_manifest.json"

FUNC_RE = re.compile(
    r"create\s+or\s+replace\s+function\s+(?P<schema>public|private)\.(?P<name>[a-z_][a-z0-9_]*)\s*\((?P<args>[^)]*)\)"
    r"(?P<rest>.*?)\bas\s+\$\$(?P<body>.*?)\$\$\s*;",
    re.IGNORECASE | re.DOTALL,
)
ARG_RE = re.compile(r"^\s*(?:p_[a-z0-9_]+|[a-z_][a-z0-9_]*)\s+[\w\.\[\] ]+", re.IGNORECASE)
NAME_RE = re.compile(r"^\s*([a-z_][a-z0-9_]*)\s+", re.IGNORECASE)


def parse_args(raw: str) -> list[dict]:
    raw = (raw or "").strip()
    if not raw:
        return []
    parts, depth, cur = [], 0, ""
    for ch in raw:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append(cur)
            cur = ""
        else:
            cur += ch
    if cur.strip():
        parts.append(cur)
    out = []
    for p in parts:
        raw = p.strip()
        direction = "in"
        low = raw.lower()
        for d in ("inout", "out", "in"):
            if low.startswith(d + " "):
                direction = d
                raw = raw[len(d):].strip()
                break
        m = NAME_RE.match(raw)
        if not m:
            continue
        name = m.group(1)
        rest = raw[m.end():].strip()
        has_default = " default " in (" " + rest.lower())
        typ = re.split(r"\s+default\s+", rest, flags=re.IGNORECASE)[0].strip()
        out.append({"name": name, "type": typ, "default": has_default, "direction": direction})
    return out


def parse_sql(path: pathlib.Path) -> dict:
    text = path.read_text(encoding="utf-8")
    funcs = {}
    for m in FUNC_RE.finditer(text):
        schema, name = m.group("schema"), m.group("name")
        key = f"{schema}.{name}"
        if key in funcs:
            continue
        args = parse_args(m.group("args"))
        # 함수 본문 **뒤**에 오는 권한 문장을 찾는다(다음 함수 시작 전까지).
        tail_start = m.end()
        nxt = FUNC_RE.search(text, tail_start)
        tail = text[tail_start: nxt.start() if nxt else len(text)]
        call_args = [a for a in args if a["direction"] in ("in", "inout")]
        sig = f"{schema}.{name}(" + ",".join(a["type"].replace(" ", "") for a in call_args) + ")"
        grants, revokes = [], []
        sig_re = r"([a-z_]+\.[a-z_0-9]+\s*\([^)]*\))"
        for g in re.finditer(r"grant\s+execute\s+on\s+function\s+" + sig_re + r"\s+to\s+([^;]+);", tail, re.IGNORECASE):
            if g.group(1).lower().replace(" ", "").startswith(key.lower() + "("):
                grants += [r.strip() for r in g.group(2).split(",")]
        for r in re.finditer(r"revoke\s+all\s+on\s+function\s+" + sig_re + r"\s+from\s+([^;]+);", tail, re.IGNORECASE):
            if r.group(1).lower().replace(" ", "").startswith(key.lower() + "("):
                revokes += [x.strip() for x in r.group(2).split(",")]
        body = m.group("body")
        funcs[key] = {
            "schema": schema,
            "name": name,
            "arg_names": [a["name"] for a in call_args],
            "arg_types": [a["type"] for a in call_args],
            "required_args": [a["name"] for a in call_args if not a["default"]],
            "defaults": {a["name"]: None for a in call_args if a["default"]},
            "out_params": [a["name"] for a in args if a["direction"] == "out"],
            "signature": sig,
            "security_definer": "security definer" in m.group("rest").lower(),
            "search_path_empty": "set search_path = ''" in body.split("\nas $$")[0].lower()
                                 or "set search_path = ''" in m.group("rest").lower(),
            "execute_roles": sorted({x for x in grants if x.lower() in ("authenticated", "anon", "service_role", "public")}),
            "revoked_from": sorted({x for x in revokes if x}),
            "file": path.name,
        }
    return funcs


def build() -> dict:
    funcs = {}
    for f in FILES:
        funcs.update(parse_sql(SUPABASE / f))
    return {
        "generated_from": FILES,
        "note": "SQL 원문에서 생성한 RPC 서명·EXECUTE 권한 목록. 앱 코드가 아니라 DB 정의의 사본이다.",
        "functions": [funcs[k] for k in sorted(funcs)],
    }


def embedded_js(manifest: dict) -> str:
    return "var RPC_MANIFEST = " + json.dumps(manifest, ensure_ascii=False, indent=2) + ";"


def main(argv: list[str]) -> int:
    manifest = build()
    text = json.dumps(manifest, ensure_ascii=False, indent=2) + "\n"
    if "--check" in argv:
        have = OUT.read_text(encoding="utf-8") if OUT.exists() else ""
        if have != text:
            print("DRIFT: rpc_manifest.json 이 SQL 과 다릅니다 — build_rpc_manifest.py 를 다시 실행하세요")
            return 1
        print(f"OK: rpc_manifest.json 최신 (함수 {len(manifest['functions'])}개)")
        return 0
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT.relative_to(ROOT)} — 함수 {len(manifest['functions'])}개")
    for f in manifest["functions"]:
        if f["name"] in ("claim_approval", "complete_approval", "reconcile_stale_executions",
                         "import_local_backup", "update_task", "upsert_setting"):
            print(f"  {f['signature']}  execute={f['execute_roles'] or '[]'}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
