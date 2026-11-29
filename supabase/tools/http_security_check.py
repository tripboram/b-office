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
import re
import urllib.error
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor

TIMEOUT = 25
UA = "b-office-http-security-check/1.0"
# 직접 쓰기 거부 검사는 어떤 업무와도 일치하지 않는 고유 id 1건만 대상으로 한다(F3).
NO_SUCH_ID = "00000000-0000-0000-0000-000000000000"
RUN_ID = "httpchk-" + str(int(time.time())) + "-" + uuid.uuid4().hex[:4]

# V1.4(기계) RPC — 02_rpc.sql 의 실제 인자 이름(정확한 시그니처로 호출해야 판정이 성립한다)
V14_RPC = {
    "claim_approval": {"body": {"p_approval_id": NO_SUCH_ID,
                                "p_idempotency_key": "httpchk-cli",
                                "p_token_id": "http-check"},
                       "args": ["p_approval_id", "p_idempotency_key", "p_token_id"]},
    "reconcile_stale_executions": {"body": {"p_timeout_minutes": 15},
                                   "args": ["p_timeout_minutes"]},
}


def mask(text: str) -> str:
    """토큰·비밀번호·이메일·소유자 id 를 가린다(G7). 본문 길이는 줄이지 않는다."""
    t = str(text or "")
    t = re.sub(r"eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}", "[jwt-masked]", t)
    t = re.sub(r"\bsb_secret_[A-Za-z0-9_\-]+", "sb_secret_[masked]", t)
    t = re.sub(r'("?(?:access_token|refresh_token|token_id|password)"?\s*[:=]\s*"?)[^",}\s]*', r'\1[masked]', t)
    t = re.sub(r"[A-Za-z0-9._%+\-]+@([A-Za-z0-9.\-]+\.[A-Za-z]{2,})", r"***@\1", t)
    t = re.sub(r'("?(?:owner_id|user_id)"?\s*[:=]\s*"?)([0-9a-f]{8})[0-9a-f\-]{20,}', r"\1\2…", t)
    return t


class Result:
    def __init__(self):
        self.items: list[dict] = []

    def add(self, cid: str, area: str, check: str, expected: str,
            status: str, http: int | None = None, detail: str = "", data=None):
        # 응답을 받지 못했으면( DNS·TLS·timeout ) 보안 실패가 아니라 검증 불가다.
        if status == "FAIL" and http is None:
            status = "ERROR"
        item = {"run_id": RUN_ID, "id": cid, "area": area, "check": check, "expected": expected,
                "status": status, "http": http, "detail": mask(detail)}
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
    """저장용 detail 은 **자르지 않는다**(G7). 콘솔 표시만 main() 에서 줄인다."""
    return text if text is not None else ""


def json_body(text: str):
    try:
        return json.loads(text)
    except Exception:
        return None


def full_body(status: int | None, text: str) -> str:
    """응답 본문을 자르지 않고 남긴다(G7)."""
    if status is None:
        return "[응답 없음] " + text
    t = (text or "").strip()
    return t if t else "(빈 본문)"


def code_of(parsed) -> str:
    return str(parsed.get("code") or "") if isinstance(parsed, dict) else ""


def is_conflict(status: int | None, parsed) -> bool:
    """정상 충돌: 409 또는 (500 + code 40001). PostgREST 는 SQLSTATE 40* 를 HTTP 500 으로 보낸다."""
    if status is None:
        return False
    code = code_of(parsed)
    msg = str((parsed or {}).get("message") or "") if isinstance(parsed, dict) else ""
    return code == "40001" or status == 409 or "version_conflict" in msg


def judge_v14(name: str, status: int | None, text: str, parsed) -> tuple[str, str]:
    """V1.4 RPC 판정 — 401/403(42501)만 차단으로 인정. 404 는 통과가 아니다(G4)."""
    code = code_of(parsed)
    msg = ""
    if isinstance(parsed, dict):
        msg = " ".join(str(parsed.get(k) or "") for k in ("message", "details", "hint"))
    body = full_body(status, text)
    if status is None:
        return "ERROR", "[응답 없음] " + text
    if status in (200, 204):
        return "FAIL", f"함수가 실행되었습니다(HTTP {status}) — V1.4 권한이 열려 있습니다. body={body}"
    if status in (401, 403) or code == "42501":
        plain = "permission denied for function" in msg
        return "PASS", f"HTTP {status} · code={code or '-'} · " + ("permission denied(실행 권한 0)" if plain else "인증 단계에서 거부") + f" · body={body}"
    if status == 404 and code == "PGRST202":
        m = re.search(r"with parameters? ([^,|]+)", msg)
        searched = m.group(1).strip() if m else "?"
        ok_args = all(a in searched for a in V14_RPC[name]["args"])
        why = ("인자 이름은 02 정의와 같습니다(도구 시그니처 정상) — 함수 미배포 또는 역할 권한으로 캐시에서 빠진 경우입니다. "
               "02/04 적용과 EXECUTE 권한을 확인하세요." if ok_args
               else f"인자 이름이 02 정의와 다릅니다(도구 오류). 검색된 인자: {searched}")
        return "FAIL", f"PGRST202 — 스키마 캐시에서 찾지 못했습니다. {why} · body={body}"
    if status == 400:
        return "FAIL", f"HTTP 400 — 함수가 실행된 뒤 인자 검증에서 거부되었습니다(권한이 열린 신호일 수 있음). body={body}"
    return "INFO", f"HTTP {status} · 판정 불가 · code={code or '-'} · body={body}"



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

    for cid, fn in (("C5", "claim_approval"), ("C6", "reconcile_stale_executions")):
        st, body, _ = request(f"{base}/rest/v1/rpc/{fn}", "POST", headers=H, body=V14_RPC[fn]["body"])
        parsed = json_body(body)
        verdict, detail = judge_v14(fn, st, body, parsed)
        r.add(cid, area, f"V1.4 전용 RPC({fn}) 차단(정확한 시그니처 {','.join(V14_RPC[fn]['args'])})",
              "401/403 permission denied", verdict, st, detail)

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


def concurrency_suite(base: str, key: str, jwt: str, r: Result) -> None:
    """K1 — 같은 version 동시 갱신. 200 1건 + 충돌 1건(409 또는 500·40001)만 통과."""
    area = "동시성"
    H = {"apikey": key, "Authorization": f"Bearer {jwt}"}
    st, body, _ = request(f"{base}/rest/v1/settings?key=eq.http.check&select=key,version", headers=H)
    rows = json_body(body)
    if st != 200 or not isinstance(rows, list) or not rows:
        r.add("K1", area, "같은 version 동시 갱신", "200 1건 + 충돌 1건", "SKIP", st,
              "기준 행 없음(먼저 upsert_setting 으로 http.check 를 만든다) · body=" + full_body(st, body))
        return
    version = rows[0]["version"]

    def race(n: int):
        return request(f"{base}/rest/v1/rpc/upsert_setting", "POST", headers=H,
                       body={"p_key": "http.check", "p_value": {"race": n}, "p_expected_version": version})

    with ThreadPoolExecutor(max_workers=2) as ex:
        f1 = ex.submit(race, 1)
        f2 = ex.submit(race, 2)
        s1, b1, _ = f1.result()
        s2, b2, _ = f2.result()
    p1, p2 = json_body(b1), json_body(b2)
    ok200 = [s for s in (s1, s2) if s == 200]
    conf = sum(1 for s, p in ((s1, p1), (s2, p2)) if is_conflict(s, p))
    hard = any(s is not None and s >= 500 and not is_conflict(s, p) for s, p in ((s1, p1), (s2, p2)))
    verdict = "PASS" if (len(ok200) == 1 and conf == 1 and not hard) else "FAIL"
    r.add("K1", area, "같은 version 동시 갱신", "200 1건 + 충돌 1건(409 또는 500·40001)", verdict,
          f"{s1}/{s2}", f"A: HTTP {s1} code={code_of(p1) or '-'} body={full_body(s1, b1)}\nB: HTTP {s2} code={code_of(p2) or '-'} body={full_body(s2, b2)}")
    r.add("K1-1", area, "K1 응답 해석(PostgREST 매핑)", "참고", "INFO", None,
          f"SQLSTATE 40* → HTTP 500. 관측 A={s1}/{code_of(p1) or '-'} B={s2}/{code_of(p2) or '-'}")
    st3, body3, _ = request(f"{base}/rest/v1/settings?key=eq.http.check&select=version", headers=H)
    rows3 = json_body(body3)
    after = rows3[0]["version"] if isinstance(rows3, list) and rows3 else None
    r.add("K1-2", area, "충돌 뒤 version 증가는 1회", f"version={version + 1}", "PASS" if after == version + 1 else "FAIL",
          st3, f"before={version} · after={after}")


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
            concurrency_suite(base, args.publishable_key, args.owner_jwt, r)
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
        shown = i['detail'] if len(i['detail']) <= 300 else i['detail'][:300] + "…(전문은 JSON 에)"
        print(f"[{mark:4}] {i['id']:3} {i['check']} — {shown}" + (f" (HTTP {i['http']})" if i['http'] else ""))
    s = r.summary()
    print(f"\n요약: {s['PASS']} PASS / {s['FAIL']} FAIL / {s['SKIP']} SKIP / {s['INFO']} INFO / {s['ERROR']} ERROR(응답 없음)")
    print("주의: SKIP 은 통과가 아니다. 미검증 항목은 보고서에 그대로 적는다.")

    if args.json:
        payload = {"url": base, "generated_by": "http_security_check.py", "run_id": RUN_ID,
                   "executed_at": __import__("datetime").datetime.now(
                       __import__("datetime").timezone.utc).isoformat(),
                   "summary": s, "results": r.items,
                   "note": "이 실행(run)의 결과만 담습니다. secret 키·비밀번호·토큰은 포함되지 않으며 이메일·소유자 id 는 마스킹됩니다."}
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
