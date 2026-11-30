#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — CSP **적용 후** 호환성 확인 (로컬, 스테이징 미접속)

두 호스팅 방식을 그대로 흉내 낸다.
  (1) 헤더 방식  — Cloudflare Pages `_headers` 와 같이 `/`·`/index.html` 응답에 CSP 헤더를 붙인다.
  (2) meta 방식  — GitHub Pages 처럼 응답 헤더를 못 쓰는 환경: index.html 의
                   <meta http-equiv="Content-Security-Policy"> 만으로 적용하고, 사이트 하위 경로(/b-office/)에서 연다.

두 방식 모두 로그인 → 파트 열기 → 업무 추가 → 완료 토글 → 메모 입력 → 복사 → 다중 탭까지 실행하며
`securitypolicyviolation` 이 0건인지, JS 오류가 없는지 확인하고, 음성 대조(허용하지 않은 origin)로
정책이 실제로 걸려 있는지도 확인한다.

사용법
  python3 supabase/tools/build_staging_bundle.py     # 번들(압축 해제본) 먼저
  python3 supabase/tools/csp_check.py
"""
from __future__ import annotations

import functools
import http.server
import importlib.util
import json
import os
import pathlib
import re
import shutil
import socketserver
import threading
from urllib.parse import urlparse

REPO = pathlib.Path(__file__).resolve().parents[2]
WS = REPO.parents[1] if (REPO.parents[1] / "documents").exists() else pathlib.Path("/workspace")
BUNDLE = WS / ".tmp" / "https-bundle-check"
PROD_BUNDLE = WS / ".tmp" / "production-bundle-check"
META_SITE = WS / ".tmp" / "csp-meta-site"
CHROMIUM = os.environ.get(
    "B_OFFICE_CHROMIUM",
    "/workspace/.cache/ms-playwright/chromium_headless_shell-1255/chrome-headless-shell-linux64/chrome-headless-shell",
)
os.environ.setdefault("LD_LIBRARY_PATH", "/workspace/.tmp/chlibs/usr/lib/x86_64-linux-gnu")

# 실제 적용하는 정책(헤더, frame-ancestors 포함)
CSP = ("default-src 'self'; "
       "script-src 'self' 'unsafe-inline'; "
       "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; "
       "font-src 'self' data: https://cdn.jsdelivr.net; "
       "img-src 'self' data:; "
       "connect-src 'self' https://*.supabase.co; "
       "object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
# meta 방식(frame-ancestors 는 meta 에서 적용되지 않아 뺀다)
CSP_META = CSP.replace("frame-ancestors 'none'", "").strip().rstrip(";")
# 이 검사에서만: 로컬 테스트 대역(127.0.0.1:8899)을 connect-src 에 더한다. 제출 정책에는 없다.
LOCAL = "http://127.0.0.1:8899"


def with_local(policy: str) -> str:
    return policy.replace("connect-src 'self' ", "connect-src 'self' " + LOCAL + " ")


def load_mock():
    spec = importlib.util.spec_from_file_location("mock_supabase", REPO / "supabase/tools/mock_supabase.py")
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    try:
        srv = m.ThreadingHTTPServer(("127.0.0.1", 8899), m.Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    except OSError:
        pass
    return m


def serve(directory: pathlib.Path, csp_paths=()):
    class H(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def end_headers(self):
            path = urlparse(self.path).path
            if csp_paths and (path in csp_paths or path.rstrip("/") in csp_paths):
                self.send_header("Content-Security-Policy", HEADER_CSP)
            super().end_headers()

    srv = socketserver.TCPServer(("127.0.0.1", 0), functools.partial(H, directory=str(directory)))
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return port


HEADER_CSP = with_local(CSP)


def flow(p, base_url, label, results, check):
    """앱의 핵심 흐름을 실제로 써 본다. 위반·오류를 수집해 돌려준다."""
    p.add_init_script("""
      window.__csp = [];
      document.addEventListener('securitypolicyviolation', function (e) {
        window.__csp.push({directive: e.effectiveDirective || e.violatedDirective,
                           blocked: e.blockedURI, sample: (e.sample || '').slice(0, 120)});
      });
    """)
    errs = []
    p.on("pageerror", lambda e: errs.append(str(e)))
    p.goto(base_url, wait_until="load")
    p.wait_for_timeout(400)
    p.evaluate("() => localStorage.clear()")
    p.reload(wait_until="load")
    p.wait_for_timeout(300)
    check(f"{label}: 로그인 화면 표시", p.is_visible("#authScreen"))
    p.fill("#loginEmail", "owner@example.com")
    p.fill("#loginPw", "test-password-123")
    p.click("#loginBtn")
    p.wait_for_function("() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout=25000)
    p.wait_for_timeout(900)
    check(f"{label}: 업무 화면 열림(7 카드)", p.evaluate("() => document.querySelectorAll('.card').length") == 7)
    p.click(".card")
    p.wait_for_timeout(400)
    p.fill("#addInput", "CSP 확인용 업무")
    p.click("#addForm button[type=submit]")
    p.wait_for_timeout(700)
    p.click("#mMemo")
    p.fill("#mMemo", "CSP 확인용 메모")
    p.wait_for_timeout(500)
    p.evaluate("() => { const t = document.querySelector('#mTasks .tick'); if (t) t.click(); }")
    p.wait_for_timeout(400)
    p.evaluate("() => { const b = document.getElementById('copyGpt'); if (b) b.click(); }")
    p.wait_for_timeout(400)
    viol = p.evaluate("() => window.__csp")
    check(f"{label}: CSP 위반 0건", len(viol) == 0, viol[:5])
    check(f"{label}: JS 오류 0", len(errs) == 0, errs[:3])
    # 음성 대조 — 허용하지 않은 origin 은 막혀야 한다(정책이 실제로 걸려 있다는 증거)
    p.evaluate("() => { try { fetch('https://example.com/csp-probe').catch(() => {}); } catch (e) {} }")
    p.wait_for_timeout(800)
    neg = p.evaluate("() => window.__csp")
    check(f"{label}: 정책 실제 적용(음성 대조 위반 ≥ 1)",
          any("connect" in (v.get("directive") or "") for v in neg), neg[:3])
    # 폰트(jsdelivr) 로드 확인 — style-src/font-src 허용이 실제로 동작하는지
    fonts = p.evaluate("() => document.fonts ? Array.from(document.fonts).filter(f => f.status === 'loaded').length : -1")
    check(f"{label}: 웹폰트 로드", isinstance(fonts, int) and fonts >= 1, fonts)
    return viol


def main() -> int:
    global HEADER_CSP
    prod_zip = WS / "documents" / "b-office-v1.2-production-bundle.zip"
    if not PROD_BUNDLE.exists() and prod_zip.exists():
        import zipfile
        PROD_BUNDLE.mkdir(parents=True, exist_ok=True)
        zipfile.ZipFile(prod_zip).extractall(PROD_BUNDLE)
    if not (BUNDLE / "index.html").exists():
        print("스테이징 번들 압축 해제본이 없습니다: python3 supabase/tools/build_staging_bundle.py")
        return 2
    mock = load_mock()

    results = []

    def check(name, ok, detail=""):
        results.append({"name": name, "ok": bool(ok), "detail": str(detail)[:400]})
        print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)) if detail else ""))

    from playwright.sync_api import sync_playwright

    with sync_playwright() as pw:
        b = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])

        # (1) 헤더 방식 — Cloudflare Pages: / 와 /index.html 에만 CSP (검사 패널은 예외)
        port = serve(BUNDLE, csp_paths=("/", "/index.html"))
        base = f"http://127.0.0.1:{port}"
        for (w, h, label) in [(1440, 900, "헤더/데스크톱"), (390, 844, "헤더/iPhone 390")]:
            ctx = b.new_context(viewport={"width": w, "height": h}, locale="ko-KR")
            p = ctx.new_page()
            flow(p, base + "/index.html?mock=1", label, results, check)
            ctx.close()
        # 다중 탭 — 같은 컨텍스트의 두 번째 탭도 CSP 아래에서 정상 부팅
        ctx = b.new_context(viewport={"width": 1440, "height": 900}, locale="ko-KR")
        p1 = ctx.new_page()
        flow(p1, base + "/index.html?mock=1", "헤더/탭1", results, check)
        p2 = ctx.new_page()
        errs2 = []
        p2.on("pageerror", lambda e: errs2.append(str(e)))
        p2.goto(base + "/index.html?mock=1", wait_until="load")
        p2.wait_for_function("() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", timeout=25000)
        p2.wait_for_timeout(900)
        v2 = p2.evaluate("() => window.__csp || []")
        check("헤더/탭2: CSP 위반 0건·JS 오류 0", len(v2) == 0 and len(errs2) == 0, (v2[:3], errs2[:2]))
        ctx.close()

        # (2) meta 방식 — GitHub Pages: 헤더 없이 meta 만, 하위 경로(/b-office/)
        if META_SITE.exists():
            shutil.rmtree(META_SITE)
        (META_SITE / "b-office").mkdir(parents=True)
        html = (BUNDLE / "index.html").read_text(encoding="utf-8")
        meta = ('<meta http-equiv="Content-Security-Policy" content="' + with_local(CSP_META) + '" />')
        html = html.replace('<meta charset="utf-8" />', '<meta charset="utf-8" />\n' + meta, 1)
        (META_SITE / "b-office" / "index.html").write_text(html, encoding="utf-8")
        port2 = serve(META_SITE, csp_paths=())          # 헤더 없음 = GitHub Pages
        base2 = f"http://127.0.0.1:{port2}/b-office/index.html"
        for (w, h, label) in [(1440, 900, "meta/데스크톱"), (390, 844, "meta/iPhone 390")]:
            ctx = b.new_context(viewport={"width": w, "height": h}, locale="ko-KR")
            p = ctx.new_page()
            flow(p, base2 + "?mock=1", label, results, check)
            ctx.close()

        # (3) 산출물 점검 — 두 번들에 실제로 들어간 정책
        hdr = (BUNDLE / "_headers").read_text(encoding="utf-8")
        check("_headers: CSP 가 서비스 루트(/)에 있음", re.search(r"^/\n(?:  .*\n)*?  Content-Security-Policy: ", hdr, re.M) is not None)
        check("_headers: CSP 가 /index.html 에도 있음", "/index.html\n  Content-Security-Policy:" in hdr)
        check("_headers: 검사 패널 경로에는 CSP 없음(QA 도구 예외)",
              hdr.split("/*")[1].split("/")[0].count("Content-Security-Policy") == 0)
        check("_headers: CSP 에 frame-ancestors 'none'", "frame-ancestors 'none'" in hdr)
        b.close()

    if PROD_BUNDLE.exists():
        h2 = (PROD_BUNDLE / "_headers").read_text(encoding="utf-8")
        idx = (PROD_BUNDLE / "index.html").read_text(encoding="utf-8")
        check("운영 번들: _headers 가 /* 전체에 CSP", "/*\n  Content-Security-Policy:" in h2)
        check("운영 번들: index.html meta CSP 가 있음(frame-ancestors 제외)",
              'http-equiv="Content-Security-Policy"' in idx and "frame-ancestors" not in
              idx.split('http-equiv="Content-Security-Policy"')[1].split("/>")[0])
        check("운영 번들: DEPLOY_ENV=production", 'var DEPLOY_ENV = "production";' in idx)
        check("운영 번들: 검사 패널·fixture 없음",
              not (PROD_BUNDLE / "http_security_check.html").exists()
              and not (PROD_BUNDLE / "fixtures").exists())

    ok = all(r["ok"] for r in results)
    print(f"\n=== {sum(1 for r in results if r['ok'])}/{len(results)} PASS ===")
    out = WS / "documents" / "b-office-v1.2-pre-prod-results" / "csp_after.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"policy": CSP, "policy_meta": CSP_META,
                               "policy_used_in_local_check": with_local(CSP),
                               "results": results, "ok": ok},
                              ensure_ascii=False, indent=2), encoding="utf-8")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
