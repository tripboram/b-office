#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
K1 후속 — `migTaskOnServer()` / `migSettingOnServer()` 의 4xx·비정상 응답 처리 검증 (로컬 mock)

확인하는 것
  · 404 P0002·명시적 0행(200 []) 만 `absent` 로 확정한다
  · 그 밖의 4xx(400·408·422·429)·비정상 응답(배열 아님·행 스키마 이상)·네트워크 실패는 `unknown`
  · 다른 확인 키에서 행을 찾으면 4xx 가 있어도 `found` (성공이 우선)
  · 4xx 뒤에 아무 키에서도 행을 못 찾으면 `absent` 가 아니라 `unknown` (행 없음으로 확정하지 않는다)
  · 실제 장부 경로(migConfirmTask)에서도 4xx 는 verifying(확인 대기) — done·failed 아님

사용법
  python3 supabase/tools/browser_test_unknown.py
"""
from __future__ import annotations

import functools
import http.server
import importlib.util
import json
import os
import pathlib
import socketserver
import sys
import threading

ROOT = pathlib.Path(__file__).resolve().parents[2]
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-pre-prod-results/unknown-shots")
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


def check(name, ok, detail=""):
    RESULTS.append((name, bool(ok), detail))
    print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)) if detail else ""))


def reset_mock():
    with mock.LOCK:
        mock.STORE["tasks"] = []
        mock.STORE["settings"] = []
        mock.STORE["batches"] = {}
        mock.STORE["tokens"] = {}
        mock.STORE["refresh"] = {}
        mock.STORE["faults"] = []
        mock.STORE["rpc"] = []
        mock.STORE["counters"] = {"update_task": 0}


def put_task(legacy_id, title, part="CHIEF", done=False):
    with mock.LOCK:
        row = {
            "id": mock.new_id(), "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
            "part_id": part, "title": title, "detail": None, "status": "done" if done else "open",
            "due_date": None, "legacy_id": legacy_id, "metadata": {"local_id": legacy_id}, "version": 1,
            "source": "test", "idempotency_key": "v1:" + legacy_id, "user_edited": False,
            "created_at": mock.now(), "updated_at": mock.now(), "_done_at": None, "deleted_at": None,
        }
        mock.STORE["tasks"].append(row)
        return row


def put_setting(key, value):
    with mock.LOCK:
        row = {"key": key, "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
               "value": value, "version": 1, "user_edited": False}
        mock.STORE["settings"].append(row)
        return row


def fault(page, **kw):
    page.evaluate(
        "f => fetch('http://127.0.0.1:8899/__mock/fault',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(f)})",
        kw)


def clear_faults(page):
    page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/faults/clear',{method:'POST'})")


def login(page, email="owner@example.com", pw="test-password-123"):
    page.fill("#loginEmail", email)
    page.fill("#loginPw", pw)
    page.click("#loginBtn")


def wait_until(page, expr, timeout=25000):
    page.wait_for_function(expr, timeout=timeout)
    return True


def wait_ready(page, timeout=25000):
    wait_until(page, "() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout)


def wait_saved(page, timeout=25000):
    wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') !== 'saving'", timeout)


def probe_task(page, entry, local_id):
    return page.evaluate(
        "a => window.__bOffice.migTaskOnServer(a.entry, a.localId)", {"entry": entry, "localId": local_id})


def probe_setting(page, entry):
    return page.evaluate("e => window.__bOffice.migSettingOnServer(e)", entry)


def states(page, kind="tasks"):
    led = page.evaluate("() => window.__bOffice.migLedger()") or {}
    return {k: v.get("state") for k, v in ((led.get("followup") or {}).get(kind) or {}).items()}


def legacy_board(tasks, memo="", motion=True, links=None):
    parts = {p: {"memo": "", "tasks": []} for p in
             ["chief", "business", "brand", "media", "finance", "life", "lab"]}
    parts["chief"]["memo"] = memo
    for t in tasks:
        parts[t.pop("part", "chief")]["tasks"].append(t)
    return {"version": 1, "motion": motion,
            "links": links if links is not None else {"chatgpt": "", "hixfield": ""},
            "parts": parts}


def main() -> int:
    SHOTS.mkdir(parents=True, exist_ok=True)
    reset_mock()
    msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
    threading.Thread(target=msrv.serve_forever, daemon=True).start()

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

    srv = socketserver.TCPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=str(ROOT)))
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}/index.html?mock=1"

    console, pageerrors = [], []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])
        ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="ko-KR")
        page = ctx.new_page()
        page.on("dialog", lambda d: d.accept())
        page.on("console", lambda m: console.append(m.type + ": " + m.text) if m.type == "error" else None)
        page.on("pageerror", lambda e: pageerrors.append(str(e)))
        page.goto(base, wait_until="load")
        page.wait_for_timeout(250)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)

        # =================================================================
        # A. migTaskOnServer — 응답 케이스 행렬 (단위)
        # =================================================================
        row = put_task("u1", "승인 값", part="CHIEF")
        entry = {"dbId": row["id"], "legacyId": "u1",
                 "item": {"id": "u1", "text": "승인 값", "due": "", "done": False, "partId": "chief"}}
        page.evaluate("() => window.__bOffice.syncAll({})")
        page.wait_for_timeout(600)

        r = probe_task(page, entry, "u1")
        check("A-대조군: 행 있음·값 일치 → found", r.get("status") == "found", r.get("status"))

        cases = [
            ("status:400", "server", "400"),
            ("status:422", "server", "422"),
            ("status:408", "server", "408"),      # classify=retry → 확인 불가(unknown)
            ("status:429", "server", "429"),
            ("status:401", "auth", "401"),
            ("status:403", "auth", "403"),
            ("status:500", "server", "500"),
            ("object_body", "server", "200-비배열"),
            ("html_body", "server", "200-빈본문"),
            ("no_id_row", "server", "200-스키마이상"),
            ("drop_connection", "network", "네트워크"),
        ]
        for mode, want_reason, label in cases:
            clear_faults(page)
            for p_ in ("rest/v1/tasks?id=eq.", "rest/v1/tasks?idempotency_key=eq.", "rest/v1/tasks?legacy_id=eq."):
                fault(page, path=p_, mode=mode)
            r = probe_task(page, entry, "u1")
            clear_faults(page)
            check(f"A: {label} → unknown(행 없음 아님) · 사유 {want_reason}",
                  r.get("status") == "unknown" and r.get("reason") == want_reason,
                  (r.get("status"), r.get("reason"), r.get("http")))

        # 404 P0002 — 서버가 '없다'고 답한 경우만 absent
        clear_faults(page)
        fault(page, path="rest/v1/tasks?id=eq.", mode="missing_p0002")
        r = probe_task(page, entry, "u1")
        clear_faults(page)
        check("A: 404 P0002 → absent", r.get("status") == "absent", r)

        # 명시적 0행(200 []) → absent
        clear_faults(page)
        r = probe_task(page, {"dbId": "00000000-0000-4000-8000-000000000000", "item": {"id": "nope", "text": "x"}},
                       "nope")
        check("A: 200 [] (세 키 모두 0행) → absent", r.get("status") == "absent", r)

        # 4xx 가 있어도 다른 키에서 행을 찾으면 found
        clear_faults(page)
        fault(page, path="rest/v1/tasks?id=eq.", mode="status:400")
        r = probe_task(page, entry, "u1")
        clear_faults(page)
        check("A: id 조회 400 → 멱등 키에서 found (성공 우선)", r.get("status") == "found", r)

        # 4xx + 다른 키 0행 → absent 가 아니라 unknown
        clear_faults(page)
        fault(page, path="rest/v1/tasks?id=eq.", mode="status:400")
        r = probe_task(page, {"dbId": "00000000-0000-4000-8000-000000000000",
                              "item": {"id": "gone", "text": "사라진 값"}}, "gone")
        clear_faults(page)
        check("A: id 400 + 나머지 0행 → unknown (absent 로 확정하지 않음)", r.get("status") == "unknown", r)

        # =================================================================
        # B. migSettingOnServer — 같은 규칙
        # =================================================================
        put_setting("memo.CHIEF", {"text": "서버 메모"})
        s_entry = {"key": "memo.CHIEF", "value": {"text": "내 메모"}, "previewVersion": 1}
        r = probe_setting(page, s_entry)
        check("B-대조군: 설정 행 있음 → found", r.get("status") == "found", r.get("status"))
        for mode, label in (("status:400", "400"), ("object_body", "200-비배열"), ("status:429", "429")):
            clear_faults(page)
            fault(page, path="rest/v1/settings?key=eq.", mode=mode)
            r = probe_setting(page, s_entry)
            clear_faults(page)
            check(f"B: 설정 {label} → unknown", r.get("status") == "unknown", r)
        clear_faults(page)
        r = probe_setting(page, {"key": "links.hixfield", "value": {"url": "x"}})
        check("B: 설정 0행(200 []) → absent", r.get("status") == "absent", r)

        # =================================================================
        # C. 실제 장부 경로 — 4xx 는 verifying(확인 대기), done·failed 아님
        # =================================================================
        reset_mock()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)
        put_task("j1-u", "서버 원래 값")
        page.reload(wait_until="load")
        page.wait_for_timeout(2200)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([{"id": "j1-u", "text": "이 기기 값 U", "due": "", "done": False}]), ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2200)
        page.click("#migrationBannerOpen")
        wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
        page.wait_for_timeout(250)
        with mock.LOCK:
            mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != "j1-u"]
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        wait_until(page, "() => /실패/.test(document.getElementById('migResult').textContent)", 15000)
        page.evaluate("""() => {
          const b = [...document.querySelectorAll('#migResult button')].find(x => x.textContent.includes('확인 필요'));
          if (b) b.click();
        }""")
        page.wait_for_timeout(350)
        # 장부를 '확인 대기'로 두고 서버 조회 경로를 강제한다(큐는 비어 있고 서버 행도 아직 없다).
        page.evaluate("() => window.__bOffice.dropAllQueue()")
        page.evaluate("""() => {
          const b = window.__bOffice, rec = b.pendingMigration();
          const key = Object.keys(rec.followup.tasks)[0];
          rec.followup.tasks[key] = { state: 'verifying', at: new Date().toISOString(), message: '검증용' };
          localStorage.setItem('b-office-v1:migration:' + b.scopeId(), JSON.stringify(rec));
        }""")
        fault(page, path="rest/v1/tasks?id=eq.", mode="status:400")
        fault(page, path="rest/v1/tasks?idempotency_key=eq.", mode="status:400")
        fault(page, path="rest/v1/tasks?legacy_id=eq.", mode="status:400")
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(1200)
        st = states(page).get("missing:j1-u")
        done1 = page.evaluate("() => !!window.__bOffice.state.meta.migrationDone")
        check("C: 조회 400 → verifying(확인 대기)", st == "verifying", st)
        check("C: 조회 400 을 완료로 마감하지 않음", done1 is False, done1)
        check("C: 배너가 '확인 대기'로 표시", "확인 대기" in page.inner_text("#migrationBannerText"),
              page.inner_text("#migrationBannerText"))
        check("C: '행 소실·실패'로 오판하지 않음", st != "failed" and st != "needs_review", st,)
        clear_faults(page)
        # 주입 해제 뒤 실제로 저장된 행(멱등 키)이 나타나면 그때 완료된다
        created = put_task("j1-u", "이 기기 값 U")
        with mock.LOCK:
            created["idempotency_key"] = "v1:j1-u"
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(800)
        page.evaluate("() => window.__bOffice.resumeMigrationIfPending()")
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 20000)
        check("C: 주입 해제 뒤 실제 조회로 완료", ok, states(page))
        page.screenshot(path=str(SHOTS / "01-after-4xx-verify.png"))

        # =================================================================
        # D. probeTaskRow(충돌 경로) — null 대신 상태
        # =================================================================
        reset_mock()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)
        row2 = put_task("c1", "충돌 행")
        r = page.evaluate("id => window.__bOffice.probeTaskRow(id)", row2["id"])
        check("D: 행 있음 → found", r.get("status") == "found", r.get("status"))
        clear_faults(page)
        fault(page, path="rest/v1/tasks?id=eq.", mode="status:403")
        r = page.evaluate("id => window.__bOffice.probeTaskRow(id)", row2["id"])
        check("D: 403 → unknown(행 없음 아님)", r.get("status") == "unknown", r)
        clear_faults(page)
        r = page.evaluate("id => window.__bOffice.probeTaskRow('00000000-0000-4000-8000-000000000001')")
        check("D: 0행 → absent", r.get("status") == "absent", r)
        clear_faults(page)

        real_console = [c for c in console if "injected failure" not in c and "Failed to load resource" not in c]
        check("콘솔 오류 0(주입 응답 제외)", len(real_console) == 0, real_console[:5])
        check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:5])
        ctx.close()
        browser.close()

    total = len(RESULTS)
    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{total} PASS ===")
    out = pathlib.Path("/workspace/documents/b-office-v1.2-pre-prod-results/unknown-results.json")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps([{"name": n, "ok": ok, "detail": str(d)} for n, ok, d in RESULTS],
                              ensure_ascii=False, indent=2), encoding="utf-8")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
