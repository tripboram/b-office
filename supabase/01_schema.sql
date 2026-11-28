-- =============================================================================
-- B. Office — V1.2 / 01_schema.sql
-- 대상 프로젝트: b-office-staging (Supabase, Northeast Asia (Seoul))
--                https://adqnpldmoqmzrvjcwxl.supabase.co
-- 기준 문서   : docs/SUPABASE_DESIGN.md (2026-11-28, CTO&CSO TASK 01~06 반영본, 1,983줄)
--                docs/V1.2_MIGRATION_AND_TEST_PLAN.md
-- 작성        : CHIEF & COO Bella (dev 브랜치 전용, Pre-SQL 준비 단계)
--
-- 실행 순서   : 01_schema.sql  →  02_rpc.sql  →  03_verify_security_and_concurrency.sql
--
-- ★ 실행 금지  : Cel CTO 검수 전에는 b-office-staging에 이 파일을 실행하지 않는다.
-- ★ 범위      : 스키마·RLS·권한·트리거·헬퍼 함수만. RPC는 02_rpc.sql, 검증은 03_*.sql.
-- ★ 비용      : 무료 플랜(0원). 유료 기능·확장(pgvector, pgroonga, pg_cron) 없음.
-- ★ 데이터    : 이 파일은 실제 사용자 데이터를 넣지 않는다(스키마 + 시드 3행만).
--
-- 이 파일이 만드는 것
--   1) private 스키마 · private.app_owners(소유자 허용목록) · 헬퍼 함수
--   2) public.task_status enum ('open','in_progress','blocked','done','archived')
--      → todo/doing 은 존재하지 않는다. 상태값 정의는 이 enum 하나뿐이다.
--   3) 7개 테이블 tasks / projects / approvals / reports / knowledge / activity_logs / settings
--   4) 인덱스(부분 고유 인덱스 포함) · 트리거(task_guard 단일 / *_touch / 결재 전이 가드)
--   5) RLS 활성화 + 정책(authenticated 소유자 전용, anon 정책 없음)
--   6) 권한: 도메인 테이블은 읽기 전용(A안) — 쓰기는 security definer RPC만
--   7) 기본 EXECUTE 권한 회수(ALTER DEFAULT PRIVILEGES)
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

-- authenticated 에게 USAGE 만 준다(테이블 권한 아님).
--   이유: RLS 정책식이 private.is_owner() 를 호출한다. PostgreSQL 은 스키마 안의 함수를
--   호출하려면 그 스키마의 USAGE 가 필요하다. USAGE 가 없으면 정책 평가 시
--   "permission denied for schema private" 로 조회 자체가 실패한다.
--   → docs/SUPABASE_DESIGN.md 3.3 의 "private 에 grant usage 를 주지 않는다"는
--     RLS 정책과 함께 쓸 수 없어, USAGE 만 부여하는 것으로 확정한다(테이블·함수 권한은 그대로 회수).
grant usage on schema private to authenticated;

comment on schema private is
  'B. Office 내부 헬퍼(소유자 허용목록·호출자 검증·patch 해석·감사 로그). 테이블 권한 없음.';

-- -----------------------------------------------------------------------------
-- 2. 소유자 허용목록 (private.app_owners)
--    공개 가입을 막아도 운영 실수로 계정이 생길 수 있으므로, "대표 1명"만 통과시킨다.
-- -----------------------------------------------------------------------------
create table if not exists private.app_owners (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  note       text,
  created_at timestamptz not null default pg_catalog.now()
);

comment on table private.app_owners is
  'B. Office 단일 소유자 허용목록. 행이 정확히 1개일 때만 private.owner_id() 가 값을 돌려준다.';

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

revoke all on function private.caller_role() from public, anon, authenticated;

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

revoke all on function private.is_owner() from public, anon;
grant execute on function private.is_owner() to authenticated;

-- 3-3) 단일 소유자 ID — 허용목록이 정확히 1행일 때만 통과(기계 호출은 auth.uid() 가 없다)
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
  select pg_catalog.count(*), pg_catalog.min(o.user_id)
    into v_n, v_id
    from private.app_owners o;

  if v_n <> 1 then
    raise exception 'owner_not_unique: % (private.app_owners 는 정확히 1행이어야 합니다)', v_n
      using errcode = 'P0001';
  end if;

  return v_id;
end;
$$;

revoke all on function private.owner_id() from public, anon, authenticated;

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

revoke all on function private.assert_human_owner() from public, anon, authenticated;

-- 3-5) 기계(벨라) 전용 RPC 의 첫 줄 — Edge Function 이 service_role 로만 호출한다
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
  '벨라(기계)용 RPC 공통 첫 줄. service_role 세션이 아니면 42501 로 거부한다(사람 세션 호출 차단).';

revoke all on function private.assert_pickle_caller() from public, anon, authenticated;
grant execute on function private.assert_pickle_caller() to service_role;

-- 3-6) patch 해석 도우미 — "키 없음 = 변경 없음", "키 있고 null = NULL 로 변경"
--      두 함수는 security definer RPC 본문에서만 쓰인다(호출자에게 실행권을 주지 않는다).
create or replace function private.patch_text(p_patch jsonb, p_key text, p_current text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
           when p_patch ? p_key then pg_catalog.nullif(p_patch ->> p_key, '')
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
           when p_patch ? p_key then pg_catalog.nullif(p_patch ->> p_key, '')::date
           else p_current
         end;
$$;

revoke all on function private.patch_text(jsonb, text, text) from public, anon, authenticated;
revoke all on function private.patch_date(jsonb, text, date) from public, anon, authenticated;

-- 3-7) 감사 로그 기록 — 서버 측 RPC 만 쓰는 유일한 쓰기 경로
--      같은 (owner, idempotency_key, action) 재기록은 조용히 무시한다(재시도 안전).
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
  from public, anon, authenticated;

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
-- 5. 트리거 함수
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

revoke all on function public.touch_row() from public, anon, authenticated;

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
  'tasks 의 모든 수정 경로(직접 update·RPC·이관)에 걸리는 단일 가드. version 증가·완료 시각·전이표를 여기서만 처리한다.';

revoke all on function public.task_guard() from public, anon, authenticated;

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

revoke all on function public.approval_transition_guard() from public, anon, authenticated;

-- -----------------------------------------------------------------------------
-- 6. 테이블 (참조 순서: projects → tasks → approvals → reports → knowledge → settings → activity_logs)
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

-- 이관 멱등성의 핵심: deleted_at 조건을 넣지 않는다.
--   소프트 삭제된 행과 같은 legacy_id 를 재이관할 때 새 행을 만들지 않고 기존 행을 복원하기 위해서다.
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
  '대표 결재. 승인은 사람 세션(decide_approval)만, 선점·실행 기록은 벨라(claim_approval/complete_approval)만 한다.';
comment on column public.approvals.execution_key is
  '실행 1회성 키(선점 시 발급, 전역 unique). 같은 키 재호출은 재실행이 아니라 상태 조회다.';
comment on column public.approvals.execution_started_at is
  '선점 시각. 15분 초과 시 reconcile_stale_executions 가 reconciling 으로 옮긴다.';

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
  version    integer not null default 1,
  created_at timestamptz not null default pg_catalog.now(),
  updated_at timestamptz not null default pg_catalog.now(),
  constraint settings_owner_key_uniq unique (owner_id, key)
);

comment on table public.settings is
  '사용자 설정 key-value. ui.motion / links.* / memo.<PART> / migration.state / pickle.enabled. 시크릿(키·토큰)은 저장하지 않는다.';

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
-- 7. RLS — 행 단위 격리 (anon 정책 없음 = 비로그인 0행/권한 오류)
--    정책은 2차 방어선이다. 1차 방어선은 8절의 권한 회수(도메인 테이블 읽기 전용)다.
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

-- private.app_owners 도 같은 원칙: 클라이언트 권한 0 + RLS(정책 없음 = definer 함수만 접근).
--   Data API 노출 스키마에 private 가 실수로 포함되더라도 읽히지 않게 하는 이중 방어다.
revoke all on table private.app_owners from anon, authenticated;
alter table private.app_owners enable row level security;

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
-- 10. 소유자 허용목록 시드 — 프로젝트에 사용자가 정확히 1명일 때만 자동 등록
--     (16.2 5단계에서 Add user 로 만든 그 계정이 유일한 사용자다)
-- -----------------------------------------------------------------------------
do $$
declare
  v_n    integer;
  v_id   uuid;
  v_note text;
begin
  if exists (select 1 from private.app_owners) then
    raise notice 'app_owners: already seeded (%)', (select pg_catalog.count(*) from private.app_owners);
    return;
  end if;

  select pg_catalog.count(*) into v_n from auth.users;

  if v_n = 1 then
    select u.id into v_id from auth.users u limit 1;
    insert into private.app_owners (user_id, note)
    values (v_id, 'initial single-owner seed')
    on conflict (user_id) do nothing;
    raise notice 'app_owners: seeded %', v_id;
  elsif v_n = 0 then
    raise notice 'app_owners: auth.users 가 비어 있습니다. Authentication > Users 에서 소유자 1명을 만든 뒤 이 파일을 다시 실행하세요.';
  else
    raise notice 'app_owners: auth.users 가 %행입니다. 소유자 UUID 로 private.app_owners 를 직접 시드하세요.', v_n;
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 11. 기본 설정 시드 3행 (업무 데이터 아님 — 앱 상태 기본값)
-- -----------------------------------------------------------------------------
do $$
declare
  v_owner uuid;
begin
  if (select pg_catalog.count(*) from private.app_owners) <> 1 then
    raise notice 'settings seed: skipped (app_owners 가 정확히 1행이 아닙니다)';
    return;
  end if;

  select o.user_id into v_owner from private.app_owners o limit 1;

  insert into public.settings (owner_id, key, value) values
    (v_owner, 'ui.motion',       '{"enabled": true}'::jsonb),
    (v_owner, 'migration.state', '{"state": "not_started"}'::jsonb),
    (v_owner, 'pickle.enabled',  '{"enabled": false}'::jsonb)
  on conflict (owner_id, key) do nothing;

  raise notice 'settings seed: ok (3 rows)';
end $$;

-- -----------------------------------------------------------------------------
-- 12. 적용 결과 자기점검 — 기대값과 다르면 여기서 바로 드러난다
-- -----------------------------------------------------------------------------
do $$
declare
  v_tables  integer;
  v_policy  integer;
  v_trigger integer;
  v_secdrf  integer;
  v_badpath integer;
begin
  select pg_catalog.count(*) into v_tables
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relkind = 'r'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings');

  select pg_catalog.count(*) into v_policy
    from pg_catalog.pg_policy p
    join pg_catalog.pg_class c on c.oid = p.polrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public';

  select pg_catalog.count(*) into v_trigger
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and t.tgname in ('tasks_guard', 'projects_touch', 'approvals_transition',
                      'approvals_touch', 'reports_touch', 'knowledge_touch', 'settings_touch');

  select pg_catalog.count(*) into v_secdrf
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'private')
     and p.prosecdef
     and not exists (
       select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
        where c.cfg like 'search_path=%'
          and pg_catalog.replace(c.cfg, '"', '') = 'search_path='
     );

  if v_tables <> 7 then
    raise exception 'self_check: tables=% (기대 7)', v_tables using errcode = 'P0001';
  end if;
  if v_policy < 25 then
    raise exception 'self_check: policies=% (기대 25 이상)', v_policy using errcode = 'P0001';
  end if;
  if v_trigger <> 7 then
    raise exception 'self_check: triggers=% (기대 7)', v_trigger using errcode = 'P0001';
  end if;
  if v_secdrf > 0 then
    raise exception 'self_check: search_path 미고정 definer 함수 %개', v_secdrf using errcode = 'P0001';
  end if;

  raise notice 'self_check: ok — tables=7, policies=%, triggers=7, definer search_path 고정', v_policy;
end $$;

-- =============================================================================
-- 끝. 다음: 02_rpc.sql (쓰기 RPC — 사람용 / 벨라용 분리)
-- =============================================================================
