#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
J1-④ 재접속 간헐 실패 재현 하네스 (로컬 mock, 스테이징 미접속)

browser_test_j1.py 의 ④ 시나리오를 한 번에 여러 번 반복하면서, 실패한 회차의
  · 페이지 콘솔·JS 오류
  · mock 서버가 받은 요청 순서(타임스탬프 포함)
  · 250ms 간격 상태 표본(장부 상태·큐 길이·쓰기 탭 여부·부팅 단계·저장 표시)
  · localStorage 의 대기열·이관 장부 원문
을 그대로 보관한다. 실패 원인을 추정하지 않고, 실제로 무엇이 멈췄는지 기록하는 것이 목적이다.

사용법
  python3 supabase/tools/repro_j1d.py                 # 10회
  python3 supabase/tools/repro_j1d.py --runs 20 --out /workspace/documents/.../j1d
  python3 supabase/tools/repro_j1d.py --timeout 30
"""
from __future__ import annotations

import argparse
import functools
import http.server
import importlib.util
import json
import os
import pathlib
import socketserver
import sys
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHROMIUM = os.environ.get(
    "B_OFFICE_CHROMIUM",
    "/workspace/.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux64/chrome-headless-shell",
)
os.environ.setdefault("LD_LIBRARY_PATH", "/workspace/.tmp/chlibs/usr/lib/x86_64-linux-gnu")

spec = importlib.util.spec_from_file_location("mock_supabase", ROOT / "supabase" / "tools" / "mock_supabase.py")
mock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mock)

from playwright.sync_api import sync_playwright  # noqa: E402

MOCK_URL = "http://127.0.0.1:8899"


def reset_mock() -> None:
    with mock.LOCK:
        mock.STORE["tasks"] = []
        mock.STORE["settings"] = []
        mock.STORE["batches"] = {}
        mock.STORE["tokens"] = {}
        mock.STORE["refresh"] = {}
        mock.STORE["faults"] = []
        mock.STORE["rpc"] = []
        mock.STORE["log"] = []
        mock.STORE["counters"] = {"update_task": 0}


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


def drop_server_task(legacy_id: str) -> None:
    with mock.LOCK:
        mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != legacy_id]


def live_rows(title):
    with mock.LOCK:
        return [dict(t) for t in mock.STORE["tasks"]
                if t.get("title") == title and not t.get("deleted_at")]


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


def wait_until(page, expr, timeout=25000, arg=None):
    page.wait_for_function(expr, timeout=timeout, arg=arg)
    return True


def wait_ready(page, timeout=25000):
    wait_until(page, "() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout)


def wait_saved(page, timeout=25000):
    wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') !== 'saving'", timeout)


def snap(page):
    return page.evaluate("""() => {
      const b = window.__bOffice;
      const led = b.migLedger() || {};
      const st = {};
      Object.entries((led.followup || {}).tasks || {}).forEach(([k, v]) => { st[k] = v && v.state; });
      return {
        states: st,
        counts: led.counts || null,
        queue: (b.cloud.queue || []).map(q => ({ type: q.type, localId: q.localId, mig: q.mig || null })),
        inflight: b.cloud.inflight ? { type: b.cloud.inflight.type, localId: b.cloud.inflight.localId } : null,
        done: !!(b.state && b.state.meta && b.state.meta.migrationDone),
        tabActive: !!b.tab.active,
        phase: b.bootPhase().phase,
        sync: document.getElementById('syncBtn').getAttribute('data-state'),
        syncText: document.getElementById('syncLabel').textContent,
        online: navigator.onLine,
        lastError: b.cloud.lastError || null,
        reconnecting: !!b.cloud.reconnecting,
        busy: !!b.cloud.busy,
        lastResult: (b.lastResult() || null)
      };
    }""")


def prepare(page, legacy, title):
    """browser_test_j1.py 의 prep_row_missing 과 같은 경로."""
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
    page.evaluate("""() => {
      const b = [...document.querySelectorAll('#migResult button')].find(x => x.textContent.includes('확인 필요'));
      if (b) b.click();
    }""")
    page.wait_for_timeout(350)


def run_once(pw, browser, base, idx, timeout_s, outdir):
    reset_mock()
    ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="ko-KR")
    page = ctx.new_page()
    console, pageerrors, reqs, responses = [], [], [], []
    t_start = time.time()

    def now_ms():
        return int((time.time() - t_start) * 1000)

    page.on("dialog", lambda d: d.accept())
    page.on("console", lambda m: console.append({"t": now_ms(), "type": m.type, "text": m.text}))
    page.on("pageerror", lambda e: pageerrors.append({"t": now_ms(), "text": str(e)}))

    def on_req(r):
        if "127.0.0.1:8899" in r.url and "/__mock" not in r.url:
            reqs.append({"t": now_ms(), "method": r.method, "url": r.url.replace(MOCK_URL, "")})

    def on_resp(r):
        if "127.0.0.1:8899" in r.url and "/__mock" not in r.url:
            responses.append({"t": now_ms(), "status": r.status, "url": r.url.replace(MOCK_URL, "")})

    page.on("request", on_req)
    page.on("response", on_resp)
    page.on("requestfailed", lambda r: reqs.append({"t": now_ms(), "failed": r.failure, "url": r.url.replace(MOCK_URL, "")})
            if "127.0.0.1:8899" in r.url else None)

    rec = {"run": idx, "start": time.strftime("%H:%M:%S"), "samples": [], "verdict": None}
    try:
        page.goto(base, wait_until="load")
        page.wait_for_timeout(250)
        prepare(page, "j1-d", "이 기기 값 D")
        ctx.set_offline(True)
        page.wait_for_timeout(300)
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(700)
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(600)
        rec["offline"] = snap(page)

        ctx.set_offline(False)
        t_reload = time.time() - t_start
        page.reload(wait_until="load")
        rec["reload_at_ms"] = int(t_reload * 1000)
        wait_ready(page)
        rec["ready_at_ms"] = now_ms()
        rec["after_ready"] = snap(page)

        deadline = time.time() + timeout_s
        ok = False
        while time.time() < deadline:
            s = snap(page)
            s["t"] = now_ms()
            rec["samples"].append(s)
            if s["done"]:
                ok = True
                break
            page.wait_for_timeout(250)
    except Exception as e:                       # 시간 초과·예외 모두 기록하고 계속한다
        rec["error"] = type(e).__name__ + ": " + str(e)[:600]
    finally:
        try:
            rec["final"] = snap(page)
        except Exception as e:
            rec["final"] = {"error": str(e)[:200]}
        try:
            rec["localStorage"] = page.evaluate("""() => {
              const o = {};
              for (let i = 0; i < localStorage.length; i++) {
                const k = localStorage.key(i);
                const v = localStorage.getItem(k);
                o[k] = (v && v.length > 4000) ? v.slice(0, 4000) + '…(' + v.length + ' bytes)' : v;
              }
              return o;
            }""")
        except Exception:
            rec["localStorage"] = {}
        rec["console"] = console
        rec["pageerrors"] = pageerrors
        rec["requests"] = reqs
        rec["responses"] = responses
        with mock.LOCK:
            rec["mock_log"] = list(mock.STORE.get("log") or [])
        rec["rows"] = live_rows("이 기기 값 D")
        rec["verdict"] = "PASS" if (rec.get("final") or {}).get("done") and "error" not in rec else "FAIL"
        rec["seconds"] = round(time.time() - t_start, 1)
        ctx.close()

    outdir.mkdir(parents=True, exist_ok=True)
    (outdir / f"j1d-run{idx:02d}.json").write_text(json.dumps(rec, ensure_ascii=False, indent=2), encoding="utf-8")
    print(("PASS " if rec["verdict"] == "PASS" else "FAIL ") + f"run {idx} · {rec['seconds']}s"
          + (" · " + rec.get("error", "") if rec.get("error") else "")
          + ("" if rec["verdict"] == "PASS" else " · " + json.dumps(rec.get("final", {}), ensure_ascii=False)[:400]))
    return rec


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=10)
    ap.add_argument("--timeout", type=float, default=30.0, help="browser_test_j1 과 같은 30초")
    ap.add_argument("--out", default="/workspace/documents/b-office-v1.2-pre-prod-results/j1d-repro")
    ap.add_argument("--page", default="index.html", help="서버 루트 기준 페이지 경로(진단용 사본 포함)")
    args = ap.parse_args()
    outdir = pathlib.Path(args.out)

    msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
    threading.Thread(target=msrv.serve_forever, daemon=True).start()

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

    handler = functools.partial(Quiet, directory=str(ROOT))
    srv = socketserver.TCPServer(("127.0.0.1", 0), handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}/{args.page.lstrip(chr(47))}?mock=1"

    results = []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])
        for i in range(1, args.runs + 1):
            results.append(run_once(pw, browser, base, i, args.timeout, outdir))
        browser.close()

    passed = sum(1 for r in results if r["verdict"] == "PASS")
    print(f"\n=== J1-④ 반복 {passed}/{len(results)} PASS ===")
    (outdir / "summary.json").write_text(json.dumps(
        [{"run": r["run"], "verdict": r["verdict"], "seconds": r["seconds"],
          "error": r.get("error"), "final": r.get("final")} for r in results],
        ensure_ascii=False, indent=2), encoding="utf-8")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
