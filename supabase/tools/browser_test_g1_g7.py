#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — G1~G7 검증 (Playwright Chromium + 로컬 테스트 대역)

검증 대상
  G1  첫 로그인 시 미저장 예시 체크리스트가 실제 업무처럼 보이지 않는다(로딩 → 빈 상태 → 명시적 예시 추가)
  G2  390x844 · 375x812 에서 가로 스크롤·요소 넘침 0 (여러 화면 상태)
  G3  오프라인에서 LIVE → OFFLINE, 저장 5상태 구분
  G4  패널 C5/C6 — 정확한 시그니처, 404 를 통과로 보지 않음(매니페스트 근거)
  G5  500 + code 40001 을 충돌로 분류(재시도·자동 덮어쓰기 금지), K1 엄격 판정
  G6  이관 vs 사용자 수정(A/B/C) 데이터 보호, 승인 당시 version 대조, 승인 후 서버 변경 → 충돌 검토
  G7  패널 결과 실행별 분리·run_id·전문 보존·마스킹·SKIP 구분

사용법
  python3 supabase/tools/browser_test_g1_g7.py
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
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-g1-g7-shots")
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
SAMPLE_TEXT = "주간 브리핑 정리"      # PARTS[chief].tasks[0] — 기본 예시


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


def rpc_calls(fn=None):
    with mock.LOCK:
        rows = [dict(r) for r in mock.STORE["rpc"]]
    return [r for r in rows if not fn or r["fn"] == fn]


def fault(page, **kw) -> None:
    page.evaluate(
        "f => fetch('http://127.0.0.1:8899/__mock/fault',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(f)})",
        kw,
    )


def clear_faults(page) -> None:
    page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/faults/clear',{method:'POST'})")


def wait_until(page, expr, timeout=15000, arg=None):
    for _ in range(int(timeout / 200)):
        try:
            if page.evaluate(expr, arg):
                return True
        except Exception:
            pass
        page.wait_for_timeout(200)
    return False


def login(page, email="owner@example.com", pw="test-password-123") -> None:
    page.fill("#loginEmail", email)
    page.fill("#loginPw", pw)
    page.click("#loginBtn")


def wait_state(page, states, timeout=20000) -> str:
    for _ in range(int(timeout / 200)):
        s = page.get_attribute("#syncBtn", "data-state")
        if s in states:
            return s
        page.wait_for_timeout(200)
    return page.get_attribute("#syncBtn", "data-state")


def open_part(page, part="chief") -> None:
    page.click(f'.card[data-part="{part}"]')
    page.wait_for_timeout(250)


def close_part(page) -> None:
    if page.is_visible("#modal"):
        page.click("#mClose")
        page.wait_for_timeout(150)


OVERFLOW_JS = """() => {
  const de = document.documentElement, vw = window.innerWidth;
  const bad = [];
  document.querySelectorAll('body *').forEach(el => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return;
    if (r.right > vw + 0.5 || r.left < -0.5) {
      bad.push({tag: el.tagName, id: el.id, cls: (el.className||'').toString().slice(0,40),
                right: Math.round(r.right), left: Math.round(r.left),
                txt: (el.textContent||'').trim().slice(0,30)});
    }
  });
  return {vw, docScrollW: de.scrollWidth, bodyScrollW: document.body.scrollWidth, bad: bad.slice(0,8)};
}"""


def measure(page, label, width):
    r = page.evaluate(OVERFLOW_JS)
    ok = r["docScrollW"] <= r["vw"] and r["bodyScrollW"] <= r["vw"] and not r["bad"]
    check(f"G2 {width}: {label} 가로 넘침 0", ok,
          f"scrollW={r['docScrollW']} vw={r['vw']} bad={r['bad']}" if not ok else f"scrollW={r['docScrollW']}")
    return ok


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
    panel_url = f"http://127.0.0.1:{port}/supabase/tools/http_security_check.html"

    console, pageerrors = [], []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])

        def new_page(width=1440, height=900, mobile=False, url=base):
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
            p.goto(url, wait_until="load")
            p.wait_for_timeout(250)
            return ctx, p

        # =================================================================
        # G1 — 첫 로그인: 예시 체크리스트가 실제 업무처럼 보이지 않는다
        # =================================================================
        reset_mock()
        ctx, page = new_page()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(200)
        fault(page, path="/rest/v1/tasks", mode="delay:1500")
        login(page)
        page.wait_for_timeout(500)
        boot = page.evaluate("window.__bOffice.bootPhase()")
        check("G1: 첫 pull 전 로딩 상태", boot["phase"] == "loading" and boot["loading"] is True, boot)
        check("G1: 로딩 중 예시 업무가 화면에 없음", SAMPLE_TEXT not in page.inner_text("body"),
              page.inner_text("body")[:120])
        check("G1: 로딩 중 카드 수치 대신 '불러오는 중'",
              "불러오는 중" in page.inner_text("#partCards"), page.inner_text("#partCards")[:120])
        open_part(page, "chief")
        check("G1: 로딩 중 체크리스트는 로딩 표시", page.locator('#mTasks [data-loading="1"]').count() == 1,
              page.inner_text("#mTasks")[:80])
        page.screenshot(path=str(SHOTS / "01-g1-loading.png"))
        close_part(page)
        ok = wait_until(page, "() => window.__bOffice && window.__bOffice.bootPhase().phase === 'ready'", 20000)
        check("G1: 첫 동기화 완료 후 ready", ok, page.evaluate("window.__bOffice.bootPhase()"))
        page.wait_for_timeout(400)
        check("G1: 서버 업무 0건이면 자동 업로드 0", len(server_tasks(mock.OWNER_ID)) == 0, len(server_tasks(mock.OWNER_ID)))
        check("G1: 예시 업무가 저장되지 않음",
              page.evaluate("window.__bOffice.taskTotal()") == 0,
              page.evaluate("window.__bOffice.taskTotal()"))
        page.click('[data-tab="status"]')
        page.wait_for_timeout(200)
        check("G1: 빈 상태 안내", "저장된 업무가 없습니다" in page.inner_text("#taskList"), page.inner_text("#taskList")[:120])
        check("G1: 명시적 예시 추가 버튼", page.locator("#taskList .seed-btn").count() == 1)
        page.screenshot(path=str(SHOTS / "02-g1-empty.png"))
        page.click('#taskList .seed-btn')
        page.wait_for_timeout(1200)
        seeded_total = page.evaluate("window.__bOffice.taskTotal()")
        check("G1: 버튼을 누르면 예시 업무 생성", seeded_total > 0, seeded_total)
        ok = wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 20000)
        page.wait_for_timeout(600)
        rows = server_tasks(mock.OWNER_ID)
        check("G1: 버튼으로 추가한 예시만 서버 반영", ok and len(rows) == seeded_total,
              f"queue={page.evaluate('window.__bOffice.cloud.queue.length')} rows={len(rows)} total={seeded_total}")
        check("G1: 화면에 예시 업무 표시", SAMPLE_TEXT in page.inner_text("body"))
        page.screenshot(path=str(SHOTS / "03-g1-seeded.png"))
        ctx.close()

        # 기존 저장 상태(사용자 데이터)는 그대로 — 예시를 덮어쓰거나 지우지 않는다
        reset_mock()
        ctx, page = new_page()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        login(page)
        wait_until(page, "() => window.__bOffice.bootPhase().phase === 'ready'", 20000)
        page.wait_for_timeout(300)
        open_part(page, "chief")
        page.fill("#addInput", "사용자가 직접 넣은 업무")
        page.click("#addForm button[type=submit]")
        page.wait_for_timeout(900)
        close_part(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        open_part(page, "chief")
        check("G1: 재접속 후 사용자 업무 유지", "사용자가 직접 넣은 업무" in page.inner_text("#mTasks"),
              page.inner_text("#mTasks")[:120])
        close_part(page)
        check("G1: 재접속 후 예시가 끼어들지 않음",
              page.evaluate("window.__bOffice.taskTotal()") == 1,
              page.evaluate("window.__bOffice.taskTotal()"))
        ctx.close()

        # =================================================================
        # G2 — 모바일 레이아웃 (390x844 · 375x812)
        # =================================================================
        for (w, h) in [(390, 844), (375, 812)]:
            reset_mock()
            ctx, page = new_page(width=w, height=h, mobile=True)
            page.evaluate("() => localStorage.clear()")
            page.reload(wait_until="load")
            page.wait_for_timeout(200)
            measure(page, "로그인 화면", w)
            login(page)
            wait_until(page, "() => window.__bOffice.bootPhase().phase === 'ready'", 20000)
            page.wait_for_timeout(400)
            measure(page, "첫 로그인(빈 보드)", w)
            check(f"G2 {w}: 5탭 유지", page.eval_on_selector_all(".tab", "e=>e.length") == 5)
            check(f"G2 {w}: 7파트 카드·핀 유지",
                  page.eval_on_selector_all(".card", "e=>e.length") == 7 and
                  page.eval_on_selector_all(".pin", "e=>e.length") == 7)
            check(f"G2 {w}: 캐릭터 7종 유지",
                  page.evaluate("['🦉','🐺','🦊','🐰','🐻','🐱','🦝'].every(e => document.getElementById('pins').textContent.includes(e))"))
            open_part(page, "chief")
            page.fill("#addInput", "가" * 120)
            page.click("#addForm button[type=submit]")
            page.wait_for_timeout(500)
            measure(page, "아주 긴 제목 + 파트 상세", w)
            close_part(page)
            for tab in ("meeting", "work", "status", "memo", "office"):
                page.click(f'[data-tab="{tab}"]')
                page.wait_for_timeout(150)
                measure(page, f"{tab} 탭", w)
            page.click('[data-tab="office"]')
            page.wait_for_timeout(150)
            page.screenshot(path=str(SHOTS / f"04-g2-{w}.png"))
            # 두 번째 탭 → 보기 전용 안내 바
            p2 = ctx.new_page()
            p2.goto(base, wait_until="load")
            p2.wait_for_timeout(1600)
            measure(p2, "보기 전용 안내 바", w)
            p2.close()
            ctx.close()

        # =================================================================
        # G3 — 오프라인 표시 · 저장 5상태
        # =================================================================
        reset_mock()
        ctx, page = new_page(width=390, height=844, mobile=True)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        login(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        check("G3: 온라인일 때 LIVE", page.get_attribute("#liveBadge", "data-state") == "live"
              and page.inner_text("#liveLabel").strip() == "LIVE",
              page.get_attribute("#liveBadge", "data-state") + "/" + page.inner_text("#liveLabel"))
        color_live = page.evaluate("getComputedStyle(document.querySelector('#liveBadge i')).backgroundColor")
        ctx.set_offline(True)
        page.wait_for_timeout(600)
        check("G3: 오프라인 즉시 OFFLINE", page.inner_text("#liveLabel").strip() == "OFFLINE",
              page.inner_text("#liveLabel"))
        check("G3: 오프라인 배지 상태값", page.get_attribute("#liveBadge", "data-state") == "offline")
        color_off = page.evaluate("getComputedStyle(document.querySelector('#liveBadge i')).backgroundColor")
        check("G3: 오프라인 점 색이 LIVE(초록)와 다름", color_off != color_live, f"{color_live} → {color_off}")
        check("G3: 동기화 표시도 오프라인", page.get_attribute("#syncBtn", "data-state") == "offline",
              page.get_attribute("#syncBtn", "data-state"))
        check("G3: 오프라인 안내 문구", "오프라인" in page.inner_text("#syncLabel"), page.inner_text("#syncLabel"))
        page.screenshot(path=str(SHOTS / "05-g3-offline.png"))
        ctx.set_offline(False)
        page.wait_for_timeout(1200)
        check("G3: 복귀하면 LIVE", page.get_attribute("#liveBadge", "data-state") == "live",
              page.get_attribute("#liveBadge", "data-state"))
        # 5상태 문구가 서로 다르고 의미가 드러나는지
        labels = page.evaluate("""() => {
          const out = {};
          ['offline','local','saving','saved','error','conflict'].forEach(s => {
            window.__bOffice.setSync(s);
            out[s] = document.getElementById('syncLabel').textContent;
          });
          window.__bOffice.setSync('saved');
          return out;
        }""")
        check("G3: 저장 5상태 문구 구분",
              len({labels["offline"], labels["local"], labels["saving"], labels["saved"],
                   labels["error"], labels["conflict"]}) == 6,
              labels)
        # 실제 동작: 전송 대기 → 완료
        fault(page, path="rpc/update_task", mode="delay:1200")
        open_part(page, "chief")
        page.fill("#addInput", "전송 대기 확인 업무")
        page.click("#addForm button[type=submit]")
        page.wait_for_timeout(600)
        check("G3: 전송 대기 표시", "전송 대기" in page.inner_text("#syncLabel") or "서버 전송 중" in page.inner_text("#syncLabel"),
              page.inner_text("#syncLabel"))
        ok = wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        check("G3: 완료 후 '동기화 완료'", ok and "동기화 완료" in page.inner_text("#syncLabel"),
              page.inner_text("#syncLabel"))
        close_part(page)
        ctx.close()

        # =================================================================
        # G5 — 500 + code 40001 을 충돌로 다룬다(자동 덮어쓰기·무한 재시도 금지)
        # =================================================================
        clone = page.evaluate if False else None
        reset_mock()
        ctx, page = new_page()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        login(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        unit = page.evaluate("""() => ({
          c500: window.__bOffice.classify({status:500, data:{code:'40001'}, text:'{}'}),
          c500x: window.__bOffice.classify({status:500, data:{code:'XX000'}, text:'{}'}),
          c500plain: window.__bOffice.classify({status:500, data:{message:'boom'}, text:'{}'}),
          c409: window.__bOffice.classify({status:409, data:{code:'40001'}, text:'{}'}),
          cP0001: window.__bOffice.classify({status:400, data:{code:'P0001'}, text:'{}'})
        })""")
        check("G5: 500+40001 = 충돌", unit["c500"] == "conflict", unit)
        check("G5: 409 = 충돌", unit["c409"] == "conflict", unit)
        check("G5: 다른 500 = 일시 장애(재시도)", unit["c500x"] == "retry" and unit["c500plain"] == "retry", unit)
        check("G5: 400 P0001 = 영구 실패", unit["cP0001"] == "permanent", unit)
        # 실제: 다른 기기가 먼저 수정 → 사용자 수정은 500+40001 → 충돌 검토(덮어쓰지 않음)
        open_part(page, "chief")
        page.fill("#addInput", "동시 수정 기준 업무")
        page.click("#addForm button[type=submit]")
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        page.wait_for_timeout(400)
        close_part(page)
        rows = server_tasks(mock.OWNER_ID)
        target = rows[0] if rows else None
        check("G5: 기준 업무 준비", bool(target), len(rows))
        if target:
            page.evaluate("id => fetch('http://127.0.0.1:8899/__mock/bump?task_id=' + id, {method:'POST'})", target["id"])
            page.wait_for_timeout(200)
            open_part(page, "chief")
            page.locator('#mTasks li:has-text("동시 수정 기준 업무") .tick').first.click()
            page.wait_for_timeout(2500)
            state = page.get_attribute("#syncBtn", "data-state")
            check("G5: 500+40001 → 충돌 검토 창", page.is_visible("#conflictModal"), state)
            check("G5: 500+40001 → 저장 표시가 '확인 필요(충돌)'", state == "conflict",
                  f"{state} / {page.inner_text('#syncLabel')}")
            check("G5: 충돌 문구", "확인 필요" in page.inner_text("#syncLabel"), page.inner_text("#syncLabel"))
            check("G5: 충돌 항목에 내 값 보존",
                  page.locator('[data-conflict] .conflict-box').count() >= 2,
                  page.inner_text("#conflictList")[:120])
            page.screenshot(path=str(SHOTS / "06-g5-conflict.png"))
            # 재시도 폭주 없음: 큐가 비고 실패 항목도 없다
            check("G5: 재시도 폭주 없음(큐 0)",
                  page.evaluate("window.__bOffice.cloud.queue.length === 0"),
                  page.evaluate("window.__bOffice.cloud.queue.length"))
            check("G5: 서버 행이 임의로 덮이지 않음",
                  any(r["id"] == target["id"] and r["status"] == "open" for r in server_tasks(mock.OWNER_ID)))
            page.click("#conflictAllServer")
            page.wait_for_timeout(800)
            close_part(page)
        ctx.close()

        # =================================================================
        # G6 — 이관 vs 사용자 수정(데이터 보호) · 승인 후 서버 변경
        # =================================================================
        reset_mock()
        ctx, page = new_page()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        login(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        # (a) HTTP 수준: expected_version 불일치 → 쓰지 않고 conflict 로 돌려준다
        setup = page.evaluate("""async () => {
          const st = window.__bOffice;
          const t = await fetch('http://127.0.0.1:8899/rest/v1/rpc/import_local_backup', {method:'POST',
            headers:{'apikey':'sb_publishable_test_key_for_local_mock','Content-Type':'application/json',
                     'Authorization':'Bearer ' + st.session().access_token},
            body: JSON.stringify({p_batch_id:'g6-a0', p_payload:{schema_version:1, tasks:[
              {legacy_id:'g6-a', part_id:'CHIEF', title:'원래 값', status:'open', expected_version:0, metadata:{}}]}})});
          const r0 = await t.json();
          const u = await fetch('http://127.0.0.1:8899/rest/v1/rpc/import_local_backup', {method:'POST',
            headers:{'apikey':'sb_publishable_test_key_for_local_mock','Content-Type':'application/json',
                     'Authorization':'Bearer ' + st.session().access_token},
            body: JSON.stringify({p_batch_id:'g6-a1', p_payload:{schema_version:1, tasks:[
              {legacy_id:'g6-a', part_id:'CHIEF', title:'승인 뒤 바뀐 이관 값', status:'open',
               expected_version: 99, metadata:{}}]}, setting_versions:{'memo.CHIEF': 99}})});
          const r1 = await u.json();
          const rows = await (await fetch('http://127.0.0.1:8899/rest/v1/tasks?legacy_id=eq.g6-a&select=id,title,version',
            {headers:{'apikey':'sb_publishable_test_key_for_local_mock','Authorization':'Bearer ' + st.session().access_token}})).json();
          return {first: r0, second: r1, rows: rows};
        }""")
        check("G6: expected_version 불일치 → version_conflict 1", setup["second"].get("version_conflict") == 1, setup["second"])
        check("G6: 충돌 근거(legacy_id·양쪽 version) 보존",
              bool(setup["second"].get("conflicts")) and setup["second"]["conflicts"][0].get("legacy_id") == "g6-a"
              and setup["second"]["conflicts"][0].get("expected_version") == 99, setup["second"].get("conflicts"))
        check("G6: 행은 덮이지 않고 그대로", bool(setup["rows"]) and setup["rows"][0]["title"] == "원래 값"
              and setup["rows"][0]["version"] == 1, setup["rows"])
        # (b) 앱: 미리보기 → 승인 사이에 다른 기기가 수정 → 충돌 검토로 (자동 덮어쓰기 금지)
        with mock.LOCK:
            for t in mock.STORE["tasks"]:
                if t.get("_owner") == mock.OWNER_ID:
                    t["deleted_at"] = mock.now()
        legacy = {
            "version": 1, "motion": True,
            "links": {"chatgpt": "https://chatgpt.com", "hixfield": ""},
            "parts": {p: {"memo": "", "tasks": []} for p in
                      ["chief", "business", "brand", "media", "finance", "life", "lab"]},
        }
        legacy["parts"]["chief"]["tasks"] = [{"id": "g6-b", "text": "기기의 값", "due": "", "done": False}]
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(legacy, ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1800)
        check("G6: 미리보기 표시(신규 1)", "신규 1" in page.inner_text("#migSummary"), page.inner_text("#migSummary"))
        # 승인 직전에 같은 legacy_id 행이 다른 기기에서 먼저 만들어지고 바뀐 상황을 만든다
        page.evaluate("""async () => {
          const st = window.__bOffice;
          await fetch('http://127.0.0.1:8899/rest/v1/rpc/import_local_backup', {method:'POST',
            headers:{'apikey':'sb_publishable_test_key_for_local_mock','Content-Type':'application/json',
                     'Authorization':'Bearer ' + st.session().access_token},
            body: JSON.stringify({p_batch_id:'g6-b-other', p_payload:{schema_version:1, tasks:[
              {legacy_id:'g6-b', part_id:'CHIEF', title:'다른 기기 값', status:'open', expected_version:0, metadata:{}}]}})});
        }""")
        page.wait_for_timeout(400)
        page.click("#migApply")
        ok = wait_until(page, "() => document.getElementById('migrateModal').hidden === true", 20000)
        check("G6: 승인 요청 완료", ok)
        ok = wait_until(page, "() => !document.getElementById('conflictModal').hidden", 12000)
        check("G6: 승인 뒤 서버 변경 → 자동 덮어쓰기 대신 충돌 검토", ok,
              page.inner_text("#conflictList")[:160] if ok else "no conflict")
        rows = [r for r in server_tasks(mock.OWNER_ID) if r.get("legacy_id") == "g6-b"]
        check("G6: 서버 값은 보존(덮지 않음)", bool(rows) and rows[0]["title"] == "다른 기기 값", rows and rows[0]["title"])
        if ok:
            page.screenshot(path=str(SHOTS / "07-g6-conflict.png"))
            page.locator('[data-mig-conflict="migration-task"] button:has-text("승인한 값 유지")').first.click()
            page.wait_for_timeout(2500)
            rows = [r for r in server_tasks(mock.OWNER_ID) if r.get("legacy_id") == "g6-b"]
            check("G6: 대표가 고른 뒤에만 승인 값 반영", bool(rows) and rows[0]["title"] == "기기의 값",
                  rows and rows[0]["title"])
        ctx.close()

        # =================================================================
        # G4 · G7 — 검사 패널 (동시성 포함) + 결과 규칙
        # =================================================================
        reset_mock()
        ctx, page = new_page()
        page.goto(panel_url, wait_until="load")
        page.wait_for_timeout(300)
        page.fill("#url", MOCK_URL)
        page.fill("#key", mock.API_KEY)
        page.fill("#email", "owner@example.com")
        page.fill("#pw", "test-password-123")
        page.check("#synthetic")
        page.click("#btnLogin")
        wait_until(page, "() => /로그인 검사 완료/.test((document.getElementById('st2')||{}).textContent||'')", 40000)

        def panel_rows():
            out = {}
            for tr in page.locator("#rows tr").all():
                cells = tr.locator("td").all_inner_texts()
                if len(cells) >= 6:
                    out[cells[0].strip()] = {"status": cells[4].strip(), "detail": cells[5] if len(cells) > 5 else ""}
            return out

        rows = panel_rows()
        check("G4: C5 PASS(정확한 시그니처 · 403)", rows.get("C5", {}).get("status") == "PASS", rows.get("C5", {}).get("detail", "")[:160])
        check("G4: C6 PASS(정확한 시그니처 · 403)", rows.get("C6", {}).get("status") == "PASS", rows.get("C6", {}).get("detail", "")[:160])
        check("G4: C5 근거 INFO(매니페스트 · EXECUTE 0)", rows.get("C5E", {}).get("status") == "INFO", rows.get("C5E", {}).get("detail", "")[:120])
        calls = rpc_calls("claim_approval")
        check("G4: claim_approval 을 02 정의 인자로 호출",
              bool(calls) and set(calls[-1]["body"].keys()) == {"p_approval_id", "p_idempotency_key", "p_token_id"},
              calls[-1]["body"] if calls else None)
        calls = rpc_calls("reconcile_stale_executions")
        check("G4: reconcile 을 p_timeout_minutes 로 호출",
              bool(calls) and set(calls[-1]["body"].keys()) == {"p_timeout_minutes"}, calls[-1]["body"] if calls else None)
        judge = page.evaluate("""() => ({
          wrong404: window.__httpPanel.judgeV14({status:404, text:'{}', data:{code:'PGRST202',
            details:'Searched for the function public.claim_approval with parameters p_actor, p_approval_id, p_lease_seconds but no matches'}}, 'claim_approval'),
          right404: window.__httpPanel.judgeV14({status:404, text:'{}', data:{code:'PGRST202',
            details:'Searched for the function public.claim_approval with parameters p_approval_id, p_idempotency_key, p_token_id but no matches'}}, 'claim_approval'),
          denied: window.__httpPanel.judgeV14({status:403, text:'{}', data:{code:'42501', message:'permission denied for function claim_approval'}}, 'claim_approval'),
          ran: window.__httpPanel.judgeV14({status:200, text:'{}', data:{}}, 'claim_approval')
        })""")
        check("G4: 404(인자 불일치) = FAIL", judge["wrong404"]["status"] == "FAIL", judge["wrong404"]["detail"][:120])
        check("G4: 404(정확한 인자)도 통과 아님 = FAIL", judge["right404"]["status"] == "FAIL", judge["right404"]["detail"][:120])
        check("G4: 403 permission denied = PASS", judge["denied"]["status"] == "PASS")
        check("G4: 200(실행됨) = FAIL", judge["ran"]["status"] == "FAIL")

        # G5 — K1: 200/500 + 40001, 전문 보존
        check("G5: K1 PASS(200 1건 + 500·40001 1건)", rows.get("K1", {}).get("status") == "PASS", rows.get("K1", {}).get("detail", "")[:140])
        detail = rows.get("K1", {}).get("detail", "")
        check("G5: K1 이 양쪽 전체 본문을 보존(절단 없음)",
              len(detail) > 260 and '"code": "40001"' in detail and "body=" in detail, len(detail))
        check("G5: K1 해석 INFO(PostgREST 40*→500)", rows.get("K1-1", {}).get("status") == "INFO", rows.get("K1-1", {}).get("detail", "")[:120])

        # G7 — 실행별 분리·run_id
        before = page.evaluate("window.__httpPanel.results().length")
        run1 = page.evaluate("window.__httpPanel.runId()")
        ids1 = [r["id"] for r in page.evaluate("window.__httpPanel.results()")]
        page.fill("#pw", "test-password-123")   # 패널은 실행 뒤 비밀번호를 지운다 — 다시 넣는다
        page.click("#btnLogin")   # 같은 영역 재실행 — 누적되지 않아야 한다
        wait_until(page, "() => /로그인 검사 완료/.test((document.getElementById('st2')||{}).textContent||'')", 40000)
        after = page.evaluate("window.__httpPanel.results().length")
        run2 = page.evaluate("window.__httpPanel.runId()")
        pairs = page.evaluate("window.__httpPanel.results().map(r => [r.id, r.run_id])")
        check("G7: 같은 영역 재실행 시 결과 누적 없음", before == after, f"{before} → {after}")
        check("G7: 실행마다 새 run_id", run1 != run2, f"{run1} / {run2}")
        check("G7: 테스트별 run_id 기록", all(r[1] == run2 for r in pairs), pairs[:2])
        check("G7: 중복 ID 없음", len([i for i in ids1]) == len(set(ids1)), ids1)

        # 마스킹
        masked = page.evaluate("""() => window.__httpPanel.maskText(JSON.stringify({
          access_token: 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcdefghijklmnop',
          owner_id: '9d5bbb56-9746-4e4a-84ce-cbc395533ca4', email: 'owner@example.com',
          note: 'Authorization: Bearer abc.def.ghi'
        }))""")
        check("G7: 토큰·이메일·소유자 id 마스킹",
              "eyJ" not in masked and "9d5bbb56-9746" not in masked and "owner@example.com" not in masked
              and "***@example.com" in masked, masked[:160])

        # 동시성 패널 — N4(보호) 포함
        page.click("#btnConc")
        ok = wait_until(page, "() => /동시성 검사 완료/.test((document.getElementById('st3')||{}).textContent||'')", 90000)
        check("G6: 동시성 실행 완료", ok, page.inner_text("#st3")[:120])
        rows = panel_rows()
        for cid in ("N1", "N2", "N3", "N4", "N5", "N9"):
            check(f"G6/패널 {cid} PASS", rows.get(cid, {}).get("status") == "PASS", (rows.get(cid) or {}).get("detail", "")[:200])
        check("G6: N4 판정에 A·B·C 세 경우 기록", "A(수정 먼저)" in rows.get("N4", {}).get("detail", "")
              and "B(이관 먼저)" in rows.get("N4", {}).get("detail", "")
              and "C(동시)" in rows.get("N4", {}).get("detail", ""), rows.get("N4", {}).get("detail", "")[:200])
        check("G7: N4 결과는 별도 통과 조건(INFO 참고행 분리)", rows.get("N4-1", {}).get("status") == "INFO", rows.get("N4-1", {}).get("detail", "")[:120])

        summary = page.evaluate("""() => { const p = window.__httpPanel.payload(); return p.summary; }""")
        check("G7: SKIP 은 PASS 로 세지 않음", summary.get("PASS", 0) == len([r for r in page.evaluate("window.__httpPanel.results()") if r["status"] == "PASS"]), summary)
        payload = page.evaluate("() => window.__httpPanel.payload()")
        check("G7: JSON 에 run_id·executed_at 포함", bool(payload.get("run_id")) and bool(payload.get("executed_at")), list(payload.keys()))
        check("G7: JSON 에 비밀번호·토큰 없음", "test-password-123" not in json.dumps(payload, ensure_ascii=False)
              and "eyJhbGci" not in json.dumps(payload, ensure_ascii=False))
        page.screenshot(path=str(SHOTS / "08-panel-results.png"))
        ctx.close()

        browser.close()

    allowed = ("401 (Unauthorized)", "403 (Forbidden)", "409 (Conflict)", "Failed to load resource",
               "400 (Bad Request)", "500 (Internal Server Error)", "404 (Not Found)", "net::ERR_INTERNET_DISCONNECTED")
    unexpected = [c for c in console if not any(a in c for a in allowed)]
    check("콘솔 오류 0(주입 응답 제외)", len(unexpected) == 0, unexpected[:3])
    check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:3])

    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{len(RESULTS)} PASS ===")
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
