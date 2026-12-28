#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.3a — 프런트(v13-ui.js) ↔ SQL(05_v13_rpc.sql) 계약 검사

  python3 tools/v13_contract_check.py

브라우저 없이 잡을 수 있는 가장 흔한 런타임 사고는 **RPC 인자 이름 불일치**다.
(PostgREST 는 JSON 키를 함수 인자 이름으로 매핑한다 — 이름이 다르면 404 PGRST202)

확인
  1) deskRpc("함수", { … }) 의 키 집합 == SQL 함수의 인자 이름 집합
  2) 화면이 조회하는 PostgREST 컬럼이 CREATE TABLE 에 실제로 있는가
  3) 화면이 쓰는 테이블 이름이 SQL/스키마에 있는가
"""
from __future__ import annotations

import pathlib
import re
import sys

REPO = pathlib.Path(__file__).resolve().parents[1]
UI = REPO / "src" / "v13-ui.js"
SQL05 = REPO / "supabase" / "05_v13_rpc.sql"
SQL01 = REPO / "supabase" / "01_schema.sql"
SQL02 = REPO / "supabase" / "02_rpc.sql"


def sql_params(sql: str) -> dict[str, list[str]]:
    out: dict[str, list[str]] = {}
    for m in re.finditer(r"create or replace function public\.(\w+)\s*\((.*?)\)\s*returns\b",
                         sql, re.S | re.I):
        name, args = m.group(1), m.group(2)
        params = []
        depth = 0
        cur = ""
        for ch in args:
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            if ch == "," and depth == 0:
                params.append(cur)
                cur = ""
            else:
                cur += ch
        if cur.strip():
            params.append(cur)
        names = []
        for p in params:
            p = p.strip()
            if not p:
                continue
            pname = p.split()[0]
            if pname.lower() in ("out", "inout"):
                pname = p.split()[1]
            names.append(pname)
        out[name] = names
    return out


def ui_calls(js: str) -> dict[str, list[set[str]]]:
    calls: dict[str, list[set[str]]] = {}
    for m in re.finditer(r'deskRpc\("(\w+)",\s*\{((?:[^{}]|\{[^{}]*\})*)\}\s*\)', js, re.S):
        fn, body = m.group(1), m.group(2)
        flat = re.sub(r"\{[^{}]*\}", "{}", body)          # 중첩 객체(예: p_metadata)의 키는 제외
        keys = set(re.findall(r"(\w+)\s*:", flat))
        calls.setdefault(fn, []).append(keys)
    return calls


def table_columns(sql: str, table: str) -> set[str]:
    m = re.search(r"create table if not exists public\.%s\s*\((.*?)\n\);" % table, sql, re.S | re.I)
    if not m:
        return set()
    cols = set()
    for line in m.group(1).splitlines():
        line = line.strip()
        if not line or line.startswith("--"):
            continue
        first = line.split()[0].strip(",")
        if first and re.match(r"^[a-z_][a-z0-9_]*$", first) and first not in (
                "check", "constraint", "primary", "unique", "foreign", "references"):
            cols.add(first)
    return cols


def main() -> int:
    js = UI.read_text(encoding="utf-8")
    sql5 = SQL05.read_text(encoding="utf-8")
    sql1 = SQL01.read_text(encoding="utf-8")
    params = sql_params(SQL02.read_text(encoding="utf-8"))
    params.update(sql_params(sql5))
    calls = ui_calls(js)
    fails: list[str] = []

    for fn, key_sets in sorted(calls.items()):
        if fn not in params:
            fails.append(f"화면이 부르는 {fn} 이 02/05 SQL 에 없습니다")
            continue
        expected = set(params[fn])
        for keys in key_sets:
            if keys != expected:
                fails.append(f"{fn}: 화면 키 {sorted(keys)} != SQL 인자 {sorted(expected)}")
        print(f"— {fn}: 화면 {len(key_sets)}곳 / SQL 인자 {len(expected)}개")

    # 변수로 넘기는 호출(import_desk_item) — applyInbox 의 body 객체를 직접 확인
    m = re.search(r'var body = \{(.*?)\};\s*\n\s*return deskRpc\("(\w+)"', js, re.S)
    if not m:
        fails.append("applyInbox 의 body 객체를 찾지 못했습니다")
    else:
        body_keys = set(re.findall(r"(\w+)\s*:", re.sub(r"\{[^{}]*\}", "{}", m.group(1))))
        fn = m.group(2)
        expected = set(params.get(fn, []))
        if body_keys != expected:
            fails.append(f"{fn}: 화면 키 {sorted(body_keys)} != SQL 인자 {sorted(expected)}")
        print(f"— {fn}: 변수 body {len(body_keys)}개 / SQL 인자 {len(expected)}개")

    # 화면이 조회하는 컬럼
    for m in re.finditer(r'deskGet\("(/rest/v1/(\w+)\?select=([^&"]+))', js):
        path, table, cols = m.group(1), m.group(2), m.group(3)
        if cols.strip() == "*":
            print(f"— {table}: select * (컬럼 검사 생략)")
            continue
        schema = table_columns(sql1, table) | table_columns(sql5, table)
        if not schema:
            fails.append(f"{table}: 스키마에서 CREATE TABLE 을 찾지 못했습니다")
            continue
        want = {c.strip() for c in cols.split(",") if c.strip()}
        missing = want - schema
        if missing:
            fails.append(f"{table} select: 없는 컬럼 {sorted(missing)}")
        print(f"— {table}: select 컬럼 {len(want)}개 확인")

    if fails:
        print("\nFAIL 프런트↔SQL 계약")
        for f in fails:
            print("  ✗ " + f)
        return 1
    print("\nOK 프런트↔SQL 계약 일치")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
