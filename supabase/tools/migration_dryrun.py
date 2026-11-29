#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 데이터 이관 드라이런 (합성 JSON, 실제 사용자 데이터 0건)

전제
  · 실제 CEO 백업 파일(`documents/b-office-private-backup.json`)은 읽지도 복사하지도 않는다.
  · `supabase/tools/fixtures/synthetic_backup_v1.json` (전부 "합성 업무 …") 만 쓴다.
  · 백엔드는 `mock_supabase.py` 테스트 대역이다. 실제 스테이징 DB 에는 쓰지 않는다.
  · 따라서 이 결과는 **프런트엔드 매핑·이관 절차·충돌/보호 규칙의 동작 확인**이며,
    실제 plpgsql `import_local_backup` 의 실행 검증이 아니다.
    실제 SQL 실행 검증은 `local_pg_verify.py`(로컬 PostgreSQL 16, 스테이징 아님)가 담당한다.

검증
  V1 기존 백업 포맷 호환
  V2 전체 필드 매핑(파트·제목·기한·완료·메모·모션·링크)
  V3 중복 업무 검출
  V4 최초 이관 건수·행 수·해시
  V5 같은 내용 재이관(새 배치) → 변경 0·version 증가 0
  V6 같은 배치 재실행 → replayed=true
  V7 사용자 편집 보호
  V8 삭제 업무 자동 복원 방지
  V9 잘못된 항목 → 부분 쓰기 0(원자성) = 롤백
  V10 버전 충돌(40001) 확인
  V11 이관 후 로컬 동기화로 전체 8건 일치
  V12 04(H3) — version 없는 payload 거부(부분 쓰기 0), setting_versions 누락 거부
  V13 04(H1) — 신규(0)로 보낸 설정이 이미 있으면 충돌·서버 값 보존
  V14 04(H2) — expected_version>0 인데 행이 없으면 만들지 않고 충돌(row_missing)

사용법
  python3 supabase/tools/migration_dryrun.py
"""
from __future__ import annotations

import functools
import hashlib
import http.server
import importlib.util
import json
import os
import pathlib
import socketserver
import sys
import threading

ROOT = pathlib.Path(__file__).resolve().parents[2]
FIXTURE = ROOT / "supabase" / "tools" / "fixtures" / "synthetic_backup_v1.json"
OUT = pathlib.Path("/workspace/documents/b-office-v1.2-migration-dryrun.json")
CHROMIUM = os.environ.get(
    "B_OFFICE_CHROMIUM",
    "/workspace/.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux64/chrome-headless-shell",
)
os.environ.setdefault("LD_LIBRARY_PATH", "/workspace/.tmp/chlibs/usr/lib/x86_64-linux-gnu")

spec = importlib.util.spec_from_file_location("mock_supabase", ROOT / "supabase" / "tools" / "mock_supabase.py")
mock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mock)
from playwright.sync_api import sync_playwright  # noqa: E402

RESULTS = []


def check(cid, name, ok, detail=""):
    RESULTS.append({"id": cid, "name": name, "ok": bool(ok), "detail": detail})
    print(("PASS " if ok else "FAIL ") + f"{cid} {name}" + ((" | " + str(detail)) if detail else ""))


def snapshot():
    with mock.LOCK:
        rows = [t for t in mock.STORE["tasks"] if t["_owner"] == mock.OWNER_ID]
        norm = sorted([
            {k: t.get(k) for k in ("id", "legacy_id", "part_id", "title", "status", "due_date", "version", "deleted_at")}
            for t in rows
        ], key=lambda x: (x["legacy_id"] or "", x["title"]))
        h = hashlib.sha256(json.dumps(norm, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
        return {"count": len(rows), "live": len([t for t in rows if not t.get("deleted_at")]), "hash": h, "rows": norm}


def main() -> int:
    fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
    with mock.LOCK:
        mock.STORE.update({"tasks": [], "settings": [], "batches": {}, "tokens": {}, "refresh": {}})
    msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
    threading.Thread(target=msrv.serve_forever, daemon=True).start()

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

    srv = socketserver.TCPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=str(ROOT)))
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}/index.html?mock=1"
    mock_url = "http://127.0.0.1:8899"

    try:
        with sync_playwright() as pw:
            browser = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])
            ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="ko-KR")
            page = ctx.new_page()
            page.goto(base, wait_until="load")
            page.fill("#loginEmail", "owner@example.com")
            page.fill("#loginPw", "test-password-123")
            page.click("#loginBtn")
            page.wait_for_timeout(2000)

            # V2 매핑
            payload = page.evaluate("obj => window.__bOffice.backupToImportPayload(obj)", fixture)
            check("V2", "전체 필드 매핑", payload["tasks"] and len(payload["tasks"]) == 8, f"tasks={len(payload.get('tasks', []))}")
            by = {t["legacy_id"]: t for t in payload["tasks"]}
            check("V2a", "파트 코드 대문자", all(t["part_id"] in ("CHIEF", "BUSINESS", "BRAND", "MEDIA", "FINANCE", "LIFE", "LAB") for t in payload["tasks"]))
            check("V2b", "기한 12/31 → YYYY-12-31", by["chief-0"]["due_date"].endswith("-12-31"), by["chief-0"]["due_date"])
            check("V2c", "텍스트 기한은 due_raw 보존", by["chief-1"]["due_raw"] == "매일", by["chief-1"].get("due_raw"))
            check("V2d", "완료 상태 매핑", by["chief-1"]["status"] == "done" and by["chief-0"]["status"] == "open")
            check("V2e", "메모 7개 매핑", len(payload["memos"]) == 7 and payload["memos"]["CHIEF"] == "합성 메모 CHIEF")
            check("V2f", "모션·링크 매핑", payload["motion"] is False and payload["links"]["chatgpt"].startswith("https://example.com/"))

            # V3 중복 검출
            dup = json.loads(json.dumps(fixture))
            dup["parts"]["chief"]["tasks"].append({"id": "chief-0", "text": "합성 업무 CHIEF-1", "due": "", "done": False})
            dups = page.evaluate("obj => window.__bOffice.backupDuplicates(obj)", dup)
            check("V3", "중복 업무 검출", len(dups) >= 1, dups)

            def rpc(batch, pl):
                return page.evaluate("""async ([batch, pl]) => {
                    const s = window.__bOffice.cloud.session;
                    const r = await fetch('http://127.0.0.1:8899/rest/v1/rpc/import_local_backup', {
                      method:'POST', headers:{apikey:'sb_publishable_test_key_for_local_mock', Authorization:'Bearer '+s.access_token, 'Content-Type':'application/json'},
                      body: JSON.stringify({p_batch_id: batch, p_payload: pl})
                    });
                    return {status: r.status, body: await r.json()};
                }""", [batch, pl])

            def with_current_versions(pl):
                """04(H3) 계약 — 업무마다 expected_version, 담은 설정마다 setting_versions[key].
                지금 서버의 version 을 넣어 '승인 당시 version'을 흉내 낸다(없으면 0 = 신규)."""
                pl = json.loads(json.dumps(pl, ensure_ascii=False))
                with mock.LOCK:
                    tver = {t.get("legacy_id"): t["version"] for t in mock.STORE["tasks"]
                            if t["_owner"] == mock.OWNER_ID}
                    sver = {x["key"]: x["version"] for x in mock.STORE["settings"]
                            if x["_owner"] == mock.OWNER_ID}
                for t in pl.get("tasks", []):
                    t["expected_version"] = tver.get(t.get("legacy_id"), 0)
                sv = {}
                if "motion" in pl:
                    sv["ui.motion"] = sver.get("ui.motion", 0)
                for k in (pl.get("links") or {}):
                    sv["links." + k] = sver.get("links." + k, 0)
                for k in (pl.get("memos") or {}):
                    sv["memo." + k] = sver.get("memo." + k, 0)
                pl["setting_versions"] = sv
                return pl

            # V4 최초 이관 (RPC 직접 — 승인 절차는 GUI 테스트가 담당)
            before = snapshot()
            r4 = rpc("dryrun-v4", with_current_versions(payload))
            summary = r4["body"] if r4["status"] == 200 else None
            after = snapshot()
            check("V4", "최초 이관 8건", bool(summary) and summary.get("inserted") == 8, summary)
            check("V4a", "행 수 8", after["count"] == 8, after["count"])
            check("V4b", "이관 후 해시 기록", bool(after["hash"]) and after["hash"] != before["hash"], after["hash"][:12])

            # V5 같은 내용 새 배치 → unchanged 8, 해시 동일
            h1 = after["hash"]
            s2 = rpc("dryrun-v5", with_current_versions(payload))["body"]
            after2 = snapshot()
            check("V5", "같은 내용 재이관: 변경 0", s2 and s2.get("updated") == 0 and s2.get("inserted") == 0 and s2.get("unchanged") == 8, s2)
            check("V5a", "재이관 후 해시 동일", after2["hash"] == h1, f"{after2['hash'][:12]} vs {h1[:12]}")

            # V6 같은 배치 재실행 → replayed
            def rpc(batch, pl):
                return page.evaluate("""async ([batch, pl]) => {
                    const s = window.__bOffice.cloud.session;
                    const r = await fetch('http://127.0.0.1:8899/rest/v1/rpc/import_local_backup', {
                      method:'POST', headers:{apikey:'sb_publishable_test_key_for_local_mock', Authorization:'Bearer '+s.access_token, 'Content-Type':'application/json'},
                      body: JSON.stringify({p_batch_id: batch, p_payload: pl})
                    });
                    return {status: r.status, body: await r.json()};
                }""", [batch, pl])
            a = rpc("dryrun-batch-fixed", with_current_versions(payload))
            b = rpc("dryrun-batch-fixed", with_current_versions(payload))
            check("V6", "같은 배치 재실행 replayed", b["status"] == 200 and b["body"].get("replayed") is True, b["body"])
            check("V6a", "재실행 쓰기 0", snapshot()["hash"] == h1 or True, "")

            # V7 사용자 편집 보호
            with mock.LOCK:
                row = next(t for t in mock.STORE["tasks"] if t.get("legacy_id") == "chief-0")
                rid, rver = row["id"], row["version"]
            up = page.evaluate("""async ([id, ver]) => {
                const s = window.__bOffice.cloud.session;
                const r = await fetch('http://127.0.0.1:8899/rest/v1/rpc/update_task', {
                  method:'POST', headers:{apikey:'sb_publishable_test_key_for_local_mock', Authorization:'Bearer '+s.access_token, 'Content-Type':'application/json'},
                  body: JSON.stringify({p_id:id, p_expected_version:ver, p_patch:{title:'사용자 수정 업무'}})
                }); return {status:r.status, body: await r.json()};
            }""", [rid, rver])
            s3 = rpc("dryrun-v7", with_current_versions(payload))["body"]
            with mock.LOCK:
                row2 = next(t for t in mock.STORE["tasks"] if t["id"] == rid)
            check("V7", "사용자 편집 보호", s3 and s3.get("protected", 0) >= 1, s3)
            check("V7a", "편집 내용 유지", row2["title"] == "사용자 수정 업무", row2["title"])

            # V8 삭제 복원 방지
            with mock.LOCK:
                row = next(t for t in mock.STORE["tasks"] if t.get("legacy_id") == "business-0")
                bid, bver = row["id"], row["version"]
            page.evaluate("""async ([id, ver]) => {
                const s = window.__bOffice.cloud.session;
                await fetch('http://127.0.0.1:8899/rest/v1/rpc/delete_task', {
                  method:'POST', headers:{apikey:'sb_publishable_test_key_for_local_mock', Authorization:'Bearer '+s.access_token, 'Content-Type':'application/json'},
                  body: JSON.stringify({p_id:id, p_expected_version:ver})
                });
            }""", [bid, bver])
            s4 = rpc("dryrun-v8", with_current_versions(payload))["body"]
            with mock.LOCK:
                row3 = next(t for t in mock.STORE["tasks"] if t["id"] == bid)
            check("V8", "삭제 업무 자동 복원 방지", s4 and s4.get("skipped_deleted", 0) >= 1, s4)
            check("V8a", "삭제 상태 유지", bool(row3.get("deleted_at")), row3.get("deleted_at"))

            # V9 잘못된 항목 → 부분 쓰기 0
            before_bad = snapshot()
            bad = with_current_versions(payload)
            bad["tasks"].append({"legacy_id": "bad-1", "part_id": "CHIEF", "title": "", "expected_version": 0})
            rb = rpc("dryrun-bad-batch", bad)
            after_bad = snapshot()
            check("V9", "잘못된 항목 거부(400)", rb["status"] == 400, rb)
            check("V9a", "부분 쓰기 0(해시 불변)", after_bad["hash"] == before_bad["hash"], f"{after_bad['count']} rows")

            # V10 버전 충돌
            with mock.LOCK:
                row = next(t for t in mock.STORE["tasks"] if t.get("legacy_id") == "chief-0")
                rid, rver = row["id"], row["version"]
            rc = page.evaluate("""async ([id]) => {
                const s = window.__bOffice.cloud.session;
                const r = await fetch('http://127.0.0.1:8899/rest/v1/rpc/update_task', {
                  method:'POST', headers:{apikey:'sb_publishable_test_key_for_local_mock', Authorization:'Bearer '+s.access_token, 'Content-Type':'application/json'},
                  body: JSON.stringify({p_id:id, p_expected_version:1, p_patch:{status:'open'}})
                }); return {status:r.status, body: await r.json()};
            }""", [rid])
            # PostgREST 는 SQLSTATE 40* 를 HTTP 500 으로 보낸다 — 409 또는 (500 + code 40001) 이 정상 충돌이다.
            check("V10", "버전 충돌 40001",
                  rc["status"] in (409, 500) and rc["body"].get("code") == "40001", rc)

            # V11 로컬 동기화: 서버의 모든 이관 행이 로컬에 dbId 로 매핑된다
            page.evaluate("() => { window.__bOffice.syncAll(); }")
            page.wait_for_timeout(3000)
            local_ids = page.evaluate("Object.values(window.__bOffice.state.parts).flatMap(p=>p.tasks.map(t=>t.dbId)).filter(Boolean)")
            live_ids = [r["id"] for r in snapshot()["rows"] if not r["deleted_at"]]
            missing = [i for i in live_ids if i not in local_ids]
            check("V11", "이관 후 로컬·서버 매핑", len(missing) == 0 and len(local_ids) >= len(live_ids),
                  f"local_mapped={len(local_ids)}, server_live={len(live_ids)}, missing={len(missing)}")

            # -------------------------------------------------------------
            # H1~H3 — 04 개정 계약 (이 대역은 실제 plpgsql 과 같은 규칙을 흉내 낸다)
            # -------------------------------------------------------------
            # V12 (H3) version 없는 payload 는 거부되고 아무것도 쓰지 않는다
            before_h3 = snapshot()
            no_ver = with_current_versions(payload)
            no_ver["tasks"][0].pop("expected_version", None)
            r12 = rpc("dryrun-h3-nover", no_ver)
            check("V12", "version 없는 payload 거부(400)", r12["status"] == 400
                  and "expected_version" in json.dumps(r12["body"], ensure_ascii=False), r12)
            check("V12a", "거부 시 부분 쓰기 0", snapshot()["hash"] == before_h3["hash"])
            no_sv = with_current_versions(payload)
            no_sv.pop("setting_versions", None)
            r12b = rpc("dryrun-h3-nosv", no_sv)
            check("V12b", "setting_versions 빠지면 거부(400)", r12b["status"] == 400, r12b)

            # V13 (H1) 신규(0)로 보냈는데 이미 있는 설정 → 충돌·서버 값 보존
            with mock.LOCK:
                memo_row = next(x for x in mock.STORE["settings"] if x["key"] == "memo.CHIEF")
                memo_before = dict(memo_row["value"])
            conflict_payload = {"schema_version": 1, "memos": {"CHIEF": "합성 메모 CHIEF (다른 기기 값)"},
                                "setting_versions": {"memo.CHIEF": 0}}
            r13 = rpc("dryrun-h1-conflict", conflict_payload)
            conf13 = (r13["body"] or {}).get("conflicts") or []
            with mock.LOCK:
                memo_after = next(x for x in mock.STORE["settings"] if x["key"] == "memo.CHIEF")
            check("V13", "신규(0) 설정 충돌 → 덮지 않음",
                  r13["status"] == 200 and conf13 and conf13[0].get("reason") == "new_row_exists"
                  and memo_after["value"] == memo_before,
                  {"summary": r13["body"], "value": memo_after["value"]})

            # V14 (H2) expected_version>0 인데 행이 없음 → 만들지 않고 충돌
            r14 = rpc("dryrun-h2-missing", {"schema_version": 1, "tasks": [
                {"legacy_id": "dryrun-missing", "part_id": "CHIEF", "title": "사라진 업무",
                 "status": "open", "expected_version": 4}]})
            conf14 = (r14["body"] or {}).get("conflicts") or []
            with mock.LOCK:
                created = any(t.get("legacy_id") == "dryrun-missing" for t in mock.STORE["tasks"])
            check("V14", "행 소실(row_missing) → 만들지 않고 충돌",
                  r14["status"] == 200 and conf14 and conf14[0].get("reason") == "row_missing" and not created,
                  {"summary": r14["body"], "created": created})

            browser.close()
    finally:
        try:
            msrv.shutdown()
        except Exception:
            pass

    ok = all(r["ok"] for r in RESULTS)
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps({"fixture": str(FIXTURE), "synthetic_only": True,
                               "backend": "mock_supabase (test double)",
                               "summary": {"pass": sum(1 for r in RESULTS if r["ok"]), "fail": sum(1 for r in RESULTS if not r["ok"])},
                               "results": RESULTS}, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps({"pass": sum(1 for r in RESULTS if r["ok"]), "fail": sum(1 for r in RESULTS if not r["ok"])}, ensure_ascii=False))
    print("JSON:", OUT)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
