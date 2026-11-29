#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — I1~I5 실환경 최종 보완 브라우저 검증 (Playwright Chromium)

대상: `dev` 의 index.html (로컬 HTTP)
백엔드: supabase/tools/mock_supabase.py (메모리 테스트 대역, 실제 스테이징 미접속)
       — 실패 주입(/__mock/fault)으로 응답 유실·지연·5xx/4xx 응답을 재현한다.

검증 범위
  I1  OFFLINE → 온라인 복귀 시 '재연결 중…' 표시, 일시 오류 자동 재시도·큐 보존,
      실제 서버 오류(4xx·인증)는 숨기지 않고 표시, 유예 후 지속 실패는 '연결 오류'
  I2  이관 미리보기: 기존 서버 값이 있는 메모·링크·모션의 기본 선택 = '서버 값 유지'
      (신규 설정만 '내 값 사용'), 서버 업무 삭제 기본 미선택
  I3  승인 접수와 서버 저장 완료를 구분한 결과 패널(신규·변경·보호·충돌·실패·미완료)
  I4  이관 장부: 큐 적재만으로 완료 금지, 실제 저장 확인 후에만 완료,
      실패·오프라인 대기 보존, 재시도 중복 생성 방지(멱등 키)
  I5  저장 안내 문구(기기 저장 / 서버 전송 대기 / 클라우드 동기화 완료) 일관성

사용법
  python3 supabase/tools/browser_test_i1_i5.py
  B_OFFICE_CHROMIUM=/path/to/chrome-headless-shell python3 supabase/tools/browser_test_i1_i5.py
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
        # I1 — 재연결 중… / 일시 오류와 실제 서버 오류 구분
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=390, height=844, mobile=True)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        check("I1: 온라인 기준 LIVE", page.get_attribute("#liveBadge", "data-state") == "live",
              page.get_attribute("#liveBadge", "data-state") + "/" + page.inner_text("#liveLabel"))

        page.evaluate("() => window.__bOffice.reconnect.setGrace(1600)")
        ctx.set_offline(True)
        page.wait_for_timeout(500)
        check("I1: 오프라인 OFFLINE", page.get_attribute("#liveBadge", "data-state") == "offline"
              and page.inner_text("#liveLabel").strip() == "OFFLINE", page.inner_text("#liveLabel"))
        # 오프라인 중 변경 → 큐 보존
        page.click('[data-tab="office"]')
        page.wait_for_timeout(150)
        page.eval_on_selector_all(".card", "e => e[0].click()")
        page.wait_for_timeout(350)
        page.fill("#addInput", "오프라인에서 만든 업무")
        page.click("#addForm button[type=submit]")
        page.wait_for_timeout(400)
        q_off = page.evaluate("() => window.__bOffice.cloud.queue.length")
        check("I1: 오프라인 변경은 큐에 보존", q_off >= 1, q_off)

        # 복귀 직후 첫 요청을 503 으로 실패시킨다 → 짧은 '연결 오류'가 번쩍이면 안 된다.
        put_fault(path="/rest/v1", mode="status:503")
        ctx.set_offline(False)
        page.wait_for_timeout(250)
        st1 = page.get_attribute("#liveBadge", "data-state")
        lab1 = page.inner_text("#liveLabel").strip()
        check("I1: 복귀 직후 '재연결 중…'", st1 == "reconnecting" and "재연결 중" in lab1, st1 + "/" + lab1)
        sync1 = page.get_attribute("#syncBtn", "data-state")
        check("I1: 복귀 직후 저장 표시도 오류가 아님", sync1 in ("reconnecting", "saving"),
              sync1 + "/" + page.inner_text("#syncLabel"))
        page.screenshot(path=str(SHOTS / "01-i1-reconnecting.png"))
        check("I1: 복귀 직후 큐 보존", page.evaluate("() => window.__bOffice.cloud.queue.length") >= 1,
              page.evaluate("() => window.__bOffice.cloud.queue.length"))
        # 일시 오류가 사라지면 자동 재시도로 회복 → LIVE, 큐 0, 서버에 1건
        clear_faults(page)
        ok = wait_until(page, "() => document.getElementById('liveBadge').getAttribute('data-state') === 'live'", 30000)
        check("I1: 자동 재시도로 LIVE 복귀", ok, page.get_attribute("#liveBadge", "data-state"))
        ok = wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 30000)
        check("I1: 대기 데이터가 서버로 전송됨", ok and len([t for t in server_tasks(mock.OWNER_ID)
              if t.get("title") == "오프라인에서 만든 업무" and not t.get("deleted_at")]) == 1,
              [t.get("title") for t in server_tasks(mock.OWNER_ID)])

        # 유예가 지나도 계속 실패하면 숨기지 않고 '연결 오류'로 보여 준다
        page.evaluate("() => window.__bOffice.reconnect.setGrace(700)")
        for _ in range(6):
            fault(page, path="/rest/v1", mode="status:503")
        ctx.set_offline(True)
        page.wait_for_timeout(300)
        ctx.set_offline(False)
        page.wait_for_timeout(1900)
        st2 = page.get_attribute("#liveBadge", "data-state")
        check("I1: 지속 실패는 '연결 오류'로 표시", st2 == "error", st2 + "/" + page.inner_text("#liveLabel"))
        clear_faults(page)
        page.evaluate("() => window.__bOffice.syncAll({auto:false})")
        ok = wait_until(page, "() => document.getElementById('liveBadge').getAttribute('data-state') === 'live'", 20000)
        check("I1: 오류 후 회복", ok, page.get_attribute("#liveBadge", "data-state"))

        # 실제 서버 오류(4xx)는 재연결 구간이어도 즉시 보인다 — 숨기지 않는다
        page.evaluate("() => window.__bOffice.reconnect.setGrace(5000)")
        fault(page, path="rpc/create_task", mode="status:400")
        page.fill("#addInput", "서버가 거부한 업무")
        page.click("#addForm button[type=submit]")
        page.wait_for_timeout(1200)
        check("I1: 실제 서버 오류는 숨기지 않음",
              page.get_attribute("#syncBtn", "data-state") in ("conflict", "error"),
              page.get_attribute("#syncBtn", "data-state") + "/" + page.inner_text("#syncLabel"))
        check("I1: 서버가 받지 않은 변경을 사용자에게 표시", page.is_visible("#conflictModal")
              and "서버가 받지 않은 변경" in page.inner_text("#conflictList"),
              page.inner_text("#conflictList")[:120])
        clear_faults(page)
        ctx.close()

        # =====================================================================
        # I2 — 이관 승인 기본값: 기존 서버 값은 '서버 값 유지'
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=1440, height=900)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        put_setting("memo.CHIEF", {"text": "서버 메모"})
        put_setting("links.chatgpt", {"url": "https://server.example/chat"})
        put_setting("ui.motion", {"enabled": False})
        put_task("i2-existing", "서버에만 있는 업무")
        page.wait_for_timeout(300)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([{"id": "i2-a", "text": "신규 이관 업무", "due": "", "done": False}],
                         memo="내 메모", motion=True,
                         links={"chatgpt": "https://local.example/chat", "hixfield": "https://local.example/hix"}),
            ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        open_migrate(page)
        page.wait_for_timeout(300)
        sel = page.evaluate("""() => {
          const out = {};
          document.querySelectorAll('[data-mig-setting]').forEach(w => {
            const key = w.getAttribute('data-mig-setting');
            const on = w.querySelector('input[type=radio]:checked');
            out[key] = on ? on.value : null;
          });
          const del = document.querySelector('input[data-mig-missing]');
          return {choices: out, deleteChecked: del ? del.checked : null,
                  decisions: window.__bOffice.mig.decisions.settings};
        }""")
        check("I2: 기존 메모는 '서버 값 유지'가 기본", sel["choices"].get("memo.CHIEF") == "server", sel)
        check("I2: 기존 링크는 '서버 값 유지'가 기본", sel["choices"].get("links.chatgpt") == "server", sel)
        check("I2: 기존 모션은 '서버 값 유지'가 기본", sel["choices"].get("ui.motion") == "server", sel)
        check("I2: 신규 설정(서버 행 없음)은 '내 값 사용'이 기본", sel["choices"].get("links.hixfield") == "local", sel)
        check("I2: 서버 업무 삭제는 기본 미선택", sel["deleteChecked"] is False, sel["deleteChecked"])
        page.screenshot(path=str(SHOTS / "02-i2-defaults.png"))
        # 승인해도 기존 서버 값이 덮이지 않는다
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        page.wait_for_timeout(2500)
        s = {x["key"]: x["value"] for x in server_settings(mock.OWNER_ID)}
        check("I2: 승인 후 서버 메모 보존", s.get("memo.CHIEF", {}).get("text") == "서버 메모", s.get("memo.CHIEF"))
        check("I2: 승인 후 서버 링크 보존", s.get("links.chatgpt", {}).get("url") == "https://server.example/chat", s.get("links.chatgpt"))
        check("I2: 승인 후 서버 모션 보존", s.get("ui.motion", {}).get("enabled") is False, s.get("ui.motion"))
        check("I2: 신규 설정은 반영", s.get("links.hixfield", {}).get("url") == "https://local.example/hix", s.get("links.hixfield"))
        page.evaluate("() => document.getElementById('migResultClose').click()")
        ctx.close()

        # =====================================================================
        # I3 — 승인 접수 vs 서버 저장 완료 결과 패널
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=1440, height=900)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([{"id": "i3-a", "text": "결과 패널 신규 업무", "due": "", "done": False}]),
            ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        open_migrate(page)
        page.click("#migApply")
        ok = wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        check("I3: 승인 후 결과 모달이 열림(토스트로 끝나지 않음)", ok)
        check("I3: 검토 창은 닫히고 결과 창이 따로 열림",
              page.evaluate("() => document.getElementById('migrateModal').hidden === true"))
        ok = wait_until(page, "() => /이관 완료/.test(document.getElementById('migResult').textContent)", 20000)
        txt = page.inner_text("#migResult")
        check("I3: 실제 저장 확인 뒤 '이관 완료' 표시", ok, txt[:200])
        check("I3: 신규 건수 표시", "신규" in txt and "1" in txt, txt[:200])
        for word in ["변경", "보호", "충돌", "실패"]:
            check(f"I3: 결과에 '{word}' 항목 표시", word in txt, txt[:200])
        check("I3: 미완료 작업 여부 문구", ("미완료" in txt) or ("모든 승인 항목" in txt), txt[:200])
        page.screenshot(path=str(SHOTS / "03-i3-result.png"))
        page.evaluate("() => document.getElementById('migResultClose').click()")
        ctx.close()

        # =====================================================================
        # I4-a — row_missing: 오프라인 생성 요청은 '완료'가 아니다
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=1440, height=900)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        row0 = put_task("i4-a", "서버 원래 값")
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([{"id": "i4-a", "text": "이 기기 값", "due": "", "done": False}]),
            ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        open_migrate(page)
        with mock.LOCK:
            mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != "i4-a"]
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        wait_until(page, "() => /실패/.test(document.getElementById('migResult').textContent)", 15000)
        check("I4: 행 소실은 자동 생성하지 않고 확인 필요로 남김",
              "실패" in page.inner_text("#migResult"), page.inner_text("#migResult")[:180])
        # 확인 필요 항목 보기 → 충돌 창의 '이 기기 값으로 만들기'
        page.evaluate("""() => {
          const b = [...document.querySelectorAll('#migResult button')].find(x => x.textContent.includes('확인 필요'));
          if (b) b.click();
        }""")
        page.wait_for_timeout(400)
        mk = page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")')
        check("I4: 충돌 해결 UI(이 기기 값으로 만들기) 표시", mk.count() >= 1, mk.count())
        ctx.set_offline(True)
        page.wait_for_timeout(300)
        mk.first.click()
        page.wait_for_timeout(700)
        led = page.evaluate("() => window.__bOffice.migLedger()")
        queued = [v for v in (led or {}).get("followup", {}).get("tasks", {}).values() if v.get("state") == "queued"]
        check("I4: 오프라인 생성 요청은 'queued'(완료 아님)",
              bool(queued) and not any(v.get("state") == "done" for v in led["followup"]["tasks"].values()), led)
        check("I4: 이관 장부가 조기 완료되지 않음",
              page.evaluate("() => !window.__bOffice.state.meta.migrationDone"), "migrationDone")
        check("I4: 배너가 미완료(대기)를 알림",
              "대기" in page.inner_text("#migrationBannerText") or "후속" in page.inner_text("#migrationBannerText"),
              page.inner_text("#migrationBannerText"))
        check("I4: 오프라인 중 서버 행은 0", len([t for t in server_tasks(mock.OWNER_ID)
              if t.get("title") == "이 기기 값" and not t.get("deleted_at")]) == 0)
        # 온라인 복귀 → 실제 저장 확인 후에만 완료
        ctx.set_offline(False)
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        rows = [t for t in server_tasks(mock.OWNER_ID) if t.get("title") == "이 기기 값" and not t.get("deleted_at")]
        check("I4: 온라인 저장 확인 뒤에만 이관 완료", ok, page.evaluate("() => window.__bOffice.state.meta.migrationDone"))
        check("I4: 생성은 정확히 1건", len(rows) == 1, len(rows))
        led2 = page.evaluate("() => window.__bOffice.migLedger()")
        check("I4: 장부가 비워지고 완료 요약이 남음", led2 is None and
              (page.evaluate("() => window.__bOffice.lastResult()") or {}).get("completedAt") is not None, led2)
        # 다시 동기화해도 중복 생성 0
        page.evaluate("() => window.__bOffice.syncAll({auto:false})")
        page.wait_for_timeout(1500)
        rows = [t for t in server_tasks(mock.OWNER_ID) if t.get("title") == "이 기기 값" and not t.get("deleted_at")]
        check("I4: 재동기화 후에도 중복 생성 없음", len(rows) == 1, len(rows))
        ctx.close()

        # =====================================================================
        # I4-b — 생성 실패(4xx): 실패 보존·이관 미완료·재시도 후 완료
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=1440, height=900)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        put_task("i4-b", "서버 원래 값 B")
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([{"id": "i4-b", "text": "이 기기 값 B", "due": "", "done": False}]),
            ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        open_migrate(page)
        with mock.LOCK:
            mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != "i4-b"]
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        page.evaluate("""() => {
          const b = [...document.querySelectorAll('#migResult button')].find(x => x.textContent.includes('확인 필요'));
          if (b) b.click();
        }""")
        page.wait_for_timeout(300)
        fault(page, path="rpc/create_task", mode="status:400")
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(1500)
        led = page.evaluate("() => window.__bOffice.migLedger()")
        failed = [v for v in (led or {}).get("followup", {}).get("tasks", {}).values() if v.get("state") == "failed"]
        check("I4: 저장 실패는 failed 로 보존", bool(failed), led)
        check("I4: 실패 시 이관 완료 아님", page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
        check("I4: 실패 항목이 화면에 남음",
              page.locator('#conflictList [data-mig-failed]').count() >= 1,
              page.locator('#conflictList [data-mig-failed]').count())
        clear_faults(page)
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        rows = [t for t in server_tasks(mock.OWNER_ID) if t.get("title") == "이 기기 값 B" and not t.get("deleted_at")]
        check("I4: 재시도 성공 후에만 이관 완료", ok and len(rows) == 1, (ok, len(rows)))
        ctx.close()

        # =====================================================================
        # I4-c — 응답 유실 후 재시도: 같은 키로 중복 생성 0
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=1440, height=900)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        put_task("i4-c", "서버 원래 값 C")
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(
            legacy_board([{"id": "i4-c", "text": "이 기기 값 C", "due": "", "done": False}]),
            ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(2500)
        open_migrate(page)
        with mock.LOCK:
            mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != "i4-c"]
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        page.evaluate("""() => {
          const b = [...document.querySelectorAll('#migResult button')].find(x => x.textContent.includes('확인 필요'));
          if (b) b.click();
        }""")
        page.wait_for_timeout(300)
        fault(page, path="rpc/create_task", mode="lose_response")
        page.locator('#conflictList [data-mig-failed] button:has-text("이 기기 값으로 만들기")').first.click()
        page.wait_for_timeout(1200)
        # 응답 유실 → 큐 유지. 다시 보내면 같은 idempotency key 로 1건만 남아야 한다.
        page.evaluate("() => window.__bOffice.flushQueue()")
        page.wait_for_timeout(1500)
        page.evaluate("() => window.__bOffice.syncAll({auto:false})")
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        rows = [t for t in server_tasks(mock.OWNER_ID) if t.get("title") == "이 기기 값 C" and not t.get("deleted_at")]
        check("I4: 응답 유실 후 재시도로 완료", ok, ok)
        check("I4: 재시도에도 중복 생성 0(멱등 키)", len(rows) == 1, len(rows))
        ctx.close()

        # =====================================================================
        # I5 — 저장 안내 문구 일관성
        # =====================================================================
        reset_mock()
        ctx, page = new_page(width=390, height=844, mobile=True)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        note = page.inner_text("#savedNote")
        check("I5: 완료 상태는 '기기·클라우드 동기화 완료'", "클라우드 동기화 완료" in note, note)
        check("I5: '이 브라우저에 저장' 문구 없음", "이 브라우저에 저장" not in note, note)
        ctx.set_offline(True)
        page.wait_for_timeout(500)
        note = page.inner_text("#savedNote")
        check("I5: 오프라인은 '서버 전송 대기'", "서버 전송 대기" in note, note)
        ctx.set_offline(False)
        page.wait_for_timeout(1500)
        fault(page, path="rpc/create_task", mode="delay:1200")
        open_part(page, "chief")
        page.fill("#addInput", "I5 문구 확인 업무")
        page.click("#addForm button[type=submit]")
        page.wait_for_timeout(500)
        note = page.inner_text("#savedNote")
        check("I5: 전송 중에는 '서버 전송 대기 N건'", "서버 전송 대기" in note, note)
        wait_until(page, "() => document.getElementById('syncBtn').getAttribute('data-state') === 'saved'", 20000)
        page.keyboard.press("Escape")   # 파트 상세 시트를 닫고 탭 이동
        page.wait_for_timeout(300)
        page.click('[data-tab="work"]')
        page.wait_for_timeout(200)
        lead = page.inner_text("main")
        check("I5: 링크 안내가 기기 저장→서버 동기화 구조를 설명",
              "이 기기에 저장한 뒤 로그인하면 서버로 동기화" in lead, lead[:160])
        check("I5: 화면 어디에도 '이 브라우저에 저장됩니다/됨' 없음",
              page.evaluate("() => !/이 브라우저에 저장(됩|됨)/.test(document.body.innerText)"))
        page.screenshot(path=str(SHOTS / "04-i5-saved-note.png"))
        ctx.close()

        # 콘솔·JS 오류
        real_console = [c for c in console if "injected failure" not in c and "Failed to load resource" not in c]
        check("콘솔 오류 0(주입 응답 제외)", len(real_console) == 0, real_console[:5])
        check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:5])

    total = len(RESULTS)
    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{total} PASS ===")
    (SHOTS / "results-i1-i5.json").write_text(json.dumps(
        [{"name": n, "ok": ok, "detail": d} for n, ok, d in RESULTS], ensure_ascii=False, indent=2), encoding="utf-8")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
