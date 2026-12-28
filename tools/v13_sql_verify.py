#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.3a — 05 SQL 로컬 PostgreSQL 검증 (§스테이징/운영 아님)

  PG_BIN=... python3 tools/v13_sql_verify.py            # 전체 검증 + JSON(-j 경로)
  python3 tools/v13_sql_verify.py --keep                # 서버를 켜 둔 채 종료

무엇을 확인하나 (실제 PostgreSQL 트랜잭션)
  · 05 가 01·02(+04) 위에 그대로 적용되는가
  · create/update/delete_report 의 검증·버전 충돌·소프트 삭제
  · cancel_approval 의 상태 전이
  · import_desk_item: 신규 / 같은 내용(중복, 0쓰기) / 다른 내용(차단) / 변경 반영(update)
  · 비소유자·anon 은 실행 자체가 거부되는가, 장부(desk_inbox) RLS 가 남의 행을 숨기는가
  · 롤백이 이 파일이 만든 객체만 지우고 기존 데이터는 남기는가
"""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

TOOLS = pathlib.Path(__file__).resolve().parent
REPO = TOOLS.parent
sys.path.insert(0, str(REPO / "supabase" / "tools"))

import local_pg_verify as L  # noqa: E402  (부트스트랩·psql 도우미 재사용)

L.DATADIR = REPO / ".tmp" / "pgverify_v13"
L.PORT = 55441
SQL = REPO / "supabase"
OWNER = L.OWNER
OTHER = "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb"


def as_role(role: str, sub: str, stmt: str) -> str:
    claims = json.dumps({"sub": sub, "role": role})
    return f"set role {role}; set request.jwt.claims = '{claims}';\n" + stmt


def run_json(db: str, role: str, sub: str, expr: str):
    r = L.psql_raw(as_role(role, sub, f"select {expr};"), db)
    if r.returncode != 0 or "ERROR" in r.stderr:
        return False, None, (r.stderr or r.stdout).strip()
    try:
        return True, json.loads(r.stdout.strip()), ""
    except Exception:
        return True, r.stdout.strip(), ""


def run_stmt(db: str, role: str, sub: str, stmt: str):
    r = L.psql_raw(as_role(role, sub, stmt), db)
    ok = r.returncode == 0 and "ERROR" not in r.stderr
    return ok, (r.stderr or r.stdout).strip()


def one(db: str, sql: str, role: str = None):
    if role:
        sql = as_role(role, OWNER, sql)
    r = L.psql_raw(sql, db)
    if r.returncode != 0 or "ERROR" in r.stderr:
        raise RuntimeError((r.stderr or r.stdout).strip()[:800])
    return r.stdout.strip()


def prepare_db_local(db: str) -> None:
    """local_pg_verify.prepare_db 는 관리 DB 를 'postgres' 로 고정한다.
    이 클러스터(부트스트랩)에는 template1 만 있으므로 template1 을 관리 DB 로 쓴다."""
    import re as _re
    adm = "template1"
    L.psql_raw(f"drop database if exists {db}", adm)
    r = L.psql_raw(f"create database {db} template template1", adm)
    if r.returncode != 0:
        raise RuntimeError("DB 생성 실패: " + (r.stderr or r.stdout)[:600])
    # 부트스트랩 클러스터에는 plpgsql 이 없다(initdb 대신 --boot 사용). 01 이 plpgsql 을 쓴다.
    r = L.psql_raw("create extension if not exists plpgsql;", db)
    if r.returncode != 0:
        raise RuntimeError("plpgsql 확장 생성 실패: " + (r.stderr or r.stdout)[:400])
    # 01 은 `alter default privileges for role postgres` 를 쓴다. 부트스트랩 클러스터의 관리자 역할이
    # POSTGRES(대문자)뿐이라 소문자 postgres 역할을 만들어 준다(없으면 skipped).
    L.psql_raw("create role postgres;", db)
    L.psql_raw("create role anon nologin; create role authenticated nologin; create role service_role nologin;", db)
    L.psql_raw("grant usage on schema public to anon, authenticated, service_role;", db)
    sc = L.DATADIR / "scaffold.sql"
    sc.write_text(L.SCAFFOLD)
    r = L.psql_file(sc, db)
    if r.returncode != 0:
        raise RuntimeError("scaffold 실패: " + r.stderr[:800])
    L.psql_raw(f"insert into auth.users(id,email,email_confirmed_at) values "
               f"('{OWNER}','verify-owner@example.com',now())", db)
    src = (SQL / "01_schema.sql").read_text(encoding="utf-8")
    src = _re.sub(r"c_owner text := '[^']*';", f"c_owner text := '{OWNER}';", src, count=1)
    one01 = L.DATADIR / "01_applied.sql"
    one01.write_text(src, encoding="utf-8")
    r = L.psql_file(one01, db)
    if r.returncode != 0:
        raise RuntimeError("01 적용 실패: " + r.stderr[-1500:])
    r = L.psql_file(SQL / "02_rpc.sql", db)
    if r.returncode != 0:
        raise RuntimeError("02 적용 실패: " + r.stderr[-1500:])
    r = L.psql_file(SQL / "04_v12_import_concurrency_protection.sql", db)
    if r.returncode != 0:
        raise RuntimeError("04 적용 실패: " + r.stderr[-1500:])


def lit(v) -> str:
    if v is None:
        return "null"
    if isinstance(v, (int, float)):
        return str(v)
    return "'" + str(v).replace("'", "''") + "'"


def jlit(obj) -> str:
    return lit(json.dumps(obj, ensure_ascii=False)) + "::jsonb"


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--json", default="")
    args = ap.parse_args(argv)

    rep = L.Report()
    try:
        L.ensure_cluster()
        L.start_server()
        prepare_db_local("v13")
        db = "v13"

        # 0) 05 적용
        r = L.psql_file(SQL / "05_v13_rpc.sql", db)
        rep.check("V13-00", "05_v13_rpc.sql 적용", r.returncode == 0, (r.stderr or "")[-1200:])
        if r.returncode != 0:
            raise RuntimeError("05 적용 실패 — 이후 검사를 건너뜁니다")

        # 1) 객체·권한
        n = one(db, "select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace "
                    "where (n.nspname='public' and p.proname in ('create_report','update_report','delete_report',"
                    "'cancel_approval','import_desk_item')) or (n.nspname='private' and p.proname like 'v13\\_%')")
        rep.check("V13-01", "함수 10개 생성", n == "10", n)
        rls = one(db, "select relrowsecurity from pg_class where oid='public.desk_inbox'::regclass")
        rep.check("V13-02", "desk_inbox RLS 켜짐", rls == "t", rls)
        for fn, sig in [
            ("create_report", "text,text,text,date,date,text,jsonb"),
            ("update_report", "uuid,integer,jsonb"),
            ("delete_report", "uuid,integer"),
            ("cancel_approval", "uuid,integer"),
            ("import_desk_item", "text,text,text,jsonb,text,integer"),
        ]:
            a = one(db, f"select has_function_privilege('anon', 'public.{fn}({sig})', 'EXECUTE')")
            u = one(db, f"select has_function_privilege('authenticated', 'public.{fn}({sig})', 'EXECUTE')")
            rep.check("V13-03", f"{fn}: anon 실행 불가 / authenticated 가능", a == "f" and u == "t", f"anon={a} auth={u}")

        # 2) 직접 쓰기 차단
        ok, msg = run_stmt(db, "authenticated", OWNER,
                           "insert into public.reports (kind,title,body_md,source) values ('weekly','x','y','ceo');")
        rep.check("V13-04", "reports 직접 INSERT 거부", not ok, msg[:300])

        # 3) create_report
        ok, row, msg = run_json(db, "authenticated", OWNER,
                                "to_jsonb(public.create_report('weekly','주간 보고','# 본문', '2026-12-05','2026-12-11','ceo',"
                                "'{\"department\":\"BUSINESS\"}'::jsonb))")
        rep.check("V13-05", "create_report 성공", ok and row and row.get("version") == 1, msg or str(row)[:200])
        rid = (row or {}).get("id")

        ok, _, msg = run_json(db, "authenticated", OWNER,
                              "to_jsonb(public.create_report('weekly','','본문',null,null,'ceo','{}'::jsonb))")
        rep.check("V13-06", "빈 제목 거부(invalid_title)", not ok and "invalid_title" in msg, msg[:200])

        # 4) update_report 버전
        ok, _, msg = run_json(db, "authenticated", OWNER,
                              f"to_jsonb(public.update_report({lit(rid)}, 99, '{{\"title\":\"바뀐 제목\"}}'::jsonb))")
        rep.check("V13-07", "update_report 버전 충돌(version_conflict)", not ok and "version_conflict" in msg, msg[:200])
        ok, row, msg = run_json(db, "authenticated", OWNER,
                                f"to_jsonb(public.update_report({lit(rid)}, 1, '{{\"title\":\"바뀐 제목\"}}'::jsonb))")
        rep.check("V13-08", "update_report 정상 반영(version 2)",
                  ok and row and row.get("version") == 2 and row.get("title") == "바뀐 제목", msg or str(row)[:200])

        # 5) delete_report (soft)
        ok, row, msg = run_json(db, "authenticated", OWNER, f"to_jsonb(public.delete_report({lit(rid)}, 2))")
        rep.check("V13-09", "delete_report 소프트 삭제", ok and row and row.get("deleted_at"), msg or str(row)[:200])
        alive = one(db, f"select count(*) from public.reports where id={lit(rid)} and deleted_at is null")
        rep.check("V13-10", "삭제 후에도 행은 남는다", alive == "0" and
                  one(db, f"select count(*) from public.reports where id={lit(rid)}") == "1", alive)

        # 6) import_desk_item — 신규/중복/차단/변경
        h1 = "0123456789abcdef"
        payload1 = {"title": "수신함 보고", "body_md": "본문 A", "department": "BRAND",
                    "report_kind": "task_report", "period_start": "2026-12-01", "period_end": "2026-12-07",
                    "dedupe_key": "test-report-1"}
        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('report','test-report-1','{h1}',{jlit(payload1)},'create',null)")
        rep.check("V13-11", "수신함 신규 저장(created)", ok and res.get("status") == "created" and res.get("target_version") == 1,
                  msg or str(res)[:300])
        tid = (res or {}).get("target_id")

        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('report','test-report-1','{h1}',{jlit(payload1)},'create',null)")
        rep.check("V13-12", "같은 내용 재수신 → unchanged(0쓰기)",
                  ok and res.get("status") == "unchanged" and res.get("target_version") == 1, msg or str(res)[:300])
        rep.check("V13-13", "장부 1행만 존재",
                  one(db, "select count(*) from public.desk_inbox where dedupe_key='test-report-1'") == "1")

        payload2 = dict(payload1, body_md="본문 B")
        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('report','test-report-1','fedcba9876543210',{jlit(payload2)},'create',null)")
        rep.check("V13-14", "다른 내용 + create → blocked_overwrite",
                  ok and res.get("status") == "blocked_overwrite" and "덮어쓸" in (res.get("message") or ""), msg or str(res)[:300])
        rep.check("V13-15", "차단 시 대상 version 불변",
                  one(db, f"select version from public.reports where id={lit(tid)}") == "1")

        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('report','test-report-1','fedcba9876543210',{jlit(payload2)},'update',1)")
        rep.check("V13-16", "변경 반영(update) → updated/version 2",
                  ok and res.get("status") == "updated" and res.get("target_version") == 2, msg or str(res)[:300])
        body = one(db, f"select body_md from public.reports where id={lit(tid)}")
        rep.check("V13-17", "본문이 새 값으로 바뀜", body == "본문 B", body)

        ok, _, msg = run_json(db, "authenticated", OWNER,
                              f"public.import_desk_item('report','test-report-1','aaaaaaaabbbbbbbb',{jlit(payload1)},'update',1)")
        rep.check("V13-18", "변경 반영 중 버전 충돌(version_conflict)", not ok and "version_conflict" in msg, msg[:200])

        ok, _, msg = run_json(db, "authenticated", OWNER,
                              "public.import_desk_item('report','no-such-key','0123456789abcdef',"
                              + jlit(payload1) + ",'update',1)")
        rep.check("V13-19", "없는 키를 update → not_found", not ok and "not_found" in msg, msg[:200])

        # 6-b) SQLSTATE 실측 — 클라이언트 분류(classify)가 기대는 코드
        ok, probe_row, _ = run_json(db, "authenticated", OWNER,
            "to_jsonb(public.create_report('weekly','상태 코드 검사용','본문',null,null,'ceo','{}'::jsonb))")
        probe_id = (probe_row or {}).get("id") or rid
        r = L.psql_raw(as_role("authenticated", OWNER,
            "do $$ begin begin perform public.update_report(" + lit(probe_id) + ", 99, '{}'::jsonb); "
            "exception when serialization_failure then raise notice 'V13_SQLSTATE_40001'; end; end $$;"), db)
        rep.check("V13-19a", "버전 충돌 SQLSTATE=40001(serialization_failure)",
                  "V13_SQLSTATE_40001" in (r.stderr or ""), (r.stderr or "")[:300])
        r = L.psql_raw(as_role("authenticated", OWNER,
            "do $$ begin begin perform public.create_report('weekly','','x',null,null,'ceo','{}'::jsonb); "
            "exception when invalid_parameter_value then raise notice 'V13_SQLSTATE_22023'; end; end $$;"), db)
        rep.check("V13-19b", "검증 실패 SQLSTATE=22023(invalid_parameter_value)",
                  "V13_SQLSTATE_22023" in (r.stderr or ""), (r.stderr or "")[:300])

        # 7) 승인 요청 수신 + 결정
        ap_payload = {"title": "출국 전 돌봄 일정", "summary": "확정안 승인", "risk_level": "medium",
                      "expires_at": "2026-12-12T23:59:59+09:00", "dedupe_key": "test-appr-1"}
        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('approval','test-appr-1','1111222233334444',{jlit(ap_payload)},'create',null)")
        aid = (res or {}).get("target_id")
        rep.check("V13-20", "승인 요청 신규 저장", ok and res.get("status") == "created", msg or str(res)[:300])
        st = one(db, f"select status from public.approvals where id={lit(aid)}")
        rep.check("V13-21", "승인 상태 pending", st == "pending", st)

        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"to_jsonb(public.decide_approval({lit(aid)}, 'approved', '확인'))")
        rep.check("V13-22", "대표 승인 처리", ok and res.get("status") == "approved", msg or str(res)[:200])

        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('approval','test-appr-1','5555666677778888',"
                                + jlit(dict(ap_payload, summary="다른 내용")) + ",'update',2)")
        rep.check("V13-23", "결정된 승인은 변경 차단", ok and res.get("status") == "blocked_overwrite", msg or str(res)[:300])

        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"to_jsonb(public.cancel_approval({lit(aid)}, null))")
        rep.check("V13-24", "결정된 승인은 철회 불가(not_cancelable)", not ok and "not_cancelable" in msg, msg[:200])

        # 새 승인 → cancel
        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"public.import_desk_item('approval','test-appr-2','9999000011112222',"
                                + jlit(dict(ap_payload, title="철회할 요청", dedupe_key="test-appr-2")) + ",'create',null)")
        aid2 = (res or {}).get("target_id")
        ok, res, msg = run_json(db, "authenticated", OWNER,
                                f"to_jsonb(public.cancel_approval({lit(aid2)}, 1))")
        rep.check("V13-25", "pending 승인 철회 → canceled", ok and res.get("status") == "canceled", msg or str(res)[:200])

        # 8) 권한·RLS
        ok, _, msg = run_json(db, "authenticated", OTHER,
                              f"public.import_desk_item('report','other-key-1','0123456789abcdef',{jlit(payload1)},'create',null)")
        rep.check("V13-26", "비소유자(authenticated)는 거부(42501)",
                  not ok and ("42501" in msg or "not_owner" in msg), msg[:200])
        ok, _, msg = run_json(db, "anon", OTHER,
                              "public.create_report('weekly','x','y',null,null,'ceo','{}'::jsonb)")
        rep.check("V13-27", "anon 은 실행 권한 없음", not ok and ("permission denied" in msg.lower() or "42501" in msg), msg[:200])

        cnt_other = one(db, "select count(*) from public.desk_inbox", role="authenticated") if False else None
        r = L.psql_raw(as_role("authenticated", OTHER, "select count(*) from public.desk_inbox;"), db)
        rep.check("V13-28", "장부 RLS — 비소유자는 0행", r.stdout.strip() == "0", r.stdout.strip() + r.stderr[:200])
        r = L.psql_raw(as_role("authenticated", OWNER, "select count(*) from public.desk_inbox;"), db)
        rep.check("V13-29", "장부 RLS — 소유자는 자기 행 조회", int(r.stdout.strip() or -1) >= 2, r.stdout.strip())

        # 9) 로그
        logs = one(db, "select count(*) from public.activity_logs where action in ('inbox.import','report.create','approval.cancel')")
        rep.check("V13-30", "activity_logs 기록", int(logs) >= 4, logs)

        # 10) 롤백 — 별도 DB 에서
        prepare_db_local("v13rb")
        r = L.psql_file(SQL / "05_v13_rpc.sql", "v13rb")
        rep.check("V13-31", "롤백용 DB 에 05 적용", r.returncode == 0, (r.stderr or "")[-800:])
        L.psql_raw(as_role("authenticated", OWNER,
                           "select public.create_report('weekly','남아야 하는 보고','본문',null,null,'ceo','{}'::jsonb);"),
                   "v13rb")
        before = L.psql_raw("select count(*) from public.reports;", "v13rb").stdout.strip()
        r = L.psql_file(SQL / "05_v13_rpc_rollback.sql", "v13rb")
        rep.check("V13-32", "롤백 SQL 적용", r.returncode == 0, (r.stderr or "")[-800:])
        after = L.psql_raw("select count(*) from public.reports;", "v13rb").stdout.strip()
        gone = L.psql_raw("select count(*) from pg_proc where proname in "
                          "('create_report','update_report','delete_report','cancel_approval','import_desk_item');",
                          "v13rb").stdout.strip()
        tbl = L.psql_raw("select count(*) from pg_class where relname='desk_inbox';", "v13rb").stdout.strip()
        rep.check("V13-33", "롤백 후 함수·장부 제거", gone == "0" and tbl == "0", f"funcs={gone} table={tbl}")
        rep.check("V13-34", "롤백 후 보고서 데이터 보존", before == after == "1", f"before={before} after={after}")

        # 11) 재적용(멱등)
        r = L.psql_file(SQL / "05_v13_rpc.sql", "v13rb")
        rep.check("V13-35", "05 재적용 성공(create or replace)", r.returncode == 0, (r.stderr or "")[-800:])

    finally:
        if not args.keep:
            try:
                L.stop_server()
            except Exception:
                pass

    s = rep.summary()
    print(f"\n총 {s['total']} · PASS {s['pass']} · FAIL {s['fail']}")
    if args.json:
        pathlib.Path(args.json).write_text(json.dumps({"summary": s, "rows": rep.rows}, ensure_ascii=False, indent=2),
                                          encoding="utf-8")
        print("json:", args.json)
    return 0 if s["fail"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
