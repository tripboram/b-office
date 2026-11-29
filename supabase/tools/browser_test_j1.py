#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — J1 이관 장부 복구 안전성 브라우저 검증 (Playwright Chromium)

대상: `dev` 의 index.html (로컬 HTTP)
백엔드: supabase/tools/mock_supabase.py (메모리 테스트 대역, 실제 스테이징 미접속)

검증하는 것 (Cel CTO 「I1~I6 최종 검수 및 잔여 보완」 J1)
  · 큐 유실        — 큐에 없고 로컬에도 없다는 이유만으로 done 이 되지 않는다
  · 로컬 항목 유실 — 서버 저장 확인 전에는 done/이관 완료가 아니다. 승인 장부의 원본 값으로 다시 시도된다
  · 응답 유실      — 전송 중에는 queued, 실제 저장이 확인된 뒤에만 done (중복 생성 0)
  · 재접속        — 확인 불가(오프라인) 상태에서는 확인 대기로 남고, 복귀 뒤 확인된 때만 완료
  · 설정 row_missing 응답 유실·재시도 — 값까지 서버와 대조해 완료, 실패로 남기지 않는다
  · 명시적 포기(abandoned)와 저장 성공(done)의 구분

사용법
  python3 supabase/tools/browser_test_j1.py
  B_OFFICE_CHROMIUM=/path/to/chrome-headless-shell python3 supabase/tools/browser_test_j1.py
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
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-j1-j3-shots")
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
MOCK_URL = "http://127.0.0.1:8899"


def check(name: str, ok: bool, detail="") -> None:
    RESULTS.append((name, bool(ok), detail))
    print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)) if detail else ""))


def reset_mock() -> None:
    with mock.LOCK:
        mock.STORE["tasks"] = []
        mock.STORE["settings"] = []
        mock.STORE["batches"] = {}
        mock.STORE["tokens"] = {}
        mock.STORE["refresh"] = {}
        mock.STORE["faults"] = []
        mock.STORE["rpc"] = []
        mock.STORE["counters"] = {"update_task": 0}


def server_tasks():
    with mock.LOCK:
        return [dict(t) for t in mock.STORE["tasks"] if t.get("_owner") == mock.OWNER_ID]


def server_settings():
    with mock.LOCK:
        return [dict(s) for s in mock.STORE["settings"] if s.get("_owner") == mock.OWNER_ID]


def live_rows(title):
    return [t for t in server_tasks() if t.get("title") == title and not t.get("deleted_at")]


def put_task(legacy_id: str, title: str, part="CHIEF", done=False):
    with mock.LOCK:
        row = {
            "id": mock.new_id(), "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
            "part_id": part, "title": title, "detail": None, "status": "done" if done else "open",
            "due_date": None, "legacy_id": legacy_id, "metadata": {}, "version": 1,
            "source": "test", "idempotency_key": None, "user_edited": False,
            "created_at": mock.now(), "updated_at": mock.now(), "_done_at": None, "deleted_at": None,
        }
        mock.STORE["tasks"].append(row)
        return row


def put_setting(key: str, value: dict):
    with mock.LOCK:
        row = {"key": key, "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
               "value": value, "version": 1, "user_edited": False}
        mock.STORE["settings"].append(row)
        return row


def drop_server_task(legacy_id: str) -> None:
    with mock.LOCK:
        mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != legacy_id]


def drop_server_setting(key: str) -> None:
    with mock.LOCK:
        mock.STORE["settings"] = [s for s in mock.STORE["settings"] if s.get("key") != key]


def fault(page, **kw) -> None:
    page.evaluate(
        "f => fetch('http://127.0.0.1:8899/__mock/fault',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(f)})",
        kw,
    )


def clear_faults(page) -> None:
    page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/faults/clear',{method:'POST'})")


def wait_until(page, expr, timeout=20000, arg=None):
    page.wait_for_function(expr, timeout=timeout, arg=arg)
    return True


def legacy_board(tasks, memo="", motion=True, links=None):
    parts = {p: {"memo": "", "tasks": []} for p in
             ["chief", "business", "brand", "media", "finance", "life", "lab"]}
    parts["chief"]["memo"] = memo
    for t in tasks:
        parts[t.pop("part", "chief")]["tasks"].append(t)
    return {"version": 1, "motion": motion,
            "links": links if links is not None else {"chatgpt": "", "hixfield": ""},
            "parts": parts}


def login(page, email="owner@example.com", pw="test-password-123"):
    page.fill("#loginEmail", email)
    page.fill("#loginPw", pw)
    page.click("#loginBtn")


def wait_ready(page, timeout=25000):
    wait_until(page, "() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout)


def wait_saved(page, timeout=25000):
    wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') !== 'saving'", timeout)


def ledger(page):
    return page.evaluate("() => window.__bOffice.migLedger()")


def states(page, kind="tasks"):
    led = ledger(page) or {}
    return {k: v.get("state") for k, v in ((led.get("followup") or {}).get(kind) or {}).items()}


def pending_entry(page, idx=0):
    rec = page.evaluate("() => window.__bOffice.pendingMigration()")
    return (rec or {}).get("approved", {}).get("tasks", [])[idx]


def open_conflict_create(page):
    page.evaluate("""() => {
      const b = [...document.querySelectorAll('#migResult button')].find(x => x.textContent.includes('확인 필요'));
      if (b) b.click();
    }""")
    page.wait_for_timeout(350)


def prep_row_missing(page, legacy, title):
    """서버 행이 승인 전에 사라진(row_missing) 항목을 준비한다 — 바로 생성 선택 직전 상태."""
    reset_mock()
    page.evaluate("() => localStorage.clear()")
    page.reload(wait_until="load")
    page.wait_for_timeout(250)
    login(page)
    wait_ready(page)
    wait_saved(page)
    put_task(legacy, "서버 원래 값")
    page.reload(wait_until="load")
    page.wait_for_timeout(2200)
    page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
        legacy_board([{"id": legacy, "text": title, "due": "", "done": False}]), ensure_ascii=False))
    page.reload(wait_until="load")
    page.wait_for_timeout(2200)
    page.click("#migrationBannerOpen")
    wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
    page.wait_for_timeout(250)
    drop_server_task(legacy)
    page.click("#migApply")
    wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
    wait_until(page, "() => /실패/.test(document.getElementById('migResult').textContent)", 15000)
    open_conflict_create(page)


def main() -> int:
    SHOTS.mkdir(parents=True, exist_ok=True)
    reset_mock()
    msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
    threading.Thread(target=msrv.serve_forever, daemon=True).start()

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

    handler = functools.partial(Quiet, directory=str(ROOT))
    srv = socketserver.TCPServer(("127.0.0.1", 0), handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}/index.html?mock=1"

    console, pageerrors = [], []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])

        def new_ctx(width=1440, height=900):
            ctx = browser.new_context(viewport={"width": width, "height": height}, locale="ko-KR")
            p = ctx.new_page()
            p.on("dialog", lambda d: d.accept())
            p.on("console", lambda m: console.append(m.type + ": " + m.text) if m.type == "error" else None)
            p.on("pageerror", lambda e: pageerrors.append(str(e)))
            p.goto(base, wait_until="load")
            p.wait_for_timeout(250)
            return ctx, p

        # =====================================================================
        # J1-① 큐 유실 — 큐에서도 로컬에서도 사라져도 done 이 아니다
        # =====================================================================
        ctx, page = new_ctx()
        prep_row_missing(page, "j1-a", "이 기기 값 A")
        ctx.set_offline(True)
        page.wait_for_timeout(300)
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(700)
        check("J1-①: 오프라인 생성 요청은 queued(완료 아님)", states(page).get("missing:j1-a") == "queued",
              states(page))
        check("J1-①: 큐에 요청이 남아 있음", len(page.evaluate("() => window.__bOffice.queueDump()")) >= 1,
              page.evaluate("() => window.__bOffice.queueDump()"))
        # 큐 유실 재현: 오프라인 상태에서 대기열을 비운다(앱이 다시 열리며 큐가 사라진 상황과 같다).
        dropped = page.evaluate("() => window.__bOffice.dropAllQueue()")
        check("J1-①: 큐 유실 재현(대기열 0)", dropped == 0, dropped)
        ctx.set_offline(False)
        page.wait_for_timeout(400)
        # 재실행과 같은 경로: reconcileMigrationQueue 가 실제 서버를 조회한다
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(900)
        st = states(page).get("missing:j1-a")
        check("J1-①: 큐 유실 후 done 이 아니다", st != "done", st)
        check("J1-①: 서버 저장 확인 불가 → failed 로 남고 값 보존", st == "failed", st)
        check("J1-①: 이관 완료로 표시되지 않음",
              page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
        ent = pending_entry(page)
        check("J1-①: 승인 장부에 원본 값 보존", (ent or {}).get("item", {}).get("text") == "이 기기 값 A",
              (ent or {}).get("item"))
        check("J1-①: 다시 시도할 수 있도록 needsCreate 표시", (ent or {}).get("needsCreate") is True,
              (ent or {}).get("needsCreate"))
        check("J1-①: 배너가 실패를 알림", "실패" in page.inner_text("#migrationBannerText"),
              page.inner_text("#migrationBannerText"))
        page.screenshot(path=str(SHOTS / "01-j1-queue-lost.png"))
        # 원본 값으로 다시 만들기 → 서버 저장 확인 뒤에만 완료
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        rows = live_rows("이 기기 값 A")
        check("J1-①: 재시도로 서버 저장 확인 후 완료", ok and len(rows) == 1, (ok, len(rows)))
        ctx.close()

        # =====================================================================
        # J1-② 로컬 항목 유실 — 로컬에 없다는 것은 저장 성공의 증거가 아니다
        # =====================================================================
        ctx, page = new_ctx()
        prep_row_missing(page, "j1-b", "이 기기 값 B")
        ctx.set_offline(True)
        page.wait_for_timeout(300)
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(700)
        lid = pending_entry(page)["item"]["id"]
        # 큐도, 이 기기 업무도 사라진 상황
        page.evaluate("() => window.__bOffice.dropAllQueue()")
        removed = page.evaluate("id => window.__bOffice.removeLocalTask(id)", lid)
        check("J1-②: 이 기기 업무 유실 재현", removed is True, removed)
        ctx.set_offline(False)
        page.wait_for_timeout(400)
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(900)
        st = states(page).get("missing:j1-b")
        check("J1-②: 로컬·큐 모두 없어도 done 이 아니다", st != "done", st)
        check("J1-②: 서버에도 없으므로 failed(확인 필요)", st == "failed", st)
        check("J1-②: 이관 완료로 표시되지 않음",
              page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
        check("J1-②: 서버 행은 여전히 0", len(live_rows("이 기기 값 B")) == 0, len(live_rows("이 기기 값 B")))
        check("J1-②: 장부가 '이 기기에 값이 없어 보내지 않음'으로 마감하지 않음",
              "보내지 않음" not in json.dumps(ledger(page), ensure_ascii=False), states(page))
        # 장부의 원본 값으로 다시 만들 수 있다
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        rows = live_rows("이 기기 값 B")
        check("J1-②: 장부 원본 값으로 재생성·저장 확인 후 완료", ok and len(rows) == 1, (ok, len(rows)))
        check("J1-②: 재생성 값이 승인한 원본과 같음", bool(rows) and rows[0].get("title") == "이 기기 값 B",
              rows[0].get("title") if rows else None)
        page.screenshot(path=str(SHOTS / "02-j1-local-lost.png"))
        ctx.close()

        # =====================================================================
        # J1-③ 응답 유실 — done 은 서버 행이 확인된 때만, 중복 생성 0
        # =====================================================================
        ctx, page = new_ctx()
        prep_row_missing(page, "j1-c", "이 기기 값 C")
        fault(page, path="rpc/create_task", mode="lose_response")
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        done_without_row = False
        obs = []
        for _ in range(40):
            page.wait_for_timeout(100)
            st = states(page).get("missing:j1-c")
            n = len(live_rows("이 기기 값 C"))
            if st:
                obs.append((st, n))
            if st == "done" and n == 0:
                done_without_row = True
                break
            if page.evaluate("() => !!window.__bOffice.state.meta.migrationDone"):
                break
        check("J1-③: done 은 서버 행이 확인된 때만 기록", not done_without_row, obs[:12])
        check("J1-③: 서버 행 0건인데 done 으로 먼저 마감하지 않음",
              not any(s == "done" and n == 0 for s, n in obs), obs[:8])
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 30000)
        rows = live_rows("이 기기 값 C")
        check("J1-③: 재시도 후 서버 저장 확인으로 완료", ok, ok)
        check("J1-③: 같은 멱등 키로 중복 생성 0", len(rows) == 1, len(rows))
        check("J1-③: 완료 뒤 이 기기 업무에 서버 id 연결",
              page.evaluate("() => {const t=window.__bOffice.state.parts.chief.tasks.find(x=>x.text==='이 기기 값 C'); return !!(t && t.dbId);}"))
        ctx.close()

        # =====================================================================
        # J1-④ 재접속 — 확인 불가 상태에서는 확인 대기, 복귀 뒤 확인된 때만 완료
        # =====================================================================
        ctx, page = new_ctx()
        prep_row_missing(page, "j1-d", "이 기기 값 D")
        ctx.set_offline(True)
        page.wait_for_timeout(300)
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(700)
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(600)
        st = states(page).get("missing:j1-d")
        check("J1-④: 오프라인 확인 불가 → 확인 대기(queued/verifying)", st in ("queued", "verifying"), st)
        check("J1-④: 오프라인에서 done/이관 완료 아님",
              page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
        # 재접속: 앱을 다시 열어도 대기열이 보존되고, 서버 저장이 확인된 뒤에만 완료된다
        ctx.set_offline(False)
        page.reload(wait_until="load")
        wait_ready(page)
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 30000)
        rows = live_rows("이 기기 값 D")
        check("J1-④: 재접속 후 저장 확인으로 완료", ok, ok)
        check("J1-④: 재접속 후에도 중복 생성 0", len(rows) == 1, len(rows))
        ctx.close()

        # =====================================================================
        # J1-⑤ 설정 row_missing — 응답 유실 후 값 대조로 확인, 재시도
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)
        put_setting("memo.CHIEF", {"text": "서버 메모"})
        page.reload(wait_until="load")
        page.wait_for_timeout(2200)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([], memo="내 메모"), ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2200)
        page.click("#migrationBannerOpen")
        wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
        page.wait_for_timeout(250)
        page.click('input[data-mig-schoice="memo.CHIEF:local"]')
        page.wait_for_timeout(150)
        drop_server_setting("memo.CHIEF")          # 승인 직전에 서버 행이 사라진다(row_missing)
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        wait_until(page, "() => /실패/.test(document.getElementById('migResult').textContent)", 15000)
        open_conflict_create(page)
        sst = states(page, "settings")
        check("J1-⑤: 설정 row_missing 은 failed(확인 필요)", sst.get("memo.CHIEF") == "failed", sst)
        fault(page, path="rpc/upsert_setting", mode="lose_response")
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(1500)
        # 응답은 유실됐지만 서버에는 값이 남았다 → 값 대조로 done, 실패로 남기지 않는다
        sst = states(page, "settings")
        check("J1-⑤: 응답 유실 → 서버 값 대조로 완료(failed 아님)", sst.get("memo.CHIEF") in ("done", None), sst)
        srows = [s for s in server_settings() if s.get("key") == "memo.CHIEF"]
        check("J1-⑤: 서버 설정 행 1개·값 일치", len(srows) == 1 and srows[0].get("value", {}).get("text") == "내 메모",
              [s.get("value") for s in srows])
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 20000)
        fr = (page.evaluate("() => window.__bOffice.lastResult()") or {}).get("followup") or {}
        check("J1-⑤: 설정까지 확인된 뒤 이관 완료", ok, fr)
        check("J1-⑤: 포기(abandoned)로 세지 않고 저장 확인으로 셈", fr.get("abandoned", 0) == 0 and fr.get("done") == 1, fr)
        page.screenshot(path=str(SHOTS / "03-j1-setting-row-missing.png"))
        ctx.close()

        # =====================================================================
        # J1-⑥ 명시적 포기(abandoned)와 저장 성공(done)의 구분
        # =====================================================================
        ctx, page = new_ctx()
        prep_row_missing(page, "j1-e", "이 기기 값 E")
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값 버리기")').first.click()
        page.wait_for_timeout(900)
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 15000)
        fr = (page.evaluate("() => window.__bOffice.lastResult()") or {}).get("followup") or {}
        check("J1-⑥: 포기는 abandoned 로 기록", fr.get("abandoned") == 1 and fr.get("done") == 0, fr)
        check("J1-⑥: 포기해도 서버에는 만들지 않음", len(live_rows("이 기기 값 E")) == 0,
              len(live_rows("이 기기 값 E")))
        check("J1-⑥: 포기 항목은 완료로 세지 않고 별도로 셈", ok and fr.get("total") == 1, (ok, fr))
        ctx.close()

        real_console = [c for c in console if "injected failure" not in c and "Failed to load resource" not in c]
        check("콘솔 오류 0(주입 응답 제외)", len(real_console) == 0, real_console[:5])
        check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:5])

    total = len(RESULTS)
    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{total} PASS ===")
    SHOTS.mkdir(parents=True, exist_ok=True)
    (SHOTS / "results-j1.json").write_text(json.dumps(
        [{"name": n, "ok": ok, "detail": str(d)} for n, ok, d in RESULTS], ensure_ascii=False, indent=2),
        encoding="utf-8")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
