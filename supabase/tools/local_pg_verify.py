#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
04(H1~H4) 로컬 PostgreSQL 검증 하네스 — **스테이징/운영이 아니다**

목적
  실제 PostgreSQL 16 서버에서 01 → 02 → 04 를 적용하고, H1~H4 가 실제로 동작하는지 확인한다.
  정적 검사(문법)와 모의 대역(mock_supabase.py)만으로는 확인할 수 없는 것들 —
    · 동시 INSERT 경쟁(unique_violation)이 서버 오류가 아니라 충돌로 돌아오는지
    · expected_version > 0 인데 행이 없을 때 만들지 않는지
    · version 없는 payload 가 거부되는지(H3), replay 는 그대로인지
    · 04/롤백이 단일 트랜잭션으로 원자적인지(H4)
  — 를 실제 트랜잭션·실제 동시 세션으로 검증한다.

전제
  · PostgreSQL 서버 바이너리가 필요하다. 기본값은 이 작업 환경의 pgserver 번들(16.2)이다.
      PG_BIN=/path/to/bin python3 supabase/tools/local_pg_verify.py
  · 컨테이너에 /etc/passwd 가 없어 initdb 를 쓸 수 없으므로, 부트스트랩 모드로 클러스터를 직접 만든다
    (postgres --boot + system_views/information_schema). 이 과정은 전부 로컬 데이터 디렉터리 안에서만 일어난다.
  · Supabase 가 제공하는 최소 환경(역할 anon/authenticated/service_role, auth 스키마·auth.uid())을 흉내 낸다.
    스테이징의 RLS·Auth 동작을 대신 검증하는 것이 아니다.

사용법
  python3 supabase/tools/local_pg_verify.py             # 전체 검증(요약 + JSON)
  python3 supabase/tools/local_pg_verify.py --keep      # 서버를 켜 둔 채 종료(디버깅)
  python3 supabase/tools/local_pg_verify.py --json out.json

종료코드: 모든 검사 PASS 면 0, 하나라도 FAIL 이면 1, 환경 문제로 실행 불가면 2.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]          # repo root (work/b-office-deploy)
SUPABASE = ROOT / "supabase"
DEFAULT_BIN = pathlib.Path(
    "/workspace/.local/lib/python3.12/site-packages/pgserver/pginstall/bin")
DEFAULT_SHARE = DEFAULT_BIN.parent / "share" / "postgresql"
DATADIR = ROOT / ".tmp" / "pgverify"
PORT = int(os.environ.get("PGVERIFY_PORT", "55440"))
OWNER = "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa"

# genbki.pl 이 빌드 시 치환하는 C 매크로 — 이 환경의 postgres.bki 는 치환 전 상태로 들어 있다.
BKI_SUBS = [
    (r"\bNAMEDATALEN\b", "64"),
    (r"\bFLOAT8PASSBYVAL\b", "t"),
    (r"\bSIZEOF_POINTER\b", "8"),
    (r"\bALIGNOF_POINTER\b", "8"),
    (r"\bENCODING\b", "6"),            # PG_UTF8
    (r"\bLOCALE_PROVIDER\b", "c"),
    (r"\bLC_COLLATE\b", "C"),
    (r"\bLC_CTYPE\b", "C"),
    (r"\bICU_RULES\b", "_null_"),
    (r"\bICU_LOCALE\b", "_null_"),
]

SCAFFOLD = """-- 로컬 검증용 Supabase 최소 환경(스테이징 아님)
create schema if not exists auth;

create table if not exists auth.users (
  id uuid primary key,
  email text,
  email_confirmed_at timestamptz,
  created_at timestamptz not null default now()
);

create or replace function auth.uid() returns uuid
language sql stable
as $$
  select coalesce(
           nullif(current_setting('request.jwt.claim.sub', true), ''),
           (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')
         )::uuid
$$;

create or replace function auth.role() returns text
language sql stable
as $$
  select coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), 'authenticated')
$$;

grant usage on schema auth to anon, authenticated, service_role;
grant select on auth.users to authenticated, service_role;
grant execute on function auth.uid() to anon, authenticated, service_role;
grant execute on function auth.role() to anon, authenticated, service_role;
"""


# ---------------------------------------------------------------------------
# PostgreSQL 기동/정지 (부트스트랩 포함)
# ---------------------------------------------------------------------------
def bin_dir() -> pathlib.Path:
    p = pathlib.Path(os.environ.get("PG_BIN", str(DEFAULT_BIN)))
    if not (p / "postgres").exists():
        raise SystemExit(f"postgres 바이너리를 찾지 못했습니다: {p} (PG_BIN 으로 지정하세요)")
    return p


def share_dir() -> pathlib.Path:
    p = pathlib.Path(os.environ.get("PG_SHARE", str(DEFAULT_SHARE)))
    if not (p / "postgres.bki").exists():
        raise SystemExit(f"share 파일을 찾지 못했습니다: {p} (PG_SHARE 로 지정하세요)")
    return p


def run(cmd: list[str] | str, **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, shell=isinstance(cmd, str), capture_output=True, text=True, **kw)


def ensure_cluster() -> None:
    b = bin_dir()
    s = share_dir()
    if (DATADIR / "PG_VERSION").exists() and (DATADIR / "global" / "pg_control").exists():
        return
    if DATADIR.exists():
        shutil.rmtree(DATADIR)
    DATADIR.mkdir(parents=True, mode=0o700)
    for d in ["pg_wal", "pg_xact", "pg_commit_ts", "pg_multixact/members", "pg_multixact/offsets",
              "pg_tblspc", "pg_twophase", "pg_notify", "pg_stat", "pg_stat_tmp", "pg_replslot",
              "pg_snapshots", "pg_serial", "pg_logical/snapshots", "pg_logical/mappings",
              "pg_subtrans", "global", "base"]:
        (DATADIR / d).mkdir(parents=True, exist_ok=True)
    (DATADIR / "PG_VERSION").write_text("16\n")
    (DATADIR / "postgresql.conf").write_text(
        f"port = {PORT}\n"
        f"unix_socket_directories = '{DATADIR}'\n"
        "listen_addresses = ''\n"
        "max_connections = 40\n"
        "shared_buffers = 64MB\n"
        "fsync = on\n"
        "synchronous_commit = on\n"
        "log_checkpoints = false\n"
        "wal_level = minimal\n"
        "max_wal_senders = 0\n"
        "lc_messages = 'C'\n"
        "log_min_messages = warning\n")
    (DATADIR / "pg_hba.conf").write_text("local all all trust\n")
    (DATADIR / "pg_ident.conf").write_text("")

    bki = (s / "postgres.bki").read_text()
    for pat, val in BKI_SUBS:
        bki = re.sub(pat, val, bki)
    proc = subprocess.run(
        [str(b / "postgres"), "--boot", "-F", "-D", str(DATADIR)],
        input=bki, text=True, capture_output=True,
        env={**os.environ, "LC_ALL": "C", "LANG": "C"})
    if proc.returncode != 0 or "FATAL" in proc.stderr:
        raise SystemExit(f"bootstrap 실패:\n{proc.stdout[-2000:]}\n{proc.stderr[-2000:]}")

    # initdb 가 만드는 DB 디렉터리 표식
    (DATADIR / "base" / "1" / "PG_VERSION").write_text("16\n")


def start_server() -> None:
    b = bin_dir()
    # 이전 실행이 남긴 postmaster.pid 정리
    pid = DATADIR / "postmaster.pid"
    if pid.exists():
        run([str(b / "pg_ctl"), "-D", str(DATADIR), "-m", "immediate", "stop"])
        pid.unlink(missing_ok=True)
    r = run([str(b / "pg_ctl"), "-D", str(DATADIR), "-l", str(DATADIR / "server.log"),
             "-w", "-t", "20", "start"])
    if r.returncode != 0:
        log = (DATADIR / "server.log").read_text()[-3000:] if (DATADIR / "server.log").exists() else ""
        raise SystemExit(f"서버 기동 실패:\n{r.stdout}\n{r.stderr}\n{log}")
    psql_raw("select 1", bootstrap_db())   # 접속 확인


def bootstrap_db() -> str:
    """아직 postgres DB 가 없을 수 있으므로 template1 로 붙는다."""
    r = psql_raw("select 1", "postgres")
    return "postgres" if r.returncode == 0 else "template1"


def stop_server() -> None:
    run([str(bin_dir() / "pg_ctl"), "-D", str(DATADIR), "-m", "fast", "stop"])


def psql_raw(sql: str, db: str = "postgres", stop_on_error: bool = False) -> subprocess.CompletedProcess:
    cmd = [str(bin_dir() / "psql"), "-h", str(DATADIR), "-p", str(PORT), "-U", "POSTGRES",
           "-d", db, "-v", "ON_ERROR_STOP=" + ("1" if stop_on_error else "0"), "-q", "-tA", "-c", sql]
    return run(cmd, env={**os.environ, "LC_ALL": "C", "LANG": "C"})


def psql_file(path: pathlib.Path, db: str, stop: bool = True) -> subprocess.CompletedProcess:
    cmd = [str(bin_dir() / "psql"), "-h", str(DATADIR), "-p", str(PORT), "-U", "POSTGRES",
           "-d", db, "-v", "ON_ERROR_STOP=" + ("1" if stop else "0"), "-q", "-tA", "-f", str(path)]
    return run(cmd, env={**os.environ, "LC_ALL": "C", "LANG": "C"})


def sql_one(sql: str, db: str) -> str:
    r = psql_raw(sql, db)
    if r.returncode != 0:
        raise RuntimeError(f"SQL 실패: {sql}\n{r.stderr}")
    return r.stdout.strip()


def as_owner(stmt: str) -> str:
    """대표(authenticated) 세션으로 실행하는 문장 묶음."""
    claims = json.dumps({"sub": OWNER, "role": "authenticated"})
    return (f"set role authenticated; set request.jwt.claims = '{claims}';\n" + stmt)


def owner_json(expr: str, db: str) -> tuple[bool, object, str]:
    """owner 세션에서 jsonb 식 1개를 실행한다. (성공?, 값, 오류메시지)"""
    stmt = as_owner(f"select {expr};")
    r = psql_raw(stmt, db)
    if r.returncode != 0 or "ERROR" in r.stderr:
        return False, None, (r.stderr or r.stdout).strip()
    try:
        return True, json.loads(r.stdout.strip()), ""
    except Exception:
        return True, r.stdout.strip(), ""


def owner_exec(stmt: str, db: str) -> tuple[bool, str]:
    r = psql_raw(as_owner(stmt), db)
    ok = r.returncode == 0 and "ERROR" not in r.stderr
    return ok, (r.stderr or r.stdout).strip()


# ---------------------------------------------------------------------------
# DB 준비
# ---------------------------------------------------------------------------
def prepare_db(db: str, with_04: bool = False, import_sql: pathlib.Path | None = None) -> None:
    psql_raw(f"drop database if exists {db}", "postgres")
    r = psql_raw(f"create database {db} template template0", "postgres")
    if r.returncode != 0:
        # template0 이 없는 최초 1회는 template1 로 만든다
        psql_raw(f"create database {db}", "postgres")
    # 역할은 클러스터 전역이다 — 이미 있으면 오류는 무시한다(CREATE ROLE 은 DO 블록 안에서 실행할 수 없다).
    psql_raw("create role anon nologin; create role authenticated nologin; create role service_role nologin;", db)
    psql_raw("grant usage on schema public to anon, authenticated, service_role;", db)
    sc = DATADIR / "scaffold.sql"
    sc.write_text(SCAFFOLD)
    r = psql_file(sc, db)
    if r.returncode != 0:
        raise RuntimeError(f"scaffold 실패: {r.stderr}")
    psql_raw(f"insert into auth.users(id,email,email_confirmed_at) values "
             f"('{OWNER}','verify-owner@example.com',now())", db)

    src = (SUPABASE / "01_schema.sql").read_text()
    src = re.sub(r"c_owner text := '[^']*';", f"c_owner text := '{OWNER}';", src, count=1)
    one = DATADIR / "01_applied.sql"
    one.write_text(src)
    r = psql_file(one, db)
    if r.returncode != 0:
        raise RuntimeError(f"01 적용 실패: {r.stderr[-2000:]}")
    r = psql_file(SUPABASE / "02_rpc.sql", db)
    if r.returncode != 0:
        raise RuntimeError(f"02 적용 실패: {r.stderr[-2000:]}")
    if with_04:
        r = psql_file(import_sql or (SUPABASE / "04_v12_import_concurrency_protection.sql"), db)
        if r.returncode != 0:
            raise RuntimeError(f"04 적용 실패: {r.stderr[-2000:]}")


# ---------------------------------------------------------------------------
# 검사
# ---------------------------------------------------------------------------
class Report:
    def __init__(self) -> None:
        self.rows: list[dict] = []

    def check(self, cid: str, name: str, ok: bool, detail="") -> None:
        self.rows.append({"id": cid, "name": name, "ok": bool(ok),
                          "detail": (detail if isinstance(detail, str) else json.dumps(detail,
                                                                                      ensure_ascii=False))[:900]})
        print(("PASS " if ok else "FAIL ") + cid + " " + name + ("" if ok else "  ← " + str(detail)[:400]))

    def summary(self) -> dict:
        n = len(self.rows)
        p = sum(1 for r in self.rows if r["ok"])
        return {"total": n, "pass": p, "fail": n - p}


def import_payload(db: str, batch: str, payload: dict) -> tuple[bool, object, str]:
    body = json.dumps(payload, ensure_ascii=False).replace("'", "''")
    return owner_json(f"public.import_local_backup('{batch}', '{body}'::jsonb)", db)


def setting_row(db: str, key: str) -> dict:
    out = sql_one(f"select coalesce(jsonb_agg(to_jsonb(s) - 'owner_id'), '[]'::jsonb) "
                  f"from public.settings s where s.key = '{key}'", db)
    arr = json.loads(out or "[]")
    return arr[0] if arr else {}


def task_row(db: str, legacy: str) -> dict:
    out = sql_one(f"select coalesce(jsonb_agg(jsonb_build_object("
                  f"'id', t.id, 'title', t.title, 'version', t.version, 'deleted_at', t.deleted_at)), '[]'::jsonb) "
                  f"from public.tasks t where t.legacy_id = '{legacy}'", db)
    arr = json.loads(out or "[]")
    return arr[0] if arr else {}


def run_checks(rep: Report) -> None:
    # ---------- H3: 필수 version -------------------------------------------
    db = "h3"
    prepare_db(db, with_04=True)

    ok, val, err = import_payload(db, "h3-a", {"schema_version": 1, "tasks": [
        {"legacy_id": "h3-a", "part_id": "CHIEF", "title": "version 없음", "status": "open", "metadata": {}}]})
    rep.check("H3-1", "tasks[].expected_version 누락 → 거부(필수 version)", (not ok)
              and "expected_version 필수" in err, err)
    rep.check("H3-2", "거부된 payload 는 아무것도 쓰지 않음(업무 0·배치 0)",
              task_row(db, "h3-a") == {} and
              sql_one("select count(*) from private.migration_batches where batch_id like 'h3-a%'", db) == "0")

    ok, val, err = import_payload(db, "h3-b", {"schema_version": 1, "tasks": [
        {"legacy_id": "h3-b", "part_id": "CHIEF", "title": "설정 version 없음", "status": "open",
         "expected_version": 0, "metadata": {}}], "memos": {"CHIEF": "메모"}})
    rep.check("H3-3", "setting_versions 누락 → 거부(22023)", (not ok) and "setting_versions" in err, err)

    ok, val, err = import_payload(db, "h3-c", {"schema_version": 1,
                                               "memos": {"CHIEF": "메모"}, "setting_versions": {"memo.CHIEF": -1}})
    rep.check("H3-4", "setting_versions 음수 → 거부", (not ok) and "0 이상" in err, err)

    ok, val, err = import_payload(db, "h3-d", {"schema_version": 1, "tasks": [
        {"legacy_id": "h3-d", "part_id": "CHIEF", "title": "정상", "status": "open",
         "expected_version": 0, "metadata": {}}], "memos": {"CHIEF": "메모"}, "setting_versions": {"memo.CHIEF": 0}})
    rep.check("H3-5", "version 포함 payload 는 적용", ok and isinstance(val, dict) and val.get("inserted") == 1,
              err or val)
    ok2, val2, err2 = import_payload(db, "h3-d", {"schema_version": 1, "tasks": [
        {"legacy_id": "h3-d", "part_id": "CHIEF", "title": "정상", "status": "open",
         "expected_version": 0, "metadata": {}}], "memos": {"CHIEF": "메모"}, "setting_versions": {"memo.CHIEF": 0}})
    rep.check("H3-6", "같은 배치·같은 payload 재실행 = replay(쓰기 0)",
              ok2 and isinstance(val2, dict) and val2.get("replayed") is True and val2.get("inserted") == 0,
              val2 if not ok2 else val2)

    # 04 적용 전에 이미 적용된 배치(예전 payload)의 replay 는 그대로 동작해야 한다
    db2 = "h3legacy"
    prepare_db(db2, with_04=False)
    legacy_payload = {"schema_version": 1, "tasks": [
        {"legacy_id": "h3-legacy", "part_id": "CHIEF", "title": "예전 payload", "status": "open", "metadata": {}}]}
    okL, valL, errL = import_payload(db2, "h3-legacy-1", legacy_payload)
    rep.check("H3-7", "[04 이전] 02 규칙으로 적용(대조군)", okL and isinstance(valL, dict) and valL.get("inserted") == 1,
              errL or valL)
    r = psql_file(SUPABASE / "04_v12_import_concurrency_protection.sql", db2)
    rep.check("H4-1", "04 를 02 위에 적용(자기점검 통과)", r.returncode == 0 and "h_self_check: ok" in r.stderr,
              (r.stderr or "")[-400:])
    okR, valR, errR = import_payload(db2, "h3-legacy-1", legacy_payload)
    rep.check("H3-8", "04 적용 뒤에도 예전 payload 의 replay 는 그대로(멱등)",
              okR and isinstance(valR, dict) and valR.get("replayed") is True, errR or valR)
    okN, valN, errN = import_payload(db2, "h3-legacy-2", legacy_payload)
    rep.check("H3-9", "04 적용 뒤 같은 예전 payload 라도 새 배치는 거부", (not okN) and "expected_version" in errN, errN)

    # ---------- H1: 설정 ----------------------------------------------------
    db = "h1"
    prepare_db(db, with_04=True)

    ok, val, err = import_payload(db, "h1-a", {"schema_version": 1, "links": {"chatgpt": "https://a.example"},
                                               "setting_versions": {"links.chatgpt": 0}})
    rep.check("H1-1", "신규 설정 expected_version=0 → 생성", ok and isinstance(val, dict)
              and val.get("settings_written") == 1, err or val)
    row = setting_row(db, "links.chatgpt")
    rep.check("H1-2", "생성된 값·version", row.get("value", {}).get("url") == "https://a.example"
              and row.get("version") == 1, row)

    ok, val, err = import_payload(db, "h1-b", {"schema_version": 1, "links": {"chatgpt": "https://b.example"},
                                               "setting_versions": {"links.chatgpt": 0}})
    conf = (val or {}).get("conflicts") or [] if isinstance(val, dict) else []
    rep.check("H1-3", "같은 설정을 다시 0(신규)으로 → 충돌(덮지 않음)", ok and isinstance(val, dict)
              and val.get("version_conflict") == 1 and conf
              and conf[0].get("type") == "setting" and conf[0].get("reason") == "new_row_exists",
              err or val)
    rep.check("H1-4", "충돌 시 서버 값 보존", setting_row(db, "links.chatgpt").get("value", {}).get("url")
              == "https://a.example", setting_row(db, "links.chatgpt"))

    ok, val, err = import_payload(db, "h1-c", {"schema_version": 1, "links": {"chatgpt": "https://c.example"},
                                               "setting_versions": {"links.chatgpt": 5}})
    conf = (val or {}).get("conflicts") or [] if isinstance(val, dict) else []
    rep.check("H1-5", "version 불일치 → 충돌(version_mismatch)", ok and conf
              and conf[0].get("reason") == "version_mismatch" and conf[0].get("server_version") == 1,
              err or val)

    ok, val, err = import_payload(db, "h1-d", {"schema_version": 1, "links": {"hixfield": "https://d.example"},
                                               "setting_versions": {"links.hixfield": 3}})
    conf = (val or {}).get("conflicts") or [] if isinstance(val, dict) else []
    rep.check("H1-6", "expected_version>0 인데 행 없음 → 만들지 않고 충돌(row_missing)",
              ok and conf and conf[0].get("reason") == "row_missing"
              and conf[0].get("server_version") is None and setting_row(db, "links.hixfield") == {},
              err or val)

    # --- H1 동시 생성 경쟁(실제 두 세션) ---
    key = "links.hixfield"   # H1-6 에서 row_missing 으로 끝나 아직 행이 없다
    a_sql = DATADIR / "h1_race_a.sql"
    a_sql.write_text(
        "begin;\n"
        f"insert into public.settings (owner_id, key, value) values ('{OWNER}','{key}','{{\"url\":\"https://other.example\"}}'::jsonb);\n"
        "select pg_sleep(2.5);\ncommit;\n")
    b_sql = DATADIR / "h1_race_b.sql"
    b_sql.write_text(as_owner(
        "select public.import_local_backup('h1-race', "
        "'{\"schema_version\":1,\"links\":{\"hixfield\":\"https://b.example\"},"
        "\"setting_versions\":{\"links.hixfield\":0}}'::jsonb);\n"))
    pa = subprocess.Popen([str(bin_dir() / "psql"), "-h", str(DATADIR), "-p", str(PORT), "-U", "POSTGRES",
                           "-d", db, "-q", "-f", str(a_sql)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(0.6)
    rb = psql_file(b_sql, db)
    pa.wait(timeout=30)
    txt = (rb.stdout or "") + (rb.stderr or "")
    rep.check("H1-7", "동시 신규 설정 생성 → 서버 오류(unique_violation) 아닌 충돌",
              rb.returncode == 0 and "duplicate key" not in txt and "23505" not in txt, txt[-500:])
    try:
        out = json.loads(rb.stdout.strip().splitlines()[-1]) if rb.stdout.strip() else {}
    except Exception:
        out = {}
    conf = out.get("conflicts") or []
    rep.check("H1-8", "경쟁에서 이긴 설정 보존 + 근거 반환",
              bool(conf) and conf[0].get("type") == "setting" and conf[0].get("server_version") == 1
              and setting_row(db, key).get("value", {}).get("url") == "https://other.example",
              {"conflicts": conf, "row": setting_row(db, key)})

    # ---------- H2: 업무 ----------------------------------------------------
    db = "h2"
    prepare_db(db, with_04=True)

    ok, val, err = import_payload(db, "h2-a", {"schema_version": 1, "tasks": [
        {"legacy_id": "h2-a", "part_id": "CHIEF", "title": "신규", "status": "open",
         "expected_version": 0, "metadata": {}}]})
    rep.check("H2-1", "신규 업무 expected_version=0 → 생성", ok and isinstance(val, dict)
              and val.get("inserted") == 1, err or val)

    ok, val, err = import_payload(db, "h2-b", {"schema_version": 1, "tasks": [
        {"legacy_id": "h2-a", "part_id": "CHIEF", "title": "다른 기기 값", "status": "open",
         "expected_version": 0, "metadata": {}}]})
    conf = (val or {}).get("conflicts") or [] if isinstance(val, dict) else []
    rep.check("H2-2", "0(신규)인데 행이 이미 있음 → 충돌(new_row_exists)",
              ok and conf and conf[0].get("reason") == "new_row_exists"
              and val.get("version_conflict") == 1, err or val)

    ok, val, err = import_payload(db, "h2-c", {"schema_version": 1, "tasks": [
        {"legacy_id": "h2-a", "part_id": "CHIEF", "title": "승인 뒤 바뀐 값", "status": "open",
         "expected_version": 9, "metadata": {}}]})
    conf = (val or {}).get("conflicts") or [] if isinstance(val, dict) else []
    rep.check("H2-3", "version 불일치 → 충돌(version_mismatch) · 행 보존",
              ok and conf and conf[0].get("reason") == "version_mismatch"
              and conf[0].get("server_version") == 1 and task_row(db, "h2-a").get("title") == "신규",
              err or val)

    ok, val, err = import_payload(db, "h2-d", {"schema_version": 1, "tasks": [
        {"legacy_id": "h2-missing", "part_id": "CHIEF", "title": "있었는데 사라짐", "status": "open",
         "expected_version": 4, "metadata": {}}]})
    conf = (val or {}).get("conflicts") or [] if isinstance(val, dict) else []
    rep.check("H2-4", "expected_version>0 인데 행 없음 → 만들지 않고 충돌(row_missing)",
              ok and conf and conf[0].get("reason") == "row_missing" and task_row(db, "h2-missing") == {},
              err or val)

    # 삭제된 업무는 되살리지 않는다(유지)
    okE, _ = owner_exec(
        "select public.delete_task((select id from public.tasks where legacy_id='h2-a'), 1);", db)
    ok, val, err = import_payload(db, "h2-e", {"schema_version": 1, "tasks": [
        {"legacy_id": "h2-a", "part_id": "CHIEF", "title": "되살리기 시도", "status": "open",
         "expected_version": 1, "metadata": {}}]})
    rep.check("H2-5", "삭제된 업무는 자동 복원하지 않음(skipped_deleted)",
              okE and ok and isinstance(val, dict) and val.get("skipped_deleted") == 1,
              err or val)

    # --- H2 동시 생성 경쟁 ---
    legacy = "h2-race"
    a_sql = DATADIR / "h2_race_a.sql"
    a_sql.write_text(
        "begin;\n"
        f"insert into public.tasks (owner_id, legacy_id, part_id, title, status, source, metadata) "
        f"values ('{OWNER}','{legacy}','CHIEF','다른 기기가 먼저 만든 값','open','migration','{{}}'::jsonb);\n"
        "select pg_sleep(2.5);\ncommit;\n")
    b_sql = DATADIR / "h2_race_b.sql"
    b_sql.write_text(as_owner(
        "select public.import_local_backup('h2-race', "
        "'{\"schema_version\":1,\"tasks\":[{\"legacy_id\":\"h2-race\",\"part_id\":\"CHIEF\","
        "\"title\":\"이번 배치 값\",\"status\":\"open\",\"expected_version\":0,\"metadata\":{}}]}'::jsonb);\n"))
    pa = subprocess.Popen([str(bin_dir() / "psql"), "-h", str(DATADIR), "-p", str(PORT), "-U", "POSTGRES",
                           "-d", db, "-q", "-f", str(a_sql)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    time.sleep(0.6)
    rb = psql_file(b_sql, db)
    pa.wait(timeout=30)
    txt = (rb.stdout or "") + (rb.stderr or "")
    rep.check("H2-6", "동시 신규 업무 생성 → 서버 오류 아닌 충돌",
              rb.returncode == 0 and "duplicate key" not in txt and "23505" not in txt, txt[-600:])
    try:
        out = json.loads(rb.stdout.strip().splitlines()[-1]) if rb.stdout.strip() else {}
    except Exception:
        out = {}
    conf = out.get("conflicts") or []
    rep.check("H2-7", "conflicts[] 에 승자 id·양쪽 version·reason(concurrent_create)",
              bool(conf) and conf[0].get("reason") == "concurrent_create"
              and conf[0].get("legacy_id") == legacy and conf[0].get("id")
              and conf[0].get("expected_version") == 0 and conf[0].get("server_version") == 1,
              {"conflicts": conf})
    rep.check("H2-8", "version_conflict·conflict 카운터 함께 반환",
              out.get("version_conflict") == 1 and out.get("conflict") == 1, out)
    rep.check("H2-9", "승자 행 보존(제목·version)", task_row(db, legacy).get("title") == "다른 기기가 먼저 만든 값"
              and task_row(db, legacy).get("version") == 1, task_row(db, legacy))

    # ---------- H4: 원자성 ---------------------------------------------------
    db = "h4"
    prepare_db(db, with_04=False)
    before = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)

    text = (SUPABASE / "04_v12_import_concurrency_protection.sql").read_text()
    broken = text.replace(
        "\ncommit;\n",
        "\n-- 강제 실패 주입(자기점검 뒤): 부분 설치가 남지 않아야 한다\n"
        "do $$ begin raise exception 'h4_forced_failure'; end $$;\ncommit;\n")
    f = DATADIR / "04_broken.sql"
    f.write_text(broken)
    r = psql_file(f, db)
    after = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    rep.check("H4-2", "자기점검/실행 실패 시 부분 설치 없음(함수 정의 불변)",
              r.returncode != 0 and before == after, {"rc": r.returncode, "before": before, "after": after,
                                                      "err": (r.stderr or "")[-300:]})

    # 정상 적용 → verify → 롤백
    r = psql_file(SUPABASE / "04_v12_import_concurrency_protection.sql", db)
    applied = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    rep.check("H4-3", "정상 적용 시 함수 정의 변경", r.returncode == 0 and applied != before,
              {"rc": r.returncode, "err": (r.stderr or "")[-300:]})

    fp_before = sql_one("select md5(coalesce((select jsonb_agg(to_jsonb(t) order by t.id)::text from public.tasks t),'[]') "
                        "|| coalesce((select jsonb_agg(to_jsonb(s) order by s.id)::text from public.settings s),'[]'))", db)
    r = psql_file(SUPABASE / "04_v12_import_concurrency_protection_verify.sql", db)
    fp_after = sql_one("select md5(coalesce((select jsonb_agg(to_jsonb(t) order by t.id)::text from public.tasks t),'[]') "
                       "|| coalesce((select jsonb_agg(to_jsonb(s) order by s.id)::text from public.settings s),'[]'))", db)
    rep.check("H4-4", "verify(읽기 전용) 실행 — STATE=APPLIED, 데이터 불변",
              r.returncode == 0 and "APPLIED" in r.stdout and fp_before == fp_after,
              {"out": r.stdout[-400:], "err": (r.stderr or "")[-300:]})

    r = psql_file(SUPABASE / "04_v12_import_concurrency_protection_rollback.sql", db)
    rb_ok = sql_one("select case when to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') is null "
                    "then 'gone' else 'exists' end", db)
    restored = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    rep.check("H4-5", "롤백 → 02 정의·권한 복원, 헬퍼 제거, 데이터 불변",
              r.returncode == 0 and rb_ok == "gone" and restored == before and fp_before == fp_after,
              {"rc": r.returncode, "helper": rb_ok, "restored": restored, "err": (r.stderr or "")[-300:]})

    r = psql_file(SUPABASE / "04_v12_import_concurrency_protection_verify.sql", db)
    rep.check("H4-6", "롤백 뒤 verify — STATE=ROLLED_BACK", r.returncode == 0 and "ROLLED_BACK" in r.stdout,
              r.stdout[-300:])

    # 재실행 안전(멱등): 04 두 번, 롤백 두 번
    r1 = psql_file(SUPABASE / "04_v12_import_concurrency_protection.sql", db)
    md5_a = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    r2 = psql_file(SUPABASE / "04_v12_import_concurrency_protection.sql", db)
    md5_b = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    rep.check("H4-8", "04 재적용 멱등(두 번 적용해도 정의 동일)",
              r1.returncode == 0 and r2.returncode == 0 and md5_a == md5_b,
              {"rc": [r1.returncode, r2.returncode], "same": md5_a == md5_b})

    rb1 = psql_file(SUPABASE / "04_v12_import_concurrency_protection_rollback.sql", db)
    rb2 = psql_file(SUPABASE / "04_v12_import_concurrency_protection_rollback.sql", db)
    rep.check("H4-9", "롤백 재실행 멱등(두 번 모두 성공)",
              rb1.returncode == 0 and rb2.returncode == 0
              and "h_rollback_check: ok" in (rb1.stderr or "") and "h_rollback_check: ok" in (rb2.stderr or ""),
              {"rc": [rb1.returncode, rb2.returncode]})

    # 롤백 자체의 원자성: 실패를 주입하면 아무것도 바뀌지 않는다(04 적용 상태 유지)
    r = psql_file(SUPABASE / "04_v12_import_concurrency_protection.sql", db)
    md5_04 = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    rbt = (SUPABASE / "04_v12_import_concurrency_protection_rollback.sql").read_text()
    f = DATADIR / "rollback_broken.sql"
    f.write_text(rbt.replace("\ncommit;\n", "\ndo $$ begin raise exception 'h4_rb_forced'; end $$;\ncommit;\n"))
    r = psql_file(f, db)
    still = sql_one("select case when to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') "
                    "is not null then 'exists' else 'gone' end", db)
    md5_after = sql_one("select md5(pg_get_functiondef('public.import_local_backup(text,jsonb)'::regprocedure))", db)
    rep.check("H4-7", "롤백 실패 주입 시 아무것도 되돌리지 않음(원자성)",
              r.returncode != 0 and still == "exists" and md5_after == md5_04,
              {"rc": r.returncode, "helper": still})


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--json", default="")
    args = ap.parse_args(argv)

    if not shutil.which(str(bin_dir() / "postgres")):
        print("postgres 바이너리 없음", file=sys.stderr)
        return 2
    DATADIR.parent.mkdir(parents=True, exist_ok=True)
    ensure_cluster()
    start_server()
    rep = Report()
    try:
        # 부트스트랩 직후 1회: postgres 롤 + 시스템 뷰 + postgres/template0 DB
        bdb = bootstrap_db()
        # 01 은 `alter default privileges for role postgres` 를 쓰므로 Supabase 와 같은 이름의 롤이 필요하다.
        psql_raw("create role postgres superuser login createdb createrole", bdb)
        s = share_dir()
        has_views = sql_one(
            "select count(*) from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace "
            "where n.nspname = 'pg_catalog' and c.relname = 'pg_views'", bdb)
        if has_views == "0":
            psql_file(s / "system_views.sql", bdb, stop=False)
        # 부트스트랩 bki 의 prosrc 자리표시자('see system_functions.sql')를 실제 본문으로 바꾼다.
        # (이걸 하지 않으면 xpath 같은 SQL 함수가 인라인될 때 문법 오류가 난다)
        psql_file(s / "system_functions.sql", bdb, stop=False)
        if sql_one("select count(*) from pg_namespace where nspname = 'information_schema'", bdb) == "0":
            psql_file(s / "information_schema.sql", bdb, stop=False)
        psql_raw("create extension if not exists plpgsql", bdb)
        if sql_one("select count(*) from pg_database where datname = 'template0'", bdb) == "0":
            psql_raw("create database template0 is_template true allow_connections false", bdb)
        if sql_one("select count(*) from pg_database where datname = 'postgres'", bdb) == "0":
            psql_raw("create database postgres", bdb)
        run_checks(rep)
    except Exception as exc:  # 환경/적용 실패도 결과로 남긴다
        import traceback
        traceback.print_exc()
        rep.check("ENV", "검증 실행", False, str(exc))
    finally:
        if not args.keep:
            stop_server()

    s = rep.summary()
    print(f"\nSUMMARY: {s['pass']}/{s['total']} PASS, {s['fail']} FAIL")
    if args.json:
        pathlib.Path(args.json).write_text(json.dumps({"summary": s, "checks": rep.rows},
                                                      ensure_ascii=False, indent=2))
    return 0 if s["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
