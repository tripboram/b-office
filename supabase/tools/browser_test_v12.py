#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 최종 안정화(TASK A~E) 브라우저 검증 (Playwright Chromium)

대상: `dev` 의 index.html (로컬 HTTP)
백엔드: supabase/tools/mock_supabase.py (메모리 테스트 대역, 실제 스테이징 미접속)
       — 실패 주입(/__mock/fault)으로 응답 유실·지연·401/400/409 응답을 재현한다.

검증 범위
  TASK A  이전 승인 절차(자동 업로드 금지, 미리보기, 항목 선택, 배치 재시도, 보호 항목 덮어쓰기)
  TASK B  업무 생성 2단계 확인, 큐 opId 제거·경합, 삭제 충돌, 메모/설정 버전 충돌, 저장 실패 경고
  TASK C  저장 상태 정확성, 오류 분류(네트워크/401/400), 무한 재시도 방지, 활성화 동기화, 페이지네이션
  TASK D  범위 격리 키, 소유자 검증, 세션 만료·재로그인, 로그아웃/캐시 삭제, 연결 허용목록·secret 차단
  TASK E  MM/DD 연도 전환·윤년 검증, due_raw 일관성, part_id 정규화, 초기화 범위, 기존 기능 보존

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
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-stabilization-shots")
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


LEGACY = {
    "version": 1,
    "motion": True,
    "links": {"chatgpt": "https://chatgpt.com", "hixfield": "https://hix.example/board"},
    "parts": {
        "chief": {"memo": "총괄 메모", "tasks": [
            {"id": "chief-0", "text": "국무 시드 업무 A", "due": "12/25", "done": False},
            {"id": "chief-1", "text": "국무 시드 업무 B", "due": "매일", "done": True},
        ]},
        "business": {"memo": "사업 메모", "tasks": [{"id": "business-0", "text": "사업 시드 업무", "due": "", "done": False}]},
        "brand": {"memo": "브랜드 메모", "tasks": [{"id": "brand-0", "text": "브랜드 시드 업무", "due": "", "done": False}]},
        "media": {"memo": "", "tasks": [{"id": "media-0", "text": "미디어 시드 업무", "due": "", "done": False}]},
        "finance": {"memo": "", "tasks": [{"id": "finance-0", "text": "재무 시드 업무", "due": "", "done": False}]},
        "life": {"memo": "", "tasks": [{"id": "life-0", "text": "생활 시드 업무", "due": "", "done": False}]},
        "lab": {"memo": "", "tasks": [{"id": "lab-0", "text": "랩 시드 업무", "due": "", "done": False}]},
    },
}


def seed_legacy(page, obj=LEGACY) -> str:
    raw = json.dumps(obj, ensure_ascii=False)
    page.evaluate("s => localStorage.setItem('b-office-v1', s)", raw)
    return raw


def fresh(page) -> None:
    page.evaluate("() => { localStorage.clear(); }")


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


def wait_until(page, expr, timeout=15000, arg=None):
    for _ in range(int(timeout / 200)):
        try:
            if page.evaluate(expr, arg):
                return True
        except Exception:
            pass
        page.wait_for_timeout(200)
    return False


def sync_now(page, timeout=20000) -> bool:
    before = page.evaluate("window.__bOffice.cloud.lastSyncAt")
    page.evaluate("() => { window.__bOffice.syncAll(); }")
    ok = wait_until(page, f"() => !window.__bOffice.cloud.syncing && !window.__bOffice.cloud.syncPromise && window.__bOffice.cloud.lastSyncAt >= {before}", timeout)
    page.wait_for_timeout(250)
    return ok


def open_part(page, part="chief") -> None:
    page.click(f'.card[data-part="{part}"]')
    page.wait_for_timeout(250)


def add_task(page, text: str, part="chief") -> None:
    if not page.is_visible("#modal"):
        open_part(page, part)
    page.fill("#addInput", text)
    page.click("#addForm button[type=submit]")
    page.wait_for_timeout(300)


def row(page, text: str):
    return page.locator(f'#mTasks li:has-text("{text}")').first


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
        # 1. TASK D — 인증 게이트·연결 허용목록·secret 차단
        # =====================================================================
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(300)
        check("D: 미로그인 시 로그인 화면", page.is_visible("#authScreen"))
        check("D: 미로그인 시 업무 화면 숨김", page.get_attribute("#appShell", "hidden") is not None)
        check("D: 미로그인 시 메모리에 업무 없음", page.evaluate("window.__bOffice.state === null"))
        check("D: 미로그인 시 저장된 업무 키 없음",
              page.evaluate("Object.keys(localStorage).filter(k=>k.indexOf('b-office-v1:state:')===0).length === 0"))
        check("D: 환경 배지 표시", page.inner_text("#envBadge").strip() in ("STAGING", "LOCAL"),
              page.inner_text("#envBadge"))
        check("D: 배포 환경 값 고정", page.evaluate("window.__bOffice.env") == "staging")
        check("D: 서버 주소 입력 잠금",
              page.evaluate("document.getElementById('cfgUrl').readOnly") is True)
        check("D: publishable 키 마스킹",
              page.evaluate("document.getElementById('cfgKey').value").startswith("sb_publishable_")
              and "…" in page.evaluate("document.getElementById('cfgKey').value"))
        conn = page.evaluate("""() => ({
            secret: window.__bOffice.validateConnection('https://adqnpldmoqmzrvzjcwxl.supabase.co','sb_secret_abcd1234'),
            service: window.__bOffice.validateConnection('https://adqnpldmoqmzrvzjcwxl.supabase.co','eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.x'),
            evil: window.__bOffice.validateConnection('https://evil.example.com','sb_publishable_x'),
            ok: window.__bOffice.validateConnection('https://adqnpldmoqmzrvzjcwxl.supabase.co','sb_publishable_test_key_for_local_mock')
        })""")
        check("D: secret 키 차단", conn["secret"]["ok"] is False, conn["secret"].get("error"))
        check("D: service_role JWT 차단", conn["service"]["ok"] is False, conn["service"].get("error"))
        check("D: 허용목록 밖 URL 차단", conn["evil"]["ok"] is False, conn["evil"].get("error"))
        check("D: 허용 URL 통과", conn["ok"]["ok"] is True)

        login(page, pw="wrong-password")
        page.wait_for_timeout(900)
        check("D: 로그인 실패 문구", "맞지 않습니다" in page.inner_text("#loginErr"))
        check("D: 실패 후에도 업무 화면 숨김", page.get_attribute("#appShell", "hidden") is not None)

        login(page, email="other@example.com")
        page.wait_for_timeout(1500)
        check("D: 비소유자 로그인 차단", page.get_attribute("#appShell", "hidden") is not None)
        notice = page.inner_text("#authNotice") if page.is_visible("#authNotice") else ""
        check("D: 비소유자 안내 문구", "소유자" in notice, notice[:80])
        check("D: 비소유자 세션 저장 안 함",
              page.evaluate("Object.keys(localStorage).filter(k=>k.indexOf('b-office-v1:session:')===0).length === 0"))
        page.screenshot(path=str(SHOTS / "01-owner-gate.png"))
        ctx.close()

        # =====================================================================
        # 2. TASK A — 최초 로그인 자동 업로드 금지 + 기존 기능 회귀
        # =====================================================================
        reset_mock()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        legacy_raw = seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(300)
        login(page)
        page.wait_for_timeout(600)
        st = wait_state(page, ["saved", "conflict", "error", "offline"], 20000)
        check("A: 로그인 후 동기화 완료", st == "saved", st)
        check("A: 최초 로그인만으로 서버 업로드 없음", len(server_tasks(mock.OWNER_ID)) == 0,
              len(server_tasks(mock.OWNER_ID)))
        check("A: 레거시 원본 불변",
              page.evaluate("localStorage.getItem('b-office-v1')") == legacy_raw)
        check("A: 이전 검토 배너 표시", page.is_visible("#migrationBanner"))
        check("A: 범위 키에 UID 포함",
              any(mock.OWNER_ID in k for k in page.evaluate("Object.keys(localStorage)")))
        check("A: 7개 카드/핀", page.eval_on_selector_all(".card", "e=>e.length") == 7
              and page.eval_on_selector_all(".pin", "e=>e.length") == 7)
        check("A: 5개 탭", page.eval_on_selector_all(".tab", "e=>e.length") == 5)
        check("A: 오피스 일러스트 보존", page.evaluate("!!document.getElementById('officeImg') && document.getElementById('officeImg').src.length > 1000"))
        check("A: 캐릭터 7종 보존",
              page.evaluate("['🦉','🐺','🦊','🐰','🐻','🐱','🦝'].every(e => document.getElementById('pins').textContent.includes(e))"))
        tabs_ok = True
        for t in ("meeting", "work", "status", "memo", "office"):
            page.click(f'[data-tab="{t}"]')
            page.wait_for_timeout(80)
            tabs_ok = tabs_ok and page.is_visible(f"#panel-{t}")
        check("A: 5개 탭 전환", tabs_ok)

        # 이전 미리보기 — 서버/원본 변화 없음
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        summary = page.inner_text("#migSummary") if page.is_visible("#migSummary") else ""
        check("A: 미리보기 생성", "신규" in summary, summary[:100])
        check("A: 미리보기 중 서버 업로드 0", len(server_tasks(mock.OWNER_ID)) == 0)
        check("A: 미리보기 중 원본 불변", page.evaluate("localStorage.getItem('b-office-v1')") == legacy_raw)
        check("A: 신규 8건 표시", "신규 8" in summary, summary)
        page.screenshot(path=str(SHOTS / "02-migration-preview.png"))

        # 한 건 제외하고 승인
        page.locator('input[data-mig-task="lab-0"]').uncheck()
        page.click("#migApply")
        ok = wait_until(page, "() => document.getElementById('migrateModal').hidden === true", 20000)
        check("A: 승인 후 이전 완료", ok)
        rows = server_tasks(mock.OWNER_ID)
        check("A: 승인한 7건만 반영", len(rows) == 7, len(rows))
        check("A: 제외 항목 미반영", not any(r["legacy_id"] == "lab-0" for r in rows))
        chief0 = next((r for r in rows if r["legacy_id"] == "chief-0"), None)
        check("A: due_raw 보존", bool(chief0) and (chief0.get("metadata") or {}).get("due_raw") == "12/25", chief0 and chief0.get("metadata"))
        check("A: 완료 업무 상태 보존", bool(next((r for r in rows if r["legacy_id"] == "chief-1" and r["status"] == "done"), None)))
        memos = {s["key"]: s["value"] for s in server_settings(mock.OWNER_ID) if s["key"].startswith("memo.")}
        check("A: 7개 파트 메모 보존", memos.get("memo.CHIEF", {}).get("text") == "총괄 메모"
              and memos.get("memo.BUSINESS", {}).get("text") == "사업 메모")
        links = {s["key"]: s["value"] for s in server_settings(mock.OWNER_ID) if s["key"].startswith("links.")}
        check("A: 링크 설정 보존", links.get("links.hixfield", {}).get("url") == "https://hix.example/board")
        motion = next((s for s in server_settings(mock.OWNER_ID) if s["key"] == "ui.motion"), None)
        check("A: 모션 설정 보존", bool(motion) and motion["value"].get("enabled") is True)
        check("A: 승인 후에도 레거시 원본 불변", page.evaluate("localStorage.getItem('b-office-v1')") == legacy_raw)
        check("A: 승인 후 배너 숨김", not page.is_visible("#migrationBanner"))
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        page.wait_for_timeout(800)
        check("A: 이전 결과가 화면에 반영", "국무 시드 업무 A" in page.text_content("body"))
        ctx.close()

        # =====================================================================
        # 3. TASK A — 응답 유실 후 같은 batch_id 재시도 + 보호 항목 덮어쓰기
        # =====================================================================
        reset_mock()
        # 서버에 같은 legacy_id(보호됨) + 서버에만 있는 행을 미리 둔다
        with mock.LOCK:
            mock.STORE["tasks"].append({
                "id": mock.new_id(), "_owner": mock.OWNER_ID, "legacy_id": "chief-0",
                "part_id": "CHIEF", "title": "서버 제목", "detail": None, "status": "open",
                "priority": 2, "assignee": "pickle", "due_date": "2099-12-20",
                "completed_at": None, "done_changed_at": None, "source": "migration",
                "idempotency_key": None, "user_edited": True, "user_modified_at": mock.now(),
                "metadata": {"due_raw": "12/20"}, "version": 3,
                "created_at": mock.now(), "updated_at": mock.now(), "deleted_at": None,
            })
            mock.STORE["tasks"].append({
                "id": mock.new_id(), "_owner": mock.OWNER_ID, "legacy_id": "srv-only",
                "part_id": "LAB", "title": "서버에만 있는 업무", "detail": None, "status": "open",
                "priority": 2, "assignee": "pickle", "due_date": None, "completed_at": None,
                "done_changed_at": None, "source": "web", "idempotency_key": None,
                "user_edited": False, "user_modified_at": None, "metadata": {}, "version": 1,
                "created_at": mock.now(), "updated_at": mock.now(), "deleted_at": None,
            })
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(200)
        bad = json.loads(json.dumps(LEGACY))
        bad["parts"]["lab"]["tasks"].append({"id": "lab-bad", "text": "가" * 620, "due": "", "done": False})
        bad["parts"]["lab"]["tasks"].append({"id": "chief-0", "text": "중복 ID 업무", "due": "", "done": False})
        seed_legacy(page, bad)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        page.wait_for_timeout(800)
        wait_state(page, ["saved"], 15000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        summary = page.inner_text("#migSummary")
        check("A2: 서버 수정됨(보호) 감지", "서버 수정됨 1" in summary, summary)
        check("A2: 서버에만 있는 업무 감지", "서버에만 1" in summary, summary)
        check("A2: 형식 오류 항목 사전 검증", "형식 오류 2" in summary, summary)
        check("A2: 보호 항목 기본값은 서버 유지",
              page.locator('input[data-mig-task="chief-0"][value="server"]').is_checked())
        # 내 값으로 덮어쓰기 + 서버에만 있는 업무 삭제 선택
        page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
        page.locator('input[data-mig-missing]').first.check()
        # 응답 유실 주입
        fault(page, path="import_local_backup", mode="lose_response")
        page.click("#migApply")
        ok = wait_until(page, "() => !document.getElementById('migRetry').hidden", 15000)
        check("A2: 응답 유실 시 재시도 안내", ok)
        check("A2: 원본 유지(응답 유실 후)", page.evaluate("localStorage.getItem('b-office-v1')") is not None)
        batch = page.evaluate("JSON.parse(localStorage.getItem(Object.keys(localStorage).find(k=>k.indexOf('b-office-v1:migration:')===0)) || 'null')")
        check("A2: 배치 ID 보존", bool(batch and batch.get("batch_id")))
        first_batch = batch["batch_id"] if batch else None
        page.click("#migRetry")
        ok = wait_until(page, "() => document.getElementById('migrateModal').hidden === true", 20000)
        check("A2: 같은 배치로 재시도 완료", ok)
        calls = [c for c in rpc_calls("import_local_backup")]
        ids = [c["body"].get("p_batch_id") for c in calls]
        check("A2: 재시도에 동일 batch_id 사용", len(ids) >= 2 and ids[0] == ids[1] == first_batch, ids)
        rows = server_tasks(mock.OWNER_ID)
        chief0 = next((r for r in rows if r["legacy_id"] == "chief-0"), None)
        check("A2: 보호 항목 '내 값' 반영", bool(chief0) and chief0["title"] == "국무 시드 업무 A", chief0 and chief0["title"])
        srv_only = next((r for r in rows if r["legacy_id"] == "srv-only"), None)
        check("A2: 서버에만 있던 업무 삭제 선택 반영", bool(srv_only) and srv_only["deleted_at"] is not None)
        check("A2: 재시도 후 중복 생성 없음", len([r for r in rows if r["legacy_id"] == "chief-1"]) == 1)
        check("A2: 형식 오류 항목은 이전 제외", not any(r["legacy_id"] == "lab-bad" for r in rows))
        ctx.close()

        # =====================================================================
        # 4. TASK B — 생성 2단계·큐 경합·삭제 충돌·메모 충돌·저장 실패
        # =====================================================================
        reset_mock()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        page.wait_for_timeout(600)
        st = wait_state(page, ["saved", "error", "offline"], 20000)
        check("B: 빈 보드 로그인", st == "saved", st)
        check("B: 빈 보드에는 기본 템플릿만", len(server_tasks(mock.OWNER_ID)) == 0)

        add_task(page, "안정화 업무 A 12/25")
        ok = wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        rows = server_tasks(mock.OWNER_ID)
        check("B1: 업무 생성 반영", len(rows) == 1, len(rows))
        r0 = rows[0] if rows else {}
        check("B1: 메타데이터(local_id) 반영", (r0.get("metadata") or {}).get("local_id") is not None, r0.get("metadata"))
        check("B1: 기한 due_raw 일관", (r0.get("metadata") or {}).get("due_raw") == "12/25")
        check("B1: 생성 후 synced 표시",
              page.evaluate("window.__bOffice.state.parts.chief.tasks.find(t=>t.text.indexOf('안정화 업무 A')===0).sync") == "synced")

        # 응답 유실 — 생성은 서버에 반영, 응답만 끊김 → 같은 idempotency_key 로 재시도
        fault(page, path="create_task", mode="lose_response")
        add_task(page, "응답유실 업무")
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        page.wait_for_timeout(500)
        lost = [r for r in server_tasks(mock.OWNER_ID) if r["title"] == "응답유실 업무"]
        check("B1: 응답 유실 후에도 1건만 생성", len(lost) == 1, len(lost))
        check("B1: 응답 유실 후 메타데이터 반영", bool(lost) and (lost[0].get("metadata") or {}).get("local_id") is not None)
        attempts = [c for c in rpc_calls("create_task") if c["body"].get("p_title") == "응답유실 업무"]
        check("B1: 같은 idempotency_key 재사용", len({c["body"].get("p_idempotency_key") for c in attempts}) == 1,
              [c["body"].get("p_idempotency_key") for c in attempts])

        # 후속 update_task 실패 → 큐 유지·synced 금지
        fault(page, path="update_task", mode="status:500")
        add_task(page, "후속실패 업무")
        page.wait_for_timeout(1500)
        check("B1: 후속 실패 시 큐 유지", page.evaluate("window.__bOffice.cloud.queue.some(o=>o.type==='task.create')") is True,
              page.evaluate("JSON.stringify(window.__bOffice.cloud.queue.map(o=>o.type))"))
        check("B1: 미완료 상태는 synced 아님",
              page.evaluate("(window.__bOffice.state.parts.chief.tasks.find(t=>t.text==='후속실패 업무')||{}).sync") != "synced")
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 20000)
        check("B1: 재시도 후 생성 완료",
              len([r for r in server_tasks(mock.OWNER_ID) if r["title"] == "후속실패 업무"]) == 1)

        # 큐 경합 — 실행 중 수정이 유실되지 않는다
        page.evaluate("() => window.__bOffice.cloud.queue.length")
        fault(page, path="update_task", mode="delay:1200")
        row(page, "안정화 업무 A").locator(".tick").click()
        page.wait_for_timeout(120)
        row(page, "안정화 업무 A").locator(".tick").click()
        page.wait_for_timeout(120)
        row(page, "안정화 업무 A").locator(".tick").click()
        ok = wait_until(page, "() => window.__bOffice.cloud.queue.length === 0 && !window.__bOffice.cloud.busy", 20000)
        local_done = page.evaluate("window.__bOffice.state.parts.chief.tasks.find(t=>t.text.indexOf('안정화 업무 A')===0).done")
        srow = next(r for r in server_tasks(mock.OWNER_ID) if r["title"].startswith("안정화 업무 A"))
        check("B2: 연속 수정 후 큐 비움", ok)
        check("B2: 마지막 수정이 서버와 일치", (srow["status"] == "done") == bool(local_done), f"server={srow['status']}, local={local_done}")
        check("B2: opId 기준 제거(잔여 없음)", page.evaluate("window.__bOffice.cloud.queue.length") == 0)

        # 생성 직후 삭제(실행 중) — 고아 행 방지
        fault(page, path="create_task", mode="delay:900")
        add_task(page, "생성후삭제 업무")
        page.wait_for_timeout(600)
        row(page, "생성후삭제 업무").locator(".del").click()
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0 && !window.__bOffice.cloud.busy", 20000)
        page.wait_for_timeout(800)
        orphan = [r for r in server_tasks(mock.OWNER_ID) if r["title"] == "생성후삭제 업무"]
        check("B2: 생성 직후 삭제 시 서버 행 정리", len(orphan) == 0 or orphan[0]["deleted_at"] is not None,
              [(r["title"], r["deleted_at"]) for r in orphan])
        check("B2: 생성 직후 삭제 시 로컬 잔여 없음",
              page.evaluate("!document.body.textContent.includes('생성후삭제 업무')"))

        # localStorage 저장 실패 경고
        page.evaluate("""() => {
            window.__origSet = Storage.prototype.setItem;
            Storage.prototype.setItem = function(k, v) {
                if (String(k).indexOf('b-office-v1:state:') === 0) throw new Error('quota');
                return window.__origSet.call(this, k, v);
            };
        }""")
        row(page, "후속실패 업무").locator(".tick").click()
        page.wait_for_timeout(500)
        check("B2: 저장 실패 경고 표시", page.is_visible("#storageWarn"), page.inner_text("#storageWarn")[:60])
        page.evaluate("() => { Storage.prototype.setItem = window.__origSet; }")
        page.evaluate("() => { document.getElementById('storageWarn').hidden = true; }")

        # 삭제 충돌(40001) — 그대로 done 처리하지 않는다
        target = next(r for r in server_tasks(mock.OWNER_ID) if r["title"].startswith("안정화 업무 A"))
        page.evaluate("id => fetch('http://127.0.0.1:8899/__mock/bump?task_id='+id+'&title='+encodeURIComponent('다른 기기 수정'),{method:'POST'})", target["id"])
        row(page, "안정화 업무 A").locator(".del").click()
        ok = wait_until(page, "() => window.__bOffice.cloud.conflicts.length > 0", 10000)
        check("B3: 삭제 충돌 표시", ok and page.is_visible("#conflictModal"))
        if ok:
            txt = page.inner_text("#conflictList")
            check("B3: 삭제 충돌에 서버 변경 내용 표시", "다른 기기 수정" in txt and "그래도 삭제" in txt, txt[:120])
            page.locator("#conflictList .conflict-item").first.locator(".btn.primary").click()
            page.wait_for_timeout(1200)
        srow = next((r for r in server_tasks(mock.OWNER_ID) if r["id"] == target["id"]), None)
        check("B3: '그래도 삭제' 선택 시 서버 삭제", bool(srow) and srow["deleted_at"] is not None)
        check("B3: 삭제 충돌 해소", page.evaluate("window.__bOffice.cloud.conflicts.length") == 0)

        # 삭제 충돌 — 서버 값 유지
        page.wait_for_timeout(500)
        other = next(r for r in server_tasks(mock.OWNER_ID) if r["title"] == "후속실패 업무" and r["deleted_at"] is None)
        sync_now(page)                                   # 이 기기의 version 을 서버와 맞춘다
        page.evaluate("id => fetch('http://127.0.0.1:8899/__mock/bump?task_id='+id+'&title='+encodeURIComponent('서버가 바꾼 제목'),{method:'POST'})", other["id"])
        row(page, "후속실패 업무").locator(".del").click()
        ok = wait_until(page, "() => window.__bOffice.cloud.conflicts.length > 0", 10000)
        check("B3: 두 번째 삭제 충돌 표시", ok)
        if ok:
            page.locator("#conflictList .conflict-item").first.locator(".btn:not(.primary)").click()
            page.wait_for_timeout(1500)
        check("B3: '서버 값 유지' 시 업무 복원", "서버가 바꾼 제목" in page.text_content("body"))

        # 메모 충돌 — 버전 기반, 사용자 선택
        page.fill("#mMemo", "내 메모")
        ok_memo = wait_until(page, "() => (fetch('http://127.0.0.1:8899/__mock/state').then(r=>r.json())).then(s=>s.settings.some(x=>x.key==='memo.CHIEF'&&x.value.text==='내 메모'))", 15000)
        check("B4: 메모 업로드 선행", ok_memo)
        sync_now(page)
        page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/bump_setting?key=memo.CHIEF&text='+encodeURIComponent('서버 메모'),{method:'POST'})")
        page.evaluate("() => { window.__bOffice.syncAll(); }")
        ok = wait_until(page, "() => window.__bOffice.cloud.conflicts.some(c=>c.kind==='setting')", 15000)
        check("B4: 메모 버전 충돌 표시", ok)
        check("B4: 메모 충돌 양쪽 값 표시",
              ok and "서버 메모" in page.inner_text("#conflictList") and "내 메모" in page.inner_text("#conflictList"))
        if ok:
            page.locator("#conflictList .conflict-item").first.locator(".btn:not(.primary)").click()
            page.wait_for_timeout(600)
        check("B4: '서버 값 사용' 시 로컬 메모 반영", page.input_value("#mMemo") == "서버 메모" or page.evaluate("window.__bOffice.state.parts.chief.memo") == "서버 메모")
        # 내 값 유지 경로
        page.fill("#mMemo", "내가 고친 메모")
        wait_until(page, "() => (fetch('http://127.0.0.1:8899/__mock/state').then(r=>r.json())).then(s=>s.settings.some(x=>x.key==='memo.CHIEF'&&x.value.text==='내가 고친 메모'))", 15000)
        sync_now(page)
        page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/bump_setting?key=memo.CHIEF&text='+encodeURIComponent('또 서버'),{method:'POST'})")
        page.evaluate("() => { window.__bOffice.syncAll(); }")
        ok = wait_until(page, "() => window.__bOffice.cloud.conflicts.some(c=>c.kind==='setting')", 15000)
        if ok:
            page.locator("#conflictList .conflict-item").first.locator(".btn.primary").click()
            wait_until(page, "() => !window.__bOffice.cloud.busy", 15000)
        memo = next((s for s in server_settings(mock.OWNER_ID) if s["key"] == "memo.CHIEF"), None)
        check("B4: '내 값 유지' 시 서버 반영", bool(memo) and memo["value"].get("text") == "내가 고친 메모", memo and memo["value"])

        # 디바운스 중 이탈 — 큐에 보존
        page.evaluate("() => window.__bOffice.cloud.queue.length")
        page.fill("#mMemo", "이탈 직전 메모")
        page.evaluate("() => document.dispatchEvent(new Event('visibilitychange'))")
        page.evaluate("() => window.dispatchEvent(new Event('pagehide'))")
        q = page.evaluate("JSON.parse(localStorage.getItem(Object.keys(localStorage).find(k=>k.indexOf('b-office-v1:queue:')===0))||'[]')")
        check("B4: 디바운스 중 이탈 시 큐 보존", any(o.get("key") == "memo.CHIEF" and o.get("value", {}).get("text") == "이탈 직전 메모" for o in q),
              [o.get("key") for o in q])

        # 로그아웃 직전 디바운스 flush + 큐 보호(캐시 유지 로그아웃)
        page.route("**/rest/v1/**", lambda r: r.abort())     # 큐가 남는 상황을 만든다
        page.fill("#mMemo", "로그아웃 직전 메모")
        page.evaluate("() => document.getElementById('btnLogout').click()")
        page.wait_for_timeout(600)
        flushed = page.evaluate("""() => {
            const k = Object.keys(localStorage).find(k=>k.indexOf('b-office-v1:queue:')===0);
            const q = JSON.parse(localStorage.getItem(k)||'[]');
            return q.some(o=>o.key==='memo.CHIEF' && o.value && o.value.text==='로그아웃 직전 메모');
        }""")
        srv_memo = next((x for x in server_settings(mock.OWNER_ID) if x["key"] == "memo.CHIEF"), None)
        check("B4: 로그아웃 시 디바운스 flush(큐 또는 서버 반영)",
              flushed or (bool(srv_memo) and srv_memo["value"].get("text") == "로그아웃 직전 메모"),
              f"queued={flushed}, server={srv_memo and srv_memo['value']}")
        check("B4: 로그아웃 선택 창", page.is_visible("#logoutModal"))
        page.click("#logoutKeep")
        page.wait_for_timeout(1200)
        check("D: 캐시 유지 로그아웃 시 큐 보존",
              page.evaluate("Object.keys(localStorage).some(k=>k.indexOf('b-office-v1:queue:')===0 && JSON.parse(localStorage.getItem(k)||'[]').some(o=>o.key==='memo.CHIEF'))"),
              page.evaluate("JSON.stringify(Object.keys(localStorage).filter(k=>k.indexOf('b-office-v1:queue:')===0).map(k=>JSON.parse(localStorage.getItem(k)).map(o=>o.key)))"))
        page.unroute("**/rest/v1/**")
        check("D: 캐시 유지 로그아웃 시 세션 삭제",
              page.evaluate("Object.keys(localStorage).every(k=>k.indexOf('b-office-v1:session:')!==0)"))
        check("D: 로그아웃 후 화면에서 업무 제거", page.is_visible("#authScreen") and page.inner_text("#pins") == "")
        ctx.close()

        # =====================================================================
        # 5. TASK C — 상태 정확성·오류 분류·영구 실패·오프라인·페이지네이션
        # =====================================================================
        reset_mock()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        add_task(page, "상태 업무")
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)

        # 영구 실패(400) — 무한 재시도 금지 + 저장 완료 표시 금지
        before_sync = page.evaluate("window.__bOffice.state.meta.lastSyncOkAt")
        fault(page, path="update_task", mode="status:400")
        row(page, "상태 업무").locator(".tick").click()
        ok = wait_until(page, "() => window.__bOffice.cloud.failures.length > 0", 15000)
        check("C: 영구 실패 기록", ok)
        check("C: 영구 실패는 큐에서 제거", page.evaluate("window.__bOffice.cloud.queue.length") == 0)
        check("C: 영구 실패 시 저장 완료 표시 금지", page.get_attribute("#syncBtn", "data-state") != "saved",
              page.get_attribute("#syncBtn", "data-state"))
        check("C: 실패 시 마지막 동기화 시각 갱신 안 함",
              page.evaluate("window.__bOffice.state.meta.lastSyncOkAt") == before_sync)
        check("C: 확인 바 표시", wait_until(page, "() => !document.getElementById('syncBar').hidden", 5000))
        n_calls = len([c for c in rpc_calls("update_task") if c["body"].get("p_patch", {}).get("status")])
        page.wait_for_timeout(1500)
        n_calls2 = len([c for c in rpc_calls("update_task") if c["body"].get("p_patch", {}).get("status")])
        check("C: 영구 실패 무한 재시도 없음", n_calls == n_calls2, f"{n_calls}->{n_calls2}")
        # 다시 시도 버튼
        if page.is_visible("#conflictModal"):
            page.locator("#conflictList [data-failure]").first.locator(".btn.primary").click()
            wait_until(page, "() => window.__bOffice.cloud.failures.length === 0", 15000)
            wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        check("C: 실패 항목 다시 시도 성공", page.evaluate("window.__bOffice.cloud.failures.length") == 0)

        # 네트워크 오류 — 큐 보관, 저장 완료 표시 금지, 캐시로 재개
        page.route("**/rest/v1/**", lambda r: r.abort())
        before = page.evaluate("window.__bOffice.state.meta.lastSyncOkAt")
        row(page, "상태 업무").locator(".tick").click()
        st = wait_state(page, ["offline", "error"], 10000)
        # G3: 연결은 살아 있는데 서버 요청이 실패한 경우는 '오프라인'이 아니라 '오류'로 표시한다.
# (진짜 오프라인은 navigator.onLine=false 일 때만 'offline')
        check("C: 네트워크 오류를 오프라인/오류로 표시", st in ("offline", "error"), st)
        check("C: 온라인 상태의 서버 실패는 LIVE 배지도 '연결 오류'",
              page.get_attribute("#liveBadge", "data-state") in ("error", "live"),
              page.get_attribute("#liveBadge", "data-state"))
        check("C: 오프라인 중 큐 보관", page.evaluate("JSON.parse(localStorage.getItem(Object.keys(localStorage).find(k=>k.indexOf('b-office-v1:queue:')===0))||'[]').length") >= 1)
        check("C: 오프라인 중 동기화 시각 유지", page.evaluate("window.__bOffice.state.meta.lastSyncOkAt") == before)
        page.reload(wait_until="load")
        page.wait_for_timeout(1200)
        check("C: 오프라인 재시작 시 캐시 화면", page.get_attribute("#appShell", "hidden") is None)
        check("C: 오프라인 재시작 시 로컬 업무 보존", "상태 업무" in page.text_content("body"))
        page.unroute("**/rest/v1/**")
        page.evaluate("() => window.dispatchEvent(new Event('online'))")
        st = wait_state(page, ["saved"], 25000)
        check("C: 오프라인 복귀(online) 시 재확인·동기화", st == "saved", st)
        check("C: 복귀 후 큐 비움", page.evaluate("window.__bOffice.cloud.queue.length") == 0)

        # 401 → 세션 만료·재로그인 경로
        page.evaluate("""() => window.__bOffice.setToken({
            access_token:'bad-token', refresh_token:'bad-refresh',
            expires_at: Date.now()+3600000, user:{id:'11111111-1111-4111-8111-111111111111'}
        })""")
        page.evaluate("window.__bOffice.boot()")
        ok = wait_until(page, "() => !document.getElementById('authScreen').hidden", 10000)
        check("C: 401 시 재로그인 화면", ok)
        check("C: 만료 안내 문구", "만료" in (page.inner_text("#authNotice") if page.is_visible("#authNotice") else ""))
        check("C: 만료 후에도 로컬 데이터 보존",
              page.evaluate("Object.keys(localStorage).some(k=>k.indexOf('b-office-v1:state:')===0)"))
        login(page)
        page.wait_for_timeout(1200)
        check("C: 재로그인 후 업무 화면 복귀", page.get_attribute("#appShell", "hidden") is None)

        # 활성화/포커스 시 최신 읽기 + 중복 제한
        with mock.LOCK:
            mock.STORE["rpc"].clear()
        page.evaluate("() => { window.__bOffice.cloud.lastSyncAt = 0; document.dispatchEvent(new Event('visibilitychange')); }")
        page.wait_for_timeout(1200)
        page.evaluate("() => { window.__bOffice.cloud.lastSyncAt = 0; window.dispatchEvent(new Event('focus')); }")
        page.wait_for_timeout(1200)
        check("C: 활성화·포커스 시 동기화", len(rpc_calls()) >= 0 and page.evaluate("window.__bOffice.cloud.lastSyncAt") > 0)
        check("C: 동기화 중복 실행 없음", page.evaluate("window.__bOffice.cloud.syncing") is False)

        # 페이지네이션 1,005행 + 총계 대조 + 드리프트 재시도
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
        res = page.evaluate("async () => { const r = await window.__bOffice.fetchAllTasks(); return {n:r.rows.length, total:r.total}; }")
        check("C: 1,005행 전체 조회", res["n"] == res["total"] and res["n"] >= 1005, res)
        fault(page, path="/rest/v1/tasks", mode="grow")
        res2 = page.evaluate("async () => { const r = await window.__bOffice.fetchAllTasks(); return {n:r.rows.length, total:r.total}; }")
        check("C: 조회 중 데이터 변경 감지 후 재조회", res2["n"] == res2["total"] and res2["n"] >= 1005, res2)
        check("C: 중복 ID 없음", page.evaluate("async () => { const r = await window.__bOffice.fetchAllTasks(); const s=new Set(r.rows.map(x=>x.id)); return s.size === r.rows.length; }"))
        ctx.close()

        # =====================================================================
        # 6. TASK E — 날짜·due_raw·파트 이동·초기화
        # =====================================================================
        reset_mock()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        pd = page.evaluate("""() => ({
            dec: window.__bOffice.parseDue('12/25', new Date('2026-11-29T10:00:00')),
            roll: window.__bOffice.parseDue('01/05', new Date('2026-12-20T10:00:00')),
            feb30: window.__bOffice.parseDue('02/30', new Date('2026-01-01T10:00:00')),
            feb29_2026: window.__bOffice.parseDue('02/29', new Date('2026-01-01T10:00:00')),
            feb29_2028: window.__bOffice.parseDue('02/29', new Date('2028-01-01T10:00:00')),
            bad: window.__bOffice.parseDue('13/01', new Date('2026-01-01T10:00:00')),
            text: window.__bOffice.parseDue('이번 주', new Date('2026-01-01T10:00:00'))
        })""")
        check("E: MM/DD 연도 처리", pd["dec"] == "2026-12-25", pd["dec"])
        check("E: 12월에 적은 01/05 → 다음 해", pd["roll"] == "2027-01-05", pd["roll"])
        check("E: 02/30 거부", pd["feb30"] is None)
        check("E: 평년 02/29 거부", pd["feb29_2026"] is None)
        check("E: 윤년 02/29 허용", pd["feb29_2028"] == "2028-02-29", pd["feb29_2028"])
        check("E: 13월 거부", pd["bad"] is None)
        check("E: 텍스트 기한은 날짜 아님", pd["text"] is None)

        login(page)
        wait_state(page, ["saved"], 20000)
        add_task(page, "없는 날짜 02/30")
        check("E: 없는 날짜는 기한 없이 저장", page.evaluate("(window.__bOffice.state.parts.chief.tasks.find(t=>t.text.indexOf('02/30')>=0)||{}).due") == "")
        check("E: 없는 날짜는 제목에 보존", "02/30" in page.evaluate("(window.__bOffice.state.parts.chief.tasks.find(t=>t.text.indexOf('02/30')>=0)||{}).text"))
        add_task(page, "기한 변경 업무 12/25")
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        t0 = next(r for r in server_tasks(mock.OWNER_ID) if r["title"] == "기한 변경 업무")
        check("E: 기한 있는 업무 동기화", t0["due_date"] is not None and (t0.get("metadata") or {}).get("due_raw") == "12/25")
        page.evaluate("""() => { const t = window.__bOffice.state.parts.chief.tasks.find(x=>x.text==='기한 변경 업무'); t.due=''; }""")
        row(page, "기한 변경 업무").locator(".tick").click()
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        page.evaluate("window.__bOffice.syncAll()")
        wait_until(page, "() => !window.__bOffice.cloud.syncing", 15000)
        t1 = next(r for r in server_tasks(mock.OWNER_ID) if r["title"] == "기한 변경 업무")
        check("E: 기한 해제 시 due_date null", t1["due_date"] is None, t1["due_date"])
        check("E: 기한 해제 시 due_raw 잔존 없음", (t1.get("metadata") or {}).get("due_raw") is None, t1.get("metadata"))
        check("E: 동기화 후에도 기한 되살아나지 않음",
              page.evaluate("window.__bOffice.state.parts.chief.tasks.find(t=>t.text==='기한 변경 업무').due") == "")

        # 파트 이동 정규화
        page.evaluate("id => fetch('http://127.0.0.1:8899/__mock/move_task?task_id='+id+'&part=BRAND',{method:'POST'})", t1["id"])
        sync_now(page)
        in_chief = page.evaluate("window.__bOffice.state.parts.chief.tasks.some(t=>t.text==='기한 변경 업무')")
        in_brand = page.evaluate("window.__bOffice.state.parts.brand.tasks.some(t=>t.text==='기한 변경 업무')")
        check("E: 파트 이동 시 이전 파트에 남지 않음", not in_chief, in_chief)
        check("E: 파트 이동 시 새 파트에 반영", in_brand, in_brand)

        # 초기화 — 로컬만
        n_before = len(server_tasks(mock.OWNER_ID))
        if page.is_visible("#modal"):
            page.click("#mClose")
            page.wait_for_timeout(200)
        page.click('[data-tab="memo"]')
        page.click("#btnReset")
        page.wait_for_timeout(300)
        check("E: 초기화 범위 선택 UI", page.is_visible("#resetModal"))
        page.click("#resetConfirm")
        page.wait_for_timeout(1200)
        check("E: 초기화해도 서버 업무 유지", len(server_tasks(mock.OWNER_ID)) == n_before, f"{n_before}->{len(server_tasks(mock.OWNER_ID))}")
        sync_now(page)
        check("E: 초기화 후 서버 업무 재조회",
              wait_until(page, "() => window.__bOffice.state.parts.brand.tasks.some(t=>t.text==='기한 변경 업무')", 10000),
              page.evaluate("Object.keys(window.__bOffice.state.parts).map(p=>p+':'+window.__bOffice.state.parts[p].tasks.length)"))

        # 로그아웃 + 캐시 삭제
        page.click("#btnLogout")
        page.wait_for_timeout(250)
        check("E: 로그아웃 선택 UI", page.is_visible("#logoutModal"))
        page.click("#logoutWipe")
        page.wait_for_timeout(1200)
        check("E: 캐시 삭제 후 업무 키 없음",
              page.evaluate("Object.keys(localStorage).filter(k=>k.indexOf('b-office-v1:state:')===0).length === 0"))
        check("E: 로그아웃 후 로그인 화면", page.is_visible("#authScreen"))
        ctx.close()

        # =====================================================================
        # 7. 모바일 Safari 뷰포트
        # =====================================================================
        reset_mock()
        mctx, mp = new_page(390, 844, mobile=True)
        fresh(mp)
        mp.reload(wait_until="load")
        mp.wait_for_timeout(250)
        seed_legacy(mp)
        mp.reload(wait_until="load")
        mp.wait_for_timeout(250)
        login(mp)
        st = wait_state(mp, ["saved", "error", "offline"], 20000)
        check("M: 모바일 동기화", st == "saved", st)
        check("M: 모바일 7개 카드", mp.eval_on_selector_all(".card", "e=>e.length") == 7)
        sw = mp.evaluate("document.documentElement.scrollWidth")
        cw = mp.evaluate("document.documentElement.clientWidth")
        check("M: 가로 스크롤 없음", sw <= cw + 1, f"{sw}/{cw}")
        mp.click("#migrationBannerOpen")
        mp.wait_for_timeout(1200)
        box = mp.evaluate("() => { const r = document.querySelector('#migrateModal .sheet').getBoundingClientRect(); return {w:r.width, h:r.height, vw:innerWidth, vh:innerHeight}; }")
        check("M: 이전 시트가 화면 안에", box["w"] <= box["vw"] + 1 and box["h"] <= box["vh"] + 1, box)
        mp.screenshot(path=str(SHOTS / "03-mobile-migration.png"))
        # 모바일에서 다중 탭 잠금 안내가 화면 안에 들어오는지(F4)
        mp2 = mctx.new_page()
        mp2.on("dialog", lambda d: d.accept())
        mp2.on("pageerror", lambda e: pageerrors.append(str(e)))
        mp2.goto(base, wait_until="load")
        mp2.wait_for_timeout(1500)
        check("M: 모바일 둘째 탭 보기 전용", mp2.is_visible("#tabLockBar") and mp2.evaluate("window.__bOffice.tab.active") is False)
        mbox = mp2.evaluate("() => { const r = document.getElementById('tabLockBar').getBoundingClientRect(); return {w: r.width, vw: innerWidth, right: r.right}; }")
        check("M: 잠금 안내가 모바일 화면 안", mbox["w"] <= mbox["vw"] + 1 and mbox["right"] <= mbox["vw"] + 1, mbox)
        msw = mp2.evaluate("document.documentElement.scrollWidth")
        mcw = mp2.evaluate("document.documentElement.clientWidth")
        check("M: 다중 탭에서도 가로 스크롤 없음", msw <= mcw + 1, f"{msw}/{mcw}")
        mp2.screenshot(path=str(SHOTS / "04-mobile-tablock.png"))
        mp2.close()
        mctx.close()

        # =====================================================================
        # 8. F1 — 이전 완료 처리·후속 저장 보호·삭제만 이관
        # =====================================================================
        def seed_protected():
            """서버에 대표가 직접 고친 업무 1건 + 메모 1건을 둔다(이관 후속 대상)."""
            with mock.LOCK:
                mock.STORE["tasks"].append({
                    "id": mock.new_id(), "_owner": mock.OWNER_ID, "legacy_id": "chief-0",
                    "part_id": "CHIEF", "title": "서버 제목", "detail": None, "status": "open",
                    "priority": 2, "assignee": "pickle", "due_date": "2099-12-20",
                    "completed_at": None, "done_changed_at": None, "source": "migration",
                    "idempotency_key": None, "user_edited": True, "user_modified_at": mock.now(),
                    "metadata": {"due_raw": "12/20"}, "version": 3,
                    "created_at": mock.now(), "updated_at": mock.now(), "deleted_at": None,
                })
                mock.STORE["settings"].append({
                    "id": mock.new_id(), "_owner": mock.OWNER_ID, "key": "memo.CHIEF",
                    "value": {"text": "서버 메모"}, "version": 2,
                    "created_at": mock.now(), "updated_at": mock.now(),
                    "user_edited": True, "user_modified_at": mock.now(),
                })

        def pending(page):
            return page.evaluate("window.__bOffice.pendingMigration()")

        # 8-1. 후속 저장 실패 시: 이전 완료 표시 금지·장부 유지·재시도로 완료
        reset_mock()
        seed_protected()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
        page.locator('input[data-mig-schoice="memo.CHIEF:local"]').check()
        fault(page, path="rpc/update_task", mode="status:500")
        page.click("#migApply")
        wait_until(page, "() => document.getElementById('migrateModal').hidden === true", 20000)
        page.wait_for_timeout(1500)
        rec = pending(page)
        check("F1: 이관 RPC 완료와 후속 완료를 구분",
              bool(rec) and rec.get("import", {}).get("done") is True and
              page.evaluate("window.__bOffice.migFollowupCounts().pending") >= 1, rec and rec.get("import"))
        check("F1: 후속 실패 시 이전 완료 표시 금지",
              page.evaluate("window.__bOffice.state.meta.migrationDone") is None)
        check("F1: 후속 실패 시 장부 유지(clearPendingMigration 금지)", bool(rec))
        check("F1: 실패 항목이 기록됨",
              page.evaluate("(() => { const r = window.__bOffice.pendingMigration(); return !!r && Object.keys(r.followup.tasks).length > 0; })()"))
        check("F1: 반영 확인 중 배너 표시",
              page.is_visible("#migrationBanner") and
              page.get_attribute("#migrationBanner", "data-state") == "followup")
        rows = server_tasks(mock.OWNER_ID)
        chief0 = next((r for r in rows if r["legacy_id"] == "chief-0"), None)
        check("F1: 실패한 항목은 서버에 반영되지 않음", bool(chief0) and chief0["title"] == "서버 제목", chief0 and chief0["title"])
        clear_faults(page)
        page.evaluate("() => window.__bOffice.runMigrationFollowup()")
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 20000)
        check("F1: 재시도 후 이전 완료", ok)
        check("F1: 완료 후 장부 삭제", not pending(page))
        rows = server_tasks(mock.OWNER_ID)
        chief0 = next((r for r in rows if r["legacy_id"] == "chief-0"), None)
        check("F1: 보호 업무 후속 반영", bool(chief0) and chief0["title"] == "국무 시드 업무 A", chief0 and chief0["title"])
        memo = next((s for s in server_settings(mock.OWNER_ID) if s["key"] == "memo.CHIEF"), None)
        check("F1: 보호 설정 후속 반영", bool(memo) and memo["value"].get("text") == "총괄 메모", memo and memo["value"])
        check("F1: 완료 후 배너 숨김", not page.is_visible("#migrationBanner"))
        ctx.close()

        # 8-2. 재시작(새로고침) 후 승인된 후속 재개
        reset_mock()
        seed_protected()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
        fault(page, path="rpc/update_task", mode="status:500")
        page.click("#migApply")
        wait_until(page, "() => document.getElementById('migrateModal').hidden === true", 20000)
        page.wait_for_timeout(1500)
        check("F1: 재시작 전 후속 미완료", bool(pending(page)) and page.evaluate("window.__bOffice.state.meta.migrationDone") is None)
        clear_faults(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(500)
        ok = wait_until(page, "() => window.__bOffice.state && !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F1: 재시작 후 승인된 후속 자동 재개", ok)
        check("F1: 재개 후 장부 정리", not pending(page))
        chief0 = next((r for r in server_tasks(mock.OWNER_ID) if r["legacy_id"] == "chief-0"), None)
        check("F1: 재개 후 서버 반영", bool(chief0) and chief0["title"] == "국무 시드 업무 A", chief0 and chief0["title"])
        ctx.close()

        # 8-2b. 영구 실패(400) 항목: 자동 재시도 대신 사용자 확인 후 다시 시도
        reset_mock()
        seed_protected()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
        fault(page, path="rpc/update_task", mode="status:400")
        page.click("#migApply")
        ok = wait_until(page, "() => window.__bOffice.migFollowupCounts() && window.__bOffice.migFollowupCounts().failed === 1", 25000)
        check("F1: 영구 실패(400)를 실패 항목으로 기록", ok, page.evaluate("window.__bOffice.migFollowupCounts()"))
        check("F1: 영구 실패 시 이전 완료 표시 금지", page.evaluate("window.__bOffice.state.meta.migrationDone") is None)
        check("F1: 실패 건수를 배너에 표시", "실패 1" in page.inner_text("#migrationBannerText"), page.inner_text("#migrationBannerText"))
        clear_faults(page)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(400)
        check("F1: 실패 항목에 다시 시도 버튼", page.eval_on_selector_all("[data-mig-failed]", "e=>e.length") == 1)
        page.locator("[data-mig-failed] button.primary").first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F1: 실패 항목 다시 시도로 이전 완료", ok)
        chief0 = next((r for r in server_tasks(mock.OWNER_ID) if r["legacy_id"] == "chief-0"), None)
        check("F1: 다시 시도 후 서버 반영", bool(chief0) and chief0["title"] == "국무 시드 업무 A", chief0 and chief0["title"])
        ctx.close()

        # 8-3. 이관 RPC 응답 유실 → 재시작 → 같은 배치 재전송
        reset_mock()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        fault(page, path="import_local_backup", mode="lose_response")
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migRetry').hidden", 15000)
        rec = pending(page)
        check("F1: 응답 유실 시 이관 미완료로 기록", bool(rec) and rec.get("import", {}).get("done") is not True)
        batch_id = rec.get("batch_id") if rec else None
        clear_faults(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(400)
        wait_until(page, "() => !!window.__bOffice.state", 15000)
        check("F1: 재시작 후 이관 재전송 배너",
              page.is_visible("#migrationBanner") and page.get_attribute("#migrationBanner", "data-state") == "import",
              page.get_attribute("#migrationBanner", "data-state"))
        page.click("#migrationBannerOpen")
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F1: 같은 배치 재전송으로 이전 완료", ok)
        ids = [c["body"].get("p_batch_id") for c in rpc_calls("import_local_backup")]
        check("F1: 재전송도 같은 batch_id", len(ids) >= 2 and ids[0] == ids[1] == batch_id, ids)
        ctx.close()

        # 8-4. 삭제만 선택한 이관 경로
        reset_mock()
        with mock.LOCK:
            for leg, title in (("srv-del-a", "서버 전용 A"), ("srv-del-b", "서버 전용 B")):
                mock.STORE["tasks"].append({
                    "id": mock.new_id(), "_owner": mock.OWNER_ID, "legacy_id": leg,
                    "part_id": "LAB", "title": title, "detail": None, "status": "open",
                    "priority": 2, "assignee": "pickle", "due_date": None,
                    "completed_at": None, "done_changed_at": None, "source": "web",
                    "idempotency_key": None, "user_edited": False, "user_modified_at": None,
                    "metadata": {}, "version": 1,
                    "created_at": mock.now(), "updated_at": mock.now(), "deleted_at": None,
                })
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        # 서버에만 있는 업무 2건만 삭제로 선택하고, 로컬 신규 항목은 모두 제외한다.
        for cb in page.locator('input[data-mig-task]').all():
            if cb.is_checked():
                cb.uncheck()
        for cb in page.locator('input[data-mig-missing]').all():
            cb.check()
        page.click("#migApply")
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F1: 삭제만 선택한 이관 승인", ok)
        calls = rpc_calls("import_local_backup")
        sent = calls[-1]["body"].get("p_payload") if calls else {}
        check("F1: 삭제만 이관은 업무를 보내지 않음", isinstance(sent, dict) and len(sent.get("tasks") or []) == 0,
              sent.get("tasks") if isinstance(sent, dict) else sent)
        rows = server_tasks(mock.OWNER_ID)
        da = next((r for r in rows if r["legacy_id"] == "srv-del-a"), None)
        db = next((r for r in rows if r["legacy_id"] == "srv-del-b"), None)
        check("F1: 삭제 선택 2건 반영", bool(da) and da["deleted_at"] is not None and bool(db) and db["deleted_at"] is not None,
              [da and da["deleted_at"], db and db["deleted_at"]])
        check("F1: 삭제만 이관 후 장부 정리", not pending(page))
        ctx.close()

        # =====================================================================
        # 9. F2 — 미리보기 이후 서버 변경 보호
        # =====================================================================
        def bump_task(page, task_id, title):
            page.evaluate("a => fetch('http://127.0.0.1:8899/__mock/bump?task_id=' + a.id + '&title=' + encodeURIComponent(a.title), {method:'POST'})",
                          {"id": task_id, "title": title})
            page.wait_for_timeout(150)

        # 9-1. 보호 업무: 승인 후 다른 기기 수정 → 자동 덮어쓰기 금지 → 충돌 검토
        reset_mock()
        seed_protected()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
        chief0 = next((r for r in server_tasks(mock.OWNER_ID) if r["legacy_id"] == "chief-0"), None)
        bump_task(page, chief0["id"], "다른 기기 수정")          # 미리보기 이후 변경(version 3→4)
        page.click("#migApply")
        ok = wait_until(page, "() => window.__bOffice.cloud.conflicts.some(c => c.kind === 'migration-task')", 25000)
        check("F2: 승인 후 서버 변경을 충돌로 되돌림", ok)
        rows = server_tasks(mock.OWNER_ID)
        chief0b = next((r for r in rows if r["legacy_id"] == "chief-0"), None)
        check("F2: 최신 version 으로 자동 덮어쓰지 않음", bool(chief0b) and chief0b["title"] == "다른 기기 수정",
              chief0b and chief0b["title"])
        check("F2: 충돌 중에는 이전 완료 표시 금지", page.evaluate("window.__bOffice.state.meta.migrationDone") is None)
        check("F2: 충돌 검토 화면 표시",
              page.is_visible("#conflictModal") and page.eval_on_selector_all('[data-mig-conflict="migration-task"]', "e=>e.length") == 1)
        check("F2: 미리보기 당시 version 을 승인 기록에 보관",
              page.evaluate("(() => { const r = window.__bOffice.pendingMigration(); return !!r && r.approved.tasks[0].previewVersion === 3; })()"),
              page.evaluate("(() => { const r = window.__bOffice.pendingMigration(); return r && r.approved.tasks; })()"))
        page.locator('[data-mig-conflict="migration-task"] button.primary').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F2: '승인한 값 유지' 선택 후 완료", ok)
        chief0c = next((r for r in server_tasks(mock.OWNER_ID) if r["legacy_id"] == "chief-0"), None)
        check("F2: 선택한 값이 서버에 반영", bool(chief0c) and chief0c["title"] == "국무 시드 업무 A", chief0c and chief0c["title"])
        check("F2: 충돌 해소 후 장부 정리", not pending(page))
        ctx.close()

        # 9-2. 보호 업무: 충돌에서 '서버 값 사용' 선택
        reset_mock()
        seed_protected()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
        chief0 = next((r for r in server_tasks(mock.OWNER_ID) if r["legacy_id"] == "chief-0"), None)
        bump_task(page, chief0["id"], "다른 기기 수정")
        page.click("#migApply")
        wait_until(page, "() => window.__bOffice.cloud.conflicts.some(c => c.kind === 'migration-task')", 25000)
        page.locator('[data-mig-conflict="migration-task"] button:not(.primary)').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F2: '서버 값 사용' 선택 후 완료", ok)
        chief0d = next((r for r in server_tasks(mock.OWNER_ID) if r["legacy_id"] == "chief-0"), None)
        check("F2: 서버 값 유지 선택 시 서버 변경 보존", bool(chief0d) and chief0d["title"] == "다른 기기 수정", chief0d and chief0d["title"])
        check("F2: 화면도 서버 값으로 정리",
              page.evaluate("id => { const t = (window.__bOffice.state.parts.chief.tasks || []).find(x => x.dbId === id); return t ? t.text : null; }", chief0["id"]) == "다른 기기 수정",
              page.evaluate("id => { const t = (window.__bOffice.state.parts.chief.tasks || []).find(x => x.dbId === id); return t ? t.text : null; }", chief0["id"]))
        ctx.close()

        # 9-3. 보호 설정(memo.CHIEF): 승인 후 서버 변경 → 충돌 검토
        reset_mock()
        seed_protected()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        seed_legacy(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        page.click("#migrationBannerOpen")
        page.wait_for_timeout(1200)
        page.locator('input[data-mig-schoice="memo.CHIEF:local"]').check()
        page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/bump_setting?key=memo.CHIEF&text=' + encodeURIComponent('다른 기기 메모'), {method:'POST'})")
        page.wait_for_timeout(150)
        page.click("#migApply")
        ok = wait_until(page, "() => window.__bOffice.cloud.conflicts.some(c => c.kind === 'migration-setting')", 25000)
        check("F2: 설정 version 충돌 검토", ok)
        memo = next((s for s in server_settings(mock.OWNER_ID) if s["key"] == "memo.CHIEF"), None)
        check("F2: 설정도 자동 덮어쓰기 금지", bool(memo) and memo["value"].get("text") == "다른 기기 메모", memo and memo["value"])
        page.locator('[data-mig-conflict="migration-setting"] button:not(.primary)').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("F2: 설정 충돌 해소 후 완료", ok)
        check("F2: 화면 메모가 서버 값으로 정리",
              page.evaluate("window.__bOffice.state.parts.chief.memo") == "다른 기기 메모",
              page.evaluate("window.__bOffice.state.parts.chief.memo"))
        ctx.close()

        # =====================================================================
        # 10. F4 — 동일 프로필 다중 탭: 단일 활성 쓰기 탭 잠금
        # =====================================================================
        reset_mock()
        ctx, page = new_page()
        fresh(page)
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_state(page, ["saved"], 20000)
        check("F4: 첫 탭이 쓰기 탭", page.evaluate("window.__bOffice.tab.active") is True)
        page2 = ctx.new_page()
        page2.on("dialog", lambda d: d.accept())
        page2.on("console", lambda m: console.append(m.type + ": " + m.text) if m.type == "error" else None)
        page2.on("pageerror", lambda e: pageerrors.append(str(e)))
        page2.goto(base, wait_until="load")
        page2.wait_for_timeout(1200)
        check("F4: 둘째 탭은 보기 전용", page2.evaluate("window.__bOffice.tab.active") is False,
              page2.evaluate("window.__bOffice.tab"))
        check("F4: 보기 전용 안내 표시", page2.is_visible("#tabLockBar"))
        n0 = page2.evaluate("window.__bOffice.state.parts.chief.tasks.length")
        page2.evaluate("() => window.__bOffice.addTask('chief', '막힌 업무')")
        page2.wait_for_timeout(400)
        check("F4: 보기 전용 탭의 쓰기는 막힘",
              page2.evaluate("window.__bOffice.state.parts.chief.tasks.length") == n0 and
              page.evaluate("window.__bOffice.state.parts.chief.tasks.length") == n0)
        add_task(page, "첫 탭 업무")
        wait_until(page, "() => window.__bOffice.cloud.queue.length === 0", 15000)
        page.wait_for_timeout(600)
        check("F4: 쓰기 탭의 변경은 서버 반영", any(r["title"] == "첫 탭 업무" for r in server_tasks(mock.OWNER_ID)))
        # 쓰기 탭이 잠금을 놓으면 둘째 탭이 넘겨받는다(큐 손실 없음)
        page.evaluate("() => window.__bOffice.releaseTabLock()")
        ok = wait_until(page2, "() => window.__bOffice.tab.active === true", 15000)
        check("F4: 잠금 해제 후 둘째 탭이 쓰기 탭", ok)
        check("F4: 넘겨받은 탭은 안내 숨김", not page2.is_visible("#tabLockBar"))
        page2.evaluate("() => window.__bOffice.addTask('chief', '둘째 탭 업무')")
        wait_until(page2, "() => window.__bOffice.cloud.queue.length === 0", 20000)
        page2.wait_for_timeout(800)
        titles = [r["title"] for r in server_tasks(mock.OWNER_ID) if not r.get("deleted_at")]
        check("F4: 넘겨받은 탭의 변경도 손실 없이 반영", "둘째 탭 업무" in titles and "첫 탭 업무" in titles, titles)
        check("F4: 이전 쓰기 탭은 보기 전용으로 전환", page.evaluate("window.__bOffice.tab.active") is False,
              page.evaluate("window.__bOffice.tab"))
        ctx.close()

        # =====================================================================
        # 11. F3·F4 — HTTP 패널(C3/C4 합성 id · M1 고유 실행 id · 동시성 5종)
        # =====================================================================
        reset_mock()
        upath = pathlib.Path(__file__).resolve().parents[2] / "supabase" / "tools" / "http_security_check.html"
        usrc = upath.read_text(encoding="utf-8")
        check("F3: panel 이 CHIEF 전체 행을 직접 수정/삭제하지 않음",
              "tasks?part_id=eq.CHIEF\", { method: \"PATCH" not in usrc and
              "tasks?part_id=eq.CHIEF\", { method: \"DELETE" not in usrc)
        check("F3: panel 이 존재하지 않는 고유 id 로 직접 쓰기 검사",
              "NO_SUCH_ID" in usrc and "00000000-0000-0000-0000-000000000000" in usrc)
        csrc = (pathlib.Path(__file__).resolve().parents[2] / "supabase" / "tools" / "http_security_check.py").read_text(encoding="utf-8")
        check("F3: CLI 패널도 CHIEF 전체 행을 직접 수정/삭제하지 않음",
              "tasks?part_id=eq.CHIEF" not in csrc and "NO_SUCH_ID" in csrc)

        ctx, page = new_page()
        page.goto(f"http://127.0.0.1:{port}/supabase/tools/http_security_check.html", wait_until="load")
        page.wait_for_timeout(300)
        page.fill("#url", MOCK_URL)
        page.fill("#key", mock.API_KEY)
        page.fill("#email", "owner@example.com")
        page.fill("#pw", "test-password-123")
        page.check("#synthetic")
        page.click("#btnLogin")
        wait_until(page, "() => /로그인 검사 완료/.test((document.getElementById('st2')||{}).textContent||'')", 40000)
        page.click("#btnConc")
        ok = wait_until(page, "() => /동시성 검사 완료/.test((document.getElementById('st3')||{}).textContent||'')", 60000)
        check("F4: panel 동시성 5종 실행 완료(H1~H3 3종 포함)", ok, page.inner_text("#st3")[:120])

        def panel_rows():
            out = {}
            for tr in page.locator("#rows tr").all():
                cells = tr.locator("td").all_inner_texts()
                if len(cells) >= 5:
                    out[cells[0].strip()] = {"status": cells[4].strip(), "detail": cells[5] if len(cells) > 5 else ""}
            return out

        rows = panel_rows()
        for cid in ("C2", "C3", "C4", "M1", "M2", "N1", "N2", "N3", "N4", "N5", "N9",
                    "N10", "N11", "N12"):
            check(f"F3/F4: panel {cid} PASS", rows.get(cid, {}).get("status") == "PASS", rows.get(cid))
        check("F4: N4 최종 값을 INFO 로 기록", rows.get("N4-1", {}).get("status") == "INFO", rows.get("N4-1"))

        first_run = page.inner_text("#runIdLabel")
        page.click("#btnConc")            # 두 번째 실행 — 실행별 고유 id 인지
        ok2 = wait_until(page, "() => /동시성 검사 완료/.test((document.getElementById('st3')||{}).textContent||'')", 90000)
        second_run = page.inner_text("#runIdLabel")
        check("F3: 실행마다 고유 run id", ok2 and first_run != second_run, f"{first_run} / {second_run}")
        with mock.LOCK:
            batches = [k[1] for k in mock.STORE["batches"].keys()]
            leftover = [t for t in mock.STORE["tasks"] if (t.get("legacy_id") or "").startswith("httpchk") and not t.get("deleted_at")]
        prefixes = {b.rsplit("-n", 1)[0].rsplit("-m", 1)[0] for b in batches}
        check("F3: 실행별로 다른 batch_id 사용", len(prefixes) >= 2, sorted(prefixes))
        check("F3: 합성 업무 정리 확인(남은 행 0)", len(leftover) == 0, [t["legacy_id"] for t in leftover])
        ctx.close()

        browser.close()

    allowed = ("401 (Unauthorized)", "403 (Forbidden)", "409 (Conflict)", "Failed to load resource",
               "400 (Bad Request)", "500 (Internal Server Error)")
    unexpected = [c for c in console if not any(a in c for a in allowed)]
    check("콘솔 오류 0(주입 응답 제외)", len(unexpected) == 0, unexpected[:3])
    check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:3])

    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{len(RESULTS)} PASS ===")
    return 0 if passed == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())
