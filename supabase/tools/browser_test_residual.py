#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — CTO 잔여 분기 수정 검증 (K1~K4 실패 주입, Playwright Chromium)

대상: `dev` 의 index.html (로컬 HTTP)
백엔드: supabase/tools/mock_supabase.py (메모리 테스트 대역, 실제 스테이징 미접속)

검증하는 것 (Cel CTO 「V1.2 잔여 분기 수정」 K1~K4)
  K1  401·403·503 — 서버 조회 실패를 '행 없음'으로 오판하지 않는다(migApplyOne·확인 조회)
  K2  실제 행 삭제(0행·404·소프트 삭제) — 자동 done 금지, 원본 보존 + 사용자 확인(needs_review)
  K3  행 존재 ≠ 승인 데이터 반영 — title·done·part_id·기한 대조(drift), 설정은 값 대조
  K4  위 검사와 기존 J1 / 이관 / 회귀 영향 범위 실행

사용법
  B_OFFICE_PASSWORD=test-password-123 python3 supabase/tools/browser_test_residual.py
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
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
SHOTS = pathlib.Path("/workspace/documents/b-office-v1.2-residual-results")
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
PROBE_PATH = "rest/v1/tasks?id=eq."          # migProbeTaskRow 의 조회 경로만 겨냥한다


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


def rows(owner=None):
    with mock.LOCK:
        out = [dict(t) for t in mock.STORE["tasks"]]
    return [r for r in out if not owner or r.get("_owner") == owner]


def live(title=None):
    out = [r for r in rows() if not r.get("deleted_at")]
    if title is not None:
        out = [r for r in out if r.get("title") == title]
    return out


def fault(page, **kw) -> None:
    page.evaluate(
        "f => fetch('http://127.0.0.1:8899/__mock/fault',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(f)})",
        kw,
    )


def clear_faults(page) -> None:
    page.evaluate("() => fetch('http://127.0.0.1:8899/__mock/faults/clear',{method:'POST'})")


def wait_until(page, expr, timeout=15000, arg=None):
    page.wait_for_function(expr, timeout=timeout, arg=arg)
    return True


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
    return {k: (v or {}).get("state") for k, v in ((led.get("followup") or {}).get(kind) or {}).items()}


def infos(page, kind="tasks"):
    led = ledger(page) or {}
    return ((led.get("followup") or {}).get(kind) or {})


def pending_entry(page, idx=0):
    rec = page.evaluate("() => window.__bOffice.pendingMigration()")
    tasks = (rec or {}).get("approved", {}).get("tasks", []) or []
    return tasks[idx] if len(tasks) > idx else None


def settled(page, key, timeout=15000, kind="tasks"):
    """자동 단계가 끝나 상태가 더 이상 바뀌지 않을 때까지 짧게 기다린다."""
    end = time.time() + timeout / 1000.0
    last = None
    while time.time() < end:
        st = states(page, kind).get(key)
        if st in ("done", "server", "failed", "needs_review", "conflict", "abandoned"):
            return st
        last = st
        page.wait_for_timeout(150)
    return states(page, kind).get(key) or last


def put_row(legacy_id=None, title="서버 제목", part="CHIEF", status="open", version=3,
            edited=True, due_date=None, due_raw=None, idem=None, deleted=False):
    with mock.LOCK:
        row = {
            "id": mock.new_id(), "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
            "legacy_id": legacy_id, "part_id": part, "title": title, "detail": None,
            "status": status, "priority": 2, "assignee": "pickle", "due_date": due_date,
            "completed_at": None, "done_changed_at": None, "source": "migration",
            "idempotency_key": idem, "user_edited": edited,
            "user_modified_at": mock.now() if edited else None,
            "metadata": ({"due_raw": due_raw} if due_raw else {}), "version": version,
            "created_at": mock.now(), "updated_at": mock.now(),
            "deleted_at": mock.now() if deleted else None,
        }
        mock.STORE["tasks"].append(row)
        return row


def drop_row(row_id):
    with mock.LOCK:
        mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("id") != row_id]


def set_title(row_id, title):
    with mock.LOCK:
        for t in mock.STORE["tasks"]:
            if t.get("id") == row_id:
                t["title"] = title
                t["version"] += 1
                t["updated_at"] = mock.now()


def put_setting(key, value, version=1):
    with mock.LOCK:
        mock.STORE["settings"].append({"id": mock.new_id(), "owner_id": mock.OWNER_ID, "_owner": mock.OWNER_ID,
                                       "key": key, "value": value, "version": version,
                                       "created_at": mock.now(), "updated_at": mock.now(),
                                       "user_edited": True, "user_modified_at": mock.now()})
    return value


def server_settings():
    with mock.LOCK:
        return [dict(s) for s in mock.STORE["settings"]]


LEGACY_TITLE = "국무 시드 업무 A"


def legacy_board(task_title=LEGACY_TITLE, task_id="chief-0", due="12/25"):
    parts = {p: {"memo": "", "tasks": []} for p in
             ["chief", "business", "brand", "media", "finance", "life", "lab"]}
    parts["chief"]["tasks"].append({"id": task_id, "text": task_title, "due": due, "done": False})
    return {"version": 1, "motion": True, "links": {"chatgpt": "", "hixfield": ""}, "parts": parts}


def legacy_k2(with_new=True):
    """CEO 10:27 재이관 재현용 — 동일 8건 + 서버 수정됨 6건(+ 신규 1건), 링크·메모는 서버 값 유지."""
    parts = {p: {"memo": "", "tasks": []} for p in
             ["chief", "business", "brand", "media", "finance", "life", "lab"]}
    for i in range(8):
        parts["chief"]["tasks"].append({"id": f"same-{i}", "text": f"동일 업무 {i}", "due": "", "done": False})
    for i in range(6):
        parts["chief"]["tasks"].append({"id": f"keep-{i}", "text": f"내가 가진 업무 {i}", "due": "", "done": False})
    if with_new:
        parts["chief"]["tasks"].append({"id": "new-0", "text": "새 업무", "due": "", "done": False})
    return {"version": 1, "motion": True, "links": {"chatgpt": "", "hixfield": ""}, "parts": parts}


def seed_k2_server():
    for i in range(8):
        put_row(legacy_id=f"same-{i}", title=f"동일 업무 {i}", part="CHIEF", version=1, edited=False)
    for i in range(6):
        put_row(legacy_id=f"keep-{i}", title=f"서버가 고친 업무 {i}", part="CHIEF", version=2, edited=True)
    put_setting("ui.motion", {"enabled": True})
    put_setting("links.chatgpt", {"url": "https://chatgpt.com"})
    put_setting("memo.CHIEF", {"text": "서버 메모"})


def open_result_and_conflicts(page):
    if page.is_visible("#conflictModal"):
        return
    page.click("#migrationBannerOpen")
    page.wait_for_timeout(400)


# ---------------------------------------------------------------------------
# 흐름 A — 보호 업무 이관(수정 대상 행이 있는 경우)
# ---------------------------------------------------------------------------
def setup_modify_flow(page, seed=None):
    if seed is None:
        seed = put_row(legacy_id="chief-0")
    page.evaluate("() => localStorage.clear()")
    page.reload(wait_until="load")
    page.wait_for_timeout(250)
    page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(legacy_board(), ensure_ascii=False))
    page.reload(wait_until="load")
    page.wait_for_timeout(250)
    login(page)
    wait_ready(page)
    wait_saved(page)
    page.click("#migrationBannerOpen")
    wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
    page.wait_for_timeout(250)
    page.locator('input[data-mig-task="chief-0"][value="upload"]').check()
    page.wait_for_timeout(150)
    return seed


def apply_migration(page):
    page.click("#migApply")
    wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)


# ---------------------------------------------------------------------------
# 흐름 B — 행 소실(J1 형식): 승인 뒤 서버 행이 사라진 '생성' 항목
# ---------------------------------------------------------------------------
def prep_row_missing(page, legacy, title):
    page.evaluate("() => localStorage.clear()")
    page.reload(wait_until="load")
    page.wait_for_timeout(250)
    login(page)
    wait_ready(page)
    wait_saved(page)
    put_row(legacy_id=legacy, title="서버 원래 값", version=1, edited=False)
    page.reload(wait_until="load")
    page.wait_for_timeout(2200)
    page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(legacy_board(task_title=title, task_id=legacy, due=""),
                                                                          ensure_ascii=False))
    page.reload(wait_until="load")
    page.wait_for_timeout(2200)
    page.click("#migrationBannerOpen")
    wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
    page.wait_for_timeout(250)
    with mock.LOCK:
        mock.STORE["tasks"] = [t for t in mock.STORE["tasks"] if t.get("legacy_id") != legacy]
    page.click("#migApply")
    wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
    wait_until(page, "() => /실패/.test(document.getElementById('migResult').textContent)", 15000)
    open_result_and_conflicts(page)


def main() -> int:
    SHOTS.mkdir(parents=True, exist_ok=True)
    reset_mock()
    msrv = mock.ThreadingHTTPServer(("127.0.0.1", 8899), mock.Handler)
    threading.Thread(target=msrv.serve_forever, daemon=True).start()

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *a):
            pass

    srv = socketserver.TCPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=str(ROOT)))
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
        # K1 — 401 · 403 · 503 : 조회 실패를 '행 없음'으로 오판하지 않는다
        # =====================================================================
        for label, code in [("401", 401), ("403", 403), ("503", 503)]:
            reset_mock()
            ctx, page = new_ctx()
            row = setup_modify_flow(page)
            fault(page, path=PROBE_PATH, mode=f"status:{code}")
            probe = page.evaluate("async id => await window.__bOffice.migProbeTaskRow(id)", row["id"])
            check(f"K1-{label}: 조회 결과가 unknown(absent 아님)", probe.get("status") == "unknown", probe)
            fault(page, path=PROBE_PATH, mode=f"status:{code}")   # 이관 후속의 대조 조회에도 같은 실패
            apply_migration(page)
            key = row["id"]
            st = settled(page, key, 6000)
            check(f"K1-{label}: 수정 항목이 done 이 아니다", st not in ("done", "server"), st)
            check(f"K1-{label}: 확인 대기·재시도 상태로 보존", st in ("pending", "verifying"), st)
            srv_row = next((r for r in rows() if r["id"] == row["id"]), None)
            check(f"K1-{label}: 서버 행을 완료로 바꾸지 않았다", srv_row and srv_row["title"] == "서버 제목",
                  srv_row and srv_row["title"])
            ent = pending_entry(page)
            check(f"K1-{label}: 승인 장부의 원본 값 보존", (ent or {}).get("item", {}).get("text") == LEGACY_TITLE,
                  (ent or {}).get("item"))
            check(f"K1-{label}: 이관 완료로 표시되지 않음",
                  page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
            banner = page.inner_text("#migrationBannerText")
            check(f"K1-{label}: 배너가 대기·확인 대기를 표시", ("대기" in banner), banner)
            # 복구: 주입을 풀면 승인한 값이 반영되고 그때만 완료된다
            clear_faults(page)
            page.evaluate("() => window.__bOffice.runMigrationFollowup()")
            ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
            srv_row = next((r for r in rows() if r["id"] == row["id"]), None)
            check(f"K1-{label}: 재확인 뒤 승인 값 반영·완료", ok and srv_row and srv_row["title"] == LEGACY_TITLE,
                  (ok, srv_row and srv_row["title"]))
            check(f"K1-{label}: 중복 행 없음", len(live()) == 1, len(live()))
            ctx.close()

        # =====================================================================
        # K1 — 401 인증 실패 시 행 소실로 오판하지 않는다(같은 조회, 삭제된 행 없음)
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        row = setup_modify_flow(page)
        fault(page, path=PROBE_PATH, mode="status:401")
        fault(page, path=PROBE_PATH, mode="status:401")
        apply_migration(page)
        info = infos(page).get(row["id"]) or {}
        check("K1: 401 반복에서도 rowMissing 으로 기록하지 않음", not info.get("rowMissing"), info)
        check("K1: 401 은 '행 소실' 문구를 쓰지 않음",
              "사라졌" not in str(info.get("message", "")), info.get("message"))
        ctx.close()

        # =====================================================================
        # K2 — 실제 행 삭제(0행 응답) → needs_review + 원본 보존 + 사용자 선택
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        row = setup_modify_flow(page)
        fault(page, path=PROBE_PATH, mode="drop_before")     # 조회 전에 그 행이 사라졌다
        apply_migration(page)
        key = row["id"]
        st = settled(page, key)
        check("K2-a: 행 소실 → needs_review(자동 done 아님)", st == "needs_review", st)
        info = infos(page).get(key) or {}
        check("K2-a: 상태에 rowMissing 표시", info.get("rowMissing") is True, info)
        check("K2-a: 이관 완료로 표시되지 않음",
              page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
        check("K2-a: 승인 원본 값 보존", (pending_entry(page) or {}).get("item", {}).get("text") == LEGACY_TITLE,
              (pending_entry(page) or {}).get("item"))
        check("K2-a: 배너에 확인 필요 표시", "확인 필요" in page.inner_text("#migrationBannerText"),
              page.inner_text("#migrationBannerText"))
        open_result_and_conflicts(page)
        check("K2-a: 확인 창에 선택 버튼 표시",
              page.is_visible('#conflictList [data-mig-review] button:has-text("이 기기 값으로 새로 만들기")'))
        page.screenshot(path=str(SHOTS / "01-k2-row-missing-review.png"))
        page.locator('#conflictList [data-mig-review] button:has-text("이 기기 값으로 새로 만들기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        check("K2-a: 사용자가 고른 뒤에만 완료", ok)
        check("K2-a: 승인 값으로 서버 행 1건", len(live(LEGACY_TITLE)) == 1, [r["title"] for r in live()])
        check("K2-a: 대기열 비움", page.evaluate("() => window.__bOffice.queueDump().length") == 0,
              page.evaluate("() => window.__bOffice.queueDump()"))
        ctx.close()

        # =====================================================================
        # K2-b — 조회 뒤 수정 전에 행이 삭제(update_task 404) → needs_review, 포기 선택
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        row = setup_modify_flow(page)
        fault(page, path=PROBE_PATH, mode="drop_row")        # 행이 있는 응답 뒤에 삭제
        apply_migration(page)
        key = row["id"]
        st = settled(page, key)
        check("K2-b: 404(수정 중 삭제) → needs_review", st == "needs_review", st)
        info = infos(page).get(key) or {}
        check("K2-b: 상태에 rowMissing 표시", info.get("rowMissing") is True, info)
        check("K2-b: 이관 완료로 표시되지 않음",
              page.evaluate("() => !window.__bOffice.state.meta.migrationDone"))
        check("K2-b: 서버에 행이 다시 만들어지지 않음", len(live()) == 0, [r["title"] for r in live()])
        open_result_and_conflicts(page)
        page.locator('#conflictList [data-mig-review] button:has-text("이 기기 값 버리기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 20000)
        fr = (page.evaluate("() => window.__bOffice.lastResult()") or {}).get("followup") or {}
        check("K2-b: 포기는 abandoned 로만 셈(완료 아님)", ok and fr.get("abandoned") == 1 and fr.get("done") == 0, fr)
        ctx.close()

        # =====================================================================
        # K2-c — 소프트 삭제된 행: 같은 멱등 키 재사용 없이 다시 만들고 완료
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        row = setup_modify_flow(page)
        with mock.LOCK:
            for t in mock.STORE["tasks"]:
                if t["id"] == row["id"]:
                    t["deleted_at"] = mock.now()
        apply_migration(page)
        key = row["id"]
        st = settled(page, key)
        check("K2-c: 삭제된 행 → needs_review", st == "needs_review", st)
        open_result_and_conflicts(page)
        page.locator('#conflictList [data-mig-review] button:has-text("이 기기 값으로 새로 만들기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 30000)
        check("K2-c: 다시 만들기로 완료", ok)
        check("K2-c: 살아 있는 행 1건(승인 값)", len(live(LEGACY_TITLE)) == 1, [r["title"] for r in live()])
        check("K2-c: 재시도로 되돌아가지 않음(대기열 0)",
              page.evaluate("() => window.__bOffice.queueDump().length") == 0,
              page.evaluate("() => window.__bOffice.queueDump()"))
        ctx.close()

        # =====================================================================
        # K3-a — 행 존재 + 승인 값 일치 = 완료 (긍정 대조)
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        prep_row_missing(page, "k3-a", "이 기기 값 A")
        ent = pending_entry(page)
        key, lid = ent["dbId"], ent["item"]["id"]
        match = put_row(legacy_id=None, title="이 기기 값 A", part="CHIEF", status="open",
                        version=1, edited=False, idem="v1:" + lid)
        page.evaluate("a => window.__bOffice.migConfirmTask(a.ent, a.key, a.lid)", {"ent": ent, "key": key, "lid": lid})
        page.wait_for_timeout(600)
        st = states(page).get(key)
        check("K3-a: 승인 값이 반영된 행은 확인 뒤 완료", st == "done", st)
        check("K3-a: 대조 차이 0", page.evaluate("e => window.__bOffice.migRowDiff(e, {title:'이 기기 값 A', status:'open', part_id:'CHIEF', due_date:null, metadata:{}}).length",
                                                ent) == 0)
        page.evaluate("() => window.__bOffice.runMigrationFollowup()")
        check("K3-a: 이관 완료 표시", wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 15000))
        ctx.close()

        # =====================================================================
        # K3-b — 행은 있지만 승인 값과 다르다 → 완료 아님(needs_review), 다시 쓰기로 해소
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        prep_row_missing(page, "k3-b", "이 기기 값 B")
        ent = pending_entry(page)
        key, lid = ent["dbId"], ent["item"]["id"]
        drift = put_row(legacy_id=None, title="다른 제목", part="CHIEF", status="open",
                        version=1, edited=False, idem="v1:" + lid)
        page.evaluate("a => window.__bOffice.migConfirmTask(a.ent, a.key, a.lid)", {"ent": ent, "key": key, "lid": lid})
        page.wait_for_timeout(500)
        st1 = states(page).get(key)
        page.evaluate("a => window.__bOffice.migConfirmTask(a.ent, a.key, a.lid)", {"ent": ent, "key": key, "lid": lid})
        page.wait_for_timeout(700)
        st2 = states(page).get(key)
        info = infos(page).get(key) or {}
        check("K3-b: 첫 대조는 확인 중(사람에게 바로 묻지 않음)", st1 == "verifying", st1)
        check("K3-b: 두 번째 대조에서도 다르면 needs_review", st2 == "needs_review", st2)
        check("K3-b: 어긋난 항목(제목)을 기록", any(d.get("field") == "title" for d in (info.get("drift") or {}).get("diffs", [])),
              (info.get("drift") or {}).get("diffs"))
        check("K3-b: done 으로 마감하지 않음", st2 != "done" and not page.evaluate("() => !!window.__bOffice.state.meta.migrationDone"))
        open_result_and_conflicts(page)
        check("K3-b: 확인 창에 '승인한 값으로 다시 쓰기' 표시",
              page.is_visible('#conflictList [data-mig-review] button:has-text("승인한 값으로 다시 쓰기")'))
        page.screenshot(path=str(SHOTS / "02-k3-drift-review.png"))
        page.locator('#conflictList [data-mig-review] button:has-text("승인한 값으로 다시 쓰기")').first.click()
        ok = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        got = next((r for r in rows() if r["id"] == drift["id"]), None)
        check("K3-b: 다시 쓰기 뒤 승인 값으로 완료", ok and got and got["title"] == "이 기기 값 B",
              (ok, got and got["title"]))
        check("K3-b: 중복 행 없음", len(live()) == 1, [r["title"] for r in live()])
        ctx.close()

        # =====================================================================
        # K3-c — 서버 값 사용(대표 선택) → server 로 마감, 기기에 서버 값 반영
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        prep_row_missing(page, "k3-c", "이 기기 값 C")
        ent = pending_entry(page)
        key, lid = ent["dbId"], ent["item"]["id"]
        put_row(legacy_id=None, title="서버가 가진 값", part="CHIEF", status="open",
                version=1, edited=False, idem="v1:" + lid)
        page.evaluate("a => window.__bOffice.migConfirmTask(a.ent, a.key, a.lid)", {"ent": ent, "key": key, "lid": lid})
        page.wait_for_timeout(500)
        page.evaluate("a => window.__bOffice.migConfirmTask(a.ent, a.key, a.lid)", {"ent": ent, "key": key, "lid": lid})
        page.wait_for_timeout(700)
        open_result_and_conflicts(page)
        page.locator('#conflictList [data-mig-review] button:has-text("서버 값 사용")').first.click()
        done = wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 15000)
        fr = (page.evaluate("() => window.__bOffice.lastResult()") or {}).get("followup") or {}
        check("K3-c: 서버 값 사용은 확인 완료(done)로 셈, 포기 아님", fr.get("done") == 1 and fr.get("abandoned") == 0, fr)
        local_text = page.evaluate("() => {const ts=window.__bOffice.state.parts.chief.tasks.map(x=>x.text); return ts.includes('서버가 가진 값') ? '서버가 가진 값' : ts.join('|');}")
        check("K3-c: 이 기기에 서버 값을 반영", local_text == "서버가 가진 값", local_text)
        check("K3-c: 이관 완료로 마감", done)
        ctx.close()

        # =====================================================================
        # K3-d — 이관 충돌 행 조회가 401 이면 '행 소실'로 쓰지 않는다
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        row = setup_modify_flow(page)
        set_title(row["id"], "다른 기기 수정")               # 미리보기 뒤 서버가 바뀜 → version_mismatch 충돌
        fault(page, path=PROBE_PATH, mode="status:401")
        apply_migration(page)
        page.wait_for_timeout(1200)
        st = states(page).get(row["id"])
        ent = pending_entry(page)
        check("K3-d: 충돌 행 조회 실패는 확인 대기", st == "verifying", st)
        check("K3-d: row_missing(failed)으로 기록하지 않음", ent.get("missing") is not True and st != "failed",
              {"state": st, "missing": ent.get("missing")})
        check("K3-d: 서버 행은 그대로 1건", len(rows()) == 1, len(rows()))
        check("K3-d: 이관 완료 표시 없음", not page.evaluate("() => !!window.__bOffice.state.meta.migrationDone"))
        clear_faults(page)
        page.evaluate("() => window.__bOffice.reconcileMigrationQueue()")
        page.wait_for_timeout(900)
        st2 = states(page).get(row["id"])
        check("K3-d: 연결이 돌아오면 다시 대조(완료로 단정하지 않음)", st2 not in ("done", "server"), st2)
        ctx.close()

        # =====================================================================
        # K2 — 결과 집계: 같음·서버 유지 항목은 보내지 않는다 / 빈 설정 행을 만들지 않는다
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx()
        seed_k2_server()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(legacy_k2(), ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)
        page.click("#migrationBannerOpen")
        wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
        page.wait_for_timeout(250)
        # 기본 선택은 '서버 값 유지'(보호·다른 값) — CEO 10:27 실행과 같은 상태
        plan = page.evaluate("() => window.__bOffice.buildMigPayload() && window.__bOffice.plan()")
        check("K2: 동일 8건은 '같아서 보내지 않음'으로 계산", (plan or {}).get("tasks", {}).get("same") == 8, plan)
        check("K2: 서버 유지 6건은 '보내지 않음'으로 계산", (plan or {}).get("tasks", {}).get("keep") == 6, plan)
        check("K2: 보낸 업무는 새 업무 1건", (plan or {}).get("tasks", {}).get("upload") == 1, plan)
        ps = (plan or {}).get("settings", {})
        check("K2: 설정 전송 0건(모두 서버 유지·같음·빈 값)", ps.get("sent") == [], ps)
        check("K2: 서버 값 유지 키 = chatgpt·CHIEF 메모", sorted(ps.get("keep") or []) == ["links.chatgpt", "memo.CHIEF"], ps)
        check("K2: 같은 값 모션은 보내지 않음", (ps.get("same") or []) == ["ui.motion"], ps)
        check("K2: 빈 값 hixfield 링크는 보내지 않음", "links.hixfield" in (ps.get("empty") or []) and
              "links.hixfield" not in (ps.get("sent") or []), ps)
        page.click("#migApply")
        wait_until(page, "() => !document.getElementById('migResultPanel').hidden", 20000)
        wait_until(page, "() => !!window.__bOffice.state.meta.migrationDone", 25000)
        lr = page.evaluate("() => window.__bOffice.lastResult()") or {}
        srv = lr.get("server") or {}
        check("K2: 서버 집계 — 설정 저장 0(불필요한 설정 쓰기 없음)", srv.get("settings_written") == 0, srv)
        check("K2: 서버 집계 — 신규 1(새 업무만 전송)", srv.get("inserted") == 1, srv)
        check("K2: 서버 집계 — 보호·그대로 0(보내지 않은 항목은 세지 않음)",
              srv.get("protected") == 0 and srv.get("unchanged") == 0, srv)
        check("K2: 빈 links.hixfield 설정 행을 만들지 않음",
              not any(s.get("key") == "links.hixfield" for s in server_settings()),
              [s.get("key") for s in server_settings()])
        check("K2: 빈 값 설정 행이 새로 생기지 않음",
              not any(not str((s.get("value") or {}).get("url", "x")).strip() for s in server_settings()),
              server_settings())
        panel = page.inner_text("#migResult")
        check("K2: 결과 창에 집계 범위 안내", "보낸 항목만" in panel, panel[:300])
        check("K2: 결과 창에 검토·선택 요약", "검토·선택 요약" in panel, panel[:400])
        check("K2: 요약에 동일 8건·서버 유지 6건 표시", "이미 같음(보내지 않음)8건" in panel.replace("\n", "") or
              ("이미 같음(보내지 않음)" in panel and "8건" in panel), panel[:600])
        check("K2: 요약에 보낸 설정·빈 값 항목 표시", "빈 값이라 보내지 않은 설정" in panel, panel[:700])
        page.screenshot(path=str(SHOTS / "03-k2-result-scope.png"))
        ctx.close()

        # K2-b — 보낼 항목이 하나도 없으면 아무 것도 쓰지 않는다
        reset_mock()
        ctx, page = new_ctx()
        seed_k2_server()
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        page.evaluate("s => localStorage.setItem('b-office-v1', s)", json.dumps(legacy_k2(with_new=False), ensure_ascii=False))
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)
        page.click("#migrationBannerOpen")
        wait_until(page, "() => !document.getElementById('migStepPreview').hidden", 20000)
        page.wait_for_timeout(250)
        plan = page.evaluate("() => window.__bOffice.buildMigPayload() && window.__bOffice.plan()")
        check("K2-b: 보낼 업무·설정 0건", (plan or {}).get("tasks", {}).get("upload") == 0 and
              (plan or {}).get("settings", {}).get("sent") == [], plan)
        page.click("#migApply")
        page.wait_for_timeout(1500)
        check("K2-b: 보낼 것이 없으면 이관 장부를 만들지 않음",
              page.evaluate("() => window.__bOffice.pendingMigration()") is None)
        check("K2-b: 빈 설정 행도 생기지 않음",
              not any(s.get("key") == "links.hixfield" for s in server_settings()),
              [s.get("key") for s in server_settings()])
        ctx.close()

        # =====================================================================
        # K4 — 모바일 입력: 키보드가 올라오면 입력칸을 보이게, 복사 영역은 축소
        # =====================================================================
        reset_mock()
        ctx, page = new_ctx(width=390, height=844)
        page.evaluate("() => localStorage.clear()")
        page.reload(wait_until="load")
        page.wait_for_timeout(250)
        login(page)
        wait_ready(page)
        wait_saved(page)
        vp = page.get_attribute('meta[name="viewport"]', "content") or ""
        check("K4: 확대를 막지 않음(user-scalable/maximum-scale 없음)",
              "user-scalable=no" not in vp and "maximum-scale" not in vp, vp)
        page.click(".card")
        page.wait_for_timeout(500)
        base_pad = page.evaluate("() => getComputedStyle(document.querySelector('#copyGpt')).paddingTop")
        check("K4: 키보드 없을 때 복사 버튼 기본 크기", base_pad not in ("0px", "1px", "2px"), base_pad)
        check("K4: 데스크톱·키보드 없음에서는 kb-open 아님",
              page.evaluate("() => !document.body.classList.contains('kb-open')"))
        # 키보드가 올라온 상태 재현(visualViewport 높이 축소) — 레이아웃 변경 없이 보정만 한다
        page.evaluate("""() => {
          Object.defineProperty(visualViewport, 'height', {configurable: true, get: () => 500});
          document.documentElement.style.setProperty('--app-vvheight', '500px');
          window.__bOffice.keyboard.sync();
        }""")
        check("K4: 키보드 감지", page.evaluate("() => window.__bOffice.keyboard.open() && document.body.classList.contains('kb-open')"))
        kb_pad = page.evaluate("() => getComputedStyle(document.querySelector('#copyGpt')).paddingTop")
        check("K4: 키보드 중 복사 버튼 축소", kb_pad != base_pad, (base_pad, kb_pad))
        check("K4: 복사 버튼은 숨기지 않음(누를 수 있음)",
              page.is_visible("#copyGpt") and page.is_enabled("#copyGpt"))
        page.click("#mMemo")
        page.evaluate("() => window.__bOffice.keyboard.reveal()")
        page.wait_for_timeout(250)
        box = page.evaluate("() => { const r = document.getElementById('mMemo').getBoundingClientRect(); return {top: r.top, bottom: r.bottom, vh: visualViewport.height, sheet: document.querySelector('#modal .sheet') ? document.querySelector('#modal .sheet').getBoundingClientRect().bottom : null}; }")
        check("K4: 포커스된 메모칸이 보이는 영역 안", box["top"] >= 0 and box["bottom"] <= box["vh"] + 2, box)
        page.screenshot(path=str(SHOTS / "04-k4-keyboard-memo.png"))
        # 키보드가 내려가면 원래 크기로 돌아온다
        page.evaluate("""() => {
          Object.defineProperty(visualViewport, 'height', {configurable: true, get: () => 844});
          document.documentElement.style.setProperty('--app-vvheight', '844px');
          window.__bOffice.keyboard.sync();
        }""")
        check("K4: 키보드가 내려가면 복사 버튼 원래 크기", 
              page.evaluate("() => getComputedStyle(document.querySelector('#copyGpt')).paddingTop") == base_pad)
        check("K4: kb-open 해제", page.evaluate("() => !document.body.classList.contains('kb-open')"))
        ctx.close()

        real_console = [c for c in console if "injected failure" not in c and "Failed to load resource" not in c]
        check("콘솔 오류 0(주입 응답 제외)", len(real_console) == 0, real_console[:5])
        check("페이지 JS 오류 0", len(pageerrors) == 0, pageerrors[:5])

    total = len(RESULTS)
    passed = sum(1 for _, ok, _ in RESULTS if ok)
    print(f"\n=== {passed}/{total} PASS ===")
    (SHOTS / "results-residual.json").write_text(json.dumps(
        [{"name": n, "ok": ok, "detail": str(d)} for n, ok, d in RESULTS], ensure_ascii=False, indent=2),
        encoding="utf-8")
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())
