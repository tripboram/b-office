#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 프런트엔드 실제 브라우저 검증 (Playwright Chromium)

검증 대상: `dev` 의 index.html (로컬 HTTP)
백엔드: supabase/tools/mock_supabase.py (테스트 대역, 메모리 전용)
  → 실제 스테이징에는 접속하지 않는다. 실제 스테이징 HTTP 검증은 http_security_check.py 담당.

검증 항목
  1) 미로그인: 로그인 화면만 보이고 업무 데이터가 DOM/메모리에 없다
  2) 로그인 실패 문구, 로그인 성공, 세션 유지(새로고침)
  3) V1.1 로컬 데이터 최초 1회 클라우드 이관(34건), 7파트 렌더
  4) 업무 완료 토글·추가·삭제가 RPC 로 반영
  5) 메모·모션 설정 동기화
  6) 오프라인: 저장 상태 표시, 큐 보관, 새로고침 후 로컬 보존, 재접속 시 반영
  7) 버전 충돌: 다른 기기 수정 → 충돌 모달 → "내 값 유지"
  8) 1,000행 페이지네이션: 1,005행 전체 조회
  9) 로그아웃: 세션 삭제·업무 DOM 비움
 10) 모바일 390×844: 5탭·7카드·가로 스크롤 0
 11) 콘솔·페이지 오류 0 (예상한 401/409 응답 제외)

사용법
  python3 supabase/tools/browser_test_v12.py
  B_OFFICE_CHROMIUM=/path/to/chrome-headless-shell python3 supabase/tools/browser_test_v12.py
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
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-shots")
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


def check(name: str, ok: bool, detail: str = "") -> None:
    RESULTS.append((name, bool(ok), detail))
    print(("PASS " if ok else "FAIL ") + name + ((" | " + str(detail)) if detail else ""))


def reset_mock() -> None:
    with mock.LOCK:
        mock.STORE["tasks"] = []
        mock.STORE["settings"] = []
        mock.STORE["batches"] = {}
        mock.STORE["tokens"] = {}
        mock.STORE["refresh"] = {}


def seed_localstorage(page) -> None:
    seed = {
        "version": 1,
        "motion": True,
        "links": {"chatgpt": "https://chatgpt.com", "hixfield": ""},
        "parts": {
            "chief": {"memo": "검증용 메모", "tasks": [
                {"id": "chief-0", "text": "검증 시드 업무 A", "due": "11/30", "done": False},
                {"id": "chief-1", "text": "검증 시드 업무 B", "due": "매일", "done": True},
            ]},
            "business": {"memo": "", "tasks": [{"id": "business-0", "text": "사업 시드 업무", "due": "", "done": False}]},
            "brand": {"memo": "", "tasks": [{"id": "brand-0", "text": "브랜드 시드 업무", "due": "", "done": False}]},
            "media": {"memo": "", "tasks": [{"id": "media-0", "text": "미디어 시드 업무", "due": "", "done": False}]},
            "finance": {"memo": "", "tasks": [{"id": "finance-0", "text": "재무 시드 업무", "due": "", "done": False}]},
            "life": {"memo": "", "tasks": [{"id": "life-0", "text": "생활 시드 업무", "due": "", "done": False}]},
            "lab": {"memo": "", "tasks": [{"id": "lab-0", "text": "랩 시드 업무", "due": "", "done": False}]},
        },
    }
    page.evaluate("s => localStorage.setItem('b-office-v1', JSON.stringify(s))", seed)
    page.evaluate("localStorage.removeItem('b-office-session-v1'); localStorage.removeItem('b-office-sync-queue-v1'); localStorage.removeItem('b-office-conflicts-v1')")


def login(page, url: str, email="owner@example.com", pw="test-password-123") -> None:
    page.fill("#cfgUrl", url)
    page.fill("#cfgKey", "sb_publishable_test_key_for_local_mock")
    page.fill("#loginEmail", email)
    page.fill("#loginPw", pw)
    page.click("#loginBtn")


def wait_state(page, states, timeout=20000) -> str:
    end = timeout / 250
    for _ in range(int(end)):
        s = page.get_attribute("#syncBtn", "data-state")
        if s in states:
            return s
        page.wait_for_timeout(250)
    return page.get_attribute("#syncBtn", "data-state")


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
    base = f"http://127.0.0.1:{port}/index.html"
    mock_url = "http://127.0.0.1:8899"

    console, pageerrors = [], []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=CHROMIUM, args=["--no-sandbox"])

        # ================= desktop =================
        ctx = browser.new_context(viewport={"width": 1440, "height": 900}, locale="ko-KR")
        page = ctx.new_page()
        page.on("console", lambda m: console.append(m.type + ": " + m.text) if m.type == "error" else None)
        page.on("pageerror", lambda e: pageerrors.append(str(e)))
        page.goto(base, wait_until="load")
        page.wait_for_timeout(300)
        seed_localstorage(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(400)

        # 1) 미로그인
        check("미로그인: 로그인 화면 표시", page.is_visible("#authScreen"))
        check("미로그인: 업무 화면 숨김", page.get_attribute("#appShell", "hidden") is not None)
        check("미로그인: 메모리에 업무 데이터 없음", page.evaluate("window.__bOffice.state === null"))
        body_text = page.inner_text("body")
        check("미로그인: 시드 업무가 DOM 에 없음", "검증 시드 업무" not in body_text)
        page.screenshot(path=str(SHOTS / "01-login-desktop.png"))

        # 2) 로그인 실패
        login(page, mock_url, pw="wrong-password")
        page.wait_for_timeout(1200)
        err = page.inner_text("#loginErr") if page.is_visible("#loginErr") else ""
        check("로그인 실패 문구", "맞지 않습니다" in err, err[:60])
        check("로그인 실패 후에도 업무 화면 숨김", page.get_attribute("#appShell", "hidden") is not None)

        # 3) 로그인 성공 + 최초 이관
        page.fill("#loginPw", "test-password-123")
        page.click("#loginBtn")
        page.wait_for_timeout(500)
        check("로그인 성공: 업무 화면 표시", page.get_attribute("#appShell", "hidden") is None)
        check("로그인 성공: 로그인 화면 숨김", not page.is_visible("#authScreen"))
        st = wait_state(page, ["saved", "conflict", "error", "offline"], 30000)
        check("최초 동기화 완료", st == "saved", st)
        check("7개 파트 카드", page.eval_on_selector_all(".card", "e => e.length") == 7)
        check("7개 핀", page.eval_on_selector_all(".pin", "e => e.length") == 7)
        check("5개 탭", page.eval_on_selector_all(".tab", "e => e.length") == 5)
        page.wait_for_timeout(1500)
        with mock.LOCK:
            n_cloud = len([t for t in mock.STORE["tasks"] if t["_owner"] == mock.OWNER_ID])
            seed_row = next((t for t in mock.STORE["tasks"] if t["title"] == "검증 시드 업무 A"), None)
        check("V1.1 로컬 8건 클라우드 이관", n_cloud == 8, f"cloud={n_cloud}")
        check("이관 후 dbId 매핑", seed_row is not None)
        check("시드 업무 체크 상태 보존", seed_row and seed_row["status"] == "open")
        last = page.inner_text("#syncTime")
        check("마지막 동기화 시각 표시", bool(last.strip()), last)
        page.screenshot(path=str(SHOTS / "02-office-synced-desktop.png"))

        # 3b) 기존 기능 회귀: 5탭 전환·브리프 복사·JSON 내보내기
        tabs_ok = True
        for t in ("meeting", "work", "status", "memo", "office"):
            page.click(f'[data-tab="{t}"]')
            page.wait_for_timeout(120)
            tabs_ok = tabs_ok and page.is_visible(f"#panel-{t}")
        check("회귀: 5개 탭 전환", tabs_ok)
        page.click('.card[data-part="chief"]')
        page.wait_for_timeout(200)
        page.click("#copyGpt")
        page.wait_for_timeout(500)
        check("회귀: GPT 브리프 복사", "복사" in page.inner_text("#toast"))
        page.click("#copyPickle")
        page.wait_for_timeout(400)
        check("회귀: 벨라 브리프 복사", "복사" in page.inner_text("#toast"))
        page.click("#mClose")
        page.click('[data-tab="memo"]')
        page.wait_for_timeout(150)
        with page.expect_download() as dl:
            page.click("#btnExport")
        check("회귀: JSON 내보내기", dl.value.suggested_filename.startswith("b-office-backup-"), dl.value.suggested_filename)
        page.click('[data-tab="office"]')
        page.wait_for_timeout(150)

        # 4) 완료 토글
        page.click('.card[data-part="chief"]')
        page.wait_for_timeout(250)
        row = page.locator('#mTasks li:has-text("검증 시드 업무 A")').first
        row.locator(".tick").click()
        page.wait_for_timeout(1200)
        st = wait_state(page, ["saved", "offline", "error"], 8000)
        with mock.LOCK:
            r = next((t for t in mock.STORE["tasks"] if t["title"] == "검증 시드 업무 A"), None)
        check("완료 토글 반영", bool(r) and r["status"] == "done", f"state={st}, status={r and r['status']}")

        # 5) 업무 추가
        page.fill("#addInput", "검증 추가 업무 12/25")
        page.click("#addForm button[type=submit]")
        page.wait_for_timeout(1500)
        with mock.LOCK:
            added = next((t for t in mock.STORE["tasks"] if t["title"] == "검증 추가 업무"), None)
        check("업무 추가 반영", bool(added), added and added.get("due_date"))
        check("추가 업무 기한 파싱", bool(added) and added.get("due_date", "").endswith("-12-25"), added and added.get("due_date"))

        # 6) 메모
        page.fill("#mMemo", "검증 메모 동기화")
        page.wait_for_timeout(1600)
        with mock.LOCK:
            memo = next((s for s in mock.STORE["settings"] if s["key"] == "memo.CHIEF"), None)
        check("메모 동기화", bool(memo) and memo["value"].get("text") == "검증 메모 동기화", memo and memo["value"])
        page.screenshot(path=str(SHOTS / "05-memo-desktop.png"))

        # 7) 삭제
        page.locator('#mTasks li:has-text("검증 추가 업무")').first.locator(".del").click()
        page.wait_for_timeout(1200)
        with mock.LOCK:
            deleted = next((t for t in mock.STORE["tasks"] if t["title"] == "검증 추가 업무"), None)
        check("업무 삭제(소프트) 반영", bool(deleted) and deleted.get("deleted_at") is not None)
        page.click("#mClose")
        page.wait_for_timeout(200)

        # 8) 오프라인
        page.route("**/rest/v1/**", lambda route: route.abort())
        page.click('.card[data-part="chief"]')
        page.wait_for_timeout(200)
        page.locator('#mTasks li:has-text("검증 시드 업무 B")').first.locator(".tick").click()
        page.wait_for_timeout(1200)
        st = wait_state(page, ["offline", "error"], 8000)
        check("오프라인 상태 표시", st == "offline", st)
        qlen = page.evaluate("JSON.parse(localStorage.getItem('b-office-sync-queue-v1')||'[]').length")
        check("미반영 변경 큐 보관", qlen >= 1, qlen)
        page.screenshot(path=str(SHOTS / "03-offline-desktop.png"))

        # 새로고침 후 로컬 보존
        page.reload(wait_until="load")
        page.wait_for_timeout(1500)
        check("오프라인 새로고침: 업무 화면 유지", page.get_attribute("#appShell", "hidden") is None)
        txt = page.inner_text("#panel-status") if page.is_visible("#panel-status") else ""
        # 상태 탭이 숨겨져 있어도 DOM 에는 있다
        check("오프라인 새로고침: 로컬 업무 보존", "검증 시드 업무 B" in (page.text_content("body") or ""))
        st = wait_state(page, ["offline", "error"], 8000)
        check("새로고침 후 오프라인 표시", st == "offline", st)

        # 재접속
        page.unroute("**/rest/v1/**")
        page.evaluate("window.__bOffice.syncAll()")
        st = wait_state(page, ["saved"], 15000)
        qlen = page.evaluate("JSON.parse(localStorage.getItem('b-office-sync-queue-v1')||'[]').length")
        with mock.LOCK:
            b = next((t for t in mock.STORE["tasks"] if t["title"] == "검증 시드 업무 B"), None)
        check("재접속 후 동기화", st == "saved", st)
        check("재접속 후 큐 비움", qlen == 0, qlen)
        local_b = page.evaluate("window.__bOffice.state.parts.chief.tasks.find(t=>t.text==='검증 시드 업무 B').done")
        check("오프라인 변경 서버 반영", bool(b) and (b["status"] == "done") == bool(local_b), f"server={b and b['status']}, local_done={local_b}")

        # 9) 충돌
        page.click('.card[data-part="chief"]')
        page.wait_for_timeout(200)
        task = page.evaluate("window.__bOffice.state.parts.chief.tasks.find(t=>t.text==='검증 시드 업무 A')")
        dbid = task["dbId"]
        page.evaluate("""async (id) => {
            await fetch('http://127.0.0.1:8899/__mock/bump?task_id=' + id + '&title=' + encodeURIComponent('다른 기기 수정'), {method:'POST'});
        }""", dbid)
        page.locator('#mTasks li:has-text("검증 시드 업무 A")').first.locator(".tick").click()
        page.wait_for_timeout(1500)
        check("충돌 모달 표시", page.is_visible("#conflictModal"))
        if page.is_visible("#conflictModal"):
            page.screenshot(path=str(SHOTS / "04-conflict-desktop.png"))
            txt = page.inner_text("#conflictList")
            check("충돌: 양쪽 값 표시", "내 값" in txt and "서버 값" in txt and "다른 기기 수정" in txt)
            page.click('#conflictList .conflict-actions .btn.primary')
            page.wait_for_timeout(1500)
        st = wait_state(page, ["saved"], 10000)
        with mock.LOCK:
            r = next((t for t in mock.STORE["tasks"] if t["id"] == dbid), None)
        check("충돌 해결 후 저장", st == "saved", st)
        check("내 값 유지 반영", bool(r) and r["title"] == "검증 시드 업무 A", r and r["title"])
        check("충돌 목록 비움", page.evaluate("window.__bOffice.cloud.conflicts.length") == 0)

        # 10) 페이지네이션 1,005행
        with mock.LOCK:
            for i in range(1005):
                mock.STORE["tasks"].append({
                    "id": mock.new_id(), "_owner": mock.OWNER_ID, "legacy_id": "bulk-" + str(i),
                    "part_id": "LAB", "title": "bulk " + str(i), "detail": None, "status": "open",
                    "priority": 2, "assignee": "pickle", "due_date": None, "completed_at": None,
                    "done_changed_at": None, "source": "web", "idempotency_key": None,
                    "user_edited": False, "user_modified_at": None, "metadata": {},
                    "version": 1, "created_at": mock.now(), "updated_at": mock.now(), "deleted_at": None,
                })
        res = page.evaluate("""async () => { const r = await window.__bOffice.fetchAllTasks(); return {n:r.rows.length, total:r.total}; }""")
        check("1,005행 전체 조회(페이지네이션)", res["n"] == res["total"] and res["n"] >= 1005, res)

        # 11) 로그아웃
        page.evaluate("""() => { const m=document.getElementById('modal'); if(m) m.hidden=true; document.body.style.overflow=''; }""")
        page.click("#btnLogout")
        page.wait_for_timeout(1500)
        check("로그아웃: 로그인 화면", page.is_visible("#authScreen"))
        check("로그아웃: 세션 삭제", page.evaluate("localStorage.getItem('b-office-session-v1') === null"))
        check("로그아웃: 업무 DOM 비움", page.inner_text("#pins") == "" and page.inner_text("#partCards") == "")

        # 콘솔 오류 (예상한 401/409 리소스 오류 제외)
        allowed = ("401 (Unauthorized)", "409 (Conflict)", "Failed to load resource")
        unexpected = [c for c in console if not any(a in c for a in allowed)]
        check("콘솔 오류 0(예상 401/409 제외)", len(unexpected) == 0, unexpected[:3])
        check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:3])
        ctx.close()

        # ================= mobile =================
        reset_mock()
        console2, perr2 = [], []
        mctx = browser.new_context(viewport={"width": 390, "height": 844}, device_scale_factor=3,
                                   is_mobile=True, has_touch=True, locale="ko-KR",
                                   user_agent="Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
        mp = mctx.new_page()
        mp.on("console", lambda m: console2.append(m.type + ": " + m.text) if m.type == "error" else None)
        mp.on("pageerror", lambda e: perr2.append(str(e)))
        mp.goto(base, wait_until="load")
        mp.wait_for_timeout(300)
        seed_localstorage(mp)
        mp.reload(wait_until="load")
        mp.wait_for_timeout(300)
        mp.screenshot(path=str(SHOTS / "06-login-mobile.png"))
        check("모바일: 로그인 화면", mp.is_visible("#authScreen"))
        login(mp, mock_url)
        mp.wait_for_timeout(500)
        st = wait_state(mp, ["saved", "error", "offline"], 30000)
        check("모바일: 동기화", st == "saved", st)
        check("모바일: 카드 7개", mp.eval_on_selector_all(".card", "e => e.length") == 7)
        sw = mp.evaluate("document.documentElement.scrollWidth")
        cw = mp.evaluate("document.documentElement.clientWidth")
        check("모바일: 가로 스크롤 0", sw <= cw + 1, f"{sw}/{cw}")
        mp.screenshot(path=str(SHOTS / "07-office-mobile.png"), full_page=False)
        allowed2 = ("401 (Unauthorized)", "409 (Conflict)", "Failed to load resource")
        unexpected2 = [c for c in console2 if not any(a in c for a in allowed2)]
        check("모바일: 콘솔 오류 0", len(unexpected2) == 0, unexpected2[:3])
        check("모바일: JS 오류 0", len(perr2) == 0, perr2[:3])
        mctx.close()
        browser.close()

    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{len(RESULTS)} PASS ===")
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
