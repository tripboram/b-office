#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
04 증분 마이그레이션 SQL 생성기 — G6 (N4: 이관 vs 사용자 수정 동시성 보호)

`02_rpc.sql` 의 `public.import_local_backup` 정의를 **그대로 가져와** 필요한 부분만 바꾼다.
(전체 재설치가 아니라 CREATE OR REPLACE 만 하는 증분 마이그레이션이며, 나머지 규칙은 02 와 같다.)

생성물
  1) supabase/04_v12_import_concurrency_protection.sql
  2) supabase/04_v12_import_concurrency_protection_rollback.sql
     — 02 의 원래 정의를 **바이트 그대로** 복원한다(드리프트 없음).

사용법
  python3 supabase/tools/build_04_sql.py            # 생성/갱신
  python3 supabase/tools/build_04_sql.py --check    # 파일이 02 와 어긋나면 종료코드 1
"""
from __future__ import annotations

import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
SUPABASE = ROOT / "supabase"
SRC = SUPABASE / "02_rpc.sql"
OUT = SUPABASE / "04_v12_import_concurrency_protection.sql"
OUT_RB = SUPABASE / "04_v12_import_concurrency_protection_rollback.sql"

START = "-- -----------------------------------------------------------------------------\n-- 1-8) import_local_backup"
END_MARK = "grant execute on function public.import_local_backup(text, jsonb) to authenticated;"


def extract_block(text: str) -> str:
    i = text.index(START)
    j = text.index(END_MARK, i) + len(END_MARK)
    return text[i:j]


def rep(text: str, old: str, new: str) -> str:
    n = text.count(old)
    if n != 1:
        raise SystemExit(f"ANCHOR MISMATCH ({n}) in import block:\n{old[:200]}")
    return text.replace(old, new)


def transformed_import(block: str) -> str:
    b = block

    # ---- 제목·설명 주석
    b = rep(b, "-- 1-8) import_local_backup — localStorage 백업 이관 (11.4 / TASK A·B 재설계)",
            "-- 1-8) import_local_backup — localStorage 백업 이관 (11.4 / TASK A·B 재설계 + G6 동시성 보호)")

    b = rep(b, """--   공통 보호 규칙(그대로 유지)""",
            """--   G6 — 이관과 사용자 수정의 동시성 보호 (04 증분 마이그레이션에서 추가)
--     ⑩ payload 의 업무 항목에 `expected_version`(승인·미리보기 당시 version, 신규는 0)이 오면,
--        행을 FOR UPDATE 로 잠근 뒤 **현재 version 과 원자적으로 대조**한다.
--        · 다르면 쓰지 않는다(보존). summary.conflicts 에 legacy_id·expected_version·server_version 을 남긴다.
--        · 대표는 충돌 검토에서 [승인한 값 유지] / [서버 값 사용] 을 직접 고른다(자동 덮어쓰기 금지).
--     ⑪ 설정도 payload.setting_versions {key: version} 로 같은 검증을 한다(private.import_setting_guarded).
--     ⑫ version 이 오지 않는 기존 payload 는 02 와 똑같이 동작한다(하위 호환).
--
--   공통 보호 규칙(그대로 유지)""")

    # ---- 선언부
    b = rep(b, """  v_set_wr     integer := 0;
  v_set_prot   integer := 0;
  v_set_same   integer := 0;""",
            """  v_set_wr     integer := 0;
  v_set_prot   integer := 0;
  v_set_same   integer := 0;
  v_set_pairs  jsonb := '[]'::jsonb;   -- (key, value) 목록 — 설정을 한 번에 검증·적용한다
  v_set        jsonb;
  v_set_exp    integer;               -- 승인 당시 설정 version(없으면 null)
  v_set_cur    integer;               -- 현재 서버 version
  v_exp        integer;               -- 승인 당시 업무 version(없으면 null)
  v_ex_version integer;               -- 현재 서버 업무 version
  v_conf_ver   integer := 0;          -- version 불일치로 쓰지 않은 항목 수
  v_conf_json  jsonb := '[]'::jsonb;  -- 그 항목들의 근거(legacy_id/key·양쪽 version)""")

    # ---- 설정 (3)(4)(5) → 한 번에 검증·적용
    old_settings = """  -- (3) 설정: 모션
  if p_payload ? 'motion' then
    if pg_catalog.jsonb_typeof(p_payload -> 'motion') <> 'boolean' then
      raise exception 'invalid_payload: motion 은 boolean' using errcode = '22023';
    end if;
    v_set_status := private.import_setting(
      v_owner, 'ui.motion',
      pg_catalog.jsonb_build_object('enabled', (p_payload -> 'motion')::boolean));
    if v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
    elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
    else v_set_wr := v_set_wr + 1;
    end if;
  end if;

  -- (4) 설정: 작업실 링크 2개(빈 문자열도 보존)
  if p_payload ? 'links' then
    if pg_catalog.jsonb_typeof(p_payload -> 'links') <> 'object' then
      raise exception 'invalid_payload: links 는 object' using errcode = '22023';
    end if;
    foreach v_key in array array['chatgpt', 'hixfield'] loop
      if p_payload -> 'links' ? v_key then
        v_set_status := private.import_setting(
          v_owner, 'links.' || v_key,
          pg_catalog.jsonb_build_object('url', coalesce(p_payload -> 'links' ->> v_key, '')));
        if v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
        elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
        else v_set_wr := v_set_wr + 1;
        end if;
      end if;
    end loop;
  end if;

  -- (5) 설정: 파트별 메모 7개(빈 문자열도 행을 만든다 — \"메모 없음\"과 \"아직 안 열었음\" 구분)
  if p_payload ? 'memos' then
    if pg_catalog.jsonb_typeof(p_payload -> 'memos') <> 'object' then
      raise exception 'invalid_payload: memos 는 object' using errcode = '22023';
    end if;
    foreach v_part in array v_parts loop
      if p_payload -> 'memos' ? v_part then
        v_set_status := private.import_setting(
          v_owner, 'memo.' || v_part,
          pg_catalog.jsonb_build_object('text', coalesce(p_payload -> 'memos' ->> v_part, '')));
        if v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
        elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
        else v_set_wr := v_set_wr + 1;
        end if;
      end if;
    end loop;
  end if;"""

    new_settings = """  -- (3) 설정(모션·링크·메모) — 승인 당시 version 이 오면 원자적으로 대조한다(G6 ⑪)
  --     · setting_versions[key] 가 있으면 현재 version 과 같을 때만 쓴다(다르면 conflict — 보존)
  --     · user_edited 보호·값이 같으면 쓰지 않음은 02 와 그대로다
  if p_payload ? 'motion' then
    if pg_catalog.jsonb_typeof(p_payload -> 'motion') <> 'boolean' then
      raise exception 'invalid_payload: motion 은 boolean' using errcode = '22023';
    end if;
    v_set_pairs := v_set_pairs || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('key', 'ui.motion',
        'value', pg_catalog.jsonb_build_object('enabled', (p_payload -> 'motion')::boolean)));
  end if;

  -- (4) 작업실 링크 2개(빈 문자열도 보존)
  if p_payload ? 'links' then
    if pg_catalog.jsonb_typeof(p_payload -> 'links') <> 'object' then
      raise exception 'invalid_payload: links 는 object' using errcode = '22023';
    end if;
    foreach v_key in array array['chatgpt', 'hixfield'] loop
      if p_payload -> 'links' ? v_key then
        v_set_pairs := v_set_pairs || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('key', 'links.' || v_key,
            'value', pg_catalog.jsonb_build_object('url', coalesce(p_payload -> 'links' ->> v_key, ''))));
      end if;
    end loop;
  end if;

  -- (5) 파트별 메모 7개(빈 문자열도 행을 만든다 — \"메모 없음\"과 \"아직 안 열었음\" 구분)
  if p_payload ? 'memos' then
    if pg_catalog.jsonb_typeof(p_payload -> 'memos') <> 'object' then
      raise exception 'invalid_payload: memos 는 object' using errcode = '22023';
    end if;
    foreach v_part in array v_parts loop
      if p_payload -> 'memos' ? v_part then
        v_set_pairs := v_set_pairs || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('key', 'memo.' || v_part,
            'value', pg_catalog.jsonb_build_object('text', coalesce(p_payload -> 'memos' ->> v_part, ''))));
      end if;
    end loop;
  end if;

  -- (5-b) 모은 설정을 하나씩 검증·적용
  if p_payload ? 'setting_versions'
     and pg_catalog.jsonb_typeof(p_payload -> 'setting_versions') <> 'object' then
    raise exception 'invalid_payload: setting_versions 는 object' using errcode = '22023';
  end if;

  for v_set in
    select e.value from pg_catalog.jsonb_array_elements(v_set_pairs) as e(value)
  loop
    v_key     := v_set ->> 'key';
    v_set_exp := null;

    if p_payload ? 'setting_versions' and p_payload -> 'setting_versions' ? v_key then
      begin
        v_set_exp := ((p_payload -> 'setting_versions') ->> v_key)::integer;
      exception when others then
        raise exception 'invalid_payload: setting_versions[%] 는 정수', v_key using errcode = '22023';
      end;
      if v_set_exp < 1 then
        raise exception 'invalid_payload: setting_versions[%] 는 1 이상', v_key using errcode = '22023';
      end if;
    end if;

    select g.status, g.server_version into v_set_status, v_set_cur
      from private.import_setting_guarded(v_owner, v_key, v_set -> 'value', v_set_exp) as g;

    if v_set_status = 'conflict' then
      v_conf_ver  := v_conf_ver + 1;
      v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('type', 'setting', 'key', v_key,
          'expected_version', v_set_exp, 'server_version', v_set_cur));
    elsif v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
    elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
    else v_set_wr := v_set_wr + 1;
    end if;
  end loop;"""

    b = rep(b, old_settings, new_settings)

    # ---- 업무 조회에 version 추가
    b = rep(b, """      select t.id, t.source, t.deleted_at, t.user_edited, t.part_id, t.title, t.detail,
             t.status, t.due_date, t.metadata
        into v_ex_id, v_ex_source, v_ex_deleted, v_ex_edited, v_ex_part, v_ex_title,
             v_ex_detail, v_ex_status, v_ex_due, v_ex_meta""",
            """      select t.id, t.source, t.deleted_at, t.user_edited, t.part_id, t.title, t.detail,
             t.status, t.due_date, t.metadata, t.version
        into v_ex_id, v_ex_source, v_ex_deleted, v_ex_edited, v_ex_part, v_ex_title,
             v_ex_detail, v_ex_status, v_ex_due, v_ex_meta, v_ex_version""")

    # ---- expected_version 해석
    b = rep(b, """      -- 기존 metadata 중 "내용" 부분 — 추적 키(migration_batch·first_migration_batch)는 비교에서 뺀다.
      v_ex_meta_b := v_ex_meta - 'migration_batch' - 'first_migration_batch';""",
            """      -- 기존 metadata 중 "내용" 부분 — 추적 키(migration_batch·first_migration_batch)는 비교에서 뺀다.
      v_ex_meta_b := v_ex_meta - 'migration_batch' - 'first_migration_batch';

      -- 승인(미리보기) 당시 version — 없으면 02 와 똑같이 동작한다(하위 호환).
      v_exp := null;
      if v_item ? 'expected_version' and nullif(v_item ->> 'expected_version', '') is not null then
        begin
          v_exp := (v_item ->> 'expected_version')::integer;
        exception when others then
          raise exception 'invalid_task[%]: expected_version 은 정수', v_tasks_in using errcode = '22023';
        end;
        if v_exp < 0 then
          raise exception 'invalid_task[%]: expected_version 은 0 이상(0 = 미리보기에 없던 신규)', v_tasks_in using errcode = '22023';
        end if;
      end if;""")

    # ---- version 불일치 분기
    b = rep(b, """      elsif v_ex_deleted is not null then
        -- (6-b) 대표가 지운 항목: 배치가 되살리지 않는다. 복원은 restore_task(사람)로만.
        v_deleted := v_deleted + 1;

      elsif v_ex_edited or v_ex_source <> 'migration' then""",
            """      elsif v_ex_deleted is not null then
        -- (6-b) 대표가 지운 항목: 배치가 되살리지 않는다. 복원은 restore_task(사람)로만.
        v_deleted := v_deleted + 1;

      elsif v_exp is not null and v_ex_version is distinct from v_exp then
        -- (6-b2) ★ G6 — 승인(미리보기) 뒤 서버 version 이 바뀌었다.
        --        덮어쓰지 않고 그대로 보존한 뒤, 근거와 함께 충돌로 돌려준다(대표가 다시 검토).
        v_conf_ver  := v_conf_ver + 1;
        v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('type', 'task', 'legacy_id', v_legacy, 'id', v_ex_id,
            'expected_version', v_exp, 'server_version', v_ex_version));

      elsif v_ex_edited or v_ex_source <> 'migration' then""")

    # ---- 요약: 재실행 응답에도 같은 키를 둔다(모양 고정)
    b = rep(b, """      'part_changed',      0,
      'conflict',          0,""",
            """      'part_changed',      0,
      'conflict',          0,
      'version_conflict',  0,
      'conflicts',         '[]'::jsonb,""")

    b = rep(b, """    'part_changed',       v_part_chg,
    'conflict',           v_conflict,""",
            """    'part_changed',       v_part_chg,
    'conflict',           v_conflict,
    'version_conflict',   v_conf_ver,
    'conflicts',          v_conf_json,""")

    # ---- 함수 주석
    b = rep(b, """  'localStorage 백업 1배치 이관(사람). 장부 선점→해시 확인→적용 순서(부분 반영 0). 같은 batch 재실행은 replay_count 만 올리고 쓰기 0, 내용이 같으면 version 증가 0. user_edited/삭제 보호.';""",
            """  'localStorage 백업 1배치 이관(사람). 장부 선점→해시 확인→적용 순서(부분 반영 0). 같은 batch 재실행은 replay_count 만 올리고 쓰기 0, 내용이 같으면 version 증가 0. user_edited/삭제 보호. G6 — expected_version/setting_versions 로 승인 뒤 서버 변경을 원자적으로 대조하고, 불일치는 덮지 않고 conflicts 로 돌려준다.';""")

    return b


HELPER = """-- -----------------------------------------------------------------------------
-- G6-1) private.import_setting_guarded — 설정 1건을 version 검증과 함께 쓴다
--      · p_expected_version 이 오면 지금 version 과 같을 때만 쓴다(다르면 conflict, 행은 그대로)
--      · user_edited(대표가 직접 쓴 값)는 덮지 않는다 (02 private.import_setting 과 같은 규칙)
--      · 값이 같으면 UPDATE 하지 않는다(version 증가 금지)
--      반환: status(inserted/updated/unchanged/protected/conflict) + server_version
-- -----------------------------------------------------------------------------
create or replace function private.import_setting_guarded(
  p_owner            uuid,
  p_key              text,
  p_value            jsonb,
  p_expected_version integer,
  out status         text,
  out server_version integer
) returns record
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row public.settings;
begin
  if p_owner is null or p_key is null or p_value is null
     or pg_catalog.jsonb_typeof(p_value) <> 'object' then
    raise exception 'invalid_argument' using errcode = '22023';
  end if;

  -- 행 잠금: 이관과 사용자 수정(upsert_setting)이 같은 설정에 동시에 닿으면 여기서 직렬화된다.
  select * into v_row
    from public.settings s
   where s.owner_id = p_owner
     and s.key = p_key
   for update;

  if v_row.id is null then
    insert into public.settings (owner_id, key, value, user_edited, user_modified_at)
    values (p_owner, p_key, p_value, false, null)
    returning * into v_row;

    status := 'inserted';
    server_version := v_row.version;
    return;
  end if;

  server_version := v_row.version;

  if p_expected_version is not null and v_row.version <> p_expected_version then
    status := 'conflict';       -- 승인 뒤 서버가 바뀜 — 쓰지 않는다
    return;
  end if;

  if v_row.user_edited then
    status := 'protected';
    return;
  end if;

  if v_row.value = p_value then
    status := 'unchanged';
    return;
  end if;

  update public.settings s
     set value            = p_value,
         user_edited      = false,
         user_modified_at = null
   where s.id = v_row.id
  returning * into v_row;

  status := 'updated';
  server_version := v_row.version;
  return;
end;
$$;

comment on function private.import_setting_guarded(uuid,text,jsonb,integer) is
  '이관 배치용 설정 쓰기(G6). p_expected_version 이 오면 현재 version 과 원자적으로 대조하고, 불일치는 conflict 로 보존한다. user_edited 보호·같은 값 미기록은 02 private.import_setting 과 같다.';

revoke all on function private.import_setting_guarded(uuid, text, jsonb, integer)
  from public, anon, authenticated, service_role;

"""

SELF_CHECK = """
-- =============================================================================
-- G6-3) 적용 결과 자기점검 — 정의·권한이 기대와 다르면 즉시 실패한다
-- =============================================================================
do $$
declare
  v_bad text;
begin
  if pg_catalog.to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') is null then
    raise exception 'g6_self_check: private.import_setting_guarded 정의 누락' using errcode = 'P0001';
  end if;

  if pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') is null then
    raise exception 'g6_self_check: public.import_local_backup 정의 누락' using errcode = 'P0001';
  end if;

  if not pg_catalog.has_function_privilege('authenticated', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'g6_self_check: authenticated 가 import_local_backup 을 실행할 수 없음' using errcode = 'P0001';
  end if;

  if pg_catalog.has_function_privilege('anon', 'public.import_local_backup(text,jsonb)', 'execute')
     or pg_catalog.has_function_privilege('service_role', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'g6_self_check: anon/service_role 이 import_local_backup 을 실행할 수 있음(금지)' using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(x.sig, ', ') into v_bad
    from (values ('private.import_setting_guarded(uuid,text,jsonb,integer)'),
                 ('private.import_setting(uuid,text,jsonb)'),
                 ('private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)')) as x(sig)
   where pg_catalog.has_function_privilege('authenticated', x.sig, 'execute')
      or pg_catalog.has_function_privilege('anon', x.sig, 'execute');
  if v_bad is not null then
    raise exception 'g6_self_check: private 헬퍼가 클라이언트에 노출됨 → %', v_bad using errcode = 'P0001';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_proc p
     where p.oid = pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)')
       and p.prosecdef
       and exists (select 1 from pg_catalog.unnest(p.proconfig) as c(cfg) where c.cfg = 'search_path=""')
  ) then
    raise exception 'g6_self_check: import_local_backup 의 definer/search_path 설정이 바뀜' using errcode = 'P0001';
  end if;

  raise notice 'g6_self_check: ok — 04 증분 마이그레이션 적용됨(설정/업무 이관 version 대조, 충돌 보존)';
end $$;
"""

HEADER = """-- =============================================================================
-- B. Office V1.2 — 04. 이관 동시성 보호 (G6 / N4) — **증분 마이그레이션**
--
--   대상: 이미 01_schema.sql · 02_rpc.sql 이 적용된 스테이징(b-office-staging)
--   원칙
--     · 01~03 을 다시 실행하지 않는다. 이 파일만 추가로 실행한다.
--     · 테이블·데이터를 바꾸지 않는다(신규 컬럼·마이그레이션 없음).
--     · 함수 정의만 CREATE OR REPLACE 하고, 되돌리기는 04_..._rollback.sql 로 한다.
--     · 운영 프로젝트·운영 데이터에는 CTO 검수와 CEO 승인 전 실행하지 않는다.
--
--   고치는 것
--     N4 — 사용자가 업무를 고치는 동안 이관(import_local_backup)이 같은 행에 닿을 때
--          ① 이관이 사용자의 최신 수정을 조용히 덮어쓰던 경로
--          ② 그 반대로 사용자의 수정이 version 불일치(40001 → HTTP 500)로 실패했는데
--             앱이 그것을 '일시 장애'로 보고 재시도하던 경로
--        → 승인(미리보기) 당시 version 을 payload 에 실어 보내고, 서버는 행을 FOR UPDATE 로 잠근 뒤
--          현재 version 과 대조한다. 다르면 **쓰지 않고 보존**하고 conflicts 로 돌려준다.
--          앱은 그 항목을 '충돌 검토'로 띄우고, 대표가 [승인한 값 유지]/[서버 값 사용]을 고른다.
--
--   payload 확장(없으면 02 와 동일하게 동작 — 하위 호환)
--     tasks[].expected_version       integer (선택)  승인 당시 업무 version — 0 은 "미리보기에 행이 없던 신규"
--                                   (0 인데 서버에 이미 행이 있으면 다른 기기가 먼저 만든 것 → 충돌로 보존)
--     setting_versions               object  (선택)  { "memo.CHIEF": 3, ... } 승인 당시 설정 version
--
--   반환 요약에 추가되는 키
--     version_conflict   integer  version 불일치로 쓰지 않은 항목 수
--     conflicts          array    [{type, legacy_id|key, id, expected_version, server_version}]
--
--   실행 순서
--     1) 대표/CTO: 스테이징 SQL 편집기에서 이 파일 전체 실행
--     2) 앱(index.html)은 04 적용 전에도 02 규칙으로 동작한다(보내는 필드만 무시된다)
--     3) 문제가 생기면 04_v12_import_concurrency_protection_rollback.sql 실행
-- =============================================================================

"""


def build() -> tuple[str, str]:
    src = SRC.read_text(encoding="utf-8")
    block = extract_block(src)
    new_import = transformed_import(block)

    out = HEADER + HELPER + "-- =============================================================================\n" \
        "-- G6-2) public.import_local_backup — 02 정의 + version 대조(위 주석 ⑩~⑫)\n" \
        "-- =============================================================================\n" + new_import + "\n" + SELF_CHECK

    rb_header = """-- =============================================================================
-- B. Office V1.2 — 04 롤백 (이관 동시성 보호 되돌리기)
--
--   04_v12_import_concurrency_protection.sql 을 적용하기 **전** 상태로 되돌린다.
--   · public.import_local_backup 을 02_rpc.sql 의 원래 정의로 되돌린다(아래 본문은 02 와 같다)
--   · 04 에서 추가한 private.import_setting_guarded 를 제거한다
--   · 테이블·데이터는 건드리지 않는다(04 가 만든 데이터가 없다)
--
--   실행 전 확인
--     · 앱(index.html)이 expected_version 을 보내도 02 정의는 그 필드를 무시한다(오류 없음)
--     · 적용 중 실패했다면 이 파일로 되돌린 뒤 04 적용 로그를 CTO 에게 그대로 전달한다
-- =============================================================================

drop function if exists private.import_setting_guarded(uuid, text, jsonb, integer);

"""
    rb = rb_header + "-- =============================================================================\n" \
        "-- public.import_local_backup — 02_rpc.sql 원문 복원 (02 와 같은 정의)\n" \
        "-- =============================================================================\n" + block + "\n"
    return out, rb


def main(argv: list[str]) -> int:
    out, rb = build()
    if "--check" in argv:
        ok = True
        for path, want in ((OUT, out), (OUT_RB, rb)):
            have = path.read_text(encoding="utf-8") if path.exists() else ""
            if have != want:
                print(f"DRIFT: {path.name} 가 02_rpc.sql 과 맞지 않습니다 — build_04_sql.py 를 다시 실행하세요")
                ok = False
        if ok:
            print("OK: 04 SQL 과 롤백 SQL 이 02_rpc.sql 과 일치합니다")
        return 0 if ok else 1

    OUT.write_text(out, encoding="utf-8")
    OUT_RB.write_text(rb, encoding="utf-8")
    print(f"wrote {OUT.name} ({len(out)} bytes) / {OUT_RB.name} ({len(rb)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
