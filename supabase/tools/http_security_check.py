#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 스테이징 HTTP 보안 검증 (CLI)

SQL 자동 검증(03)과 **별개로**, 실제 HTTP 엔드포인트가 비인가 요청을 거부하는지 확인한다.
secret 키·DB 비밀번호는 쓰지 않는다. publishable 키는 공개 가능한 키이며,
없으면 익명(키 없음) 항목만 검사하고 나머지는 SKIP 으로 남긴다.

사용법
  python3 supabase/tools/http_security_check.py --url https://<ref>.supabase.co
  B_OFFICE_PUBLISHABLE_KEY=sb_publishable_… python3 supabase/tools/http_security_check.py \
      --url https://<ref>.supabase.co --json http-security.json

선택(소유자 세션은 브라우저 도구 권장 — 비밀번호를 CLI 인자로 남기지 않는다)
  --owner-jwt  <access token>   소유자 조회·직접 쓰기 거부·V1.4 RPC 차단 확인
  --other-jwt  <access token>   비소유자 세션 조회 거부 확인(두 번째 테스트 계정)

종료 코드: FAIL 이 1건 이상이면 1, 아니면 0. SKIP 은 통과로 세지 않는다.
"""
from __future__ import annotations

import argparse
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request
import uuid

TIMEOUT = 25
UA = "b-office-http-security-check/1.0"
# 직접 쓰기 거부 검사는 어떤 업무와도 일치하지 않는 고유 id 1건만 대상으로 한다(F3).
NO_SUCH_ID = "00000000-0000-0000-0000-000000000000"


class Result:
    def __init__(self):
        self.items: list[dict] = []

    def add(self, cid: str, area: str, check: str, expected: str,
            status: str, http: int | None = None, detail: str = "", data=None):
        # 응답을 받지 못했으면( DNS·TLS·timeout ) 보안 실패가 아니라 검증 불가다.
        if status == "FAIL" and http is None:
            status = "ERROR"
        item = {"id": cid, "area": area, "check": check, "expected": expected,
                "status": status, "http": http, "detail": detail}
        if data is not None:
            item["data"] = data
        self.items.append(item)

    def count(self, status: str) -> int:
        return sum(1 for i in self.items if i["status"] == status)

    def summary(self) -> dict:
        return {"PASS": self.count("PASS"), "FAIL": self.count("FAIL"),
                "SKIP": self.count("SKIP"), "INFO": self.count("INFO"),
                "ERROR": self.count("ERROR")}


def request(url: str, method: str = "GET", headers: dict | None = None,
            body: dict | None = None) -> tuple[int | None, str, dict]:
    """HTTP 요청. 상태 코드·본문 앞부분·응답 헤더를 돌려준다. 예외도 상태 없음으로 표현."""
    data = None
    hdrs = {"User-Agent": UA, "Accept": "application/json"}
    if headers:
        hdrs.update(headers)
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT, context=ctx) as resp:
            raw = resp.read(4000).decode("utf-8", "replace")
            return resp.status, raw, dict(resp.headers)
    except urllib.error.HTTPError as e:
        raw = e.read(4000).decode("utf-8", "replace")
        return e.code, raw, dict(e.headers)
    except Exception as e:  # DNS·TLS·timeout
        return None, f"{type(e).__name__}: {e}", {}


def short(text: str, n: int = 220) -> str:
    text = " ".join(text.split())
    return text[:n] + ("…" if len(text) > n else "")


def json_body(text: str):
    try:
        return json.loads(text)
    except Exception:
        return None


def anon_suite(base: str, key: str | None, r: Result) -> None:
    area = "익명(비인가) 요청"

    st, body, _ = request(f"{base}/rest/v1/tasks?select=id&limit=1")
    ok = st in (401, 403)
    r.add("A1", area, "publishable 키 없이 REST 로 데이터 조회", "401/403 거부", "PASS" if ok else "FAIL",
          st, short(body))

    st, body, _ = request(f"{base}/rest/v1/")
    ok = st in (401, 403, 404)
    r.add("A2", area, "키 없이 OpenAPI/스키마 목록 접근", "401/403/404 거부", "PASS" if ok else "FAIL",
          st, short(body))

    st, body, _ = request(f"{base}/rest/v1/rpc/import_local_backup", "POST",
                          body={"p_batch_id": "httpcheck-anon", "p_payload": {"tasks": []}})
    ok = st in (401, 403)
    r.add("A3", area, "키 없이 쓰기 RPC 호출", "401/403 거부", "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/tasks?select=id",
                          headers={"Authorization": "Bearer invalid-anon-token"})
    ok = st in (401, 403)
    r.add("A4", area, "위조 Bearer 토큰으로 조회", "401/403 거부", "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/auth/v1/signup", "POST",
                          body={"email": "http-check@example.com", "password": "not-a-real-password-123"})
    ok = st in (401, 403, 422, 429)
    r.add("A5", area, "키 없이 공개 회원가입 시도", "401/403/422 거부", "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/auth/v1/settings")
    parsed = json_body(body) or {}
    if st == 200:
        r.add("A6", area, "Auth 설정 노출(가입 차단 확인)", "200 + disable_signup=true",
              "PASS" if parsed.get("disable_signup") is True else "FAIL",
              st, f"disable_signup={parsed.get('disable_signup')!r}, "
                  f"anonymous={parsed.get('external', {}).get('anonymous_users')!r}", parsed)
    else:
        r.add("A6", area, "Auth 설정 노출(가입 차단 확인)", "200",
              "ERROR" if st is None else "SKIP", st, short(body))


def key_suite(base: str, key: str, r: Result) -> None:
    area = "publishable 키(공개 키)"
    H = {"apikey": key}

    st, body, _ = request(f"{base}/auth/v1/settings", headers=H)
    parsed = json_body(body) or {}
    if st == 200:
        ok = parsed.get("disable_signup") is True
        r.add("B1", area, "공개 회원가입 차단(disable_signup)", "true", "PASS" if ok else "FAIL",
              st, f"disable_signup={parsed.get('disable_signup')!r}", parsed)
        ext = parsed.get("external") or {}
        anon_ok = ext.get("anonymous_users") is not True
        r.add("B2", area, "익명 로그인 차단", "anonymous_users != true", "PASS" if anon_ok else "FAIL",
              st, f"anonymous_users={ext.get('anonymous_users')!r}")
        mail_ok = (ext.get("email") is True) and (parsed.get("mailer_autoconfirm") is not True)
        r.add("B3", area, "Email 로그인 ON + Confirm email ON", "email=true, autoconfirm=false",
              "PASS" if mail_ok else "FAIL", st,
              f"email={ext.get('email')!r}, mailer_autoconfirm={parsed.get('mailer_autoconfirm')!r}")
    else:
        st2 = "ERROR" if st is None else "SKIP"
        r.add("B1", area, "공개 회원가입 차단(disable_signup)", "200", st2, st, short(body))
        r.add("B2", area, "익명 로그인 차단", "200", st2, st, short(body))
        r.add("B3", area, "Email 로그인 ON + Confirm email ON", "200", st2, st, short(body))

    st, body, _ = request(f"{base}/rest/v1/tasks?select=id&limit=1", headers=H)
    ok = st in (401, 403)
    r.add("B4", area, "publishable 키만으로(로그인 없이) 테이블 조회", "401/403 거부",
          "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/", headers=H)
    openapi = json_body(body) or {}
    defs = list((openapi.get("definitions") or {}).keys())
    private_defs = [d for d in defs if d in ("app_owners", "migration_batches")]
    if st == 200:
        ok = not private_defs and len(defs) > 0
        r.add("B5", area, "OpenAPI 노출 스키마에 private 테이블 없음", "private 정의 0건, public 정의 존재",
              "PASS" if ok else "FAIL", st,
              f"definitions {defs[:40]}{'…' if len(defs) > 40 else ''}")
    elif st in (401, 403) and "secret api key" in body.lower():
        # 새 키 체계: OpenAPI/schema introspection 은 secret 키 전용 → publishable 키로는 열리지 않는다.
        r.add("B5", area, "publishable 키로 OpenAPI/스키마 목록 비노출", "401 (secret 키 전용)",
              "PASS", st, short(body))
    else:
        r.add("B5", area, "publishable 키로 OpenAPI/스키마 목록 비노출", "401",
              "ERROR" if st is None else "SKIP", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/app_owners?select=*&limit=1", headers=H)
    ok = st in (404, 406) or (st == 400 and "PGRST" in body)
    r.add("B6", area, "private 테이블 이름 직접 조회", "404/406(PGRST) 거부", "PASS" if ok else "FAIL",
          st, short(body))

    st, body, _ = request(f"{base}/rest/v1/app_owners?select=*&limit=1",
                          headers={**H, "Accept-Profile": "private"})
    ok = st in (404, 406) or (st == 400 and "PGRST" in body)
    r.add("B7", area, "Accept-Profile: private 로 스키마 전환", "404/406(PGRST) 거부", "PASS" if ok else "FAIL",
          st, short(body))
    exposed_only_public = "only the following schemas are exposed: public" in body.lower()
    r.add("B9", area, "Data API 노출 스키마 = public 단독", "406 + 'only … exposed: public'",
          "PASS" if exposed_only_public else ("FAIL" if st is not None else "ERROR"), st, short(body))

    st, body, _ = request(f"{base}/auth/v1/signup", "POST", headers=H,
                          body={"email": "http-check@example.com", "password": "not-a-real-password-123"})
    parsed = json_body(body) or {}
    msg = json.dumps(parsed, ensure_ascii=False).lower()
    ok = st in (422, 403) and ("signup" in msg or "not allowed" in msg or "disabled" in msg)
    r.add("B8", area, "publishable 키로 공개 회원가입 시도", "422 Signups not allowed",
          "PASS" if ok else "FAIL", st, short(body))


def owner_suite(base: str, key: str, jwt: str, r: Result, write_test: bool) -> None:
    area = "소유자 세션"
    H = {"apikey": key, "Authorization": f"Bearer {jwt}"}

    st, body, _ = request(f"{base}/rest/v1/tasks?select=id,part_id,title,version&limit=5", headers=H)
    ok = st == 200
    rows = json_body(body)
    r.add("C1", area, "소유자 로그인 세션으로 업무 조회", "200 + 배열", "PASS" if ok and isinstance(rows, list) else "FAIL",
          st, f"{len(rows) if isinstance(rows, list) else '?'} rows")

    run_id = "httpchk-" + str(int(time.time())) + "-" + uuid.uuid4().hex[:4]
    st, body, _ = request(f"{base}/rest/v1/tasks", "POST",
                          headers={**H, "Prefer": "return=representation"},
                          body={"part_id": "CHIEF", "title": "http-check direct insert " + run_id})
    ok = st in (401, 403)
    note = ""
    made = json_body(body)
    if not ok and isinstance(made, list) and made and made[0].get("id"):
        # 권한이 뚫려 행이 만들어졌다면 즉시 삭제를 시도하고 id 를 남긴다.
        mid, mver = made[0]["id"], made[0].get("version", 1)
        dst, _, _ = request(f"{base}/rest/v1/rpc/delete_task", "POST", headers=H,
                            body={"p_id": mid, "p_expected_version": mver})
        note = f"합성 행 생성됨 id={mid} · 정리 HTTP {dst}"
    r.add("C2", area, "테이블 직접 쓰기(INSERT) 거부", "401/403", "PASS" if ok else "FAIL", st,
          note or short(body))

    st, body, _ = request(f"{base}/rest/v1/tasks?id=eq.{NO_SUCH_ID}", "PATCH",
                          headers={**H, "Prefer": "return=representation"},
                          body={"title": "http-check direct update"})
    ok = st in (401, 403)
    r.add("C3", area, "테이블 직접 수정(UPDATE) 거부(합성 id 1건)", "401/403", "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/tasks?id=eq.{NO_SUCH_ID}", "DELETE", headers=H)
    ok = st in (401, 403)
    r.add("C4", area, "테이블 직접 삭제(DELETE) 거부(합성 id 1건)", "401/403", "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/rpc/claim_approval", "POST", headers=H,
                          body={"p_approval_id": "00000000-0000-0000-0000-000000000000",
                                "p_lease_seconds": 60, "p_actor": "http-check"})
    parsed = json_body(body) or {}
    msg = json.dumps(parsed, ensure_ascii=False).lower()
    ok = st in (401, 403) or "permission denied" in msg or "42501" in msg
    r.add("C5", area, "V1.4 전용 RPC(claim_approval) 차단", "401/403 permission denied",
          "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/rpc/reconcile_stale_executions", "POST", headers=H,
                          body={"p_limit": 1})
    parsed = json_body(body) or {}
    msg = json.dumps(parsed, ensure_ascii=False).lower()
    ok = st in (401, 403) or "permission denied" in msg or "42501" in msg
    r.add("C6", area, "V1.4 전용 RPC(reconcile_stale_executions) 차단", "401/403 permission denied",
          "PASS" if ok else "FAIL", st, short(body))

    st, body, _ = request(f"{base}/rest/v1/rpc/upsert_setting", "POST", headers=H,
                          body={"p_key": "http.check", "p_value": {"ok": True}})
    ok = st == 200
    r.add("C7", area, "허용된 RPC 실행(upsert_setting)", "200", "PASS" if ok else "FAIL", st, short(body))
    if ok:
        st2, body2, _ = request(f"{base}/rest/v1/settings?key=eq.http.check&select=key,value,version",
                                headers=H)
        r.add("C8", area, "RPC 결과가 실제로 저장됨(조회)", "200 + 1행", "PASS" if st2 == 200 and body2.strip().startswith("[") else "FAIL",
              st2, short(body2))

    if write_test:
        batch = run_id + "-empty"
        st, body, _ = request(f"{base}/rest/v1/rpc/import_local_backup", "POST", headers=H,
                              body={"p_batch_id": batch,
                                    "p_payload": {"schema_version": 1, "tasks": [], "memos": {}}})
        ok = st == 200
        r.add("C9", area, "이관 RPC 실행(빈 합성 payload)", "200 + summary", "PASS" if ok else "FAIL",
              st, short(body))
    else:
        r.add("C9", area, "이관 RPC 실행(빈 합성 payload)", "쓰기 시험 옵션 필요", "SKIP", None,
              "--write-test 를 주면 실행한다(스테이징에만 쓴다)")


def other_suite(base: str, key: str, jwt: str, r: Result) -> None:
    area = "비소유자 세션"
    H = {"apikey": key, "Authorization": f"Bearer {jwt}"}
    st, body, _ = request(f"{base}/rest/v1/tasks?select=id&limit=1", headers=H)
    rows = json_body(body)
    ok = st == 200 and rows == []
    r.add("D1", area, "비소유자 세션의 업무 조회", "200 + 0행(RLS)", "PASS" if ok else "FAIL", st, short(body))
    st, body, _ = request(f"{base}/rest/v1/rpc/create_task", "POST", headers=H,
                          body={"p_part_id": "CHIEF", "p_title": "http-check other"})
    parsed = json_body(body) or {}
    msg = json.dumps(parsed, ensure_ascii=False).lower()
    ok = st in (401, 403) or "not owner" in msg or "42501" in msg
    r.add("D2", area, "비소유자 세션의 쓰기 RPC", "401/403 거부", "PASS" if ok else "FAIL", st, short(body))


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True, help="https://<project-ref>.supabase.co")
    ap.add_argument("--publishable-key", default=os.environ.get("B_OFFICE_PUBLISHABLE_KEY", ""))
    ap.add_argument("--owner-jwt", default="")
    ap.add_argument("--other-jwt", default="")
    ap.add_argument("--write-test", action="store_true", help="스테이징에 빈 합성 이관 1회 실행")
    ap.add_argument("--json", default="")
    args = ap.parse_args(argv)

    base = args.url.rstrip("/")
    r = Result()
    anon_suite(base, args.publishable_key or None, r)
    if args.publishable_key:
        key_suite(base, args.publishable_key, r)
        if args.owner_jwt:
            owner_suite(base, args.publishable_key, args.owner_jwt, r, args.write_test)
        else:
            r.add("C0", "소유자 세션", "소유자 로그인 후 항목", "owner JWT 필요", "SKIP", None,
                  "브라우저 테스트 패널(http_security_check.html)에서 대표 이메일로 로그인해 실행")
        if args.other_jwt:
            other_suite(base, args.publishable_key, args.other_jwt, r)
        else:
            r.add("D0", "비소유자 세션", "비소유자 계정 항목", "other JWT 필요", "SKIP", None,
                  "두 번째 테스트 계정이 없으면 C계열 RLS 검사(03) 결과로 대체하고 미검증으로 기록")
    else:
        for cid, area, check in [
            ("B0", "publishable 키(공개 키)", "키 기반 항목(가입 차단·OpenAPI·private 비노출)"),
            ("C0", "소유자 세션", "소유자 로그인 항목"),
            ("D0", "비소유자 세션", "비소유자 계정 항목"),
        ]:
            r.add(cid, area, check, "publishable 키 필요", "SKIP", None,
                  "B_OFFICE_PUBLISHABLE_KEY 또는 --publishable-key 로 실행(공개 가능한 키)")

    for i in r.items:
        mark = {"PASS": "PASS", "FAIL": "FAIL", "SKIP": "SKIP", "INFO": "INFO", "ERROR": "ERR "}[i["status"]]
        print(f"[{mark:4}] {i['id']:3} {i['check']} — {i['detail']}" + (f" (HTTP {i['http']})" if i['http'] else ""))
    s = r.summary()
    print(f"\n요약: {s['PASS']} PASS / {s['FAIL']} FAIL / {s['SKIP']} SKIP / {s['INFO']} INFO / {s['ERROR']} ERROR(응답 없음)")
    print("주의: SKIP 은 통과가 아니다. 미검증 항목은 보고서에 그대로 적는다.")

    if args.json:
        payload = {"url": base, "generated_by": "http_security_check.py",
                   "summary": s, "results": r.items}
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
        print("JSON:", args.json)
    if s["FAIL"]:
        return 1
    if s["ERROR"]:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
