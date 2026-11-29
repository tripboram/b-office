#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — SQL 정적 검증기 (재현 가능 / DB 서버 불필요)

무엇을 하는가
  1) 문장 단위 구문 검사       : libpg_query(PG18 문법, pglast 8.x)로 모든 최상위 문장을 파싱
  2) PL/pgSQL 본문 검사        : CREATE FUNCTION / DO 본문을 libpg_query PL/pgSQL 파서로 파싱하고,
                                 본문 안의 SQL 문장(parseMode=0)을 다시 SQL 파서로 파싱
  3) SQL 특수 구문 위반        : NULLIF·COALESCE·GREATEST·LEAST·CAST·EXTRACT·CURRENT_* 을
                                 pg_catalog. 로 한정한 경우를 찾는다(실행 시 "function does not exist")
  4) 존재하지 않는 집계        : min(uuid)/max(uuid) 처럼 uuid 집계를 쓰는 패턴을 찾는다
  5) 생성 순서(의존성)         : 앞에서 참조했는데 뒤에서 만드는 객체를 찾는다.
                                 · SQL 언어 함수 본문·인덱스·트리거·정책·ALTER/GRANT/COMMENT 는
                                   **생성 시점에** 대상이 있어야 한다 → ERROR
                                 · PL/pgSQL 본문은 실행 시점에 해석된다 → WARN
  6) ON CONFLICT 추론          : conflict 대상 컬럼·조건이 부분 고유 인덱스 정의와 일치하는지
  7) 컬럼 존재                 : INSERT 컬럼 목록·UPDATE SET 대상이 CREATE TABLE 정의에 있는지
  8) 함수 시그니처             : GRANT/REVOKE/COMMENT 의 함수 시그니처가 실제 정의와 맞는지
  9) enum 값                   : task_status 에 todo/doing 이 없는지

사용법
  python3 supabase/tools/sql_static_check.py supabase/01_schema.sql supabase/02_rpc.sql \
      supabase/03_verify_security_and_concurrency.sql --json out.json

종료 코드: ERROR 가 0건이면 0, 있으면 1.
주의: 이 검사는 "문법·구조·의존성"만 본다. 실행 의미(트리거 동작·RLS 실동작)는 스테이징 실행으로만 확인된다.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from typing import Any

try:
    from pglast import parser
except ImportError:  # pragma: no cover
    print("pglast 가 필요합니다: pip install pglast", file=sys.stderr)
    raise

# ---------------------------------------------------------------------------
# SQL 특수 구문 — pg_catalog 로 한정하면 안 되는 이름들
# (문법 요소이거나, 스키마 한정 호출이 성립하지 않는 것들)
# ---------------------------------------------------------------------------
SQL_SPECIAL = {
    "nullif", "coalesce", "greatest", "least", "cast", "extract",
    "current_date", "current_time", "current_timestamp", "localtime", "localtimestamp",
    "current_user", "session_user", "current_role", "current_catalog", "current_schema",
    "substring", "position", "overlay", "trim", "treat", "grouping",
    "collation", "cast", "row", "array", "any", "all", "some", "exists",
}

# uuid 집계가 없는 이름
NO_UUID_AGG = {"min", "max"}

# PostgreSQL 카탈로그의 "char"(단일 바이트) 타입 컬럼.
# text 와 || 로 바로 이어 붙이면 "operator is not unique" 또는 "could not determine" 로 실패한다
# (예: pg_default_acl.defaclobjtype || ':'). 반드시 ::text 로 캐스팅한다.
CHAR_COLUMNS = {
    "defaclobjtype", "polcmd", "relkind", "relpersistence", "relreplident",
    "contype", "confdeltype", "confupdtype", "confmatchtype",
    "typtype", "typcategory", "objtype", "provolatile", "proparallel",
    "attidentity", "attgenerated", "attstorage", "attalign",
}

LOC_KEYS = {"location", "stmt_location", "stmt_len", "queryLocation", "end_location"}


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
def canon(node: Any) -> Any:
    """위치 정보를 제거한 정규화 표현(비교용)."""
    if isinstance(node, dict):
        return {k: canon(v) for k, v in sorted(node.items()) if k not in LOC_KEYS}
    if isinstance(node, list):
        return [canon(v) for v in node]
    return node


def node_kind(node: Any) -> str | None:
    if isinstance(node, dict) and len(node) == 1:
        return next(iter(node))
    return None


def node_body(node: Any) -> dict:
    """노드가 {"Kind": {...}} 로 감싸였든, 필드 타입이 구체적이라 그대로 인라인됐든 본문 dict 를 돌려준다."""
    if not isinstance(node, dict):
        return {}
    k = node_kind(node)
    if k and isinstance(node[k], dict):
        return node[k]
    return node


def inline(node: Any, kind: str) -> dict:
    """특정 타입 노드의 본문(감싸진 경우와 인라인된 경우 모두)."""
    if not isinstance(node, dict):
        return {}
    if kind in node and isinstance(node[kind], dict):
        return node[kind]
    return node


def walk(node: Any):
    """모든 dict 를 순회."""
    if isinstance(node, dict):
        yield node
        for v in node.values():
            yield from walk(v)
    elif isinstance(node, list):
        for v in node:
            yield from walk(v)


def walk_kind(node: Any, kind: str):
    for d in walk(node):
        if node_kind(d) == kind:
            yield d[kind]


def string_val(n: Any) -> str | None:
    if isinstance(n, dict) and "String" in n:
        return n["String"].get("sval")
    return None


def funcname_list(fc: dict) -> list[str]:
    return [string_val(x) or "?" for x in fc.get("funcname", [])]


def line_of(sql_bytes: bytes, offset: int) -> int:
    return sql_bytes[: max(offset, 0)].count(b"\n") + 1


def mask_sql(sql: str, keep_strings: bool = False) -> str:
    """주석과 (기본적으로) 문자열 리터럴 내용을 **공백으로 가린** 같은 길이의 문자열.
    길이와 줄바꿈을 보존하므로 오프셋·줄번호가 원본과 동일하다.
    참조 검사·정규식 검사가 설명문(주석)이나 메시지 문자열에 적힌 이름을 오인하지 않게 한다.
    달러 인용($$ … $$) 안의 SQL 본문은 그대로 둔다."""
    out = list(sql)
    i, n = 0, len(sql)

    def blank(a: int, b: int):
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "

    while i < n:
        ch = sql[i]
        if ch == "$":
            m = re.match(r"\$[A-Za-z_0-9]*\$", sql[i:])
            if m:
                tag = m.group(0)
                j = sql.find(tag, i + len(tag))
                if j == -1:
                    break
                i = j + len(tag)
                continue
        if ch == "'":
            j = i + 1
            while j < n:
                if sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            if not keep_strings:
                blank(i + 1, j)
            i = j + 1
            continue
        if ch == '"':
            j = sql.find('"', i + 1)
            j = n - 1 if j == -1 else j
            i = j + 1
            continue
        if sql.startswith("--", i):
            j = sql.find("\n", i)
            j = n if j == -1 else j
            blank(i, j)
            i = j
            continue
        if sql.startswith("/*", i):
            j = sql.find("*/", i + 2)
            j = n if j == -1 else j + 2
            blank(i, j)
            i = j
            continue
        i += 1
    return "".join(out)


# ---------------------------------------------------------------------------
# 한 파일 분석
# ---------------------------------------------------------------------------
class FileReport:
    def __init__(self, path: str):
        self.path = path
        self.statements = 0
        self.plpgsql_bodies = 0
        self.plpgsql_namespace_shim = 0
        self.on_conflict_checked = 0
        self.plpgsql_sql_stmts = 0
        self.sql_function_bodies = 0
        self.sql_body_stmts = 0
        self.errors: list[dict] = []
        self.warnings: list[dict] = []
        self.objects: list[tuple[str, str, int]] = []   # (kind, name, stmt_index)
        self.counts: dict[str, int] = {}

    def error(self, check: str, line: int, message: str, **extra):
        self.errors.append({"check": check, "line": line, "message": message, **extra})

    def warn(self, check: str, line: int, message: str, **extra):
        self.warnings.append({"check": check, "line": line, "message": message, **extra})


class Checker:
    def __init__(self):
        # 전 파일 공통 카탈로그
        self.tables: dict[str, set[str]] = {}          # table -> columns
        self.table_owner: dict[str, str] = {}          # table -> schema
        self.unique_indexes: list[dict] = []
        self.on_conflict_checked = 0
        self.functions: set[str] = set()               # 'public.f(text)' 형태
        self.types: set[str] = set()
        self.policies: set[str] = set()
        self.enum_values: dict[str, list[str]] = {}

    # -- 문장 분해 ---------------------------------------------------------
    def parse_file(self, path: str) -> FileReport:
        rep = FileReport(path)
        sql = open(path, encoding="utf-8").read()
        sql_bytes = sql.encode("utf-8")

        data = json.loads(parser.parse_sql_json(sql))
        stmts = data.get("stmts", [])
        rep.statements = len(stmts)

        # DO 블록 안에서 만드는 타입(create type ... as enum)도 미리 등록한다
        for m in re.finditer(r"create\s+type\s+(?:if\s+not\s+exists\s+)?(public|private)\.([a-zA-Z_][a-zA-Z0-9_]*)",
                             mask_sql(sql, keep_strings=False), re.IGNORECASE):
            self.types.add(f"{m.group(1)}.{m.group(2)}")

        for idx, st in enumerate(stmts):
            wrapper = st.get("stmt", {})
            kind = node_kind(wrapper)
            body = node_body(wrapper)
            rep.counts[kind or "?"] = rep.counts.get(kind or "?", 0) + 1

            loc = st.get("stmt_location", 0)
            if not isinstance(loc, int) or loc < 0:
                loc = 0
            length = st.get("stmt_len", 0) or 0
            raw = ""
            if length:
                end = stmts[idx + 1].get("stmt_location", len(sql_bytes)) if idx + 1 < len(stmts) else len(sql_bytes)
                if not isinstance(end, int) or end <= loc:
                    end = loc + length
                raw = sql_bytes[loc:end].decode("utf-8", "replace")
            line = line_of(sql_bytes, loc)

            self.collect_definitions(rep, kind, body, idx, line)
            self.check_statement(rep, kind, body, raw, line, idx)

        self.check_regex(rep, sql, sql_bytes)
        return rep

    # -- 정의 수집 ---------------------------------------------------------
    def collect_definitions(self, rep: FileReport, kind: str | None, body: dict, idx: int, line: int):
        if kind == "CreateStmt":
            schema = maybe_schema(body.get("relation"))
            name = relation_name(body.get("relation"))
            cols = {c["ColumnDef"]["colname"] for c in body.get("tableElts", []) if node_kind(c) == "ColumnDef"}
            self.tables[name] = cols
            self.table_owner[name] = schema or "public"
            rep.objects.append(("table", f"{schema or 'public'}.{name}", idx))
            # 테이블 제약(PRIMARY KEY / UNIQUE)도 ON CONFLICT 추론 대상이 된다(인덱스 객체가 아니라 제약으로 존재)
            for elt in body.get("tableElts", []):
                if node_kind(elt) != "Constraint":
                    continue
                con = elt["Constraint"]
                ctype = con.get("contype")
                if ctype not in ("CONSTR_PRIMARY", "CONSTR_UNIQUE"):
                    continue
                cols = [string_val(k) for k in con.get("keys", []) if string_val(k)]
                if not cols and con.get("pkey"):
                    pass
                self.unique_indexes.append({
                    "index": con.get("conname") or f"{name}_pkey",
                    "table": name,
                    "columns": cols,
                    "where": None,
                    "file": rep.path,
                })
            # 컬럼 정의 안에 붙은 primary key / unique
            for elt in body.get("tableElts", []):
                if node_kind(elt) != "ColumnDef":
                    continue
                col = elt["ColumnDef"]
                for c in col.get("constraints", []):
                    con = c.get("Constraint", {})
                    if con.get("contype") in ("CONSTR_PRIMARY", "CONSTR_UNIQUE"):
                        self.unique_indexes.append({
                            "index": con.get("conname") or f"{name}_{col.get('colname')}_key",
                            "table": name,
                            "columns": [col.get("colname")],
                            "where": None,
                            "file": rep.path,
                        })
        elif kind == "IndexStmt":
            if body.get("unique"):
                cols = [inline(ie, "IndexElem").get("name")
                        for ie in body.get("indexParams", [])]
                self.unique_indexes.append({
                    "index": body.get("idxname"),
                    "table": relation_name(body.get("relation")),
                    "columns": cols,
                    "where": canon(body.get("whereClause")) if body.get("whereClause") else None,
                    "file": rep.path,
                })
            rep.objects.append(("index", str(body.get("idxname")), idx))
        elif kind == "CreateFunctionStmt":
            sig = function_signature(body)
            self.functions.add(sig)
            rep.objects.append(("function", sig, idx))
        elif kind == "CompositeTypeStmt":
            pass
        elif kind == "DoStmt":
            rep.objects.append(("do", f"do_{idx}", idx))
        elif kind == "CreateEnumStmt":
            name = ".".join(string_val(x) or "?" for x in body.get("typeName", []))
            vals = [string_val(v) or "?" for v in body.get("vals", [])]
            self.enum_values[name] = vals
            self.types.add(name)
            rep.objects.append(("type", name, idx))

    # -- 표현식 공통 검사 -------------------------------------------------
    def check_expr_rules(self, rep: FileReport, body: dict, line: int, scope: str = ""):
        """파싱된 SQL 표현식에서 함수 인자 수·"char" 연결 오류를 찾는다.

        · replace(a, b, c) 는 3인자만 존재한다. 4인자(정규식 플래그 'g')는 regexp_replace 의 사용법이다.
        · pg_default_acl.defaclobjtype 같은 "char" 컬럼을 ::text 없이 || 로 이으면 타입 해석에 실패한다.
        """
        where = f" :: {scope}" if scope else ""
        for fc in walk_kind(body, "FuncCall"):
            names = funcname_list(fc)
            if names and names[-1].lower() == "replace":
                nargs = len(fc.get("args") or [])
                if nargs != 3:
                    rep.error("replace_arity", line,
                              f"replace() 인자 {nargs}개 — replace 는 3개(string, from, to)만 받는다. "
                              f"정규식 치환은 regexp_replace() 를 쓴다{where}")
        for ae in walk_kind(body, "A_Expr"):
            if "AEXPR_OP" not in str(ae.get("kind")):
                continue
            ops = [string_val(x) for x in ae.get("name", [])]
            if "||" not in ops:
                continue
            for side in ("lexpr", "rexpr"):
                self._check_char_concat_operand(rep, ae.get(side), line, where)

    def _check_char_concat_operand(self, rep: FileReport, node: Any, line: int, where: str):
        if not isinstance(node, dict):
            return
        k = node_kind(node)
        if k in ("TypeCast", "CollateClause", "ParenExpr"):
            inner = node.get(k, {})
            # ::text 캐스팅이면 안전하다. 괄호는 안쪽을 계속 본다.
            if k == "ParenExpr":
                self._check_char_concat_operand(rep, inner.get("arg"), line, where)
            return
        if k == "ColumnRef":
            fields = node["ColumnRef"].get("fields", [])
            last = string_val(fields[-1]) if fields else None
            if last in CHAR_COLUMNS:
                rep.error("char_concat", line,
                          f'"char" 컬럼 {last} 를 ::text 없이 || 로 연결했다 — 타입 오류(operator is not unique){where}')
            return
        if k == "A_Expr":
            inner = node["A_Expr"]
            for side in ("lexpr", "rexpr"):
                self._check_char_concat_operand(rep, inner.get(side), line, where)

    # -- 문장별 검사 -------------------------------------------------------
    def check_statement(self, rep: FileReport, kind: str | None, body: dict, raw: str, line: int, idx: int):
        self.check_expr_rules(rep, body, line)
        # (3) SQL 특수 구문의 pg_catalog 한정
        for fc in walk_kind(body, "FuncCall"):
            names = funcname_list(fc)
            if len(names) == 2 and names[0] == "pg_catalog" and names[1].lower() in SQL_SPECIAL:
                rep.error("sql_special_qualified", line,
                          f"pg_catalog.{names[1]}() 는 SQL 특수 구문이라 함수 호출로 쓸 수 없다")

        # (4) uuid 집계
        for fc in walk_kind(body, "FuncCall"):
            names = funcname_list(fc)
            agg = names[-1].lower() if names else ""
            if agg in NO_UUID_AGG and any(
                    d.get("ColumnRef", {}).get("fields") and
                    string_val(d["ColumnRef"]["fields"][-1]) and
                    string_val(d["ColumnRef"]["fields"][-1]) in ("user_id",)
                    for d in fc.get("args", [])):
                rep.error("uuid_aggregate", line,
                          f"{agg}(user_id) — uuid 에는 {agg} 집계가 없다(ORDER BY ... LIMIT 1 로 바꾼다)")

        # (6) ON CONFLICT 추론
        if kind == "InsertStmt":
            self.check_on_conflict(rep, body, line)
            self.check_insert_columns(rep, body, line)

        if kind == "UpdateStmt":
            self.check_update_columns(rep, body, line)

        # (8) 함수 시그니처
        if kind in ("GrantStmt", "CommentStmt", "AlterFunctionStmt"):
            for obj in body.get("objects", []) if kind == "GrantStmt" else ([body.get("object")] if body.get("object") else []):
                if node_kind(obj) == "ObjectWithArgs":
                    sig = object_with_args(obj["ObjectWithArgs"])
                    if sig and sig.startswith(("public.", "private.")) and sig not in self.functions:
                        rep.error("signature_unknown", line, f"존재하지 않는 함수 시그니처: {sig}")

        # (5) 생성 순서 — 문장 안에서 참조하는 public./private. 객체
        self.check_references(rep, kind, body, raw, line, idx)

        # (2) PL/pgSQL 본문
        if kind == "CreateFunctionStmt" and is_plpgsql(body):
            self.check_plpgsql(rep, raw, line, idx)
        elif kind == "DoStmt":
            self.check_plpgsql(rep, raw, line, idx)
        # (2-2) SQL 언어 함수 본문 — 생성 시점에 파싱되는 실제 SQL 이다
        elif kind == "CreateFunctionStmt" and function_language(body) == "sql":
            self.check_sql_function_body(rep, body, line)

    # -- 참조 순서 ---------------------------------------------------------
    def check_references(self, rep: FileReport, kind: str | None, body: dict, raw: str, line: int, idx: int):
        # 생성 시점에 대상이 반드시 있어야 하는 경우
        creation_time = False
        if kind == "CreateFunctionStmt" and not is_plpgsql(body):
            creation_time = True                       # SQL 언어 함수는 생성 시 본문을 파싱·검증한다
        if kind in ("IndexStmt", "CreateTrigStmt", "CreatePolicyStmt", "AlterTableStmt",
                    "GrantStmt", "CommentStmt", "CreateStmt"):
            creation_time = True

        # 이 문장이 스스로 정의하는 객체(자기 참조는 위반이 아니다)
        self_names: set[str] = set()
        if kind == "CreateFunctionStmt":
            parts = [string_val(x) or "?" for x in body.get("funcname", [])]
            self_names.add(".".join(parts))
        if kind in ("CreateStmt", "IndexStmt", "CreatePolicyStmt", "CreateTrigStmt"):
            rel = body.get("relation")
            if rel is not None:
                schema = maybe_schema(rel) or "public"
                self_names.add(f"{schema}.{relation_name(rel)}")
        if kind == "CreateEnumStmt":
            self_names.add(".".join(string_val(x) or "?" for x in body.get("typeName", [])))

        for ref_kind, name in self.objects_referenced_in(mask_sql(raw, keep_strings=False), self_names):
            if ref_kind == "table":
                msg = f"{name} 테이블이 아직 만들어지지 않았다(이 문장보다 뒤에 정의)"
                (rep.error if creation_time else rep.warn)("dependency_order", line, msg, object=name)
            elif ref_kind == "function":
                msg = f"{name}(…) 함수가 아직 만들어지지 않았다(이 문장보다 뒤에 정의)"
                (rep.error if creation_time else rep.warn)("dependency_order", line, msg, object=name)

    def objects_referenced_in(self, raw: str, self_names: set[str] | None = None) -> list[tuple[str, str]]:
        """raw SQL 에서 public./private. 로 한정된 테이블·함수 참조를 뽑는다.
        카탈로그(pg_catalog)와 auth 스키마는 대상이 아니다."""
        self_names = self_names or set()
        out: list[tuple[str, str]] = []
        seen: set[tuple[str, str]] = set()
        for m in re.finditer(r"\b(public|private)\.([a-zA-Z_][a-zA-Z0-9_]*)\s*(\()?", raw):
            schema, name, paren = m.group(1), m.group(2), m.group(3)
            key = f"{schema}.{name}"
            if key in self_names:
                continue
            if any(f.startswith(key + "(") for f in self.functions):
                continue                      # 이미 정의된 함수
            if self.table_owner.get(name) == schema:
                continue                      # 이미 정의된 테이블(뒤에 괄호가 와도 컬럼 목록일 수 있다)
            if key in self.types or name.endswith("_seq"):
                continue
            item = ("function", key) if paren else ("table", key)
            if item not in seen:
                seen.add(item)
                out.append(item)
        return out

    # -- INSERT/UPDATE 컬럼 -------------------------------------------------
    def check_insert_columns(self, rep: FileReport, body: dict, line: int):
        table = relation_name(body.get("relation"))
        cols = body.get("cols") or []
        if not cols or table not in self.tables:
            return
        known = self.tables[table]
        for c in cols:
            name = inline(c, "ResTarget").get("name")
            if name and name not in known:
                rep.error("column_unknown", line, f"INSERT {table}: 없는 컬럼 '{name}'")

    def check_update_columns(self, rep: FileReport, body: dict, line: int):
        table = relation_name(body.get("relation"))
        if table not in self.tables:
            return
        known = self.tables[table]
        for t in body.get("targetList", []):
            r = inline(t, "ResTarget")
            name = r.get("name")
            if name and name not in known:
                rep.error("column_unknown", line, f"UPDATE {table}: 없는 컬럼 '{name}'")

    # -- ON CONFLICT --------------------------------------------------------
    def check_on_conflict(self, rep: FileReport, body: dict, line: int):
        oc = inline(inline(body.get("onConflictClause"), "OnConflictClause"), "OnConflictClause")
        if not oc:
            return
        # pglast 는 'ONCONFLICT_NOTHING' 처럼 밑줄을 붙여 내보낸다
        action = str(oc.get("action", "")).replace("_", "").lower()
        if action not in ("onconflictnothing", "onconflictupdate"):
            return
        table = relation_name(body.get("relation"))
        infer = inline(oc.get("infer"), "InferClause")
        if not infer.get("indexElems"):
            return          # ON CONFLICT DO NOTHING (대상 없음) — 추론이 필요 없다
        cols = [inline(ie, "IndexElem").get("name") for ie in infer.get("indexElems", [])]
        cols = [c for c in cols if c]
        where = canon(infer.get("whereClause")) if infer.get("whereClause") else None
        self.on_conflict_checked += 1

        candidates = [i for i in self.unique_indexes if i["table"] == table]
        for cand in candidates:
            if cand["columns"] == cols and canon(cand["where"]) == where:
                return
        # 인덱스가 있지만 조건이 다르면 42P10
        same_cols = [c for c in candidates if c["columns"] == cols]
        if same_cols:
            rep.error("on_conflict_inference", line,
                      f"ON CONFLICT ({','.join(cols)}) on {table}: 조건이 인덱스 정의와 다르다(42P10 위험)",
                      index=same_cols[0]["index"])
        else:
            rep.error("on_conflict_inference", line,
                      f"ON CONFLICT ({','.join(cols)}) on {table}: 일치하는 고유 인덱스가 없다")

    # -- PL/pgSQL ----------------------------------------------------------
    def check_plpgsql(self, rep: FileReport, raw: str, line: int, idx: int):
        rep.plpgsql_bodies += 1
        text = raw
        # 파싱 전용 치환: libpg_query 의 PL/pgSQL 파서는 사용자 정의 enum 타입 변수를 알지 못해
        # "… is not a scalar variable" 로 멈춘다. 구조 검사만을 위해 public.task_status → text 로 바꾼다.
        parse_text = re.sub(r"\bprivate\.", "public.", text)
        parse_text = parse_text.replace("public.task_status", "text")
        try:
            try:
                tree = json.loads(parser.parse_plpgsql_json(text))
            except parser.ParseError:
                tree = json.loads(parser.parse_plpgsql_json(parse_text))
                rep.plpgsql_namespace_shim += 1
        except parser.ParseError as exc:
            rep.error("plpgsql_syntax", line, f"PL/pgSQL 파싱 실패: {exc}")
            return

        for expr in walk_kind(tree, "PLpgSQL_expr"):
            query = expr.get("query")
            mode = expr.get("parseMode")
            if not query:
                continue
            if mode == 0:
                rep.plpgsql_sql_stmts += 1
                try:
                    inner = json.loads(parser.parse_sql_json(query))
                except parser.ParseError as exc:
                    rep.error("plpgsql_sql_syntax", line, f"본문 SQL 파싱 실패: {exc} :: {query[:120]}")
                    continue
                for st in inner.get("stmts", []):
                    wrapper = st.get("stmt", {})
                    k = node_kind(wrapper)
                    b = node_body(wrapper)
                    for fc in walk_kind(b, "FuncCall"):
                        names = funcname_list(fc)
                        if len(names) == 2 and names[0] == "pg_catalog" and names[1].lower() in SQL_SPECIAL:
                            rep.error("sql_special_qualified", line,
                                      f"pg_catalog.{names[1]}() — SQL 특수 구문은 스키마 한정 불가 :: {query[:80]}")
                    self.check_expr_rules(rep, b, line, f"plpgsql: {query[:60]}")
                    if k == "InsertStmt":
                        self.check_insert_columns(rep, b, line)
                        self.check_on_conflict(rep, b, line)
                    if k == "UpdateStmt":
                        self.check_update_columns(rep, b, line)
            else:
                # 표현식 모드 — 문법 검사는 이미 PL/pgSQL 파서가 했다. 특수 구문만 본다.
                for m in re.finditer(r"\bpg_catalog\.([a-zA-Z_][a-zA-Z0-9_]*)", query):
                    if m.group(1).lower() in SQL_SPECIAL:
                        rep.error("sql_special_qualified", line,
                                  f"pg_catalog.{m.group(1)}() — SQL 특수 구문은 스키마 한정 불가")

    def check_sql_function_body(self, rep: FileReport, body: dict, line: int):
        src = function_sql_body(body)
        if not src:
            return
        rep.sql_function_bodies += 1
        try:
            inner = json.loads(parser.parse_sql_json(src))
        except parser.ParseError as exc:
            rep.warn("sql_body_syntax", line, f"SQL 함수 본문 파싱 불가(파라미터 표기 등): {exc}")
            return
        for st in inner.get("stmts", []):
            wrapper = st.get("stmt", {})
            k = node_kind(wrapper)
            b = node_body(wrapper)
            rep.sql_body_stmts += 1
            for fc in walk_kind(b, "FuncCall"):
                names = funcname_list(fc)
                if len(names) == 2 and names[0] == "pg_catalog" and names[1].lower() in SQL_SPECIAL:
                    rep.error("sql_special_qualified", line,
                              f"pg_catalog.{names[1]}() — SQL 특수 구문은 스키마 한정 불가")
            self.check_expr_rules(rep, b, line, f"sql function: {src[:60]}")
            if k == "InsertStmt":
                self.check_insert_columns(rep, b, line)
                self.check_on_conflict(rep, b, line)
            if k == "UpdateStmt":
                self.check_update_columns(rep, b, line)

    # -- 정규식 보조 검사(본문 텍스트 전체) ---------------------------------
    def check_regex(self, rep: FileReport, sql: str, sql_bytes: bytes):
        # 주석·문자열 리터럴은 공백으로 가린다(설명문에 적힌 예시를 위반으로 오인하지 않게). 길이 보존.
        sql = mask_sql(sql, keep_strings=False)

        # SQL 특수 구문
        for m in re.finditer(r"\bpg_catalog\.(nullif|coalesce|greatest|least|cast|extract|"
                             r"current_timestamp|current_date|current_time|current_user|"
                             r"session_user|current_role|current_catalog|current_schema|"
                             r"localtime|localtimestamp|substring|position|overlay|trim|treat)\s*\(",
                             sql):
            rep.error("sql_special_qualified", line_of(sql_bytes, m.start()),
                      f"pg_catalog.{m.group(1)}(…) — SQL 특수 구문은 스키마 한정 금지")

        # min/max 에 uuid 컬럼
        for m in re.finditer(r"\b(min|max)\s*\(\s*(?:[a-z_]+\.)?(user_id|\w*_uuid)\s*\)", sql):
            rep.error("uuid_aggregate", line_of(sql_bytes, m.start()),
                      f"{m.group(1)}({m.group(2)}) — uuid 에는 {m.group(1)} 집계가 없다")

        # replace() 에 정규식 플래그를 넣는 오용(4인자) — 파싱되지 않는 plpgsql 표현식도 잡는다
        for m in re.finditer(r"\b(?:pg_catalog\.)?replace\s*\([^()]*'\[\[:space:\]\]'", sql):
            rep.error("replace_arity", line_of(sql_bytes, m.start()),
                      "replace(…, '[[:space:]]+', …, 'g') — replace 는 3인자만 받는다. regexp_replace() 를 쓴다")

        # "char" 카탈로그 컬럼을 ::text 없이 || 로 연결
        for m in re.finditer(r"\b(" + "|".join(sorted(CHAR_COLUMNS)) + r")\s*\|\|", sql):
            rep.error("char_concat", line_of(sql_bytes, m.start()),
                      f'"char" 컬럼 {m.group(1)} 를 ::text 없이 || 로 연결했다')

        # todo/doing
        for m in re.finditer(r"'(todo|doing)'", sql):
            rep.warn("enum_todo", line_of(sql_bytes, m.start()),
                     f"'{m.group(1)}' 문자열 — task_status enum 에는 없는 값이다(테스트에서 거부 확인용이면 정상)")


# ---------------------------------------------------------------------------
# AST helpers
# ---------------------------------------------------------------------------
def relation_name(rel: Any) -> str:
    rv = inline(rel, "RangeVar")
    return rv.get("relname", "?")


def maybe_schema(rel: Any) -> str | None:
    rv = inline(rel, "RangeVar")
    return rv.get("schemaname")


def function_signature(body: dict) -> str:
    parts = [string_val(x) or "?" for x in body.get("funcname", [])]
    name = ".".join(parts)
    args = []
    for p in body.get("parameters", []):
        fp = p.get("FunctionParameter", {})
        args.append(type_name_text(fp.get("argType")))
    return f"{name}({','.join(args)})"


def object_with_args(obj: dict) -> str | None:
    body = obj.get("ObjectWithArgs", {})
    parts = [string_val(x) or "?" for x in body.get("objname", [])]
    if not parts:
        return None
    args = [type_name_text(a) for a in body.get("objargs", [])]
    return f"{'.'.join(parts)}({','.join(args)})"


def type_name_text(t: Any) -> str:
    if not isinstance(t, dict):
        return "?"
    tn = t.get("TypeName", {})
    names = [string_val(n) or "?" for n in tn.get("names", [])]
    base = names[-1] if names else "?"
    # 축약형
    mapping = {
        "int4": "integer", "int8": "bigint", "int2": "smallint",
        "varchar": "character varying", "bool": "boolean",
        "timestamptz": "timestamp with time zone", "timestamp": "timestamp without time zone",
    }
    return mapping.get(base, base)


def function_language(body: dict) -> str:
    for opt in body.get("options", []):
        d = opt.get("DefElem", {})
        if d.get("defname") == "language":
            return (string_val(d.get("arg")) or "").lower()
    return ""


def function_sql_body(body: dict) -> str | None:
    """`language sql` 함수의 AS 문자열(본문). 여러 조각이면 마지막 것을 쓴다."""
    parts: list[str] = []
    for opt in body.get("options", []):
        d = opt.get("DefElem", {})
        if d.get("defname") == "as":
            arg = d.get("arg")
            v = string_val(arg)
            if v is not None:
                parts.append(v)
            elif node_kind(arg) == "List":
                for it in arg["List"].get("items", []):
                    sv = string_val(it)
                    if sv is not None:
                        parts.append(sv)
    return parts[-1] if parts else None


def is_plpgsql(body: dict) -> bool:
    for opt in body.get("options", []):
        d = opt.get("DefElem", {})
        if d.get("defname") == "language":
            return (string_val(d.get("arg")) or "").lower() == "plpgsql"
    return False


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+")
    ap.add_argument("--json", dest="json_path", default=None)
    args = ap.parse_args(argv)

    checker = Checker()
    reports = []
    # 1패스: 정의 수집(파일 순서대로) — 참조 검사는 파일 내 순서를 기준으로 한다
    for path in args.files:
        reports.append(checker.parse_file(path))

    total_errors = sum(len(r.errors) for r in reports)
    total_warns = sum(len(r.warnings) for r in reports)

    print(f"PostgreSQL 문법 버전: {parser.get_postgresql_version()}")
    for r in reports:
        print(f"\n== {r.path}")
        print(f"   문장 {r.statements}개 / PLpgSQL 본문 {r.plpgsql_bodies}개 / 본문 내 SQL {r.plpgsql_sql_stmts}개")
        if r.sql_function_bodies:
            print(f"   SQL 함수 본문 {r.sql_function_bodies}개 / 본문 내 SQL {r.sql_body_stmts}개")
        if r.plpgsql_namespace_shim:
            print(f"   (참고) private. 스키마 한정을 public. 으로 치환해 파싱한 본문 {r.plpgsql_namespace_shim}개"
                  f" — libpg_query 의 비-public 스키마 표현식 한계, 원문 SQL 은 그대로다")
        if r.counts:
            print("   문장 종류: " + ", ".join(f"{k}={v}" for k, v in sorted(r.counts.items())))
        print(f"   ERROR {len(r.errors)} / WARN {len(r.warnings)}")
        for e in r.errors[:40]:
            print(f"   [ERROR] L{e['line']:<5} {e['check']}: {e['message']}")
        for w in r.warnings[:40]:
            print(f"   [WARN ] L{w['line']:<5} {w['check']}: {w['message']}")
        if len(r.errors) > 40:
            print(f"   … ERROR {len(r.errors) - 40}건 더 있음(JSON 참고)")
        if len(r.warnings) > 40:
            print(f"   … WARN {len(r.warnings) - 40}건 더 있음(JSON 참고)")

    print(f"\nON CONFLICT 추론 대상 검사: {checker.on_conflict_checked}곳")
    print(f"총계: ERROR {total_errors} / WARN {total_warns}")

    if args.json_path:
        out = {
            "postgresql_grammar": parser.get_postgresql_version(),
            "files": [
                {
                    "path": r.path,
                    "statements": r.statements,
                    "plpgsql_bodies": r.plpgsql_bodies,
                    "plpgsql_namespace_shim": r.plpgsql_namespace_shim,
                    "plpgsql_sql_statements": r.plpgsql_sql_stmts,
                    "sql_function_bodies": r.sql_function_bodies,
                    "sql_function_statements": r.sql_body_stmts,
                    "statement_kinds": r.counts,
                    "errors": r.errors,
                    "warnings": r.warnings,
                }
                for r in reports
            ],
            "on_conflict_targets_checked": checker.on_conflict_checked,
            "total_errors": total_errors,
            "total_warnings": total_warns,
            "catalog": {
                "tables": {k: sorted(v) for k, v in checker.tables.items()},
                "unique_indexes": checker.unique_indexes,
                "functions": sorted(checker.functions),
                "enums": checker.enum_values,
            },
        }
        with open(args.json_path, "w", encoding="utf-8") as fh:
            json.dump(out, fh, ensure_ascii=False, indent=2)
        print(f"JSON: {args.json_path}")

    return 0 if total_errors == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
