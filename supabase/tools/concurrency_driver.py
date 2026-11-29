#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 독립 세션 동시성 드라이버 (RPC 경로, 대안)

`verify_import_concurrency.sh` 는 DB 직결(psql)이 필요하다. 이 드라이버는 **같은 경쟁을
Supabase REST/RPC 로** 재현한다. DB 비밀번호가 없고 대표 세션(JWT)만 있을 때 쓰는 대안이다.

  A. 같은 batch_id + 같은 payload 동시 2회
  B. 같은 batch_id + 다른 payload 동시 2회
  C. 다른 batch_id + 같은 legacy_id 동시 2회
  D. 실패(잘못된 payload) 후 같은 batch_id 로 정상 재시도

안전
  · URL 에 `adqnpldmoqmzrvzjcwxl.supabase.co` 와 B_OFFICE_STAGING_OK=1 이 없으면 거부한다.
  · 비밀번호는 명령줄 인자로 받지 않는다(프롬프트 또는 B_OFFICE_EMAIL/B_OFFICE_PASSWORD 환경).
  · `--write-test` 없이는 쓰기를 하지 않는다. 만든 합성 업무는 끝에 delete_task 로 소프트 삭제한다
    (장부·감사 로그는 남으므로 정리 SQL 을 출력한다).
  · secret(service_role) 키는 쓰지 않는다. publishable 키만 쓴다.

사용법
  B_OFFICE_STAGING_OK=1 B_OFFICE_EMAIL=owner@example.com \
  python3 supabase/tools/concurrency_driver.py \
    --url https://adqnpldmoqmzrvzjcwxl.supabase.co \
    --key sb_publishable_… --write-test --json out.json

  JWT 가 이미 있으면: --jwt <access_token>
  (mock 자체 시험: --url http://127.0.0.1:8899 --allow-mock)
"""
from __future__ import annotations

import argparse
import getpass
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid

RESULTS = []
TIMEOUT = 30


def check(cid, name, ok, detail=""):
    RESULTS.append({"id": cid, "name": name, "ok": bool(ok), "detail": detail})
    print(("PASS " if ok else "FAIL ") + f"{cid} {name}" + ((" | " + str(detail)) if detail else ""))


class Client:
    def __init__(self, url, key, jwt):
        self.url = url.rstrip("/")
        self.key = key
        self.jwt = jwt

    def req(self, path, method="GET", body=None):
        h = {"apikey": self.key, "Accept": "application/json", "Authorization": "Bearer " + self.jwt}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
        r = urllib.request.Request(self.url + path, data=data, headers=h, method=method)
        try:
            with urllib.request.urlopen(r, timeout=TIMEOUT) as res:
                txt = res.read().decode()
                return res.status, json.loads(txt) if txt else None
        except urllib.error.HTTPError as e:
            txt = e.read().decode()
            try:
                return e.code, json.loads(txt)
            except Exception:
                return e.code, {"raw": txt}

    def rpc(self, fn, body):
        return self.req("/rest/v1/rpc/" + fn, "POST", body)

    def tasks(self, legacy):
        st, data = self.req("/rest/v1/tasks?legacy_id=eq." + urllib.parse.quote(legacy) + "&select=id,title,status,version,deleted_at")
        return data if isinstance(data, list) else []


import urllib.parse  # noqa: E402


def concurrent(fn, n=2):
    barrier = threading.Barrier(n)
    out = [None] * n

    def run(i):
        barrier.wait()
        out[i] = fn(i)
    ts = [threading.Thread(target=run, args=(i,)) for i in range(n)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    return out


def cleanup(c: Client, legacy_ids):
    """합성 업무를 소프트 삭제하고, 남은 행을 돌려준다(F3: 정리 확인)."""
    for legacy in legacy_ids:
        for t in c.tasks(legacy):
            if not t.get("deleted_at"):
                c.rpc("delete_task", {"p_id": t["id"], "p_expected_version": t["version"]})
    left = []
    for legacy in legacy_ids:
        for t in c.tasks(legacy):
            if not t.get("deleted_at"):
                left.append(legacy)
    return left


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--key", default=os.environ.get("B_OFFICE_PUBLISHABLE_KEY", ""))
    ap.add_argument("--jwt", default=os.environ.get("B_OFFICE_JWT", ""))
    ap.add_argument("--email", default=os.environ.get("B_OFFICE_EMAIL", ""))
    ap.add_argument("--write-test", action="store_true")
    ap.add_argument("--allow-mock", action="store_true")
    ap.add_argument("--json", default="")
    args = ap.parse_args(argv)

    url = args.url.rstrip("/")
    if not args.allow_mock and ("adqnpldmoqmzrvzjcwxl.supabase.co" not in url or os.environ.get("B_OFFICE_STAGING_OK") != "1"):
        print("거부: 실제 스테이징 URL 과 B_OFFICE_STAGING_OK=1 이 필요합니다(mock 은 --allow-mock).", file=sys.stderr)
        return 2
    if not args.key:
        print("publishable 키가 필요합니다(--key 또는 B_OFFICE_PUBLISHABLE_KEY).", file=sys.stderr)
        return 2

    jwt = args.jwt
    if not jwt:
        email = args.email or input("대표 이메일: ").strip()
        pw = os.environ.get("B_OFFICE_PASSWORD") or getpass.getpass("비밀번호(화면에 표시되지 않음): ")
        st, data = Client(url, args.key, "").req("/auth/v1/token?grant_type=password", "POST",
                                                 {"email": email, "password": pw})
        if st != 200 or not data or not data.get("access_token"):
            print(f"로그인 실패: HTTP {st} {str(data)[:160]}", file=sys.stderr)
            return 2
        jwt = data["access_token"]

    if not args.write_test:
        print("쓰기 시험은 --write-test 를 줘야 실행합니다(스테이징에 합성 업무를 만든 뒤 소프트 삭제).", file=sys.stderr)
        return 2

    c = Client(url, args.key, jwt)
    stamp = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()) + "-" + uuid.uuid4().hex[:4]
    batch_a, batch_b = "concdrv-a-" + stamp, "concdrv-b-" + stamp
    leg_a, leg_b = "concdrv-a-" + stamp, "concdrv-b-" + stamp

    def payload(legacy, title, expected_version=0):
        # 04(H3) 는 tasks[].expected_version 을 필수로 검증한다 — 승인 당시 version, 신규는 0.
        task = {"legacy_id": legacy, "part_id": "CHIEF", "title": title,
                "status": "open", "due_raw": "", "done_source": "concurrency-driver",
                "expected_version": expected_version}
        return {"schema_version": 1, "tasks": [task]}

    # A. 같은 배치·같은 payload
    res = concurrent(lambda i: c.rpc("import_local_backup", {"p_batch_id": batch_a, "p_payload": payload(leg_a, "동시성 드라이버 A " + stamp)}))
    codes = [r[0] for r in res]
    bodies = [r[1] or {} for r in res]
    check("A1", "동시 호출 2건 모두 200", codes == [200, 200], codes)
    check("A2", "한쪽만 최초 적용(replayed=false 1건)", sum(1 for b in bodies if b.get("replayed") is False) == 1,
          [b.get("replayed") for b in bodies])
    check("A3", "다른 쪽은 재실행(replayed=true)", sum(1 for b in bodies if b.get("replayed") is True) == 1,
          [b.get("replayed") for b in bodies])
    rows_a = c.tasks(leg_a)
    check("A4", "legacy_id 행 1개", len(rows_a) == 1, len(rows_a))

    # B. 같은 배치·다른 payload
    b1 = payload(leg_b, "동시성 드라이버 B-1 " + stamp)
    b2 = payload(leg_b, "동시성 드라이버 B-2 " + stamp)
    res = concurrent(lambda i: c.rpc("import_local_backup", {"p_batch_id": batch_b, "p_payload": b1 if i == 0 else b2}))
    codes = sorted(r[0] for r in res)
    ok_b = codes == [200, 400]
    check("B1", "한쪽 200 · 한쪽 400", ok_b, codes)
    msg = json.dumps([r[1] for r in res], ensure_ascii=False)
    check("B2", "거부 사유 batch_payload_mismatch", "batch_payload_mismatch" in msg, msg[:160])
    rows_b = c.tasks(leg_b)
    check("B3", "부분 쓰기 0(행 1개)", len(rows_b) == 1, len(rows_b))

    # C. 다른 배치·같은 legacy_id
    stamp2 = stamp + "-c"
    res = concurrent(lambda i: c.rpc("import_local_backup", {
        "p_batch_id": "concdrv-c1-" + stamp2 if i == 0 else "concdrv-c2-" + stamp2,
        "p_payload": payload("concdrv-c-" + stamp2, "동시성 드라이버 C-" + str(i + 1) + " " + stamp2)}))
    codes = [r[0] for r in res]
    check("C1", "두 배치 모두 200", codes == [200, 200], codes)
    rows_c = c.tasks("concdrv-c-" + stamp2)
    check("C2", "같은 legacy_id 는 1행", len(rows_c) == 1, len(rows_c))
    ins = sum((r[1] or {}).get("inserted", 0) for r in res)
    check("C3", "합계 inserted=1", ins == 1, ins)
    # H2 — 진 쪽은 서버 오류(5xx/unique_violation)가 아니라 충돌 신호를 받아야 한다.
    hur = [r for r in res if r[0] >= 500]
    signals = [(r[1] or {}).get("version_conflict", 0) for r in res]
    check("C4", "동시 신규 생성: 5xx 없음", not hur, [r[0] for r in res])
    check("C5", "동시 신규 생성: 진 쪽이 충돌 근거를 반환(version_conflict≥1)",
          sum(1 for v in signals if v) == 1 and sum(1 for r in res if (r[1] or {}).get("conflicts")) == 1,
          [{"status": r[0], "version_conflict": (r[1] or {}).get("version_conflict"),
            "conflicts": (r[1] or {}).get("conflicts")} for r in res])

    # D. 실패 후 같은 배치 재시도
    batch_d = "concdrv-d-" + stamp
    bad = {"schema_version": 1, "tasks": [{"legacy_id": "concdrv-d-" + stamp, "part_id": "CHIEF",
                                          "title": "", "expected_version": 0}]}
    st1, d1 = c.rpc("import_local_backup", {"p_batch_id": batch_d, "p_payload": bad})
    check("D1", "잘못된 payload 거부", st1 == 400, st1)
    st2, d2 = c.rpc("import_local_backup", {"p_batch_id": batch_d,
                                           "p_payload": payload("concdrv-d-" + stamp, "동시성 드라이버 D " + stamp)})
    check("D2", "같은 배치로 정상 재시도", st2 == 200 and (d2 or {}).get("inserted") == 1, [st2, d2])

    extra_legs = []
    # E. 사용자 수정 vs 이관 (G6) — 수정 먼저 / 이관 먼저 / 동시
    leg_e = "concdrv-e-" + stamp
    st_e0, _ = c.rpc("import_local_backup", {"p_batch_id": "concdrv-e0-" + stamp,
                                             "p_payload": payload(leg_e, "동시성 드라이버 E 초기 " + stamp)})
    row_e = next(iter(c.tasks(leg_e)), None)
    check("E1", "기준 행 준비", st_e0 == 200 and bool(row_e), [st_e0, row_e and row_e.get("version")])
    if row_e:
        base_v = row_e["version"]
        # (A) 수정 먼저 → 이관은 덮지 않는다
        st_u, _ = c.rpc("update_task", {"p_id": row_e["id"], "p_expected_version": base_v,
                                        "p_patch": {"title": "사용자 수정 " + stamp}})
        st_i, d_i = c.rpc("import_local_backup", {"p_batch_id": "concdrv-ea-" + stamp,
                                                 "p_payload": payload(leg_e, "이관 값 " + stamp, base_v)})
        after = c.tasks(leg_e)
        kept = bool(after) and after[0]["title"] == "사용자 수정 " + stamp
        signalled = (d_i or {}).get("version_conflict", 0) > 0 or (d_i or {}).get("protected", 0) > 0
        check("E2", "수정 먼저: 사용자 값 보존·이관이 신호를 남김", st_u == 200 and st_i == 200 and kept and signalled,
              [st_u, st_i, d_i, after and after[0].get("title")])

        # (B) 이관 먼저 → 사용자 수정은 충돌(409 또는 500·40001)
        leg_e2 = "concdrv-e2-" + stamp
        c.rpc("import_local_backup", {"p_batch_id": "concdrv-e2a-" + stamp,
                                      "p_payload": payload(leg_e2, "이관 기준 " + stamp)})
        row_e2 = next(iter(c.tasks(leg_e2)), None)
        base2 = row_e2["version"] if row_e2 else None
        st_i2, _ = c.rpc("import_local_backup", {"p_batch_id": "concdrv-e2b-" + stamp,
                                                "p_payload": payload(leg_e2, "이관 먼저 " + stamp, base2)})
        st_u2, d_u2 = c.rpc("update_task", {"p_id": row_e2["id"], "p_expected_version": base2,
                                            "p_patch": {"title": "사용자 수정 B " + stamp}})
        after2 = c.tasks(leg_e2)
        conflict_signal = st_u2 in (409, 500) and (d_u2 or {}).get("code") == "40001"
        check("E3", "이관 먼저: 사용자 수정이 충돌 신호(409/500·40001)",
              st_i2 == 200 and conflict_signal and len(after2) == 1, [st_i2, st_u2, d_u2])

        # (C) 동시 실행 → 행 1개, 조용한 덮어쓰기 없음
        leg_e3 = "concdrv-e3-" + stamp
        c.rpc("import_local_backup", {"p_batch_id": "concdrv-e3a-" + stamp,
                                      "p_payload": payload(leg_e3, "동시 기준 " + stamp)})
        row_e3 = next(iter(c.tasks(leg_e3)), None)
        base3 = row_e3["version"] if row_e3 else 1
        res = concurrent(lambda i: (
            c.rpc("update_task", {"p_id": row_e3["id"], "p_expected_version": base3,
                                  "p_patch": {"title": "사용자 동시 " + stamp}}) if i == 0
            else c.rpc("import_local_backup", {"p_batch_id": "concdrv-e3b-" + stamp,
                                               "p_payload": payload(leg_e3, "이관 동시 " + stamp, base3)})))
        upd, imp = res
        after3 = c.tasks(leg_e3)
        update_won = upd[0] == 200
        silent = update_won and after3 and after3[0]["title"] != "사용자 동시 " + stamp
        check("E4", "동시: 같은 legacy_id 행 1개 유지", len(after3) == 1, len(after3))
        check("E5", "동시: 사용자 수정이 조용히 덮이지 않음", not silent,
              [upd[0], imp[0], after3 and after3[0].get("title")])
        check("E6", "동시: 수정이 실패하면 충돌 신호를 받음",
              update_won or (upd[0] in (409, 500) and (upd[1] or {}).get("code") == "40001"),
              [upd[0], upd[1]])
        extra_legs.extend([leg_e2, leg_e3])

    # 감사 로그(선택)
    st, logs = c.req("/rest/v1/activity_logs?entity_id=eq." + urllib.parse.quote(batch_a) + "&select=action")
    if st == 200 and isinstance(logs, list):
        check("G1", "감사 로그 import 1 + replay 1", len(logs) == 2, logs)
    else:
        check("G1", "감사 로그 확인(SKIP — SQL 필요)", True, f"HTTP {st} — 클라이언트 조회 불가, verify_import_concurrency.sh 로 확인")

    # 정리 및 정리 확인
    left = cleanup(c, [leg_a, leg_b, "concdrv-c-" + stamp2, "concdrv-d-" + stamp, leg_e] + extra_legs)
    check("F1", "합성 업무 정리 확인(남은 행 0)", len(left) == 0, left)
    print("\n정리: 합성 업무는 소프트 삭제했습니다. 장부·감사 로그는 남으므로 아래를 스테이징에서 실행하세요.")
    print(f"  delete from public.activity_logs where entity_id like 'concdrv-%{stamp[:12]}%';")
    print(f"  delete from public.tasks where legacy_id like 'concdrv-%{stamp[:12]}%';")
    print(f"  delete from private.migration_batches where batch_id like 'concdrv-%{stamp[:12]}%';")

    passed = sum(1 for r in RESULTS if r["ok"])
    print(f"\n=== {passed}/{len(RESULTS)} PASS ===")
    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump({"url": url, "summary": {"pass": passed, "total": len(RESULTS)}, "results": RESULTS},
                      f, ensure_ascii=False, indent=2)
        print("JSON:", args.json)
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
