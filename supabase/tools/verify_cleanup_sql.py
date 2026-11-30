#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
정리 SQL(Supabase SQL Editor 호환) 검증 — 로컬 PostgreSQL 16 (스테이징 미접속)

확인하는 것
  1) psql 전용 문법(`\\set`·`:변수`·`\\gexec`·`\\copy`)이 **없다** → SQL Editor 에 그대로 붙여 실행 가능한 표준 SQL
  2) 로컬 PG 에 01 → 02 를 적용하고 합성 데이터를 넣은 뒤,
     · 정상 실행: 대상만 지우고 실제 업무·설정·다른 회차 장부·감사 로그는 그대로(정리 감사 1건만 추가)
     · 가드: 건수 불일치 · 대표가 고친 행 · 이미 삭제된 행 · 다른 출처 · 상한 초과 · 빈 접두사 · mig- 접두사 → **전체 중단**
  3) 미리보기 SQL 이 읽기 전용으로 그대로 실행된다(문법·참조 확인)

사용법
  python3 supabase/tools/verify_cleanup_sql.py
종료코드: 모두 PASS 0, 실패 1, 환경 문제 2.
"""
from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import re
import shutil
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
SUPABASE = ROOT / "supabase"

spec = importlib.util.spec_from_file_location("local_pg_verify", ROOT / "supabase" / "tools" / "local_pg_verify.py")
pg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pg)

CLEANUP = SUPABASE / "proposals" / "cleanup_staging_test_data.sql"
PREVIEW = SUPABASE / "proposals" / "cleanup_staging_test_data_preview.sql"
DB = "cleanup_verify"
OWNER = pg.OWNER
RESULTS: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, detail="") -> None:
    RESULTS.append((name, bool(ok), str(detail)[:500]))
    print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)[:300]) if detail else ""))


def bootstrap_cluster() -> None:
    """local_pg_verify.py 와 같은 1회 부트스트랩(initdb 없이 만든 클러스터 보정) — 멱등."""
    bdb = pg.bootstrap_db()
    pg.psql_raw("create role postgres superuser login createdb createrole", bdb)
    share = pg.share_dir()
    if pg.sql_one("select count(*) from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace "
                  "where n.nspname = 'pg_catalog' and c.relname = 'pg_views'", bdb) == "0":
        pg.psql_file(share / "system_views.sql", bdb, stop=False)
    pg.psql_file(share / "system_functions.sql", bdb, stop=False)
    if pg.sql_one("select count(*) from pg_namespace where nspname = 'information_schema'", bdb) == "0":
        pg.psql_file(share / "information_schema.sql", bdb, stop=False)
    pg.psql_raw("create extension if not exists plpgsql", bdb)
    if pg.sql_one("select count(*) from pg_database where datname = 'template0'", bdb) == "0":
        pg.psql_raw("create database template0 is_template true allow_connections false", bdb)
    if pg.sql_one("select count(*) from pg_database where datname = 'postgres'", bdb) == "0":
        pg.psql_raw("create database postgres", bdb)
    # 새 DB 는 template0 에서 만들어진다 — template0 에 plpgsql 이 없으면 01 의 plpgsql 함수 생성이 실패한다.
    pg.psql_raw("alter database template0 allow_connections true", bdb)
    pg.psql_raw("create extension if not exists plpgsql", "template0")
    pg.psql_raw("alter database template0 allow_connections false", bdb)


def sql(stmt: str) -> str:
    return pg.sql_one(stmt, DB)


def seed() -> None:
    """합성 회차(concdrv-T1) + 보호 대상 + 실제 업무/설정/다른 배치를 넣는다."""
    r = pg.psql_raw(f"""
      insert into public.tasks (owner_id, legacy_id, part_id, title, status, source, user_edited, deleted_at)
      values
        ('{OWNER}', 'concdrv-T1-a', 'CHIEF',  '합성 업무 A', 'open',  'migration', false, null),
        ('{OWNER}', 'concdrv-T1-b', 'BRAND',  '합성 업무 B', 'done',  'migration', false, null),
        ('{OWNER}', 'concdrv-T1-c', 'MEDIA',  '합성 업무 C', 'open',  'web',       false, null),
        ('{OWNER}', 'real-1',       'CHIEF',  '대표 실제 업무', 'open', 'web',      false, null),
        ('{OWNER}', 'concdrv-ED-1',  'LAB', '대표가 고친 합성', 'open', 'migration', true, null),
        ('{OWNER}', 'concdrv-DEL-1', 'LAB', '이미 지운 합성', 'open', 'migration', false, now()),
        ('{OWNER}', 'concdrv-GPT-1', 'LAB', 'GPT 가 만든 합성', 'open', 'gpt',     false, null);

      insert into private.migration_batches (owner_id, batch_id, payload_hash, tasks_in, inserted)
      values ('{OWNER}', 'concdrv-T1-batch1', 'h1', 3, 3),
             ('{OWNER}', 'concdrv-T1-batch2', 'h2', 1, 1),
             ('{OWNER}', 'mig-20261129-real', 'h3', 8, 8);

      insert into public.activity_logs (owner_id, actor, action, entity_type, entity_id, after, channel)
      values ('{OWNER}', 'system', 'import_batch', 'task', 'concdrv-T1-a',
              '{{"batch_id": "concdrv-T1-batch1"}}'::jsonb, 'web'),
             ('{OWNER}', 'ceo', 'task_update', 'task', 'real-1', '{{}}'::jsonb, 'web');

      insert into public.settings (owner_id, key, value) values ('{OWNER}', 'ui.motion', '{{"enabled": true}}'::jsonb)
      on conflict (owner_id, key) do update set value = excluded.value;
    """, DB)
    if r.returncode != 0:
        print("seed 오류:", (r.stderr or "")[-600:])
    r = pg.psql_raw("select count(*) from public.tasks", DB)
    print("seed 업무 수:", r.stdout.strip())


def run_file(text: str, tag: str) -> tuple[int, str, str]:
    p = pathlib.Path(tempfile.mkdtemp()) / f"{tag}.sql"
    p.write_text(text, encoding="utf-8")
    r = pg.psql_file(p, DB, stop=True)
    shutil.rmtree(p.parent, ignore_errors=True)
    return r.returncode, r.stdout, r.stderr


def build(prefix: str, expected: int, delete_logs: bool = False) -> str:
    src = CLEANUP.read_text(encoding="utf-8")
    pat = re.compile(r"values \('[^']*',\s*\d+,\s*(?:true|false)\);")
    if not pat.search(src):
        raise SystemExit("0) 설정 값을 찾지 못했습니다(파일 형식 변경?)")
    return pat.sub(f"values ('{prefix}', {expected}, {'true' if delete_logs else 'false'});", src, count=1)


def stat(name: str) -> int:
    return int(sql(name))


def main() -> int:
    # ---------------------------------------------------------------- 정적 검사
    for f in (CLEANUP, PREVIEW):
        body = f.read_text(encoding="utf-8")
        psql_meta = [ln for ln in body.splitlines() if re.match(r"^\s*\\[a-zA-Z]", ln)]
        psql_vars = re.findall(r":'[A-Za-z_]+'|:\"[A-Za-z_]+\"", body)
        check(f"정적: {f.name} — psql 메타명령 없음", not psql_meta, psql_meta[:3])
        check(f"정적: {f.name} — :변수 치환 없음", not psql_vars, psql_vars[:3])

    if shutil.which("pg_ctl") is None and not (pg.DEFAULT_BIN / "postgres").exists():
        print("로컬 PostgreSQL 바이너리를 찾지 못했습니다(PG_BIN).")
        return 2
    try:
        pg.ensure_cluster()
        pg.start_server()
        bootstrap_cluster()
        pg.prepare_db(DB, with_04=False)
    except SystemExit as e:
        print("환경 준비 실패:", e)
        return 2

    seed()
    base_tasks = stat("select count(*) from public.tasks")
    base_logs = stat("select count(*) from public.activity_logs")
    base_batches = stat("select count(*) from private.migration_batches")
    base_settings = stat("select count(*) from public.settings")
    real_before = sql("select count(*) from public.tasks where legacy_id = 'real-1'")
    check("준비: 실제 업무 존재", int(real_before) >= 1, real_before)

    # ---------------------------------------------------------------- 미리보기(읽기 전용) 실행
    rc, out, err = run_file(PREVIEW.read_text(encoding="utf-8"), "preview")
    check("미리보기 SQL 이 그대로 실행됨(읽기 전용)", rc == 0, err[:300])
    check("미리보기 실행 뒤 데이터 변화 없음", stat("select count(*) from public.tasks") == base_tasks)

    # ---------------------------------------------------------------- 정상 실행
    rc, out, err = run_file(build("concdrv-T1", 3), "ok")
    check("정상: 실행 성공(rollback 기본)", rc == 0, err[:400])
    check("정상: NOTICE — 업무 3건 삭제", "업무 3건" in err or "업무 3건" in out, (err or out)[:300])
    after = out
    check("정상: 사후 대조 — 남은 대상 업무 0", re.search(r"^\s*0\|", after, re.M) is not None
          or "\n0|" in after, after[-400:])
    check("정상: 실제 업무 보존", sql("select count(*) from public.tasks where legacy_id = 'real-1'") == real_before,
          (real_before, sql("select count(*) from public.tasks where legacy_id = 'real-1'")))
    check("정상: 대표가 고친 행·이미 삭제된 행·다른 출처 행 보존",
          sql("select count(*) from public.tasks where legacy_id in ('concdrv-ED-1','concdrv-DEL-1','concdrv-GPT-1')") == "3")
    check("정상: 실제 승인 배치(mig-) 보존", sql("select count(*) from private.migration_batches where batch_id = 'mig-20261129-real'") == "1")
    check("정상: 설정 보존", stat("select count(*) from public.settings") == base_settings)
    check("정상: 감사 로그 보존(기본)", stat("select count(*) from public.activity_logs") >= base_logs)

    # rollback 이므로 실제 데이터는 그대로 — 파일이 rollback 으로 끝나는지 확인
    check("정상: 기본이 rollback(commit 주석)", re.search(r"^rollback;", CLEANUP.read_text(encoding="utf-8"), re.M) is not None
          and re.search(r"^-- commit;", CLEANUP.read_text(encoding="utf-8"), re.M) is not None)
    check("정상: rollback 뒤에는 삭제가 남지 않음", stat("select count(*) from public.tasks") == base_tasks)

    # ---------------------------------------------------------------- 가드
    guards = [
        ("건수 불일치", build("concdrv-T1", 5), "예상"),
        ("빈 접두사", build("", 3), "비었습니다"),
        ("짧은 접두사", build("abc", 1), "너무 짧"),
        ("mig- 접두사(실제 승인 배치)", build("mig-20261129-real", 1), "승인 배치"),
        ("대표가 고친 행 포함", build("concdrv-ED", 1), "보호 행"),
        ("이미 삭제된 행 포함", build("concdrv-DEL", 1), "보호 행"),
        ("다른 출처(gpt) 포함", build("concdrv-GPT", 1), "보호 행"),
    ]
    for label, text, expect in guards:
        rc, out, err = run_file(text, "guard")
        hit = expect in (err + out)
        check(f"가드: {label} → 중단", rc != 0 and hit, (rc, (err or out)[:200]))
        check(f"가드: {label} → 데이터 변화 없음", stat("select count(*) from public.tasks") == base_tasks)

    # 상한(200건 초과)
    pg.psql_raw(f"""insert into public.tasks (owner_id, legacy_id, part_id, title, status, source)
                    select '{OWNER}', 'concdrv-BIG-' || i, 'CHIEF', '대량 합성 ' || i, 'open', 'migration'
                      from generate_series(1, 201) i;""", DB)
    big = stat("select count(*) from public.tasks where legacy_id like 'concdrv-BIG-%'")
    rc, out, err = run_file(build("concdrv-BIG", big), "big")
    check("가드: 상한 200건 초과 → 중단", rc != 0 and "상한" in (err + out), (rc, (err or out)[:200]))

    # 감사 로그 삭제 옵션(명시했을 때만)
    rc, out, err = run_file(build("concdrv-T1", 3, delete_logs=True), "logs")
    check("옵션: delete_audit_logs=true 도 실행됨(명시적)", rc == 0
          and ("감사로그" in (err + out) or "ON" in (err + out)), (err or out)[:200])

    # ---------------------------------------------------------------- 01~04 무변경 확인
    import subprocess
    diff = subprocess.run(["git", "-C", str(ROOT), "diff", "--stat", "--", "supabase/01_schema.sql",
                           "supabase/02_rpc.sql", "supabase/03_verify_security_and_concurrency.sql",
                           "supabase/04_v12_import_concurrency_protection.sql",
                           "supabase/04_v12_import_concurrency_protection_rollback.sql"],
                          capture_output=True, text=True)
    check("01~04 SQL 무변경", diff.stdout.strip() == "", diff.stdout[:300])

    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{len(RESULTS)} PASS ===")
    out_json = pathlib.Path("/workspace/documents/b-office-v1.2-pre-prod-results/cleanup_sql_verify.json")
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(json.dumps([{"name": n, "ok": ok, "detail": d} for n, ok, d in RESULTS],
                                   ensure_ascii=False, indent=2), encoding="utf-8")
    pg.stop_server()
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    raise SystemExit(main())
