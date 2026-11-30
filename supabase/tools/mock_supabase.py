#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — 테스트용 Supabase 모사 서버 (테스트 전용, 운영 아님)

목적
  실제 스테이징에 접속하지 않고도 프런트엔드의 로그인·동기화·오프라인 큐·버전 충돌·이관
  흐름을 **실제 HTTP 로** 검증하기 위한 로컬 테스트 대역(test double)이다.
  Supabase/PostgREST 의 응답 형태(상태 코드·오류 코드·Content-Range)를 흉내 낸다.

  · 이 서버의 데이터는 전부 메모리에만 있고 프로세스를 끄면 사라진다.
  · 실제 스테이징·운영 DB 에 연결하지 않는다.
  · `import_local_backup` 의 보호 규칙(legacy_id 중복, user_edited, soft delete, batch replay)을
    테스트에 필요한 만큼만 구현한 것이며, 실제 plpgsql 함수와 동일하다고 주장하지 않는다.
  · 04 증분 마이그레이션(G6·H1~H3)과 같은 규칙을 흉내 낸다:
    · tasks[].expected_version / setting_versions 는 **필수**이며 없으면 22023(400) 이다(H3).
    · 불일치·신규 동시 생성·행 소실은 덮거나 만들지 않고 summary.conflicts[] 로 돌려준다
      (reason: version_mismatch | new_row_exists | row_missing, H1·H2).
    · 같은 batch 재실행은 검증 전에 replay 로 끝난다(예전 payload 도 그대로).
  · PostgREST 의 상태 코드 매핑을 따른다: SQLSTATE 40* (40001 포함) → HTTP 500,
    42501 → authenticated 403 / anon 401, P0002 → 404. `PGRST_CODE_MAP=False` 면 40001→409 로 되돌린다.

실행
  python3 supabase/tools/mock_supabase.py --port 8899
  → http://127.0.0.1:8899

테스트 계정
  owner@example.com / test-password-123   (소유자)
  other@example.com / test-password-123   (비소유자)
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

OWNER_ID = "11111111-1111-4111-8111-111111111111"
OTHER_ID = "22222222-2222-4222-8222-222222222222"
PASSWORD = "test-password-123"
API_KEY = "sb_publishable_test_key_for_local_mock"

LOCK = threading.RLock()
# PostgREST 는 SQLSTATE 40* 를 HTTP 500 으로 보낸다(문서: 40* → 500). 실제 스테이징과 같은 모양으로 흉내 낸다.
PGRST_CODE_MAP = True


def conflict_status() -> int:
    """version 충돌(40001)의 HTTP 상태 — PostgREST 매핑(500) 또는 고전 매핑(409)."""
    return 500 if PGRST_CODE_MAP else 409

STORE = {
    "users": {
        "owner@example.com": {"id": OWNER_ID, "email": "owner@example.com"},
        "other@example.com": {"id": OTHER_ID, "email": "other@example.com"},
    },
    "tokens": {},          # access_token -> user_id
    "refresh": {},         # refresh_token -> user_id
    "tasks": [],           # dict rows
    "settings": [],        # dict rows
    "batches": {},         # (owner,batch) -> {hash, ...}
    "log": [],
    "faults": [],          # 실패 주입 지시(테스트 전용)
    "rpc": [],             # RPC 호출 기록(테스트 검증용)
    "counters": {"update_task": 0},
}


def take_fault(path: str):
    """경로에 맞는 실패 주입 1건을 꺼낸다(선입선출)."""
    with LOCK:
        for i, f in enumerate(STORE["faults"]):
            if f.get("path") and f["path"] in path:
                if f.get("skip", 0) > 0:
                    f["skip"] -= 1
                    continue
                STORE["faults"].pop(i)
                return dict(f)
    return None


def add_fault(f):
    with LOCK:
        STORE["faults"].append(dict(f))


def now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S+00:00", time.gmtime())


def err(status: int, code: str, message: str, details=None, hint=None):
    return status, {"code": code, "message": message, "details": details, "hint": hint}


def new_id() -> str:
    return str(uuid.uuid4())


def user_from_headers(headers) -> str | None:
    auth = headers.get("Authorization", "")
    m = re.match(r"^Bearer\s+(.+)$", auth)
    if not m:
        return None
    return STORE["tokens"].get(m.group(1))


def issue_tokens(user_id: str) -> dict:
    at = "mock_access_" + uuid.uuid4().hex
    rt = "mock_refresh_" + uuid.uuid4().hex
    STORE["tokens"][at] = user_id
    STORE["refresh"][rt] = user_id
    return {"access_token": at, "refresh_token": rt, "token_type": "bearer", "expires_in": 3600}


def find_row(rows, row_id):
    for r in rows:
        if r.get("id") == row_id:
            return r
    return None


def task_public(r: dict) -> dict:
    return {k: v for k, v in r.items() if k != "_owner"}


def setting_public(r: dict) -> dict:
    return {k: v for k, v in r.items() if k != "_owner"}


def filters_match(row: dict, params: dict, owner: str) -> bool:
    if row.get("_owner") != owner:
        return False
    for key, vals in params.items():
        if key in ("select", "order", "limit", "offset", "apikey"):
            continue
        v = vals[0]
        if key == "deleted_at":
            if v == "is.null" and row.get("deleted_at") is not None:
                return False
            if v == "not.is.null" and row.get("deleted_at") is None:
                return False
            continue
        if key == "id" and v.startswith("eq."):
            if row.get("id") != v[3:]:
                return False
            continue
        if key == "part_id" and v.startswith("eq."):
            if row.get("part_id") != v[3:]:
                return False
            continue
        if key == "key" and v.startswith("eq."):
            if row.get("key") != v[3:]:
                return False
            continue
        if key == "legacy_id" and v.startswith("eq."):
            if row.get("legacy_id") != v[3:]:
                return False
            continue
        # J1 — 서버 저장 확인은 안정적 멱등 키(`v1:<local id>`)로 조회한다(실제 PostgREST 와 같은 필터).
        if key == "idempotency_key" and v.startswith("eq."):
            if row.get("idempotency_key") != v[3:]:
                return False
            continue
    return True


def upsert_setting(owner: str, key: str, value: dict, expected=None):
    with LOCK:
        row = next((s for s in STORE["settings"] if s["_owner"] == owner and s["key"] == key), None)
        if row:
            if expected is not None and row["version"] != expected:
                return err(conflict_status(), "40001",
                           f"version_conflict: expected {expected}, current {row['version']}")
            if row["value"] == value and row.get("user_edited"):
                return 200, setting_public(row)
            row["value"] = value
            row["version"] += 1
            row["updated_at"] = now()
            row["user_edited"] = True
            row["user_modified_at"] = now()
            return 200, setting_public(row)
        row = {"id": new_id(), "_owner": owner, "key": key, "value": value,
               "version": 1, "created_at": now(), "updated_at": now(),
               "user_edited": True, "user_modified_at": now()}
        STORE["settings"].append(row)
        return 200, setting_public(row)


def import_setting(owner: str, key: str, value: dict, expected=None):
    """private.import_setting_guarded(04·H1) 와 같은 규칙:
    · expected = 0  : "행이 없던 신규". 행이 없으면 만들고, 이미 있으면 conflict(보존).
    · expected > 0  : 행이 있어야 한다. 없으면 **만들지 않고** conflict(server_version=None).
    · expected version 이 현재와 다르면 conflict — 보존
    · 대표가 쓴 설정(user_edited)은 보호, 값이 같으면 version 을 올리지 않는다.
    반환: (status, server_version)"""
    with LOCK:
        row = next((s for s in STORE["settings"] if s["_owner"] == owner and s["key"] == key), None)
        if row is None:
            if expected is not None and int(expected) > 0:
                # 승인 때는 있었는데 지금 없다 — 자동으로 만들지 않는다
                return "conflict", None
            row = {"id": new_id(), "_owner": owner, "key": key, "value": value,
                   "version": 1, "created_at": now(), "updated_at": now(),
                   "user_edited": False, "user_modified_at": None}
            STORE["settings"].append(row)
            return "inserted", row["version"]
        if expected is not None and row["version"] != int(expected):
            return "conflict", row["version"]
        if row.get("user_edited"):
            return "protected", row["version"]
        if row["value"] == value:
            return "unchanged", row["version"]
        row["value"] = value
        row["version"] += 1
        row["updated_at"] = now()
        return "updated", row["version"]


def setting_conflict_reason(expected, server_version) -> str:
    if server_version is None:
        return "row_missing"
    if int(expected) == 0:
        return "new_row_exists"
    return "version_mismatch"



def import_backup(owner: str, batch_id: str, payload: dict):
    with LOCK:
        raw = json.dumps(payload, sort_keys=True, ensure_ascii=False)
        h = hashlib.md5(raw.encode()).hexdigest()
        bkey = (owner, batch_id)
        b = STORE["batches"].get(bkey)
        if b:
            if b["hash"] != h:
                return err(400, "P0001", "batch_payload_mismatch")
            b["replay_count"] += 1
            return 200, {"batch_id": batch_id, "replayed": True, "inserted": b["inserted"],
                         "updated": b["updated"], "protected": b["protected"],
                         "skipped_deleted": b["skipped"], "tasks_in": b["tasks_in"],
                         "conflict": 0, "version_conflict": 0, "conflicts": []}
        counts = {"tasks_in": 0, "inserted": 0, "updated": 0, "unchanged": 0,
                  "protected": 0, "skipped_deleted": 0, "conflict": 0, "settings_written": 0,
                  "version_conflict": 0, "conflicts": []}
        # 실제 함수와 같이 **모든 항목을 먼저 검증**한다(하나라도 틀리면 부분 쓰기 0).
        # H3 — 04 적용 뒤 계약: tasks[].expected_version 과, 설정을 담은 payload 의 setting_versions[key] 가
        #      **필수**다(정수 0 이상). 없으면 22023 으로 거부하고 아무것도 쓰지 않는다.
        for item in payload.get("tasks", []):
            legacy = (item.get("legacy_id") or "").strip()
            part = (item.get("part_id") or "").upper()
            title = item.get("title")
            if not legacy or not title or part not in ("CHIEF", "BUSINESS", "BRAND", "MEDIA", "FINANCE", "LIFE", "LAB"):
                return err(400, "22023", "invalid_task")
            if item.get("expected_version") is None:
                return err(400, "22023", "invalid_task expected_version 필수")
            try:
                exp_chk = int(item["expected_version"])
            except Exception:
                return err(400, "22023", "invalid_task expected_version")
            if exp_chk < 0:
                return err(400, "22023", "invalid_task expected_version")
            due = item.get("due_date")
            if due:
                try:
                    import datetime
                    datetime.date.fromisoformat(due)
                except Exception:
                    return err(400, "22023", "invalid_task due_date")
        sv = payload.get("setting_versions")
        if sv is not None and not isinstance(sv, dict):
            return err(400, "22023", "invalid_payload setting_versions")
        needed = []
        if payload.get("motion") is not None:
            needed.append("ui.motion")
        for k in (payload.get("links") or {}):
            needed.append("links." + k)
        for k in (payload.get("memos") or {}):
            needed.append("memo." + k)
        if needed and not isinstance(sv, dict):
            return err(400, "22023", "invalid_payload setting_versions 필수")
        for key in needed:
            if key not in sv:
                return err(400, "22023", "invalid_payload setting_versions 필수 " + key)
        for k2, v2 in (sv or {}).items():
            try:
                if int(v2) < 0:
                    raise ValueError
            except Exception:
                return err(400, "22023", "invalid_payload setting_versions")
        for item in payload.get("tasks", []):
            counts["tasks_in"] += 1
            legacy = (item.get("legacy_id") or "").strip()
            part = (item.get("part_id") or "").upper()
            title = item.get("title")
            row = next((t for t in STORE["tasks"] if t["_owner"] == owner and t.get("legacy_id") == legacy), None)
            due = item.get("due_date")
            status = item.get("status") or "open"
            meta = dict(item.get("metadata") or {})
            if item.get("due_raw") is not None:
                meta["due_raw"] = item["due_raw"]
            meta["migration_batch"] = batch_id
            exp = int(item.get("expected_version"))
            if row is None and exp > 0:
                # H2 — 승인 때 있던 행이 지금 없다: 만들지 않고 충돌(row_missing)
                counts["version_conflict"] += 1
                counts["conflicts"].append({"type": "task", "legacy_id": legacy, "id": None,
                                            "expected_version": exp, "server_version": None,
                                            "reason": "row_missing"})
                continue
            if row is None:
                STORE["tasks"].append({
                    "id": new_id(), "_owner": owner, "legacy_id": legacy, "part_id": part,
                    "title": title, "detail": None, "status": status, "priority": 2,
                    "assignee": "pickle", "due_date": due, "completed_at": None,
                    "done_changed_at": None, "source": "migration", "idempotency_key": None,
                    "user_edited": False, "user_modified_at": None, "metadata": meta,
                    "version": 1, "created_at": now(), "updated_at": now(), "deleted_at": None,
                })
                counts["inserted"] += 1
                continue
            if row.get("deleted_at"):
                counts["skipped_deleted"] += 1
                continue
            if row["version"] != exp:
                # 04(G6·H2) — 승인 뒤 서버가 바뀐 행은 덮지 않고 충돌로 돌려준다
                counts["version_conflict"] += 1
                counts["conflicts"].append({"type": "task", "legacy_id": legacy, "id": row["id"],
                                            "expected_version": exp, "server_version": row["version"],
                                            "reason": ("new_row_exists" if exp == 0 else "version_mismatch")})
                continue
            if row.get("user_edited") or row.get("source") == "web":
                counts["protected"] += 1
                continue
            same = (row["part_id"] == part and row["title"] == title and row["status"] == status
                    and (row.get("due_date") or None) == (due or None)
                    and {k: v for k, v in row.get("metadata", {}).items() if not k.startswith("migration_") and k not in ("first_migration_batch",)}
                    == {k: v for k, v in meta.items() if not k.startswith("migration_") and k not in ("first_migration_batch",)})
            if same:
                counts["unchanged"] += 1
                continue
            row["part_id"] = part
            row["title"] = title
            row["status"] = status
            row["due_date"] = due
            row["metadata"] = meta
            row["version"] += 1
            row["updated_at"] = now()
            counts["updated"] += 1
        def want_ver(key):
            return int(sv[key]) if (sv and key in sv) else None

        for key, val in (payload.get("memos") or {}).items():
            st, cur = import_setting(owner, "memo." + key, {"text": val}, want_ver("memo." + key))
            if st == "conflict":
                counts["version_conflict"] += 1
                counts["conflicts"].append({"type": "setting", "key": "memo." + key,
                                            "expected_version": int(sv["memo." + key]), "server_version": cur,
                                            "reason": setting_conflict_reason(sv["memo." + key], cur)})
            elif st in ("inserted", "updated"):
                counts["settings_written"] += 1
        if payload.get("motion") is not None:
            st, cur = import_setting(owner, "ui.motion", {"enabled": bool(payload["motion"])}, want_ver("ui.motion"))
            if st == "conflict":
                counts["version_conflict"] += 1
                counts["conflicts"].append({"type": "setting", "key": "ui.motion",
                                            "expected_version": int(sv["ui.motion"]), "server_version": cur,
                                            "reason": setting_conflict_reason(sv["ui.motion"], cur)})
            elif st in ("inserted", "updated"):
                counts["settings_written"] += 1
        for k, v in (payload.get("links") or {}).items():
            st, cur = import_setting(owner, "links." + k, {"url": v}, want_ver("links." + k))
            if st == "conflict":
                counts["version_conflict"] += 1
                counts["conflicts"].append({"type": "setting", "key": "links." + k,
                                            "expected_version": int(sv["links." + k]), "server_version": cur,
                                            "reason": setting_conflict_reason(sv["links." + k], cur)})
            elif st in ("inserted", "updated"):
                counts["settings_written"] += 1
        STORE["batches"][bkey] = {"hash": h, "inserted": counts["inserted"], "updated": counts["updated"],
                                  "protected": counts["protected"], "skipped": counts["skipped_deleted"],
                                  "tasks_in": counts["tasks_in"], "replay_count": 0}
        counts.update({"batch_id": batch_id, "replayed": False})
        return 200, counts


class Handler(BaseHTTPRequestHandler):
    server_version = "BOMockSupabase/1.0"

    def log_message(self, fmt, *args):
        STORE["log"].append("%s %s" % (self.command, self.path))

    def _cors(self):
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Headers", "apikey, authorization, content-type, prefer, accept-profile, range")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, PATCH, DELETE, OPTIONS")
        self.send_header("Access-Control-Expose-Headers", "Content-Range, Content-Length")

    def _start_fault(self, path: str):
        self._fault = take_fault(path)
        self._lose = False
        f = self._fault
        if not f:
            return None
        mode = f.get("mode", "")
        if mode.startswith("delay:"):
            time.sleep(float(mode.split(":", 1)[1]) / 1000.0)
            return None
        if mode == "lose_response":
            self._lose = True          # 효과는 적용하고 응답만 끊는다
            return None
        if mode == "drop_connection":
            self._drop = True          # 아무 응답 없이 연결을 끊는다(네트워크 오류)
            return None
        if mode.startswith("status:"):
            code = int(mode.split(":", 1)[1])
            payload = {"code": "40001" if code == 409 else ("42501" if code in (401, 403) else "22023"),
                       "message": "injected failure " + mode}
            return (code, payload)
        if mode == "object_body":
            # 200 인데 배열이 아닌 본문(프록시·캐시 오류 페이지 등 비정상 응답)
            return (200, {"ok": True, "message": "injected non-array body"})
        if mode == "html_body":
            return (200, None)
        if mode == "no_id_row":
            # 200 + 배열이지만 행 스키마가 예상과 다름(id 없음)
            return (200, [{"title": "injected schema"}])
        if mode == "missing_p0002":
            # PostgREST 함수·RPC 가 "행이 없다"고 명시적으로 답한 404
            return (404, {"code": "P0002", "message": "injected no_data_found"})
        return None

    def _send(self, status: int, body=None, extra=None):
        if getattr(self, "_lose", False):
            self._lose = False
            self.close_connection = True
            return
        if getattr(self, "_drop", False):
            # 연결을 닫아 네트워크 실패(fetch reject)를 만든다
            self._drop = False
            self.close_connection = True
            try:
                self.wfile.flush()
            except Exception:
                pass
            self.connection.close()
            return
        data = b""
        if body is not None:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self._cors()
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if data:
            self.wfile.write(data)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if not n:
            return None
        try:
            return json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:
            return None

    def _need_key(self) -> bool:
        return bool(self.headers.get("apikey"))

    def do_OPTIONS(self):
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        path = u.path
        # 실패 주입 경로는 질의 문자열까지 포함해 대조한다(예: "rest/v1/tasks?id=eq.").
        # 기존 지시("rpc/...", "/rest/v1/tasks")는 전체 경로의 부분 문자열이라 그대로 동작한다.
        forced = self._start_fault(self.path)
        if forced:
            return self._send(forced[0], forced[1])

        if path == "/__mock/state":
            with LOCK:
                return self._send(200, {"tasks": STORE["tasks"], "settings": STORE["settings"],
                                        "batches": {str(k): v for k, v in STORE["batches"].items()},
                                        "rpc": STORE["rpc"], "faults": STORE["faults"]})
        if path == "/__mock/rpclog":
            with LOCK:
                return self._send(200, STORE["rpc"])
        if path == "/__mock/rpc_clear":
            with LOCK:
                STORE["rpc"] = []
            return self._send(200, {"ok": True})
        if path == "/__mock/ping":
            return self._send(200, {"ok": True})

        if path == "/auth/v1/settings":
            if not self._need_key():
                return self._send(401, {"message": "No API key found in request"})
            return self._send(200, {"disable_signup": True, "mailer_autoconfirm": False,
                                    "external": {"email": True, "anonymous_users": False}})

        if path == "/rest/v1/":
            # 새 키 체계처럼 publishable 키로는 OpenAPI 를 열지 않는다.
            return self._send(401, {"message": "Secret API key required",
                                    "hint": "Only secret API keys can be used for this endpoint."})

        if not self._need_key():
            return self._send(401, {"message": "No API key found in request",
                                    "hint": "No `apikey` request header or url param was found."})
        if path.startswith("/rest/v1/"):
            return self._rest_get(path, q)
        return self._send(404, {"message": "not found"})

    def _rest_get(self, path, q):
        profile = (self.headers.get("Accept-Profile") or "").strip().lower()
        if profile and profile != "public":
            return self._send(406, {"code": "PGRST106", "message": "Invalid schema: " + profile,
                                    "details": None, "hint": "Only the following schemas are exposed: public"})
        owner = user_from_headers(self.headers)
        if path == "/rest/v1/tasks":
            if not owner:
                return self._send(401, {"code": "42501", "message": "permission denied for table tasks",
                                        "details": None, "hint": None})
            # 검수 K2 — 승인 뒤 행 삭제 시나리오 재현(테스트 전용 실패 주입).
            #   drop_before : 조회 응답을 내기 전에 그 행을 지운다  → 0행 응답
            #   drop_row    : 행이 있는 응답을 내고 나서 그 행을 지운다 → 이후 수정이 404
            drop_mode = (self._fault or {}).get("mode", "")
            drop_id = None
            if drop_mode in ("drop_before", "drop_row"):
                m = re.match(r"^eq\.(.+)$", ((q.get("id") or [""])[0]))
                if m:
                    drop_id = m.group(1)
                    if drop_mode == "drop_before":
                        with LOCK:
                            STORE["tasks"] = [t for t in STORE["tasks"] if t.get("id") != drop_id]
            with LOCK:
                rows = [task_public(r) for r in STORE["tasks"] if filters_match(r, q, owner)]
                rows.sort(key=lambda r: (r.get("created_at") or "", r.get("id") or ""))
                total = len(rows)
                offset = int((q.get("offset") or ["0"])[0])
                limit = int((q.get("limit") or ["1000"])[0])
                page = rows[offset:offset + limit]
            extra = {}
            if "count=exact" in (self.headers.get("Prefer") or ""):
                if page:
                    extra["Content-Range"] = f"{offset}-{offset + len(page) - 1}/{total}"
                else:
                    extra["Content-Range"] = f"*/{total}"
            self._send(200, page, extra)
            if drop_mode == "drop_row" and drop_id:
                with LOCK:
                    STORE["tasks"] = [t for t in STORE["tasks"] if t.get("id") != drop_id]
            if self._fault and self._fault.get("mode") == "grow":
                with LOCK:
                    STORE["tasks"].append({
                        "id": new_id(), "_owner": owner, "legacy_id": "drift-" + new_id()[:6],
                        "part_id": "LAB", "title": "drift row", "detail": None, "status": "open",
                        "priority": 2, "assignee": "pickle", "due_date": None, "completed_at": None,
                        "done_changed_at": None, "source": "web", "idempotency_key": None,
                        "user_edited": False, "user_modified_at": None, "metadata": {},
                        "version": 1, "created_at": now(), "updated_at": now(), "deleted_at": None,
                    })
            return None
        if path == "/rest/v1/settings":
            if not owner:
                return self._send(401, {"code": "42501", "message": "permission denied for table settings"})
            with LOCK:
                rows = [setting_public(r) for r in STORE["settings"] if filters_match(r, q, owner)]
            return self._send(200, rows)
        if path == "/rest/v1/app_owners":
            return self._send(404, {"code": "PGRST205",
                                    "message": "Could not find the table 'public.app_owners' in the schema cache"})
        return self._send(404, {"code": "PGRST205", "message": "Could not find the table"})

    def do_POST(self):
        u = urlparse(self.path)
        path = u.path
        q = parse_qs(u.query)
        body = self._body()
        forced = self._start_fault(path)
        if forced:
            return self._send(forced[0], forced[1])

        if path == "/__mock/bump":
            tid = (q.get("task_id") or [""])[0]
            with LOCK:
                row = find_row(STORE["tasks"], tid)
                if not row:
                    return self._send(404, {"error": "no task"})
                row["version"] += 1
                row["title"] = (q.get("title") or [row["title"]])[0]
                row["updated_at"] = now()
                row["user_edited"] = True
            return self._send(200, {"ok": True})

        if path == "/__mock/reset":
            with LOCK:
                STORE.update({"tasks": [], "settings": [], "batches": {}, "faults": [], "rpc": [],
                              "counters": {"update_task": 0}})
            return self._send(200, {"ok": True})

        if path == "/__mock/fault":
            add_fault(body or {})
            return self._send(200, {"ok": True, "faults": len(STORE["faults"])})

        if path == "/__mock/faults/clear":
            with LOCK:
                STORE["faults"] = []
            return self._send(200, {"ok": True})

        if path == "/__mock/move_task":
            tid = (q.get("task_id") or [""])[0]
            part = (q.get("part") or ["BRAND"])[0].upper()
            with LOCK:
                row = find_row(STORE["tasks"], tid)
                if not row:
                    return self._send(404, {"error": "no task"})
                row["part_id"] = part
                row["version"] += 1
                row["updated_at"] = now()
                row["user_edited"] = True
            return self._send(200, task_public(row))

        if path == "/__mock/bump_setting":
            key = (q.get("key") or [""])[0]
            text = (q.get("text") or [""])[0]
            with LOCK:
                row = next((x for x in STORE["settings"] if x["key"] == key), None)
                if row:
                    row["version"] += 1
                    row["value"] = {"text": text}
                    row["updated_at"] = now()
                    row["user_edited"] = True
                    return self._send(200, setting_public(row))
            return self._send(404, {"error": "no setting"})

        if path == "/__mock/seed_task":
            with LOCK:
                owner = (q.get("owner") or [OWNER_ID])[0]
                row = {"id": new_id(), "_owner": owner, "legacy_id": (q.get("legacy_id") or [None])[0],
                       "part_id": (q.get("part_id") or ["CHIEF"])[0], "title": (q.get("title") or ["seed"])[0],
                       "detail": None, "status": "open", "priority": 2, "assignee": "pickle",
                       "due_date": None, "completed_at": None, "done_changed_at": None,
                       "source": "web", "idempotency_key": None, "user_edited": False,
                       "user_modified_at": None, "metadata": {}, "version": 1,
                       "created_at": now(), "updated_at": now(), "deleted_at": None}
                STORE["tasks"].append(row)
            return self._send(200, task_public(row))

        if path == "/auth/v1/token":
            grant = (q.get("grant_type") or [""])[0]
            if grant == "password":
                email = (body or {}).get("email", "")
                pw = (body or {}).get("password", "")
                user = STORE["users"].get(email)
                if not user or pw != PASSWORD:
                    return self._send(400, {"error": "invalid_grant",
                                            "error_description": "Invalid login credentials"})
                t = issue_tokens(user["id"])
                t["user"] = user
                return self._send(200, t)
            if grant == "refresh_token":
                rt = (body or {}).get("refresh_token", "")
                uid = STORE["refresh"].get(rt)
                if not uid:
                    return self._send(400, {"error": "invalid_grant", "error_description": "Invalid Refresh Token"})
                t = issue_tokens(uid)
                t["user"] = next((u for u in STORE["users"].values() if u["id"] == uid), None)
                return self._send(200, t)
            return self._send(400, {"error": "unsupported_grant_type"})

        if path == "/auth/v1/signup":
            if not self._need_key():
                return self._send(401, {"message": "No API key found in request"})
            return self._send(422, {"code": 422, "error_code": "signup_disabled",
                                    "msg": "Signups not allowed for this instance"})

        if path == "/auth/v1/logout":
            tok = re.sub(r"^Bearer\s+", "", self.headers.get("Authorization", ""))
            with LOCK:
                uid = STORE["tokens"].pop(tok, None)
                for rt, ruid in list(STORE["refresh"].items()):
                    if ruid == uid:
                        STORE["refresh"].pop(rt, None)
            return self._send(204, None)

        if not self._need_key():
            return self._send(401, {"message": "No API key found in request"})

        if path.startswith("/rest/v1/rpc/"):
            return self._rpc(path.rsplit("/", 1)[-1], body or {})

        if path.startswith("/rest/v1/"):
            # 테이블 직접 쓰기는 권한 회수 상태(01_schema.sql)와 같이 거부한다.
            return self._send(401, {"code": "42501", "message": "permission denied for table tasks",
                                    "details": None, "hint": None})
        return self._send(404, {"message": "not found"})

    def _rpc(self, fn, body):
        owner = user_from_headers(self.headers)
        with LOCK:
            STORE["rpc"].append({"fn": fn, "body": body, "user": owner})
        if fn == "whoami":
            # 배포되지 않은 상태를 흉내 낸다(클라이언트는 기존 RPC 확인으로 넘어간다).
            return self._send(404, {"code": "PGRST202", "message": "Could not find the function public.whoami"})
        if fn in ("claim_approval", "complete_approval", "reconcile_stale_executions"):
            # PostgREST: 스키마 캐시에서 인자 이름이 맞는 함수를 찾은 뒤에야 DB 권한을 본다.
            #   → 인자 이름이 틀리면 404 PGRST202(못 찾음), 맞으면 42501(403). (01/02 의 REVOKE 상태)
            sigs = {
                "claim_approval": {"p_approval_id", "p_idempotency_key", "p_token_id"},
                "complete_approval": {"p_approval_id", "p_execution_key", "p_ok", "p_result", "p_token_id"},
                "reconcile_stale_executions": {"p_timeout_minutes"},
            }[fn]
            extra = {"reconcile_stale_executions": {"p_timeout_minutes": 15}}.get(fn, {})
            # 기본값이 있는 인자는 생략해도 된다.
            required = sigs - set(extra)
            given = set((body or {}).keys())
            if not required.issubset(given):
                searched = ", ".join(sorted(given | required))
                return self._send(404, {"code": "PGRST202",
                                        "message": f"Could not find the function public.{fn} with parameters {searched} in the schema cache",
                                        "details": f"Searched for the function public.{fn} with parameters {searched} or with a single unnamed json/jsonb parameter, but no matches were found in the schema cache.",
                                        "hint": None})
            return self._send(403, {"code": "42501", "message": "permission denied for function " + fn,
                                    "details": None, "hint": None})
        if not owner:
            return self._send(401, {"code": "42501", "message": "permission denied"})
        # private.app_owners 에 없는 사용자 = 실서버의 assert_human_owner() 실패
        if owner != OWNER_ID:
            return self._send(403, {"code": "42501", "message": "owner_only"})
        with LOCK:
            if fn == "create_task":
                part = body.get("p_part_id")
                title = body.get("p_title")
                key = body.get("p_idempotency_key")
                if not title:
                    return self._send(400, {"code": "22023", "message": "invalid_title"})
                if key:
                    ex = next((t for t in STORE["tasks"] if t["_owner"] == owner and t.get("idempotency_key") == key), None)
                    if ex:
                        return self._send(200, task_public(ex))
                row = {"id": new_id(), "_owner": owner, "legacy_id": None,
                       "part_id": (part or "").upper(), "title": title, "detail": body.get("p_detail"),
                       "status": "open", "priority": 2, "assignee": "pickle",
                       "due_date": body.get("p_due_date"), "completed_at": None, "done_changed_at": None,
                       "source": "web", "idempotency_key": key, "user_edited": False,
                       "user_modified_at": None, "metadata": {}, "version": 1,
                       "created_at": now(), "updated_at": now(), "deleted_at": None}
                STORE["tasks"].append(row)
                return self._send(200, task_public(row))
            if fn == "update_task":
                if body.get("p_id") is None:
                    return self._send(400, {"code": "22023", "message": "invalid_id"})
                STORE["counters"]["update_task"] += 1
                row = find_row(STORE["tasks"], body.get("p_id"))
                if not row or row["_owner"] != owner or row.get("deleted_at"):
                    return self._send(404, {"code": "P0002", "message": "not_found"})
                exp = body.get("p_expected_version")
                if exp is None or row["version"] != exp:
                    return self._send(conflict_status(), {"code": "40001",
                                            "message": f"version_conflict: expected {exp}, current {row['version']}"})
                patch = body.get("p_patch") or {}
                for k in ("title", "detail", "status", "priority", "assignee", "due_date"):
                    if k in patch:
                        row[k] = patch[k]
                if "status" in patch:
                    row["done_changed_at"] = now()
                    row["completed_at"] = now() if patch["status"] == "done" else None
                if "metadata" in patch:
                    row["metadata"] = patch["metadata"] or {}
                row["version"] += 1
                row["updated_at"] = now()
                row["user_edited"] = True
                row["user_modified_at"] = now()
                return self._send(200, task_public(row))
            if fn == "delete_task":
                if body.get("p_id") is None:
                    return self._send(400, {"code": "22023", "message": "invalid_id"})
                row = find_row(STORE["tasks"], body.get("p_id"))
                if not row or row["_owner"] != owner or row.get("deleted_at"):
                    return self._send(404, {"code": "P0002", "message": "not_found"})
                if row["version"] != body.get("p_expected_version"):
                    return self._send(conflict_status(), {"code": "40001", "message": "version_conflict"})
                row["deleted_at"] = now()
                row["version"] += 1
                row["user_edited"] = True
                return self._send(200, task_public(row))
            if fn == "upsert_setting":
                key = body.get("p_key")
                if not key or not re.match(r"^[A-Za-z0-9._-]+$", key):
                    return self._send(400, {"code": "22023", "message": "invalid_key"})
                val = body.get("p_value")
                if not isinstance(val, dict):
                    return self._send(400, {"code": "22023", "message": "invalid_value"})
                st, res = upsert_setting(owner, key, val, body.get("p_expected_version"))
                return self._send(st, res)
            if fn == "import_local_backup":
                if not isinstance(body.get("p_payload"), dict):
                    return self._send(400, {"code": "22023", "message": "invalid_payload"})
                st, res = import_backup(owner, body.get("p_batch_id"), body["p_payload"])
                return self._send(st, res)
        return self._send(404, {"code": "PGRST202", "message": "function not found"})

    def do_PATCH(self):
        if not self._need_key():
            return self._send(401, {"message": "No API key found in request"})
        return self._send(401, {"code": "42501", "message": "permission denied for table tasks"})

    def do_DELETE(self):
        if not self._need_key():
            return self._send(401, {"message": "No API key found in request"})
        return self._send(401, {"code": "42501", "message": "permission denied for table tasks"})


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8899)
    ap.add_argument("--host", default="127.0.0.1")
    args = ap.parse_args()
    srv = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"mock supabase on http://{args.host}:{args.port} (owner@example.com / {PASSWORD})")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
