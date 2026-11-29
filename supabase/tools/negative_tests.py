#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 정적 검사기 음성 시험 (검출력 확인)

검사기가 **실제로 위반을 잡는지** 확인한다. 좋은 파일에서 0 ERROR 가 나오는 것만으로는
검사기가 동작한다고 말할 수 없으므로, 알려진 위반을 일부러 주입한 사본을 만들어
기대한 규칙이 나오는지 본다.

사용법
  python3 supabase/tools/negative_tests.py

종료 코드: 모든 시험이 기대대로면 0, 아니면 1.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]   # 저장소 루트
CHECKER = ROOT / "supabase" / "tools" / "sql_static_check.py"
FILES = [
    ROOT / "supabase" / "01_schema.sql",
    ROOT / "supabase" / "02_rpc.sql",
    ROOT / "supabase" / "03_verify_security_and_concurrency.sql",
]

WS_MARK = "'[[:space:]]+'"


def run_checker(paths: list[Path]) -> tuple[int, dict]:
    out = Path(tempfile.mkstemp(suffix=".json")[1])
    proc = subprocess.run(
        [sys.executable, str(CHECKER), *[str(p) for p in paths], "--json", str(out)],
        cwd=str(ROOT), capture_output=True, text=True,
    )
    data = json.loads(out.read_text(encoding="utf-8")) if out.exists() else {}
    out.unlink(missing_ok=True)
    return proc.returncode, data


def rules(result: dict) -> list[str]:
    found = []
    for f in result.get("files", []):
        for issue in f.get("errors", []):
            found.append(issue.get("check", ""))
    return found


def case_baseline() -> tuple[bool, str]:
    code, data = run_checker(FILES)
    got = rules(data)
    ok = code == 0 and not got
    return ok, f"기준 파일 ERROR {len(got)}건 (기대 0)"


def case_replace_arity(tmp: Path) -> tuple[bool, str]:
    """4인자 replace(정규식 플래그) 를 다시 넣으면 replace_arity 로 잡아야 한다."""
    bad = tmp / "01_schema_bad_replace.sql"
    text = FILES[0].read_text(encoding="utf-8")
    # '[[:space:]]+' 인자를 가진 호출을 찾아, 바로 앞의 함수 이름만 replace 로 되돌린다.
    pos = text.find(WS_MARK)
    if pos < 0:
        raise SystemExit("음성 시험 준비 실패: 공백 정규화 인자를 찾을 수 없음")
    call = text.rfind("pg_catalog.regexp_replace(", 0, pos)
    if call < 0 or pos - call > 600:
        raise SystemExit("음성 시험 준비 실패: 공백 정규화 호출을 찾을 수 없음")
    text = text[:call] + "pg_catalog.replace(" + text[call + len("pg_catalog.regexp_replace("):]
    bad.write_text(text, encoding="utf-8")
    code, data = run_checker([bad] + FILES[1:])
    got = rules(data)
    ok = code == 1 and "replace_arity" in got
    return ok, f"exit={code}, rules={sorted(set(got))} (기대 replace_arity)"


def case_char_concat(tmp: Path) -> tuple[bool, str]:
    """\"char\" 컬럼을 ::text 없이 || 로 이으면 char_concat 으로 잡아야 한다."""
    bad = tmp / "03_verify_bad_charcat.sql"
    text = FILES[2].read_text(encoding="utf-8")
    old = "d.defaclobjtype::text || ':'"
    if old not in text:
        raise SystemExit(f"음성 시험 준비 실패: {old!r} 없음")
    bad.write_text(text.replace(old, "d.defaclobjtype || ':'", 1), encoding="utf-8")
    code, data = run_checker([FILES[0], FILES[1], bad])
    got = rules(data)
    ok = code == 1 and "char_concat" in got
    return ok, f"exit={code}, rules={sorted(set(got))} (기대 char_concat)"


def main() -> int:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        cases = [
            ("기준 파일 무결성", case_baseline),
            ("4인자 replace 검출", lambda: case_replace_arity(tmp)),
            ('"char" || 연결 검출', lambda: case_char_concat(tmp)),
        ]
        all_ok = True
        for name, fn in cases:
            ok, detail = fn()
            all_ok = all_ok and ok
            print(f"[{'PASS' if ok else 'FAIL'}] {name} — {detail}")
        print("총계:", "전부 통과" if all_ok else "실패 있음")
        return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
