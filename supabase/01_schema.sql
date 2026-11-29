-- =============================================================================
-- B. Office — V1.2 / 01_schema.sql
-- 대상 프로젝트: b-office-staging (Supabase, Northeast Asia (Seoul))
--                https://adqnpldmoqmzrvzjcwxl.supabase.co
-- 기준 문서   : docs/SUPABASE_DESIGN.md (2026-11-29, CTO TASK 01~05 재반영본)
--                docs/V1.2_MIGRATION_AND_TEST_PLAN.md
-- 작성        : CHIEF & COO Bella (dev 브랜치 전용, Pre-SQL 준비 단계)
--
-- 실행 순서   : 01_schema.sql  →  02_rpc.sql  →  03_verify_security_and_concurrency.sql
--               (순서 고정. 02 는 01 이 만든 함수·테이블을 쓰고, 03 은 02 가 만든 RPC 를 쓴다)
--
-- ★ 실행 금지  : Cel CTO 검수 전에는 b-office-staging에 이 파일을 실행하지 않는다.
-- ★ 범위      : 스키마·RLS·권한·트리거·헬퍼 함수만. RPC는 02_rpc.sql, 검증은 03_*.sql.
-- ★ 비용      : 무료 플랜(0원). 유료 기능·확장(pgvector, pgroonga, pg_cron) 없음.
-- ★ 데이터    : 이 파일은 실제 사용자 데이터를 넣지 않는다(설계상 기본값 3행만).
--
-- 이 파일이 만드는 것
--   1) private 스키마 · private.app_owners(소유자 허용목록) · private.migration_batches(이관 배치 장부)
--   2) 헬퍼 함수 6개 + 감사 로그 함수 1개
--   3) public.task_status enum ('open','in_progress','blocked','done','archived')
--      → todo/doing 은 존재하지 않는다. 상태값 정의는 이 enum 하나뿐이다.
--   4) 7개 테이블 tasks / projects / approvals / reports / knowledge / activity_logs / settings
--      (+ 사용자 편집 흔적 컬럼 tasks.user_edited·settings.user_edited — TASK 02)
--   5) 인덱스(부분 고유 인덱스 포함) · 트리거(task_guard 단일 / *_touch / 결재 전이 가드)
--   6) RLS 활성화 + 정책 25개(authenticated 소유자 전용, anon 정책 없음)
--   7) 권한: 도메인 테이블은 읽기 전용(A안) — 쓰기는 security definer RPC만
--   8) 기본 EXECUTE 권한 회수(ALTER DEFAULT PRIVILEGES)
--   9) 소유자 1명 등록 — **자동 등록하지 않는다.** 10절의 UUID 를 사람이 채워야 한다.
--
-- 의존성 순서 (TASK 01 — 이 순서를 지키지 않으면 생성 시점에 실패한다)
--   private.app_owners → private.is_owner/owner_id → private.migration_batches
--   → public.task_status → 트리거 함수 → 테이블·인덱스 → private.log_event
--     (log_event 는 public.activity_logs 와 그 부분 고유 인덱스 뒤에만 만들 수 있다)
--   → 트리거 → RLS 정책 → 권한 → 기본권한 → 시드 → 자기점검
--
-- SQL 표기 규칙 (TASK 01)
--   - NULLIF / COALESCE / GREATEST / LEAST / CAST / EXTRACT / CURRENT_TIMESTAMP 같은
--     **SQL 특수 구문은 절대 스키마 한정(pg_catalog.xxx)으로 쓰지 않는다.**
--     pg_proc 에 없는 문법이라 "function pg_catalog.nullif(...) does not exist" 로 실패한다.
--   - 일반 함수(count, now, char_length, string_agg 등)만 pg_catalog. 로 한정한다.
--   - min(uuid)/max(uuid) 같은 **존재하지 않는 집계**를 쓰지 않는다. uuid 정렬이 필요하면
--     ORDER BY ... LIMIT 1 로 값을 고른다(private.owner_id()).
--
-- 재실행 안전성
--   - create ... if not exists / create or replace / drop policy if exists / do 블록 가드로
--     1차 적용 후 재실행해도 오류 없이 지나간다.
--   - 단, 이미 다른 모양으로 만들어진 테이블을 자동으로 고치지는 않는다(무단 변경 금지).
--     모양이 기대와 다른지는 03_verify_security_and_concurrency.sql 1절이 컬럼 단위로 검사한다.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. 실행 전 확인 — Supabase 프로젝트에서만 실행되도록 fail-fast
-- -----------------------------------------------------------------------------
do $$
declare
  v_missing text;
begin
  select pg_catalog.string_agg(t.r, ', ' order by t.r)
    into v_missing
    from pg_catalog.unnest(array['anon', 'authenticated', 'service_role']) as t(r)
   where pg_catalog.to_regrole(t.r) is null;

  if v_missing is not null then
    raise exception 'missing_role: % — Supabase 프로젝트의 SQL Editor에서 실행해야 합니다.', v_missing
      using errcode = 'P0001';
  end if;

  if pg_catalog.to_regnamespace('auth') is null then
    raise exception 'missing_schema: auth — Supabase Auth 스키마가 없습니다.' using errcode = 'P0001';
  end if;

  if pg_catalog.to_regprocedure('auth.uid()') is null then
    raise exception 'missing_function: auth.uid() — Supabase Auth 스키마가 없습니다.' using errcode = 'P0001';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 1. private 스키마
--    도메인 7개 테이블과 분리된 내부 스키마. 테이블 권한은 누구에게도 주지 않는다.
-- -----------------------------------------------------------------------------
create schema if not exists private;

revoke all on schema private from public;
revoke all on schema private from anon;
revoke create on schema private from public, anon, authenticated;

-- authenticated 에게 USAGE 만 준다(테이블 권한 아님).
--   이유: RLS 정책식이 private.is_owner() 를 호출한다. PostgreSQL 은 스키마 안의 함수를
--   호출하려면 그 스키마의 USAGE 가 필요하다. USAGE 가 없으면 정책 평가 시
--   "permission denied for schema private" 로 조회 자체가 실패한다.
--   → USAGE 만 부여하고, 테이블 권한·함수 실행권은 필요한 것만 따로 준다(TASK 04).
--     (이 한 줄을 빠뜨리면 RLS 정책 평가가 permission denied 로 실패한다 — 12절 자기점검이 확인한다.)
grant usage on schema private to authenticated;

comment on schema private is
  'B. Office 내부 헬퍼(소유자 허용목록·호출자 검증·patch 해석·감사 로그·이관 장부). 테이블 권한 없음.';

-- -----------------------------------------------------------------------------
-- 2. 소유자 허용목록 · 이관 배치 장부
--    공개 가입을 막아도 운영 실수로 계정이 생길 수 있으므로, "대표 1명"만 통과시킨다.
-- -----------------------------------------------------------------------------
create table if not exists private.app_owners (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  note       text,
  created_at timestamptz not null default pg_catalog.now()
);

comment on table private.app_owners is
  'B. Office 단일 소유자 허용목록. 행이 정확히 1개일 때만 private.owner_id() 가 값을 돌려준다.';

revoke all on table private.app_owners from public, anon, authenticated, service_role;
alter table private.app_owners enable row level security;

-- 2-2) 이관 배치 장부 (TASK 02) — 같은 batch_id + 다른 payload_hash 를 안전하게 거부하기 위한 기록.
--      "이미 적용한 배치를 다른 내용으로 다시 보내는" 사고를 막는다. 클라이언트 권한 없음.
create table if not exists private.migration_batches (
  owner_id       uuid not null references auth.users (id) on delete cascade,
  batch_id       text not null check (pg_catalog.char_length(batch_id) between 1 and 80),
  payload_hash   text not null,
  schema_version text,
  tasks_in       integer not null default 0,
  inserted       integer not null default 0,
  updated        integer not null default 0,
  protected      integer not null default 0,
  skipped        integer not null default 0,
  restored       integer not null default 0,
  replay_count   integer not null default 0,
  first_applied_at timestamptz not null default pg_catalog.now(),
  last_seen_at   timestamptz not null default pg_catalog.now(),
  primary key (owner_id, batch_id)
);

comment on table private.migration_batches is
  '이관 배치 장부(이력의 정본). batch_id 마다 payload_hash 를 남겨 같은 배치 ID 로 다른 내용이 오면 적용하지 않고 거부한다(11.4). 행은 import_local_backup 이 도메인 데이터를 만지기 **전에** insert ... on conflict do nothing 으로 선점하며, 1행을 얻은 호출만 적용 책임을 진다.';

comment on column private.migration_batches.replay_count is
  '같은 batch_id + 같은 payload_hash 로 다시 호출된 횟수(재실행 횟수). 최초 적용은 0 이고, 재실행 1회마다 1씩 증가한다. 재실행은 tasks·settings 에 아무것도 쓰지 않는다(멱등).';

comment on column private.migration_batches.payload_hash is
  'payload 전체의 md5(text). 같은 batch_id 인데 이 값이 다르면 import_local_backup 이 P0001 로 거부하고 아무것도 쓰지 않는다.';

comment on column private.migration_batches.skipped is
  '이 배치에서 대표가 삭제해 둔 항목이라 되살리지 않고 건너뛴 수(deleted_at 보호).';

revoke all on table private.migration_batches from public, anon, authenticated, service_role;
alter table private.migration_batches enable row level security;

-- -----------------------------------------------------------------------------
-- 3. 헬퍼 함수 — 호출자 판별·소유자 확인
--    모두 security definer + set search_path = '' + 스키마 명시 참조.
--    실행 권한은 필요한 역할에만 준다(public 기본 전체 허용 회수).
-- -----------------------------------------------------------------------------

-- 3-1) 호출자의 역할(role) — JWT claim 우선, 없으면 세션의 role GUC
--      PostgREST 는 요청마다 SET LOCAL ROLE 을 하므로 두 신호가 같은 값을 가리킨다.
--      (새 키 체계 sb_publishable_/sb_secret_ 에서도 role GUC 로 판별할 수 있게 하는 보강)
create or replace function private.caller_role()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
           nullif(pg_catalog.current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
           nullif(pg_catalog.current_setting('role', true), ''),
           ''
         );
$$;

comment on function private.caller_role() is
  '호출자 역할 판별(JWT claim 우선, 없으면 role GUC). NULLIF 는 SQL 문법이라 스키마 한정하지 않는다.';

revoke all on function private.caller_role() from public, anon, authenticated, service_role;

-- 3-2) "대표인가" — 허용목록에 있는 사용자인가
create or replace function private.is_owner()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from private.app_owners o
     where o.user_id = (select auth.uid())
  );
$$;

comment on function private.is_owner() is
  'RLS 정책과 사람용 RPC 가 공통으로 쓰는 소유자 확인. auth.uid() 가 허용목록에 있어야 true.';

revoke all on function private.is_owner() from public, anon, service_role;
grant execute on function private.is_owner() to authenticated;

-- 3-3) 단일 소유자 ID — 허용목록이 정확히 1행일 때만 통과(기계 호출은 auth.uid() 가 없다)
--      ★ min(uuid) 는 PostgreSQL 에 존재하지 않는 집계다(집계 min/max 는 int·text·timestamptz 등만).
--        그래서 값은 ORDER BY 로 하나를 고르고, 행 수는 따로 센다(결정적).
create or replace function private.owner_id()
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_n  integer;
  v_id uuid;
begin
  select pg_catalog.count(*) into v_n from private.app_owners o;

  if v_n <> 1 then
    raise exception 'owner_not_unique: % (private.app_owners 는 정확히 1행이어야 합니다)', v_n
      using errcode = 'P0001';
  end if;

  select o.user_id
    into v_id
    from private.app_owners o
   order by o.created_at asc, o.user_id asc
   limit 1;

  if v_id is null then
    raise exception 'owner_not_found' using errcode = 'P0001';
  end if;

  return v_id;
end;
$$;

comment on function private.owner_id() is
  '기계(service_role) 호출용 단일 소유자 ID. 허용목록 1행일 때만, ORDER BY created_at, user_id 로 결정적으로 고른다.';

revoke all on function private.owner_id() from public, anon, authenticated, service_role;

-- 3-4) 사람(대표) 세션 전용 RPC 의 첫 줄
--      조건: auth.uid() 존재 + role='authenticated' + 허용목록에 존재
create or replace function private.assert_human_owner()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if (select auth.uid()) is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;

  if private.caller_role() <> 'authenticated' then
    raise exception 'human_session_required (role=%)', private.caller_role() using errcode = '42501';
  end if;

  if not private.is_owner() then
    raise exception 'not_owner' using errcode = '42501';
  end if;
end;
$$;

comment on function private.assert_human_owner() is
  '사람용 RPC 공통 첫 줄. 사람 세션(authenticated)이 아니면 42501 로 거부한다.';

revoke all on function private.assert_human_owner() from public, anon, authenticated, service_role;

-- 3-5) 기계(벨라) 전용 RPC 의 첫 줄 — V1.4 에서 Edge Function 이 service_role 로 호출한다
create or replace function private.assert_pickle_caller()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if private.caller_role() <> 'service_role' then
    raise exception 'service_role_required (role=%)', private.caller_role() using errcode = '42501';
  end if;
end;
$$;

comment on function private.assert_pickle_caller() is
  '벨라(기계)용 RPC 공통 첫 줄. service_role 세션이 아니면 42501 로 거부한다(사람 세션 호출 차단).'
  ' V1.2 에서는 기계용 RPC 자체가 비활성(EXECUTE 권한 없음)이고, 이 함수는 정의만 남긴다.';

-- 실행 권한은 누구에게도 주지 않는다. 기계용 RPC 가 security definer(소유자 postgres)로
-- 이 함수를 호출하므로 호출자 역할의 EXECUTE 권한은 필요 없다(V1.4 에서도 동일).
revoke all on function private.assert_pickle_caller() from public, anon, authenticated, service_role;

-- 3-6) patch 해석 도우미 — "키 없음 = 변경 없음", "키 있고 null = NULL 로 변경"
--      두 함수는 security definer RPC 본문에서만 쓰인다(호출자에게 실행권을 주지 않는다).
create or replace function private.patch_text(p_patch jsonb, p_key text, p_current text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
           when p_patch ? p_key then nullif(p_patch ->> p_key, '')
           else p_current
         end;
$$;

create or replace function private.patch_date(p_patch jsonb, p_key text, p_current date)
returns date
language sql
immutable
set search_path = ''
as $$
  select case
           when p_patch ? p_key then nullif(p_patch ->> p_key, '')::date
           else p_current
         end;
$$;

comment on function private.patch_text(jsonb, text, text) is
  'patch 키 생략/명시적 null 구분(텍스트). NULLIF 는 SQL 문법이라 pg_catalog 로 한정하지 않는다.';
comment on function private.patch_date(jsonb, text, date) is
  'patch 키 생략/명시적 null 구분(날짜). 빈 문자열은 NULL 로 해석한다.';

revoke all on function private.patch_text(jsonb, text, text) from public, anon, authenticated, service_role;
revoke all on function private.patch_date(jsonb, text, date) from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 4. 상태값 단일 정의 — public.task_status
--    앱·테이블·RPC·트리거·테스트가 모두 이 타입을 기준으로 한다.
--    todo/doing 은 존재하지 않는다(이전 초안 표기는 폐기).
-- -----------------------------------------------------------------------------
do $$
begin
  if not exists (
    select 1
      from pg_catalog.pg_type t
      join pg_catalog.pg_namespace n on n.oid = t.typnamespace
     where n.nspname = 'public'
       and t.typname = 'task_status'
  ) then
    create type public.task_status as enum ('open', 'in_progress', 'blocked', 'done', 'archived');
  end if;
end $$;

comment on type public.task_status is
  '업무 상태 단일 정의: open / in_progress / blocked / done / archived. todo·doing 은 쓰지 않는다.';

-- -----------------------------------------------------------------------------
-- 5. 트리거 함수 (테이블보다 먼저 만들어도 되는 것만 — 테이블을 참조하지 않는다)
-- -----------------------------------------------------------------------------

-- 5-1) 공통 touch — updated_at, version(단일 증가 경로)
create or replace function public.touch_row()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  new.updated_at := pg_catalog.now();
  new.version    := old.version + 1;
  return new;
end;
$$;

revoke all on function public.touch_row() from public, anon, authenticated, service_role;

-- 5-2) tasks 전용 가드 — version·updated_at·완료 시각·상태 전이를 한 곳에서 처리
--      tasks 에는 touch_row 를 걸지 않는다(두 트리거가 version 을 두 번 올린다).
create or replace function public.task_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_allowed boolean;
begin
  -- 바꿀 수 없는 값(소유자·생성 시각·이관 식별자)
  if new.owner_id is distinct from old.owner_id then
    raise exception 'owner_immutable' using errcode = '42501';
  end if;
  if new.created_at is distinct from old.created_at then
    raise exception 'created_immutable' using errcode = '42501';
  end if;
  if new.legacy_id is distinct from old.legacy_id then
    raise exception 'legacy_id_immutable' using errcode = '42501';
  end if;

  -- version·updated_at 증가의 유일한 경로
  new.version    := old.version + 1;
  new.updated_at := pg_catalog.now();

  if new.status is distinct from old.status then
    -- 5.2.1 허용 전이표(같은 상태로의 변경은 전이가 아니므로 이 분기에 오지 않는다)
    v_allowed := case old.status
                   when 'open'        then new.status in ('in_progress', 'blocked', 'done', 'archived')
                   when 'in_progress' then new.status in ('open', 'blocked', 'done', 'archived')
                   when 'blocked'     then new.status in ('open', 'in_progress', 'done', 'archived')
                   when 'done'        then new.status in ('open', 'in_progress', 'blocked', 'archived')
                   when 'archived'    then new.status in ('open', 'in_progress', 'blocked', 'done')
                 end;

    if v_allowed is not true then
      raise exception 'invalid_transition: % -> %', old.status, new.status using errcode = 'P0001';
    end if;

    if new.status = 'done' then
      new.completed_at := coalesce(new.completed_at, pg_catalog.now());
    else
      new.completed_at := null;
    end if;

    new.done_changed_at := pg_catalog.now();
  else
    -- 상태가 그대로면 완료 관련 시각은 바꿀 수 없다(요청값 무시)
    new.completed_at    := old.completed_at;
    new.done_changed_at := old.done_changed_at;
  end if;

  return new;
end;
$$;

comment on function public.task_guard() is
  'tasks 의 모든 수정 경로(직접 update·RPC·이관)에 걸리는 단일 가드. version 증가·완료 시각·전이표를 여기서만 처리한다.'
  ' user_edited 는 건드리지 않는다(이관이 스스로 사용자 편집으로 표시되지 않게).';

revoke all on function public.task_guard() from public, anon, authenticated, service_role;

-- 5-3) 결재 상태 전이 가드
create or replace function public.approval_transition_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_allowed boolean;
begin
  if new.status = old.status then
    return new;
  end if;

  v_allowed := case old.status
                 when 'pending'     then new.status in ('approved', 'rejected', 'expired', 'canceled')
                 when 'approved'    then new.status in ('executing', 'canceled', 'expired')
                 when 'executing'   then new.status in ('executed', 'failed', 'reconciling')
                 when 'reconciling' then new.status in ('executed', 'failed', 'approved')
                 when 'failed'      then new.status in ('approved', 'canceled')
                 else false
               end;

  if v_allowed is not true then
    raise exception 'invalid_transition: % -> %', old.status, new.status using errcode = 'P0001';
  end if;

  if old.status = 'pending' and new.status in ('approved', 'rejected') then
    new.decided_at := coalesce(new.decided_at, pg_catalog.now());
  end if;

  return new;
end;
$$;

comment on function public.approval_transition_guard() is
  '결재 상태 전이표(5.4) 강제. executing 은 "실행 중", reconciling 은 "외부 결과 미확인"으로 둘 다 실행 완료가 아니다.';

revoke all on function public.approval_transition_guard() from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 6. 테이블 (참조 순서: projects → tasks → approvals → reports → knowledge → activity_logs → settings)
-- -----------------------------------------------------------------------------

-- 6-1) projects — 합동 프로젝트 (V1.3 보드용, V1.2 에서는 비워 둔다)
create table if not exists public.projects (
  id          uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  code        text not null check (pg_catalog.char_length(code) between 1 and 40),
  name        text not null check (pg_catalog.char_length(name) between 1 and 200),
  description text,
  status      text not null default 'planned'
              check (status in ('planned', 'active', 'paused', 'done', 'archived')),
  lead_part   text check (lead_part in ('CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB')),
  start_date  date,
  target_date date,
  metadata    jsonb not null default '{}'::jsonb,
  version     integer not null default 1,
  created_at  timestamptz not null default pg_catalog.now(),
  updated_at  timestamptz not null default pg_catalog.now(),
  deleted_at  timestamptz
);

create unique index if not exists projects_owner_code_uidx
  on public.projects (owner_id, code) where deleted_at is null;

-- 6-2) tasks — 업무·할 일
create table if not exists public.tasks (
  id              uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users (id) on delete cascade,
  legacy_id       text,
  project_id      uuid references public.projects (id) on delete set null,
  part_id         text not null
                  check (part_id in ('CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB')),
  title           text not null check (pg_catalog.char_length(title) between 1 and 500),
  detail          text,
  status          public.task_status not null default 'open',
  priority        smallint not null default 2 check (priority between 1 and 3),
  assignee        text not null default 'pickle'
                  check (assignee in ('ceo', 'pickle', 'gpt', 'unassigned')),
  due_date        date,
  completed_at    timestamptz,
  done_changed_at timestamptz,
  source          text not null default 'web'
                  check (source in ('web', 'pickle', 'gpt', 'migration')),
  idempotency_key text,
  user_edited     boolean not null default false,
  user_modified_at timestamptz,
  metadata        jsonb not null default '{}'::jsonb,
  version         integer not null default 1,
  created_at      timestamptz not null default pg_catalog.now(),
  updated_at      timestamptz not null default pg_catalog.now(),
  deleted_at      timestamptz
);

comment on table public.tasks is
  '업무·할 일. status 는 public.task_status 하나만 쓴다. version·완료 시각은 task_guard 트리거만 갱신한다.';
comment on column public.tasks.legacy_id is
  '기존 localStorage 항목 ID(예: chief-0). 이관 멱등키. 한 번 정해지면 바꿀 수 없다.';
comment on column public.tasks.done_changed_at is
  '완료 상태가 마지막으로 바뀐 시각(완료·취소 모두). 기존 데이터에는 시각이 없어 이관 시 NULL 이다.';
comment on column public.tasks.user_edited is
  '대표가 앱에서 직접 수정/삭제한 흔적(TASK 02). update_task·delete_task·restore_task 만 true 로 세운다. '
  '이관 배치는 이 값이 true 인 행을 절대 덮어쓰지 않는다(source 만으로 판단하지 않는다).';
comment on column public.tasks.user_modified_at is
  'user_edited 를 마지막으로 세운 시각. 충돌 안내·이관 보호 판단의 근거.';

-- 이관 멱등성의 핵심: deleted_at 조건을 넣지 않는다.
--   소프트 삭제된 행과 같은 legacy_id 를 재이관할 때 "새 행"을 만들지 않기 위해서다.
--   (복원 여부는 배치가 결정하지 않는다. 삭제된 행은 건너뛰고, 복원은 대표가 restore_task 로 한다 — TASK 02)
create unique index if not exists tasks_owner_legacy_uidx
  on public.tasks (owner_id, legacy_id) where legacy_id is not null;

create unique index if not exists tasks_owner_idem_uidx
  on public.tasks (owner_id, idempotency_key) where idempotency_key is not null;

create index if not exists tasks_owner_part_status_idx
  on public.tasks (owner_id, part_id, status) where deleted_at is null;

create index if not exists tasks_project_idx
  on public.tasks (project_id) where deleted_at is null;

create index if not exists tasks_owner_due_idx
  on public.tasks (owner_id, due_date) where deleted_at is null and due_date is not null;

-- 이관 보호 판단을 빠르게 하기 위한 보조 인덱스(배치가 매 항목마다 source·user_edited 를 본다)
create index if not exists tasks_owner_legacy_live_idx
  on public.tasks (owner_id, legacy_id) where legacy_id is not null and deleted_at is null;

-- 6-3) approvals — 대표 결재
create table if not exists public.approvals (
  id                   uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id             uuid not null default auth.uid() references auth.users (id) on delete cascade,
  task_id              uuid references public.tasks (id) on delete set null,
  project_id           uuid references public.projects (id) on delete set null,
  title                text not null check (pg_catalog.char_length(title) between 1 and 200),
  summary              text,
  request_body         jsonb not null default '{}'::jsonb,
  risk_level           text not null default 'low' check (risk_level in ('low', 'medium', 'high')),
  requested_by         text not null check (requested_by in ('ceo', 'pickle', 'gpt')),
  status               text not null default 'pending'
                       check (status in ('pending', 'approved', 'rejected', 'expired',
                                         'executing', 'reconciling', 'executed', 'failed', 'canceled')),
  decided_at           timestamptz,
  decided_note         text,
  expires_at           timestamptz,
  execution_key        text,
  execution_started_at timestamptz,
  execution_result     jsonb,
  idempotency_key      text,
  version              integer not null default 1,
  created_at           timestamptz not null default pg_catalog.now(),
  updated_at           timestamptz not null default pg_catalog.now()
);

comment on table public.approvals is
  '대표 결재. 승인은 사람 세션(decide_approval)만 한다. 선점·실행 기록 RPC(claim_approval·complete_approval)는 V1.2 에서 비활성이다(V1.4).';
comment on column public.approvals.execution_key is
  '실행 1회성 키(선점 시 발급, 전역 unique). 같은 키 재호출은 재실행이 아니라 상태 조회다.';
comment on column public.approvals.execution_started_at is
  '선점 시각. 15분 초과 시 reconcile_stale_executions 가 reconciling 으로 옮긴다(V1.4).';

create unique index if not exists approvals_owner_idem_uidx
  on public.approvals (owner_id, idempotency_key) where idempotency_key is not null;

create unique index if not exists approvals_execution_key_uidx
  on public.approvals (execution_key) where execution_key is not null;

create index if not exists approvals_owner_status_idx
  on public.approvals (owner_id, status, created_at desc);

-- 6-4) reports — 업무 보고
create table if not exists public.reports (
  id           uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id     uuid not null default auth.uid() references auth.users (id) on delete cascade,
  kind         text not null
               check (kind in ('daily_brief', 'weekly', 'task_report', 'execution_result', 'audit')),
  title        text not null check (pg_catalog.char_length(title) between 1 and 200),
  body_md      text not null,
  period_start date,
  period_end   date,
  task_id      uuid references public.tasks (id) on delete set null,
  project_id   uuid references public.projects (id) on delete set null,
  source       text not null check (source in ('pickle', 'gpt', 'ceo', 'system')),
  published_at timestamptz not null default pg_catalog.now(),
  metadata     jsonb not null default '{}'::jsonb,
  version      integer not null default 1,
  created_at   timestamptz not null default pg_catalog.now(),
  updated_at   timestamptz not null default pg_catalog.now(),
  deleted_at   timestamptz
);

create index if not exists reports_owner_kind_pub_idx
  on public.reports (owner_id, kind, published_at desc);

-- 6-5) knowledge — 장기 기억·업무 지식
create table if not exists public.knowledge (
  id               uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  topic            text not null check (pg_catalog.char_length(topic) between 1 and 80),
  title            text not null check (pg_catalog.char_length(title) between 1 and 200),
  body_md          text not null,
  tags             text[] not null default '{}',
  source           text not null check (source in ('pickle', 'gpt', 'ceo')),
  confidence       text not null default 'confirmed'
                   check (confidence in ('confirmed', 'probable', 'unverified')),
  pinned           boolean not null default false,
  last_verified_at timestamptz,
  search           tsvector generated always as (
                     pg_catalog.to_tsvector('simple',
                       coalesce(title, '') || ' ' || coalesce(body_md, ''))
                   ) stored,
  version          integer not null default 1,
  created_at       timestamptz not null default pg_catalog.now(),
  updated_at       timestamptz not null default pg_catalog.now(),
  deleted_at       timestamptz
);

create index if not exists knowledge_search_idx
  on public.knowledge using gin (search);

create index if not exists knowledge_owner_topic_idx
  on public.knowledge (owner_id, topic) where deleted_at is null;

-- 6-6) activity_logs — 실행·변경 이력(추가 전용)
create table if not exists public.activity_logs (
  id              bigint generated always as identity primary key,
  owner_id        uuid not null default auth.uid() references auth.users (id) on delete cascade,
  actor           text not null check (actor in ('ceo', 'pickle', 'gpt', 'system')),
  action          text not null check (pg_catalog.char_length(action) between 1 and 60),
  entity_type     text not null
                  check (entity_type in ('task', 'project', 'approval', 'report', 'knowledge', 'settings')),
  entity_id       text,
  before          jsonb,
  after           jsonb,
  idempotency_key text,
  request_id      text,
  channel         text check (channel in ('web', 'pickle', 'api')),
  token_id        text,
  created_at      timestamptz not null default pg_catalog.now()
);

comment on table public.activity_logs is
  '추가 전용 감사 로그. 클라이언트(authenticated/anon)는 select 만 가능하고 insert/update/delete 권한이 없다. 기록은 security definer RPC 만 만든다.';

create unique index if not exists activity_logs_idem_uidx
  on public.activity_logs (owner_id, idempotency_key, action) where idempotency_key is not null;

create index if not exists activity_logs_owner_created_idx
  on public.activity_logs (owner_id, created_at desc);

create index if not exists activity_logs_entity_idx
  on public.activity_logs (owner_id, entity_type, entity_id);

-- 6-7) settings — 사용자 설정 (시크릿 저장 금지)
create table if not exists public.settings (
  id         uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id   uuid not null default auth.uid() references auth.users (id) on delete cascade,
  key        text not null check (pg_catalog.char_length(key) between 1 and 80),
  value      jsonb not null default '{}'::jsonb,
  user_edited      boolean not null default false,
  user_modified_at timestamptz,
  version    integer not null default 1,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint settings_owner_key_uniq unique (owner_id, key)
);

comment on table public.settings is
  '사용자 설정 key-value. ui.motion / links.* / memo.<PART> / migration.state / pickle.enabled. 시크릿(키·토큰)은 저장하지 않는다.';
comment on column public.settings.user_edited is
  '대표가 upsert_setting 으로 직접 쓴 흔적(TASK 02). 이 값이 true 인 설정은 이관 배치가 덮어쓰지 않는다'
  '(모션·링크·메모를 나중에 바꿔 두었는데 re-import 가 되돌리는 사고 방지).';

-- 6-8) 트리거
drop trigger if exists projects_touch on public.projects;
create trigger projects_touch
  before update on public.projects
  for each row execute function public.touch_row();

drop trigger if exists tasks_guard on public.tasks;
create trigger tasks_guard
  before update on public.tasks
  for each row execute function public.task_guard();

drop trigger if exists approvals_transition on public.approvals;
create trigger approvals_transition
  before update of status on public.approvals
  for each row execute function public.approval_transition_guard();

drop trigger if exists approvals_touch on public.approvals;
create trigger approvals_touch
  before update on public.approvals
  for each row execute function public.touch_row();

drop trigger if exists reports_touch on public.reports;
create trigger reports_touch
  before update on public.reports
  for each row execute function public.touch_row();

drop trigger if exists knowledge_touch on public.knowledge;
create trigger knowledge_touch
  before update on public.knowledge
  for each row execute function public.touch_row();

drop trigger if exists settings_touch on public.settings;
create trigger settings_touch
  before update on public.settings
  for each row execute function public.touch_row();

-- -----------------------------------------------------------------------------
-- 6-9) 감사 로그 기록 — 서버 측 RPC 만 쓰는 유일한 쓰기 경로
--      ★ 의존성(TASK 01): public.activity_logs 테이블과 activity_logs_idem_uidx 인덱스가
--        만들어진 뒤에 정의한다. 앞에서 정의하면 생성 시점에 "relation does not exist" 로 실패한다.
--      같은 (owner, idempotency_key, action) 재기록은 조용히 무시한다(재시도 안전).
-- -----------------------------------------------------------------------------
create or replace function private.log_event(
  p_owner           uuid,
  p_actor           text,
  p_action          text,
  p_entity_type     text,
  p_entity_id       text,
  p_before          jsonb,
  p_after           jsonb,
  p_idempotency_key text,
  p_request_id      text,
  p_channel         text,
  p_token_id        text
) returns bigint
language sql
security definer
set search_path = ''
as $$
  insert into public.activity_logs (
    owner_id, actor, action, entity_type, entity_id,
    before, after, idempotency_key, request_id, channel, token_id
  ) values (
    p_owner, p_actor, p_action, p_entity_type, p_entity_id,
    p_before, p_after, p_idempotency_key, p_request_id, p_channel, p_token_id
  )
  on conflict (owner_id, idempotency_key, action) where idempotency_key is not null
  do nothing
  returning id;
$$;

comment on function private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text) is
  'activity_logs 추가 전용 기록. 클라이언트는 이 테이블에 직접 쓸 수 없고 RPC 만 이 함수를 쓴다.';

revoke all on function private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)
  from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 7. RLS — 행 단위 격리 (anon 정책 없음 = 비로그인 0행/권한 오류)
--    정책은 2차 방어선이다. 1차 방어선은 8절의 권한 회수(도메인 테이블 읽기 전용)다.
--    정책 25개 = tasks·projects·approvals·reports·knowledge·settings 각 4 + activity_logs 1.
-- -----------------------------------------------------------------------------
alter table public.tasks         enable row level security;
alter table public.projects      enable row level security;
alter table public.approvals     enable row level security;
alter table public.reports       enable row level security;
alter table public.knowledge     enable row level security;
alter table public.activity_logs enable row level security;
alter table public.settings      enable row level security;

-- tasks
drop policy if exists tasks_select_owner on public.tasks;
create policy tasks_select_owner on public.tasks
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists tasks_insert_owner on public.tasks;
create policy tasks_insert_owner on public.tasks
  for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists tasks_update_owner on public.tasks;
create policy tasks_update_owner on public.tasks
  for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists tasks_delete_owner on public.tasks;
create policy tasks_delete_owner on public.tasks
  for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- projects
drop policy if exists projects_select_owner on public.projects;
create policy projects_select_owner on public.projects
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists projects_insert_owner on public.projects;
create policy projects_insert_owner on public.projects
  for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists projects_update_owner on public.projects;
create policy projects_update_owner on public.projects
  for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists projects_delete_owner on public.projects;
create policy projects_delete_owner on public.projects
  for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- approvals
drop policy if exists approvals_select_owner on public.approvals;
create policy approvals_select_owner on public.approvals
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists approvals_insert_owner on public.approvals;
create policy approvals_insert_owner on public.approvals
  for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists approvals_update_owner on public.approvals;
create policy approvals_update_owner on public.approvals
  for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists approvals_delete_owner on public.approvals;
create policy approvals_delete_owner on public.approvals
  for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- reports
drop policy if exists reports_select_owner on public.reports;
create policy reports_select_owner on public.reports
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists reports_insert_owner on public.reports;
create policy reports_insert_owner on public.reports
  for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists reports_update_owner on public.reports;
create policy reports_update_owner on public.reports
  for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists reports_delete_owner on public.reports;
create policy reports_delete_owner on public.reports
  for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- knowledge
drop policy if exists knowledge_select_owner on public.knowledge;
create policy knowledge_select_owner on public.knowledge
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists knowledge_insert_owner on public.knowledge;
create policy knowledge_insert_owner on public.knowledge
  for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists knowledge_update_owner on public.knowledge;
create policy knowledge_update_owner on public.knowledge
  for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists knowledge_delete_owner on public.knowledge;
create policy knowledge_delete_owner on public.knowledge
  for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- settings
drop policy if exists settings_select_owner on public.settings;
create policy settings_select_owner on public.settings
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists settings_insert_owner on public.settings;
create policy settings_insert_owner on public.settings
  for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists settings_update_owner on public.settings;
create policy settings_update_owner on public.settings
  for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

drop policy if exists settings_delete_owner on public.settings;
create policy settings_delete_owner on public.settings
  for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- activity_logs — select 만. insert/update/delete 정책은 만들지 않는다(감사 로그의 가치는 "누가 쓸 수 있는가"에 달려 있다).
drop policy if exists logs_select_owner on public.activity_logs;
create policy logs_select_owner on public.activity_logs
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- -----------------------------------------------------------------------------
-- 8. 권한 — 도메인 테이블은 읽기 전용(A안). 쓰기는 security definer RPC 02_rpc.sql 만.
-- -----------------------------------------------------------------------------
revoke all on public.tasks, public.projects, public.approvals, public.reports,
              public.knowledge, public.settings, public.activity_logs
  from anon;

revoke all on public.tasks, public.projects, public.approvals, public.reports,
              public.knowledge, public.settings, public.activity_logs
  from public;

grant select on public.tasks, public.projects, public.approvals, public.reports,
                public.knowledge, public.settings, public.activity_logs
  to authenticated;

revoke insert, update, delete, truncate, references, trigger
  on public.tasks, public.projects, public.approvals, public.reports,
     public.knowledge, public.settings, public.activity_logs
  from authenticated, anon;

-- activity_logs 는 select 외 전부 회수(위 문장에 포함되어 있지만 의도를 드러내 한 번 더)
revoke insert, update, delete, truncate on public.activity_logs from authenticated, anon;

-- identity 시퀀스도 클라이언트가 직접 쓸 이유가 없다(기록은 definer 함수가 만든다)
revoke all on sequence public.activity_logs_id_seq from anon, authenticated;

-- -----------------------------------------------------------------------------
-- 9. 기본 권한 회수 — 앞으로 만들어지는 함수에 EXECUTE 가 PUBLIC 에 자동으로 붙지 않게 한다
--    (이 설정이 없으면 새 함수마다 실수로 전체 공개될 수 있다)
-- -----------------------------------------------------------------------------
alter default privileges for role postgres in schema public  revoke execute on functions from public;
alter default privileges for role postgres in schema private revoke execute on functions from public;

-- 새 테이블·시퀀스도 기본값으로 전체 공개하지 않는다(필요한 것은 명시적으로 grant).
alter default privileges for role postgres in schema public revoke all on tables    from anon;
alter default privileges for role postgres in schema public revoke all on sequences from anon;
alter default privileges for role postgres in schema public revoke all on tables    from authenticated;
alter default privileges for role postgres in schema public revoke all on sequences from authenticated;

-- -----------------------------------------------------------------------------
-- 10. 소유자 1명 등록 — ★ 자동 등록하지 않는다 (TASK 04)
--
--   이전 초안은 "auth.users 가 정확히 1행이면 그 계정을 소유자로 자동 등록"했다.
--   그 방식은 ① 가입 설정이 꺼져 있다는 사실을 SQL 이 확인하지 못하고,
--              ② 운영 실수로 생긴 다른 계정 하나를 조용히 대표로 승격시키며,
--              ③ 나중에 두 번째 계정이 생기면 아무도 모르게 권한이 넓어진다.
--
--   그래서 **사람이 UUID 를 직접 적어 넣는 방식**으로 바꿨다.
--     - 아래 c_owner 가 자리표시자(<CEO_TEST_USER_UUID>)면 아무것도 하지 않고 멈춘다.
--       (dev 브랜치에는 자리표시자만 둔다 — 실제 UUID 는 실행 직전에 SQL Editor 안에서만 채운다)
--     - 형식이 UUID 가 아니거나 auth.users 에 없으면 멈춘다.
--     - 허용목록에 다른 사람이 이미 있으면 멈춘다(조용히 바꾸지 않는다).
--   멈추면 이 파일 전체가 롤백되므로 "절반만 적용된 상태"가 남지 않는다.
--
--   사전 조건(대표가 이미 끝낸 것): Authentication → Providers → Email 의
--   "Allow new users to sign up" = OFF, 그리고 Users → Add user 로 대표 계정 1개 생성.
-- -----------------------------------------------------------------------------
do $$
declare
  -- ★ dev 브랜치에서는 자리표시자 그대로 둔다(실제 UUID 를 GitHub 에 커밋하지 않는다).
  --   실행 직전에 SQL Editor 안에서만 이 값을 바꾼다 — docs/CEO_STAGING_SQL_GUIDE.md 2절.
  c_owner text := '<CEO_TEST_USER_UUID>';   -- ← 실행할 때만 대표 계정 UUID 로 바꾼다
  v_owner uuid;
  v_registered uuid;
  v_users integer;
  v_confirmed timestamptz;
begin
  if c_owner is null or c_owner = ''
     or c_owner = '<CEO_TEST_USER_UUID>'          -- 아직 안 바꿈(이 파일의 배포 기본값)
     or c_owner = '@@CEO_OWNER_UUID@@' then       -- 이전 표기 자리표시자
    raise exception 'owner_uuid_required: 이 파일 10절의 c_owner 에 대표 계정 UUID 를 넣으세요. 자동 등록하지 않습니다.'
      using errcode = 'P0001';
  end if;

  if c_owner !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'owner_uuid_invalid: c_owner 가 UUID 형식이 아닙니다(%).', c_owner using errcode = 'P0001';
  end if;

  v_owner := c_owner::uuid;

  select pg_catalog.count(*) into v_users from auth.users;

  if not exists (select 1 from auth.users u where u.id = v_owner) then
    raise exception 'owner_uuid_not_found: auth.users 에 % 가 없습니다. Authentication > Users 에서 대표 계정을 먼저 만드세요.',
      c_owner using errcode = 'P0001';
  end if;

  select o.user_id into v_registered from private.app_owners o limit 1;

  if v_registered is not null and v_registered <> v_owner then
    raise exception 'owner_mismatch: 이미 등록된 소유자(%)와 지정한 UUID(%)가 다릅니다. 자동으로 바꾸지 않습니다.',
      v_registered, c_owner using errcode = 'P0001';
  end if;

  insert into private.app_owners (user_id, note)
  values (v_owner, 'explicit CEO uuid (01_schema.sql 10절)')
  on conflict (user_id) do nothing;

  -- 이메일 확인 상태 — "Confirm email" 이 켜져 있으면 미확인 계정은 로그인할 수 없다.
  --   여기서는 막지 않고 알린다(스키마 적용 자체는 유효하다). 로그인 실패의 원인을 바로 알 수 있게 한다.
  select u.email_confirmed_at into v_confirmed from auth.users u where u.id = v_owner;
  if v_confirmed is null then
    raise notice 'app_owners 주의: % 의 email_confirmed_at 이 NULL 입니다. Authentication > Providers > Email 의 "Confirm email" 이 ON 이면 이 계정은 로그인할 수 없습니다. CEO_STAGING_SQL_GUIDE 2절 3) 을 확인하세요.',
      v_owner;
  end if;

  raise notice 'app_owners: ok — owner=%, auth.users 전체 %행', v_owner, v_users;

  if v_users > 1 then
    raise notice 'app_owners 주의: auth.users 가 %행입니다. 허용목록에 없는 계정은 RLS·RPC 모두에서 0행/42501 입니다. 불필요한 계정은 지우세요.', v_users;
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 11. 기본 설정 시드 3행 (업무 데이터 아님 — 앱 상태 기본값)
--     user_edited = false 로 만든다(이관 배치가 처음 한 번은 값을 채울 수 있게).
-- -----------------------------------------------------------------------------
do $$
declare
  v_owner uuid;
begin
  v_owner := private.owner_id();

  insert into public.settings (owner_id, key, value) values
    (v_owner, 'ui.motion',       '{"enabled": true}'::jsonb),
    (v_owner, 'migration.state', '{"state": "not_started"}'::jsonb),
    (v_owner, 'pickle.enabled',  '{"enabled": false}'::jsonb)
  on conflict (owner_id, key) do nothing;

  raise notice 'settings seed: ok (3 rows)';
end $$;

-- -----------------------------------------------------------------------------
-- 12. 적용 결과 자기점검 (TASK 05) — 기대값과 다르면 여기서 바로 드러난다
--     · B. Office 객체만 이름으로 지정해 검사한다(Supabase 내부 테이블·함수와 섞이지 않게).
--     · 개수만 세지 않고 객체별 이름·명령·역할·정책식을 확인한다.
--     · 이 블록이 실패하면 파일 전체가 롤백된다(부분 적용 방지).
-- -----------------------------------------------------------------------------
do $$
declare
  v_tables   integer;
  v_missing  text;
  v_policy   integer;
  v_pol_bad  text;
  v_pol_detail text;
  v_trigger  integer;
  v_trig_bad text;
  v_secdrf   integer;
  v_badpath  text;
  v_grant_bad text;
  v_cols     text;
begin
  -- (1) 7개 테이블
  select pg_catalog.count(*) into v_tables
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relkind = 'r'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings');

  if v_tables <> 7 then
    raise exception 'self_check: tables=% (기대 7)', v_tables using errcode = 'P0001';
  end if;

  -- (2) TASK 02 컬럼 — tasks·settings 의 user_edited / user_modified_at
  select pg_catalog.string_agg(e.tbl || '.' || e.col, ', ')
    into v_cols
    from (values
      ('tasks', 'user_edited'), ('tasks', 'user_modified_at'), ('tasks', 'done_changed_at'),
      ('settings', 'user_edited'), ('settings', 'user_modified_at')
    ) as e(tbl, col)
   where not exists (
     select 1
       from pg_catalog.pg_attribute a
       join pg_catalog.pg_class c on c.oid = a.attrelid
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public' and c.relname = e.tbl
        and a.attname = e.col and a.attnum > 0 and not a.attisdropped
   );

  if v_cols is not null then
    raise exception 'self_check: 누락 컬럼 %', v_cols using errcode = 'P0001';
  end if;

  -- (3) 정책 25개 — 이름·테이블·명령·역할·정책식까지 확인
  select pg_catalog.count(*) into v_policy
    from pg_catalog.pg_policy p
    join pg_catalog.pg_class c on c.oid = p.polrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings');

  if v_policy <> 25 then
    raise exception 'self_check: policies=% (기대 25)', v_policy using errcode = 'P0001';
  end if;

  -- 정책 이름·명령·역할·정책식이 기대와 다른 것을 모은다.
  -- ── V1.2 hotfix ①~③: 카탈로그를 이렇게 읽는 이유 ─────────────────────────────
  --  · pg_policy.polqual / polwithcheck 는 PostgreSQL 내부 노드 트리 문자열
  --    (예: {FUNCEXPR :funcid 1 :args ... })이다. 그 안에 'is_owner'·'owner_id' 같은
  --    SQL 글자는 없다(함수는 funcid 숫자로, 표현식은 노드 구조로만 남는다).
  --    → 반드시 pg_get_expr(polqual, polrelid) 로 SQL 식으로 되돌린 뒤 비교한다.
  --  · 명령(polcmd)마다 존재하는 절이 다르다. 없는 절을 요구하면 그 자체가 오류다.
  --      select ('r') = USING 만            (polwithcheck 는 NULL)
  --      insert ('a') = WITH CHECK 만       (polqual     는 NULL)
  --      update ('w') = USING + WITH CHECK  (둘 다)
  --      delete ('d') = USING 만            (polwithcheck 는 NULL)
  --  · pg_get_expr 출력에는 스키마 한정·괄호·서브쿼리 표기가 붙는다.
  --      실제 출력 예: (private.is_owner() AND (owner_id = (SELECT auth.uid() AS uid)))
  --    그래서 아래 정규화는 **표기 차이만** 지운다 —
  --      소문자화 → 따옴표 제거 → 스키마 한정(private.·auth.) 제거 → 공백 제거 →
  --      서브쿼리 'select' 제거 → 서브쿼리 컬럼 별칭 'asuid' 제거 → 괄호 제거.
  --    그 뒤 기대식과 **등호로 완전 일치**를 요구한다. 부분 일치(like)가 아니므로
  --    조건이 하나라도 늘거나 OR·NOT 이 끼면 반드시 실패한다.
  --      기대식 정규형: private.is_owner() and owner_id = (select auth.uid())
  --                                                          → is_ownerandowner_id=uid
  with expect(tbl, name, cmd, qual_n, chk_n) as (
    values
      ('tasks', 'tasks_select_owner', 'r', 'is_ownerandowner_id=uid', null),
      ('tasks', 'tasks_insert_owner', 'a', null, 'is_ownerandowner_id=uid'),
      ('tasks', 'tasks_update_owner', 'w', 'is_ownerandowner_id=uid', 'is_ownerandowner_id=uid'),
      ('tasks', 'tasks_delete_owner', 'd', 'is_ownerandowner_id=uid', null),
      ('projects', 'projects_select_owner', 'r', 'is_ownerandowner_id=uid', null),
      ('projects', 'projects_insert_owner', 'a', null, 'is_ownerandowner_id=uid'),
      ('projects', 'projects_update_owner', 'w', 'is_ownerandowner_id=uid', 'is_ownerandowner_id=uid'),
      ('projects', 'projects_delete_owner', 'd', 'is_ownerandowner_id=uid', null),
      ('approvals', 'approvals_select_owner', 'r', 'is_ownerandowner_id=uid', null),
      ('approvals', 'approvals_insert_owner', 'a', null, 'is_ownerandowner_id=uid'),
      ('approvals', 'approvals_update_owner', 'w', 'is_ownerandowner_id=uid', 'is_ownerandowner_id=uid'),
      ('approvals', 'approvals_delete_owner', 'd', 'is_ownerandowner_id=uid', null),
      ('reports', 'reports_select_owner', 'r', 'is_ownerandowner_id=uid', null),
      ('reports', 'reports_insert_owner', 'a', null, 'is_ownerandowner_id=uid'),
      ('reports', 'reports_update_owner', 'w', 'is_ownerandowner_id=uid', 'is_ownerandowner_id=uid'),
      ('reports', 'reports_delete_owner', 'd', 'is_ownerandowner_id=uid', null),
      ('knowledge', 'knowledge_select_owner', 'r', 'is_ownerandowner_id=uid', null),
      ('knowledge', 'knowledge_insert_owner', 'a', null, 'is_ownerandowner_id=uid'),
      ('knowledge', 'knowledge_update_owner', 'w', 'is_ownerandowner_id=uid', 'is_ownerandowner_id=uid'),
      ('knowledge', 'knowledge_delete_owner', 'd', 'is_ownerandowner_id=uid', null),
      ('settings', 'settings_select_owner', 'r', 'is_ownerandowner_id=uid', null),
      ('settings', 'settings_insert_owner', 'a', null, 'is_ownerandowner_id=uid'),
      ('settings', 'settings_update_owner', 'w', 'is_ownerandowner_id=uid', 'is_ownerandowner_id=uid'),
      ('settings', 'settings_delete_owner', 'd', 'is_ownerandowner_id=uid', null),
      ('activity_logs', 'logs_select_owner', 'r', 'is_ownerandowner_id=uid', null)
  ),
  actual as (
    select c.relname       as tbl,
           p.polname       as polname,
           p.polcmd::text  as cmd,
           p.polroles      as polroles,
           p.polpermissive as polpermissive,
           r.q             as qual_raw,
           r.k             as chk_raw,
           pg_catalog.regexp_replace(
             pg_catalog.replace(
               pg_catalog.replace(
                 pg_catalog.regexp_replace(
                   pg_catalog.regexp_replace(
                     pg_catalog.replace(
                       pg_catalog.regexp_replace(
                         pg_catalog.lower(coalesce(r.q, '')),
                         '["'' ]', '', 'g'),
                       'private.', ''),
                     'auth.', ''),
                   '[[:space:]]+', '', 'g'),
                 'select', ''),
               'asuid', ''),
             '[()]', '', 'g') as qual_n,
           pg_catalog.regexp_replace(
             pg_catalog.replace(
               pg_catalog.replace(
                 pg_catalog.regexp_replace(
                   pg_catalog.regexp_replace(
                     pg_catalog.replace(
                       pg_catalog.regexp_replace(
                         pg_catalog.lower(coalesce(r.k, '')),
                         '["'' ]', '', 'g'),
                       'private.', ''),
                     'auth.', ''),
                   '[[:space:]]+', '', 'g'),
                 'select', ''),
               'asuid', ''),
             '[()]', '', 'g') as chk_n
      from pg_catalog.pg_policy p
      join pg_catalog.pg_class c on c.oid = p.polrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      cross join lateral (
        select pg_catalog.pg_get_expr(p.polqual, p.polrelid)      as q,
               pg_catalog.pg_get_expr(p.polwithcheck, p.polrelid) as k
      ) r
     where n.nspname = 'public'
       and c.relname in ('tasks', 'projects', 'approvals', 'reports',
                         'knowledge', 'activity_logs', 'settings')
  ),
  bad as (
    select e.name            as name,
           a.cmd             as cmd,
           a.polroles::text  as roles,
           a.qual_raw        as qual_raw,
           a.chk_raw         as chk_raw,
           a.polname is null as missing
      from expect e
      left join actual a
             on a.tbl = e.tbl
            and a.polname = e.name
     where a.polname is null                                      -- 정책 자체가 없다
        or a.cmd is distinct from e.cmd                            -- 명령이 다르다
        or not (a.polroles = array['authenticated'::regrole::oid]) -- 대상 역할이 다르다
        or a.polpermissive is not true                             -- permissive 정책이 아니다
        or case e.cmd                                              -- 절과 정책식이 다르다
             when 'r' then a.chk_raw is not null or a.qual_n is distinct from e.qual_n
             when 'a' then a.qual_raw is not null or a.chk_n is distinct from e.chk_n
             when 'w' then a.qual_n is distinct from e.qual_n or a.chk_n is distinct from e.chk_n
             when 'd' then a.chk_raw is not null or a.qual_n is distinct from e.qual_n
           end
  )
  select pg_catalog.string_agg(b.name, ', ' order by b.name),
         pg_catalog.string_agg(distinct
           case when b.missing then '실제 정의 없음'
                else 'cmd=' || coalesce(b.cmd, '?') || ' roles=' || coalesce(b.roles, '∅')
                     || ' USING=' || coalesce(b.qual_raw, '∅')
                     || ' CHECK=' || coalesce(b.chk_raw, '∅')
           end, ' ‖ ')
    into v_pol_bad, v_pol_detail
    from bad b;

  if v_pol_bad is not null then
    raise exception 'self_check: 정책 정의 불일치 % — 실제 정의: %', v_pol_bad, v_pol_detail
      using errcode = 'P0001';
  end if;

  -- (4) 트리거 7개 활성
  select pg_catalog.count(*) into v_trigger
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and not t.tgisinternal
     and t.tgenabled <> 'D'
     and t.tgname in ('tasks_guard', 'projects_touch', 'approvals_transition',
                      'approvals_touch', 'reports_touch', 'knowledge_touch', 'settings_touch');

  if v_trigger <> 7 then
    raise exception 'self_check: triggers=% (기대 7)', v_trigger using errcode = 'P0001';
  end if;

  -- tasks 에 BEFORE UPDATE 트리거가 task_guard 하나뿐인지(version 이중 증가 방지)
  select pg_catalog.string_agg(t.tgname, ',' order by t.tgname)
    into v_trig_bad
    from pg_catalog.pg_trigger t
   where t.tgrelid = 'public.tasks'::regclass
     and not t.tgisinternal
     and (t.tgtype & 2) = 2
     and (t.tgtype & 16) = 16;

  if v_trig_bad is distinct from 'tasks_guard' then
    raise exception 'self_check: tasks BEFORE UPDATE 트리거가 % (기대 tasks_guard 하나)', v_trig_bad
      using errcode = 'P0001';
  end if;

  -- (5) definer 함수는 search_path 가 빈 값으로 고정 (B. Office 함수만 이름으로 지정)
  select pg_catalog.count(*) into v_secdrf
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'private')
     and p.proname in ('touch_row', 'task_guard', 'approval_transition_guard', 'caller_role',
                       'is_owner', 'owner_id', 'assert_human_owner', 'assert_pickle_caller',
                       'log_event')
     and p.prosecdef;

  if v_secdrf <> 6 then
    raise exception 'self_check: definer 함수 %개 (기대 6)', v_secdrf using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(p.proname, ', ' order by p.proname)
    into v_badpath
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'private')
     and p.proname in ('caller_role', 'is_owner', 'owner_id', 'assert_human_owner',
                       'assert_pickle_caller', 'log_event')
     and p.prosecdef
     and not exists (
       select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
        where c.cfg = 'search_path=""'
     );

  if v_badpath is not null then
    raise exception 'self_check: search_path 미고정 definer 함수 %', v_badpath using errcode = 'P0001';
  end if;

  -- (5-2) private 스키마 USAGE: authenticated 는 있어야 하고(RLS 정책 호출), anon 은 없어야 한다
  if not pg_catalog.has_schema_privilege('authenticated', 'private', 'USAGE') then
    raise exception 'self_check: authenticated 가 private 스키마 USAGE 를 갖고 있지 않습니다(RLS 정책 평가 실패)'
      using errcode = 'P0001';
  end if;
  if pg_catalog.has_schema_privilege('anon', 'private', 'USAGE') then
    raise exception 'self_check: anon 이 private 스키마 USAGE 를 갖고 있습니다(기대 없음)' using errcode = 'P0001';
  end if;

  -- (6) 객체별 권한: authenticated 는 7개 테이블 select 만, anon 은 아무 권한도 없다
  select pg_catalog.string_agg(x.tbl || ':' || x.priv, ', ')
    into v_grant_bad
    from (values
      ('tasks','INSERT'), ('tasks','UPDATE'), ('tasks','DELETE'), ('tasks','TRUNCATE'),
      ('projects','INSERT'), ('projects','UPDATE'), ('projects','DELETE'),
      ('approvals','INSERT'), ('approvals','UPDATE'), ('approvals','DELETE'),
      ('reports','INSERT'), ('reports','UPDATE'), ('reports','DELETE'),
      ('knowledge','INSERT'), ('knowledge','UPDATE'), ('knowledge','DELETE'),
      ('settings','INSERT'), ('settings','UPDATE'), ('settings','DELETE'),
      ('activity_logs','INSERT'), ('activity_logs','UPDATE'), ('activity_logs','DELETE'),
      ('activity_logs','TRUNCATE')
    ) as x(tbl, priv)
   where pg_catalog.has_table_privilege('authenticated', 'public.' || x.tbl, x.priv);

  if v_grant_bad is not null then
    raise exception 'self_check: authenticated 쓰기 권한 % (기대 0)', v_grant_bad using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(x.tbl || ':' || x.priv, ', ')
    into v_grant_bad
    from (values
      ('tasks','SELECT'), ('tasks','INSERT'), ('tasks','UPDATE'), ('tasks','DELETE'), ('tasks','TRUNCATE'),
      ('projects','SELECT'), ('projects','INSERT'), ('approvals','SELECT'), ('approvals','INSERT'),
      ('reports','SELECT'), ('knowledge','SELECT'), ('settings','SELECT'),
      ('activity_logs','SELECT'), ('activity_logs','INSERT'), ('activity_logs','UPDATE')
    ) as x(tbl, priv)
   where pg_catalog.has_table_privilege('anon', 'public.' || x.tbl, x.priv);

  if v_grant_bad is not null then
    raise exception 'self_check: anon 권한 % (기대 0)', v_grant_bad using errcode = 'P0001';
  end if;

  if pg_catalog.has_schema_privilege('anon', 'private', 'USAGE') then
    raise exception 'self_check: anon 이 private 스키마 USAGE 를 갖고 있습니다(기대 없음)' using errcode = 'P0001';
  end if;

  -- (7) private.app_owners·migration_batches 는 클라이언트 권한 0 + RLS
  select pg_catalog.string_agg(x.tbl, ', ')
    into v_grant_bad
    from pg_catalog.unnest(array['app_owners', 'migration_batches']) as x(tbl)
   where pg_catalog.has_table_privilege('authenticated', 'private.' || x.tbl, 'SELECT')
      or pg_catalog.has_table_privilege('authenticated', 'private.' || x.tbl, 'INSERT')
      or pg_catalog.has_table_privilege('anon', 'private.' || x.tbl, 'SELECT');

  if v_grant_bad is not null then
    raise exception 'self_check: private 테이블 권한 % (기대 0)', v_grant_bad using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(x.tbl, ', ')
    into v_grant_bad
    from pg_catalog.unnest(array['app_owners', 'migration_batches']) as x(tbl)
   where not exists (
     select 1
       from pg_catalog.pg_class c
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'private' and c.relname = x.tbl and c.relrowsecurity
   );

  if v_grant_bad is not null then
    raise exception 'self_check: private 테이블 RLS 꺼짐 %', v_grant_bad using errcode = 'P0001';
  end if;

  raise notice 'self_check: ok — tables=7, columns(user_edited·user_modified_at)=ok, policies=25(named·per-object), triggers=7, definer=6(search_path 고정), grants=read-only';
end $$;

-- =============================================================================
-- 끝. 다음: 02_rpc.sql (쓰기 RPC — 사람용 / 벨라용 분리, 벨라용은 V1.2 에서 비활성)
-- =============================================================================
