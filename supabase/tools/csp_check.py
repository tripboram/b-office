#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — CSP 후보 정책 호환성 확인 (로컬, 스테이징 미접속)

  python3 supabase/tools/csp_check.py
  → .tmp/https-bundle-check/ (배포 ZIP 압축 해제본) 을 CSP 헤더와 함께 서빙하고,
    로그인·업무 열기·메모 입력·설정 저장·복사 버튼까지 실제로 써 보며
    `securitypolicyviolation` 이벤트가 0건인지 확인한다.

  이 파일은 CSP 를 **켜지 않는다**. 운영/스테이징 반영 여부는 CTO 판단 자료로만 쓴다.

종료코드: 위반 0 이면 0, 하나라도 있으면 1, 환경 문제면 2.
"""
from __future__ import annotations

import functools
import http.server
import importlib.util
import json
import os
import pathlib
import socketserver
import threading
from urllib.parse import urlparse

REPO = pathlib.Path(__file__).resolve().parents[2]
ROOT = pathlib.Path("/workspace/.tmp/https-bundle-check")
CHROMIUM = os.environ.get(
    "B_OFFICE_CHROMIUM",
    "/workspace/.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux64/chrome-headless-shell",
)
os.environ.setdefault("LD_LIBRARY_PATH", "/workspace/.tmp/chlibs/usr/lib/x86_64-linux-gnu")

# 검수 보고서 3절의 후보 정책(그대로 _headers 에 넣을 수 있는 한 줄)
CSP = (
    "default-src 'self'; "
    "script-src 'self' 'unsafe-inline'; "
    "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; "
    "font-src 'self' data: https://cdn.jsdelivr.net; "
    "img-src 'self' data:; "
    "connect-src 'self' https://adqnpldmoqmzrvzjcwxl.supabase.co; "
    "object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
)
# 이 검사에서만 쓰는 변형 — 로컬 테스트 대역(127.0.0.1:8899)을 connect-src 에 더한다.
# 실제 스테이징에서는 Supabase origin 만 있으면 된다.
CSP_TEST = CSP.replace("connect-src 'self' ", "connect-src 'self' http://127.0.0.1:8899 ")


def main() -> int:
    if not (ROOT / "index.html").exists():
        print("배포 ZIP 압축 해제본이 없습니다: python3 supabase/tools/build_staging_bundle.py 먼저 실행")
        return 2
    spec = importlib.util.spec_from_file_location("mock_supabase", REPO / "supabase/tools/mock_supabase.py")
    mock = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mock)
    try:
        msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
        threading.Thread(target=msrv.serve_forever, daemon=True).start()
    except OSError:
        pass

    class CspHandler(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def end_headers(self):
            path = urlparse(self.path).path
            if path.endswith(".html") or path == "/":
                self.send_header("Content-Security-Policy", CSP_TEST)
            super().end_headers()

    srv = socketserver.TCPServer(("127.0.0.1", 0), functools.partial(CspHandler, directory=str(ROOT)))
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{port}"

    from playwright.sync_api import sync_playwright

    results = []

    def check(name, ok, detail=""):
        results.append(bool(ok))
        print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)) if detail else ""))

    with sync_playwright() as pw:
        b = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])
        for (w, h, label) in [(1440, 900, "데스크톱"), (390, 844, "iPhone 390")]:
            ctx = b.new_context(viewport={"width": w, "height": h}, locale="ko-KR")
            p = ctx.new_page()
            p.add_init_script("""
              window.__csp = [];
              document.addEventListener('securitypolicyviolation', function (e) {
                window.__csp.push({directive: e.effectiveDirective || e.violatedDirective,
                                   blocked: e.blockedURI, sample: (e.sample || '').slice(0, 120)});
              });
            """)
            errs = []
            p.on("pageerror", lambda e: errs.append(str(e)))
            p.goto(base + "/index.html?mock=1", wait_until="load")
            p.wait_for_timeout(400)
            p.fill("#loginEmail", "owner@example.com")
            p.fill("#loginPw", "test-password-123")
            p.click("#loginBtn")
            p.wait_for_function("() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout=25000)
            p.wait_for_timeout(1200)
            # 실제 사용 흐름 몇 가지
            p.click(".card")
            p.wait_for_timeout(400)
            p.fill("#addInput", "CSP 확인용 업무")
            p.click("#addForm button[type=submit]")
            p.wait_for_timeout(700)
            p.click("#mMemo")
            p.fill("#mMemo", "CSP 확인용 메모")
            p.wait_for_timeout(500)
            p.evaluate("() => window.__bOffice.setSync && window.__bOffice.setSync('saved', 'CSP 확인')")
            p.evaluate("() => { const t = document.querySelector('#mTasks .tick'); if (t) t.click(); }")
            p.wait_for_timeout(400)
            p.evaluate("() => { const btn = document.getElementById('copyGpt'); if (btn) btn.click(); }")
            p.wait_for_timeout(400)
            viol = p.evaluate("() => window.__csp")
            check(f"{label}: CSP 위반 0건", len(viol) == 0, viol[:5])
            # 음성 대조 — 정책이 실제로 걸려 있는지 확인(허용하지 않은 외부 origin 은 막혀야 한다)
            p.evaluate("() => { try { fetch('https://example.com/csp-probe').catch(() => {}); } catch (e) {} }")
            p.wait_for_timeout(700)
            neg = p.evaluate("() => window.__csp")
            check(f"{label}: 정책이 실제로 적용됨(음성 대조 위반 ≥ 1)",
                  any("connect" in (v.get("directive") or "") for v in neg), neg[:3])
            check(f"{label}: JS 오류 0", len(errs) == 0, errs[:3])
            check(f"{label}: 화면 정상(7개 카드·로그인 후)", p.evaluate("() => document.querySelectorAll('.card').length") == 7)
            ctx.close()
        # 정책 문자열 자체 점검
        check("정책에 frame-ancestors 'none'", "frame-ancestors 'none'" in CSP)
        check("정책에 Supabase origin 허용", "https://adqnpldmoqmzrvzjcwxl.supabase.co" in CSP)
        check("정책에 확대 차단 지시 없음", "user-scalable" not in CSP)
        check("테스트 정책은 로컬 대역만 추가(운영 정책 불변)", "127.0.0.1:8899" not in CSP)
        b.close()

    ok = all(results)
    print(f"\n=== {sum(results)}/{len(results)} PASS ===")
    out = pathlib.Path("/workspace/documents/b-office-v1.2-residual-results/csp_check.json")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"csp": CSP, "csp_for_local_check": CSP_TEST,
                              "passed": sum(results), "total": len(results), "ok": ok},
                              ensure_ascii=False, indent=2), encoding="utf-8")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
