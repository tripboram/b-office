#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — I6 iPhone 뷰포트·Safari 화면 잘림 브라우저 검증 (Playwright Chromium)

대상: `dev` 의 index.html (로컬 HTTP)
백엔드: supabase/tools/mock_supabase.py (메모리 테스트 대역, 실제 스테이징 미접속)
       — 실패 주입(/__mock/fault)으로 응답 유실·지연·5xx/4xx 응답을 재현한다.

검증 범위
  I6  iPhone 뷰포트: 가로 넘침 0, 입력칸 16px(자동 확대 방지), 키보드로 visualViewport 가
      줄어도 시트 푸터가 보임, 접근성 확대를 막는 viewport 설정 없음

사용법
  python3 supabase/tools/browser_test_i6.py
  B_OFFICE_CHROMIUM=/path/to/chrome-headless-shell python3 supabase/tools/browser_test_i6.py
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
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-i1-i6-shots")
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

OVERFLOW_JS = """() => {
  const de = document.documentElement, vw = window.innerWidth;
  const bad = [];
  document.querySelectorAll('body *').forEach(el => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return;
    if (r.right > vw + 0.5 || r.left < -0.5) {
      bad.push({tag: el.tagName, id: el.id, cls: (el.className||'').toString().slice(0,40),
                right: Math.round(r.right), left: Math.round(r.left),
                txt: (el.textContent||'').trim().slice(0,26)});
    }
  });
  return {vw, docW: de.scrollWidth, bodyW: document.body.scrollWidth,
          vv: window.visualViewport ? {w: Math.round(visualViewport.width), h: Math.round(visualViewport.height), scale: visualViewport.scale} : null,
          bad: bad.slice(0, 8)};
}"""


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


def server_tasks(owner=None):
    with mock.LOCK:
        rows = [dict(t) for t in mock.STORE["tasks"]]
    if owner:
        rows = [r for r in rows if r.get("_owner") == owner]
    return rows


def server_settings(owner=None):
    with mock.LOCK:
        rows = [dict(s) for s in mock.STORE["settings"]]
    if owner:
        rows = [r for r in rows if r.get("_owner") == owner]
    return rows


def put_task(legacy_id: str, title: str, part="CHIEF", done=False, deleted=False):
    """서버에 합성 업무 1행을 직접 만든다(테스트 대역 전용)."""
    with mock.LOCK:
        row = {
            "id": mock.new_id(), "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
            "part_id": part, "title": title, "detail": None, "status": "done" if done else "open",
            "due_date": None, "legacy_id": legacy_id, "metadata": {}, "version": 1,
            "source": "test", "idempotency_key": None, "user_edited": False,
            "created_at": mock.now(), "updated_at": mock.now(), "_done_at": None,
            "deleted_at": mock.now() if deleted else None,
        }
        mock.STORE["tasks"].append(row)
        return row


def put_setting(key: str, value: dict):
    with mock.LOCK:
        row = {"key": key, "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
               "value": value, "version": 1, "user_edited": False}
        mock.STORE["settings"].append(row)
        return row


def fault(page, **kw) -> None:
    page.evaluate(
        "f => fetch('http://127.0.0.1:8899/__mock/fault',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(f)})",
        kw,
    )


def put_fault(**kw) -> None:
    """오프라인 상태에서는 페이지 fetch 가 막히므로 대역 저장소에 직접 넣는다."""
    mock.add_fault(kw)


def clear_faults(page) -> None:
    page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/faults/clear',{method:'POST'})")


def wait_until(page, expr, timeout=15000, arg=None):
    page.wait_for_function(expr, timeout=timeout, arg=arg)
    return True


def legacy_board(tasks, memo="", motion=True, links=None):
    parts = {p: {"memo": "", "tasks": []} for p in
             ["chief", "business", "brand", "media", "finance", "life", "lab"]}
    for t in tasks:
        parts[t.pop("part", "chief")]["tasks"].append(t)
    return {"version": 1, "motion": motion,
            "links": links if links is not None else {"chatgpt": "", "hixfield": ""},
            "parts": parts}


def login(page, email="owner@example.com", pw="test-password-123"):
    page.fill("#loginEmail", email)
    page.fill("#loginPw", pw)
    page.click("#loginBtn")


def wait_ready(page, timeout=20000):
    wait_until(page, "() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout)


def open_part(page, part="chief"):
    page.click('[data-tab="office"]')
    page.wait_for_timeout(120)
    page.eval_on_selector_all(".card", f"e => e.find(x => x.textContent.includes('{part}') || true).click()")
    page.wait_for_timeout(350)


def open_migrate(page):
    page.click("#migrationBannerOpen")
    wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
    page.wait_for_timeout(250)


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

        def new_page(width=1440, height=900, mobile=False):
            ctx = browser.new_context(
                viewport={"width": width, "height": height}, locale="ko-KR",
                is_mobile=mobile, has_touch=mobile,
                user_agent=("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
                            "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1") if mobile else None,
            )
            p = ctx.new_page()
            p.on("dialog", lambda d: d.accept())
            p.on("console", lambda m: console.append(m.type + ": " + m.text) if m.type == "error" else None)
            p.on("pageerror", lambda e: pageerrors.append(str(e)))
            p.goto(base, wait_until="load")
            p.wait_for_timeout(250)
            return ctx, p

        # =====================================================================
        # I6 — iPhone 뷰포트·Safari 잘림
        # =====================================================================
        reset_mock()
        for (w, h) in [(390, 844), (375, 812), (320, 568)]:
            ctx, page = new_page(width=w, height=h, mobile=True)
            page.evaluate("() => localStorage.clear()")
            page.reload(wait_until="load")
            page.wait_for_timeout(250)
            login(page)
            wait_ready(page)
            page.wait_for_timeout(400)
            r = page.evaluate(OVERFLOW_JS)
            check(f"I6 {w}: 첫 화면 가로 넘침 0", r["docW"] <= r["vw"] and r["bodyW"] <= r["vw"] and not r["bad"],
                  f"docW={r['docW']} vw={r['vw']} bad={r['bad']}")
            for tab in ("office", "meeting", "work", "status", "memo"):
                page.click(f'[data-tab="{tab}"]')
                page.wait_for_timeout(120)
                r = page.evaluate(OVERFLOW_JS)
                check(f"I6 {w}: {tab} 탭 가로 넘침 0", r["docW"] <= r["vw"] and not r["bad"],
                      f"docW={r['docW']} bad={r['bad']}")
            page.click('[data-tab="office"]')
            page.wait_for_timeout(120)
            page.eval_on_selector_all(".card", "e => e[0].click()")
            page.wait_for_timeout(400)
            r = page.evaluate(OVERFLOW_JS)
            check(f"I6 {w}: 상세 모달 가로 넘침 0", r["docW"] <= r["vw"] and not r["bad"],
                  f"docW={r['docW']} bad={r['bad']}")
            # 키보드로 visualViewport 가 줄어든 상황: 시트 푸터(주 동작)가 보여야 한다
            page.set_viewport_size({"width": w, "height": max(360, h // 2)})
            page.wait_for_timeout(400)
            foot = page.evaluate("""() => {
              const s = document.querySelector('#modal .sheet'), f = document.querySelector('#modal .sheet-foot');
              const btn = f && f.querySelector('.btn');
              const rr = x => x ? x.getBoundingClientRect() : null;
              const sr = rr(s), fr = rr(f), br = rr(btn);
              return {sheetTop: sr && Math.round(sr.top), sheetBottom: sr && Math.round(sr.bottom),
                      footTop: fr && Math.round(fr.top), footBottom: fr && Math.round(fr.bottom),
                      btnBottom: br && Math.round(br.bottom), vvH: Math.round(visualViewport.height),
                      innerH: innerHeight, bodyScroll: document.querySelector('#modal .sheet-body').scrollHeight,
                      bodyClient: document.querySelector('#modal .sheet-body').clientHeight};
            }""")
            check(f"I6 {w}: 시트 푸터가 보이는 영역 안에 있음",
                  foot["footBottom"] is not None and foot["footBottom"] <= foot["vvH"] + 1
                  and foot["sheetBottom"] <= foot["vvH"] + 1, foot)
            check(f"I6 {w}: 주 동작 버튼이 잘리지 않음",
                  foot["btnBottom"] is not None and foot["btnBottom"] <= foot["vvH"] + 1, foot)
            page.set_viewport_size({"width": w, "height": h})
            page.wait_for_timeout(200)
            page.screenshot(path=str(SHOTS / f"05-i6-{w}.png"))
            # ESC 로 닫은 뒤 body 스크롤 잠금이 풀린다
            page.keyboard.press("Escape")
            page.wait_for_timeout(300)
            check(f"I6 {w}: 모달을 닫으면 body 스크롤 잠금 해제",
                  page.evaluate("() => document.body.style.overflow === ''"),
                  page.evaluate("() => document.body.style.overflow"))

            if w == 390:
                meta = page.evaluate("() => document.querySelector('meta[name=viewport]').content")
                check("I6: 접근성 확대를 막지 않음(user-scalable/maximum-scale 없음)",
                      "user-scalable=no" not in meta and "maximum-scale" not in meta, meta)
                fonts = page.evaluate("""() => {
                  const sel = ['.add-row input','#mMemo','.link-grid input','.memo-grid textarea'];
                  const o = {};
                  sel.forEach(s => { const el = document.querySelector(s); if (el) o[s] = getComputedStyle(el).fontSize; });
                  return o;
                }""")
                bad = {k: v for k, v in fonts.items() if float(v.replace("px", "")) < 16}
                check("I6: 모바일 입력칸 16px(포커스 자동 확대 방지)", not bad, fonts)
                # 확대(핀치) 상태에서도 레이아웃이 잘리지 않고 가로 팬이 가능하다
                cdp = ctx.new_cdp_session(page)
                cdp.send("Emulation.setPageScaleFactor", {"pageScaleFactor": 1.6})
                page.wait_for_timeout(400)
                zr = page.evaluate(OVERFLOW_JS)
                check("I6: 160% 확대에서도 레이아웃 폭 유지", zr["docW"] <= zr["vw"],
                      f"docW={zr['docW']} vw={zr['vw']} vv={zr['vv']}")
                page.mouse.move(300, 400)
                page.mouse.wheel(160, 0)
                page.wait_for_timeout(300)
                vx = page.evaluate("() => Math.round(visualViewport.offsetLeft || 0)")
                check("I6: 확대 상태에서 가로 이동(잘린 쪽을 볼 수 있음)", vx > 0, vx)
                cdp.send("Emulation.setPageScaleFactor", {"pageScaleFactor": 1.0})
            ctx.close()

        # 콘솔·JS 오류
        real_console = [c for c in console if "injected failure" not in c and "Failed to load resource" not in c]
        check("콘솔 오류 0(주입 응답 제외)", len(real_console) == 0, real_console[:5])
        check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:5])

    total = len(RESULTS)
    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{total} PASS ===")
    (SHOTS / "results-i6.json").write_text(json.dumps(
        [{"name": n, "ok": ok, "detail": d} for n, ok, d in RESULTS], ensure_ascii=False, indent=2), encoding="utf-8")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
