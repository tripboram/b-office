#!/usr/bin/env python3
"""Cloudflare 루트 ZIP 실행 확인 — 압축을 푼 폴더를 정적 서버로 띄워 실제로 연다."""
import functools
import http.server
import importlib.util
import json
import os
import pathlib
import socketserver
import threading

ROOT = pathlib.Path("/workspace/.tmp/https-bundle-check")
CHROMIUM = "/workspace/.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux64/chrome-headless-shell"
os.environ.setdefault("LD_LIBRARY_PATH", "/workspace/.tmp/chlibs/usr/lib/x86_64-linux-gnu")
spec = importlib.util.spec_from_file_location(
    "mock_supabase", "/workspace/work/b-office-deploy/supabase/tools/mock_supabase.py")
mock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mock)
try:
    msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
    threading.Thread(target=msrv.serve_forever, daemon=True).start()
except OSError:
    pass


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a):
        pass


srv = socketserver.TCPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=str(ROOT)))
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{port}"

from playwright.sync_api import sync_playwright  # noqa: E402

RES = []


def check(name, ok, detail=""):
    RES.append(ok)
    print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)) if detail else ""))


with sync_playwright() as pw:
    b = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])
    for (w, h, label) in [(390, 844, "iPhone 15/14"), (375, 812, "iPhone SE")]:
        ctx = b.new_context(viewport={"width": w, "height": h}, locale="ko-KR", is_mobile=True, has_touch=True,
                            user_agent=("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
                                        "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"))
        p = ctx.new_page()
        errs = []
        p.on("pageerror", lambda e: errs.append(str(e)))
        p.goto(base + "/index.html?mock=1", wait_until="load")
        p.wait_for_timeout(400)
        p.evaluate("() => localStorage.clear()")
        p.reload(wait_until="load")
        p.wait_for_timeout(300)
        check(f"{label}: 로그인 화면", p.is_visible("#authScreen"))
        p.fill("#loginEmail", "owner@example.com")
        p.fill("#loginPw", "test-password-123")
        p.click("#loginBtn")
        p.wait_for_timeout(3000)
        check(f"{label}: 로그인 후 화면", p.get_attribute("#appShell", "hidden") is None)
        check(f"{label}: LIVE/OFFLINE 배지 표시", p.is_visible("#liveBadge")
              and p.get_attribute("#liveBadge", "data-state") in ("live", "offline", "error", "idle"),
              p.get_attribute("#liveBadge", "data-state"))
        check(f"{label}: 빈 보드 안내", "저장된 업무가 없습니다" in p.inner_text("#panel-status") or "0 / 0" in p.inner_text("#panel-status"))
        m = p.evaluate("""() => {
          const de = document.documentElement, vw = window.innerWidth;
          let bad = 0;
          document.querySelectorAll('body *').forEach(el => {
            const r = el.getBoundingClientRect();
            if (r.width && r.height && (r.right > vw + 0.5 || r.left < -0.5)) bad++;
          });
          return {scrollW: de.scrollWidth, vw, bad};
        }""")
        check(f"{label}: 가로 넘침 0", m["scrollW"] <= m["vw"] and m["bad"] == 0, m)
        check(f"{label}: JS 오류 0", not errs, errs[:2])
        ctx.close()

    # 패널
    ctx = b.new_context(viewport={"width": 1120, "height": 900}, locale="ko-KR")
    p = ctx.new_page()
    errs = []
    p.on("pageerror", lambda e: errs.append(str(e)))
    p.goto(base + "/http_security_check.html", wait_until="load")
    p.wait_for_timeout(300)
    check("패널: 로드", p.is_visible("#btnLogin") and p.evaluate("!!window.__httpPanel"))
    check("패널: 매니페스트 내장", p.evaluate("window.__httpPanel.manifestLine('claim_approval').granted.length") == 0,
          p.evaluate("window.__httpPanel.manifestLine('claim_approval').text"))
    p.fill("#url", "http://127.0.0.1:8899")
    p.fill("#key", mock.API_KEY)
    p.fill("#email", "owner@example.com")
    p.fill("#pw", "test-password-123")
    p.click("#btnLogin")
    for _ in range(80):
        if "로그인 검사 완료" in p.inner_text("#st2"):
            break
        p.wait_for_timeout(250)
    rows = {}
    for tr in p.locator("#rows tr").all():
        cells = tr.locator("td").all_inner_texts()
        if len(cells) >= 6:
            rows[cells[0].strip()] = cells[4].strip()
    check("패널: C5 PASS", rows.get("C5") == "PASS", rows.get("C5"))
    check("패널: C6 PASS", rows.get("C6") == "PASS", rows.get("C6"))
    check("패널: K1 PASS", rows.get("K1") == "PASS", rows.get("K1"))
    check("패널: JS 오류 0", not errs, errs[:2])
    ctx.close()
    b.close()

print(f"\n=== {sum(RES)}/{len(RES)} PASS ===")
raise SystemExit(0 if all(RES) else 1)
