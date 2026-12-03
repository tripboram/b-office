-- =============================================================================
-- B. Office — V1.2 / 02_rpc.sql
-- 대상 프로젝트: b-office-staging (Supabase, Northeast Asia (Seoul))
-- 기준 문서   : docs/SUPABASE_DESIGN.md 6.5(정의 표준) · 7.1(표준 update_task) · 8.3~8.7 · 11.4
-- 작성        : CHIEF & COO Bella (dev 브랜치 전용, Pre-SQL 준비 단계)
--
-- 실행 순서   : 01_schema.sql  →  02_rpc.sql(this)  →  03_verify_security_and_concurrency.sql
-- ★ 실행 금지  : Cel CTO 검수 전에는 b-office-staging에 실행하지 않는다.
--
-- 모든 함수가 지키는 공통 골격(6.5 "모든 쓰기 RPC 공통 체크리스트")
--   1) 첫 줄 호출자 검증 : private.assert_human_owner()  또는  private.assert_pickle_caller()
--   2) set search_path = '' + 모든 객체 스키마 명시(public./private./auth./pg_catalog.)
--      (NULLIF·COALESCE·CAST 같은 SQL 특수 구문은 스키마 한정하지 않는다 — TASK 01)
--   3) owner_id 는 요청 본문에서 받지 않는다(auth.uid() 또는 private.owner_id() 로 고정)
--   4) 입력 검증(필드 화이트리스트·길이·enum·날짜)
--   5) select ... for update + version 비교(낙관적 잠금) — version 증가는 task_guard 트리거만
--   6) 같은 트랜잭션에서 activity_logs 기록(actor·token_id 는 서버가 결정, 본문 값 신뢰 금지)
--   7) revoke all from public, anon, authenticated, service_role 후 필요한 역할에만 grant execute
--
-- 사람용(authenticated) 8개
--   create_task · update_task · delete_task · restore_task · upsert_setting
--   create_approval · decide_approval · import_local_backup
--   ※ 벨라용을 사람 세션으로 호출하면 assert_human_owner()/assert_pickle_caller() 가 42501 로 거부한다.
--
-- 기계(벨라)용 3개 — ★ V1.2 에서는 **비활성**
--   claim_approval · complete_approval · reconcile_stale_executions
--   V1.2 는 "외부 실행 권한"을 열지 않는다(지시: V1.4 외부 실행 권한 활성화 금지).
--   → 함수 정의(검수·V1.4 준비)만 남기고 **모든 역할의 EXECUTE 를 회수**한다(service_role 포함).
--   → V1.4 에서 Edge Function 검수 후 `grant execute ... to service_role` 한 줄로 연다.
--   → 03_verify 는 "어느 역할도 실행할 수 없음"을 검사하고, 로직은 소유자(postgres) 권한으로 검증한다.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. 실행 전 확인 — 01_schema.sql 이 먼저 적용되어 있어야 한다
-- -----------------------------------------------------------------------------
do $$
declare
  v_missing text;
begin
  select pg_catalog.string_agg(t.n, ', ' order by t.n)
    into v_missing
    from pg_catalog.unnest(array[
           'private.assert_human_owner()',
           'private.assert_pickle_caller()',
           'private.owner_id()',
           'private.patch_text(jsonb,text,text)',
           'private.patch_date(jsonb,text,date)',
           'private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)',
           'public.task_guard()'
         ]) as t(n)
   where pg_catalog.to_regprocedure(t.n) is null;

  if v_missing is not null then
    raise exception 'missing_object: % — 01_schema.sql 을 먼저 실행하세요.', v_missing using errcode = 'P0001';
  end if;

  if pg_catalog.to_regtype('public.task_status') is null then
    raise exception 'missing_type: public.task_status — 01_schema.sql 을 먼저 실행하세요.' using errcode = 'P0001';
  end if;

  if pg_catalog.to_regclass('private.migration_batches') is null then
    raise exception 'missing_table: private.migration_batches — 01_schema.sql 을 먼저 실행하세요.' using errcode = 'P0001';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 0-2) 설정 1건을 이관 규칙에 맞게 쓰는 내부 도우미 (TASK 02)
--      · 대표가 직접 쓴 설정(user_edited = true)은 절대 덮어쓰지 않는다
--      · 값이 같으면 UPDATE 하지 않는다(불필요한 version 증가 금지)
--      · 이관이 쓴 값은 user_edited = false 로 되돌려 둔다("사용자 편집"이 아니다)
--      반환: inserted / updated / unchanged / protected
-- -----------------------------------------------------------------------------
create or replace function private.import_setting(
  p_owner uuid,
  p_key   text,
  p_value jsonb
) returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row public.settings;
begin
  select * into v_row
    from public.settings s
   where s.owner_id = p_owner
     and s.key = p_key
   for update;

  if v_row.id is null then
    insert into public.settings (owner_id, key, value, user_edited, user_modified_at)
    values (p_owner, p_key, p_value, false, null);
    return 'inserted';
  end if;

  if v_row.user_edited then
    return 'protected';
  end if;

  if v_row.value = p_value then
    return 'unchanged';
  end if;

  update public.settings s
     set value            = p_value,
         user_edited      = false,
         user_modified_at = null
   where s.id = v_row.id;

  return 'updated';
end;
$$;

comment on function private.import_setting(uuid, text, jsonb) is
  '이관 배치용 설정 쓰기. 대표가 쓴 설정(user_edited)은 보호하고, 값이 같으면 version 을 올리지 않는다.';

revoke all on function private.import_setting(uuid, text, jsonb) from public, anon, authenticated, service_role;

-- =============================================================================
-- 1. 사람(대표)용 RPC — authenticated 전용
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1-1) create_task — 업무 생성 (idempotency_key 로 중복 생성 방지)
-- -----------------------------------------------------------------------------
create or replace function public.create_task(
  p_part_id         text,
  p_title           text,
  p_detail          text default null,
  p_due_date        date default null,
  p_idempotency_key text default null
) returns public.tasks
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_row   public.tasks;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_part_id is null
     or not (p_part_id = any (array['CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB'])) then
    raise exception 'invalid_part_id: %', p_part_id using errcode = '22023';
  end if;
  if p_title is null or pg_catalog.char_length(p_title) not between 1 and 500 then
    raise exception 'invalid_title' using errcode = '22023';
  end if;
  if p_idempotency_key is not null and pg_catalog.char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key_too_short' using errcode = '22023';
  end if;

  insert into public.tasks (owner_id, part_id, title, detail, due_date, source, idempotency_key)
  values (v_owner, p_part_id, p_title, p_detail, p_due_date, 'web', p_idempotency_key)
  on conflict (owner_id, idempotency_key) where idempotency_key is not null
  do nothing
  returning * into v_row;

  if v_row.id is null then
    -- 같은 키로 이미 만든 행을 그대로 돌려준다(부수효과 1회, 로그도 1건)
    select * into v_row
      from public.tasks t
     where t.owner_id = v_owner
       and t.idempotency_key = p_idempotency_key;

    if v_row.id is null then
      raise exception 'idempotent_replay_not_found' using errcode = 'P0002';
    end if;

    return v_row;
  end if;

  perform private.log_event(
    v_owner, 'ceo', 'task.create', 'task', v_row.id::text,
    null,
    pg_catalog.jsonb_build_object('status', v_row.status, 'part_id', v_row.part_id),
    p_idempotency_key, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_row;
end;
$$;

comment on function public.create_task(text,text,text,date,text) is
  '업무 생성(사람). 같은 idempotency_key 재요청은 같은 행을 돌려주고 로그를 중복 생성하지 않는다.';

revoke all on function public.create_task(text, text, text, date, text) from public, anon, authenticated, service_role;
grant execute on function public.create_task(text, text, text, date, text) to authenticated;

-- -----------------------------------------------------------------------------
-- 1-2) update_task — 단일 표준 수정 RPC (7.1)
--      · patch: 키 없음 = 변경 없음, 값 null = NULL 로 변경
--      · 낙관적 잠금: p_expected_version 불일치 시 40001
--      · status 전이·완료 시각·version 증가는 task_guard 트리거가 처리
--      · ★ user_edited = true 로 표시한다 — 이후 이관 배치가 이 행을 덮어쓰지 않는다(TASK 02)
-- -----------------------------------------------------------------------------
create or replace function public.update_task(
  p_id               uuid,
  p_expected_version integer,
  p_patch            jsonb
) returns public.tasks
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.tasks;
  v_new public.tasks;
begin
  -- 1) 호출자 검증
  perform private.assert_human_owner();

  -- 2) 입력 검증
  if p_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;
  if p_expected_version is null or p_expected_version < 1 then
    raise exception 'version_required' using errcode = '22023';
  end if;
  if p_patch is null or pg_catalog.jsonb_typeof(p_patch) <> 'object' then
    raise exception 'invalid_patch' using errcode = '22023';
  end if;
  if exists (
    select 1
      from pg_catalog.jsonb_object_keys(p_patch) as k(name)
     where k.name not in ('title', 'detail', 'status', 'priority', 'assignee', 'due_date', 'metadata')
  ) then
    raise exception 'unknown_field: %', (select pg_catalog.string_agg(k.name, ',')
                                           from pg_catalog.jsonb_object_keys(p_patch) as k(name)
                                          where k.name not in ('title', 'detail', 'status', 'priority',
                                                               'assignee', 'due_date', 'metadata'))
      using errcode = '22023';
  end if;
  if p_patch ? 'status' and p_patch ->> 'status' is not null
     and not exists (
       select 1
         from pg_catalog.unnest(pg_catalog.enum_range(null::public.task_status)) as st(v)
        where st.v::text = p_patch ->> 'status'
     ) then
    raise exception 'invalid_status: %', p_patch ->> 'status' using errcode = '22023';
  end if;
  if p_patch ? 'title' and (p_patch ->> 'title' is null
                            or pg_catalog.char_length(p_patch ->> 'title') not between 1 and 500) then
    raise exception 'invalid_title' using errcode = '22023';
  end if;
  if p_patch ? 'priority' and p_patch ->> 'priority' is not null
     and (p_patch ->> 'priority')::integer not between 1 and 3 then
    raise exception 'invalid_priority: %', p_patch ->> 'priority' using errcode = '22023';
  end if;
  if p_patch ? 'assignee' and p_patch ->> 'assignee' is not null
     and not (p_patch ->> 'assignee' = any (array['ceo', 'pickle', 'gpt', 'unassigned'])) then
    raise exception 'invalid_assignee: %', p_patch ->> 'assignee' using errcode = '22023';
  end if;
  if p_patch ? 'metadata' and p_patch -> 'metadata' is not null
     and pg_catalog.jsonb_typeof(p_patch -> 'metadata') <> 'object' then
    raise exception 'invalid_metadata' using errcode = '22023';
  end if;

  -- 3) 행 잠금 + 낙관적 잠금 비교
  select * into v_old
    from public.tasks t
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.deleted_at is null
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;

  if v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;

  -- 4) 갱신 — version·completed_at·done_changed_at 은 트리거가 관리한다(RPC 는 건드리지 않는다)
  --    user_edited 는 "대표가 직접 고쳤다"는 표시다(이관 보호의 유일한 근거).
  update public.tasks t set
    title    = private.patch_text(p_patch, 'title',    t.title),
    detail   = private.patch_text(p_patch, 'detail',   t.detail),
    status   = case when p_patch ? 'status' and p_patch ->> 'status' is not null
                    then (p_patch ->> 'status')::public.task_status
                    else t.status end,
    priority = case when p_patch ? 'priority' and p_patch ->> 'priority' is not null
                    then (p_patch ->> 'priority')::smallint
                    else t.priority end,
    assignee = private.patch_text(p_patch, 'assignee', t.assignee),
    due_date = private.patch_date(p_patch, 'due_date', t.due_date),
    metadata = case when p_patch ? 'metadata'
                    then coalesce(p_patch -> 'metadata', '{}'::jsonb)
                    else t.metadata end,
    user_edited      = true,
    user_modified_at = pg_catalog.now()
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.version = p_expected_version
     and t.deleted_at is null
  returning * into v_new;

  if v_new.id is null then
    raise exception 'version_conflict' using errcode = '40001';
  end if;

  -- 5) 같은 트랜잭션에서 감사 로그 (actor 은 서버 결정, 본문 값 신뢰 금지)
  perform private.log_event(
    (select auth.uid()),
    'ceo',
    case when v_old.status is distinct from v_new.status
         then 'task.status_change' else 'task.update' end,
    'task',
    v_new.id::text,
    pg_catalog.to_jsonb(v_old) - 'owner_id',
    pg_catalog.to_jsonb(v_new) - 'owner_id',
    null,
    pg_catalog.gen_random_uuid()::text,
    'web',
    null
  );

  return v_new;
end;
$$;

comment on function public.update_task(uuid,integer,jsonb) is
  '업무 수정 단일 표준 RPC. patch 의 키 생략과 명시적 null 을 구분하고, version 불일치는 40001(충돌)로 끝난다. 수정하면 user_edited=true(이관 보호).';

revoke all on function public.update_task(uuid, integer, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.update_task(uuid, integer, jsonb) to authenticated;

-- -----------------------------------------------------------------------------
-- 1-3) delete_task — 소프트 삭제(복구 여지 유지). 물리 삭제는 대표 승인 후 운영자가 SQL 로 한다.
--      ★ user_edited = true — 이관 배치가 삭제된 행을 되살리지 않게 하는 근거(TASK 02)
-- -----------------------------------------------------------------------------
create or replace function public.delete_task(
  p_id               uuid,
  p_expected_version integer
) returns public.tasks
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.tasks;
  v_new public.tasks;
begin
  perform private.assert_human_owner();

  if p_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;
  if p_expected_version is null or p_expected_version < 1 then
    raise exception 'version_required' using errcode = '22023';
  end if;

  select * into v_old
    from public.tasks t
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.deleted_at is null
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;

  update public.tasks t
     set deleted_at       = pg_catalog.now(),
         user_edited      = true,
         user_modified_at = pg_catalog.now()
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.version = p_expected_version
     and t.deleted_at is null
  returning * into v_new;

  if v_new.id is null then
    raise exception 'version_conflict' using errcode = '40001';
  end if;

  perform private.log_event(
    (select auth.uid()), 'ceo', 'task.delete', 'task', v_new.id::text,
    pg_catalog.to_jsonb(v_old) - 'owner_id',
    pg_catalog.jsonb_build_object('deleted_at', v_new.deleted_at),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.delete_task(uuid,integer) is
  '업무 소프트 삭제(사람만). deleted_at 만 세우고 행은 남긴다. 삭제 후 이관 배치는 이 행을 되살리지 않는다.';

revoke all on function public.delete_task(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.delete_task(uuid, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- 1-4) restore_task — 삭제된 업무를 대표가 **명시적으로** 되살린다 (TASK 02)
--      이관 배치는 삭제된 행을 복원하지 않는다. 복원은 이 RPC(사람 세션)로만 한다.
-- -----------------------------------------------------------------------------
create or replace function public.restore_task(
  p_id               uuid,
  p_expected_version integer
) returns public.tasks
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.tasks;
  v_new public.tasks;
begin
  perform private.assert_human_owner();

  if p_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;
  if p_expected_version is null or p_expected_version < 1 then
    raise exception 'version_required' using errcode = '22023';
  end if;

  select * into v_old
    from public.tasks t
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.deleted_at is not null
   for update;

  if not found then
    raise exception 'not_found: 삭제된 업무가 아닙니다' using errcode = 'P0002';
  end if;

  if v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;

  update public.tasks t
     set deleted_at       = null,
         user_edited      = true,
         user_modified_at = pg_catalog.now()
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.version = p_expected_version
  returning * into v_new;

  if v_new.id is null then
    raise exception 'version_conflict' using errcode = '40001';
  end if;

  perform private.log_event(
    (select auth.uid()), 'ceo', 'task.restore', 'task', v_new.id::text,
    pg_catalog.jsonb_build_object('deleted_at', v_old.deleted_at),
    pg_catalog.jsonb_build_object('deleted_at', v_new.deleted_at),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.restore_task(uuid,integer) is
  '삭제(소프트)된 업무 복원(사람만, 명시적 승인). 이관 배치는 이 일을 대신하지 않는다.';

revoke all on function public.restore_task(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.restore_task(uuid, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- 1-5) upsert_setting — 설정 1건 쓰기(사람만). 시크릿 저장 금지.
--      ★ user_edited = true — 이후 이관 배치가 이 설정을 덮어쓰지 않는다(TASK 02)
-- -----------------------------------------------------------------------------
create or replace function public.upsert_setting(
  p_key              text,
  p_value            jsonb,
  p_expected_version integer default null
) returns public.settings
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_old   public.settings;
  v_new   public.settings;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_key is null or pg_catalog.char_length(p_key) not between 1 and 80 then
    raise exception 'invalid_key' using errcode = '22023';
  end if;
  if p_key !~ '^[A-Za-z0-9._-]+$' then
    raise exception 'invalid_key_format: %', p_key using errcode = '22023';
  end if;
  if p_value is null or pg_catalog.jsonb_typeof(p_value) <> 'object' then
    raise exception 'invalid_value: object 필요' using errcode = '22023';
  end if;

  select * into v_old
    from public.settings s
   where s.owner_id = v_owner
     and s.key = p_key
   for update;

  if found then
    if p_expected_version is not null and v_old.version <> p_expected_version then
      raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
        using errcode = '40001';
    end if;

    if v_old.value = p_value and v_old.user_edited then
      return v_old;  -- 값이 같으면 version 을 올리지 않는다(불필요한 충돌 방지)
    end if;

    update public.settings s
       set value            = p_value,
           user_edited      = true,
           user_modified_at = pg_catalog.now()
     where s.id = v_old.id
    returning * into v_new;

    perform private.log_event(
      v_owner, 'ceo', 'settings.update', 'settings', p_key,
      pg_catalog.jsonb_build_object('value', v_old.value),
      pg_catalog.jsonb_build_object('value', v_new.value),
      null, pg_catalog.gen_random_uuid()::text, 'web', null
    );

    return v_new;
  end if;

  insert into public.settings (owner_id, key, value, user_edited, user_modified_at)
  values (v_owner, p_key, p_value, true, pg_catalog.now())
  returning * into v_new;

  perform private.log_event(
    v_owner, 'ceo', 'settings.create', 'settings', p_key,
    null, pg_catalog.jsonb_build_object('value', v_new.value),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.upsert_setting(text,jsonb,integer) is
  '설정 1건 upsert(사람만). 값이 같고 이미 user_edited 면 아무것도 쓰지 않고, 쓰면 user_edited=true(이관 보호). 시크릿은 저장 금지.';

revoke all on function public.upsert_setting(text, jsonb, integer) from public, anon, authenticated, service_role;
grant execute on function public.upsert_setting(text, jsonb, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- 1-6) create_approval — 업무 결재 요청 생성(사람). 벨라 쪽 요청 생성은 V1.4 Edge Function 범위.
-- -----------------------------------------------------------------------------
create or replace function public.create_approval(
  p_title           text,
  p_summary         text default null,
  p_request_body    jsonb default '{}'::jsonb,
  p_risk_level      text default 'low',
  p_task_id         uuid default null,
  p_project_id      uuid default null,
  p_expires_at      timestamptz default null,
  p_idempotency_key text default null
) returns public.approvals
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_row   public.approvals;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_title is null or pg_catalog.char_length(p_title) not between 1 and 200 then
    raise exception 'invalid_title' using errcode = '22023';
  end if;
  if p_risk_level is null or not (p_risk_level = any (array['low', 'medium', 'high'])) then
    raise exception 'invalid_risk_level: %', p_risk_level using errcode = '22023';
  end if;
  if p_request_body is not null and pg_catalog.jsonb_typeof(p_request_body) <> 'object' then
    raise exception 'invalid_request_body' using errcode = '22023';
  end if;
  if p_idempotency_key is not null and pg_catalog.char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key_too_short' using errcode = '22023';
  end if;
  if p_task_id is not null and not exists (
       select 1 from public.tasks t
        where t.id = p_task_id and t.owner_id = v_owner and t.deleted_at is null
     ) then
    raise exception 'task_not_found' using errcode = 'P0002';
  end if;
  if p_project_id is not null and not exists (
       select 1 from public.projects p
        where p.id = p_project_id and p.owner_id = v_owner and p.deleted_at is null
     ) then
    raise exception 'project_not_found' using errcode = 'P0002';
  end if;

  insert into public.approvals (
    owner_id, task_id, project_id, title, summary, request_body,
    risk_level, requested_by, status, expires_at, idempotency_key
  ) values (
    v_owner, p_task_id, p_project_id, p_title, p_summary, coalesce(p_request_body, '{}'::jsonb),
    p_risk_level, 'ceo', 'pending', p_expires_at, p_idempotency_key
  )
  on conflict (owner_id, idempotency_key) where idempotency_key is not null
  do nothing
  returning * into v_row;

  if v_row.id is null then
    select * into v_row
      from public.approvals a
     where a.owner_id = v_owner
       and a.idempotency_key = p_idempotency_key;

    if v_row.id is null then
      raise exception 'idempotent_replay_not_found' using errcode = 'P0002';
    end if;

    return v_row;
  end if;

  perform private.log_event(
    v_owner, 'ceo', 'approval.request', 'approval', v_row.id::text,
    null,
    pg_catalog.jsonb_build_object('status', v_row.status, 'risk_level', v_row.risk_level),
    p_idempotency_key, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_row;
end;
$$;

comment on function public.create_approval(text,text,jsonb,text,uuid,uuid,timestamptz,text) is
  '결재 요청 생성(사람). 승인은 decide_approval 만. 실행 선점·기록 RPC 는 V1.4 까지 비활성.';

revoke all on function public.create_approval(text, text, jsonb, text, uuid, uuid, timestamptz, text)
  from public, anon, authenticated, service_role;
grant execute on function public.create_approval(text, text, jsonb, text, uuid, uuid, timestamptz, text)
  to authenticated;

-- -----------------------------------------------------------------------------
-- 1-7) decide_approval — 승인·반려 (대표 세션 전용. 벨라는 승인할 수 없다)
-- -----------------------------------------------------------------------------
create or replace function public.decide_approval(
  p_approval_id uuid,
  p_decision    text,
  p_note        text default null
) returns public.approvals
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_old   public.approvals;
  v_new   public.approvals;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_approval_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;
  if p_decision is null or not (p_decision = any (array['approved', 'rejected'])) then
    raise exception 'invalid_decision: %', p_decision using errcode = '22023';
  end if;

  select * into v_old
    from public.approvals a
   where a.id = p_approval_id
     and a.owner_id = v_owner
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;

  if v_old.status not in ('pending', 'failed') then
    raise exception 'not_decidable: %', v_old.status using errcode = 'P0001';
  end if;
  -- 전이표: failed 는 approved(재승인) 또는 canceled 로만 갈 수 있다. rejected 는 불가.
  if v_old.status = 'failed' and p_decision = 'rejected' then
    raise exception 'not_decidable: failed -> rejected' using errcode = 'P0001';
  end if;
  if v_old.expires_at is not null and v_old.expires_at <= pg_catalog.now() and p_decision = 'approved' then
    raise exception 'approval_expired' using errcode = 'P0001';
  end if;

  update public.approvals a
     set status       = p_decision,
         decided_at   = coalesce(a.decided_at, pg_catalog.now()),
         decided_note = p_note
   where a.id = p_approval_id
     and a.owner_id = v_owner
  returning * into v_new;

  perform private.log_event(
    v_owner, 'ceo',
    case when p_decision = 'approved' then 'approval.approve' else 'approval.reject' end,
    'approval', v_new.id::text,
    pg_catalog.jsonb_build_object('status', v_old.status),
    pg_catalog.jsonb_build_object('status', v_new.status, 'decided_note', v_new.decided_note),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.decide_approval(uuid,text,text) is
  '결재 승인·반려(대표 세션 전용). pending→approved/rejected, failed→approved(재승인)만 허용한다.';

revoke all on function public.decide_approval(uuid, text, text) from public, anon, authenticated, service_role;
grant execute on function public.decide_approval(uuid, text, text) to authenticated;

-- -----------------------------------------------------------------------------
-- 1-8) import_local_backup — localStorage 백업 이관 (11.4 / TASK A·B 재설계)
--
--   TASK A — 배치 선점은 **도메인 데이터를 만지기 전에, 원자적으로**
--     ① 같은 (소유자, batch_id) 의 동시 호출을 트랜잭션 범위 advisory lock 으로 직렬화한다.
--     ② 장부(private.migration_batches)에 `insert ... on conflict do nothing` 으로 **먼저** 행을 만든다.
--        · 1행 삽입에 성공한 호출 = 이 배치를 선점한 호출(적용 책임을 진다)
--        · 0행이면 = 이미 다른 호출이 커밋한 배치 → 재실행(replay) 경로로 간다
--     ③ payload_hash 비교는 tasks·settings 를 만지기 **전**에 끝난다.
--        같은 batch_id + 다른 hash  → RAISE EXCEPTION. 함수 전체가 롤백되므로 부분 쓰기가 0 이다.
--        같은 batch_id + 같은 hash  → replay_count +1, tasks/settings 쓰기 0, replayed=true 반환
--        (replay_count 의 정의는 private.migration_batches 컬럼 주석에 있다 — 01_schema.sql)
--
--   TASK B — 업무 필드와 이관 추적 metadata 를 분리한다
--     ④ "내용이 같은가" 판정은 part_id·title·detail·status·due_date + payload 의 metadata 로만 한다.
--        migration_batch / first_migration_batch 는 **판정에서 제외**한다.
--        → 새 batch_id 로 같은 내용을 다시 이관해도 UPDATE 도 version 증가도 없다(0 writes).
--     ⑤ 실제 내용이 바뀐 경우에만 UPDATE 한다. metadata 에는 그때 적용한 batch 를
--        migration_batch 로, 처음 만든 batch 를 first_migration_batch 로 남긴다.
--        source('migration') 는 최초 값 그대로다(앱에서 고치면 user_edited=true 가 이후 이관을 막는다).
--     ⑥ 이력의 정본은 private.migration_batches(배치 단위 장부) + public.activity_logs(호출 단위 감사)다.
--        tasks.metadata 의 batch 값은 화면·디버깅용 사본이며, 덮어써도 위 두 곳의 이력은 남는다.
--
--   공통 보호 규칙(그대로 유지)
--     ⑦ 대표가 앱에서 만들거나 고친 항목(user_edited)은 덮어쓰지 않는다.
--     ⑧ 대표가 지운 항목(deleted_at)은 되살리지 않는다. 복원은 restore_task(사람)로만.
--     ⑨ 설정(모션·링크·메모)도 user_edited 로 보호하고, 값이 같으면 쓰지 않는다.
--
--   반환 요약(jsonb)의 카운터
--     tasks_in / inserted / updated / unchanged / protected / skipped_deleted / part_changed / conflict
--     settings_written / settings_protected / settings_unchanged
--     replayed / claimed / replay_count / payload_hash / batch_id
-- -----------------------------------------------------------------------------
create or replace function public.import_local_backup(
  p_batch_id text,
  p_payload  jsonb
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_parts      constant text[] := array['CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB'];
  v_owner      uuid;
  v_item       jsonb;
  v_key        text;
  v_part       text;
  v_legacy     text;
  v_part_id    text;
  v_title      text;
  v_detail     text;
  v_status     public.task_status;
  v_due        date;
  v_meta       jsonb;   -- payload 의 business metadata
  v_meta_cmp   jsonb;   -- 비교용 metadata(추적 키 제외)
  v_prov       jsonb;   -- 이관 추적 metadata(현재 batch 포함)
  v_prov_cmp   jsonb;   -- 이관 추적 metadata( batch 제외)
  v_hash       text;
  v_task_id    uuid;
  v_set_status text;
  v_ex_id      uuid;
  v_ex_source  text;
  v_ex_deleted timestamptz;
  v_ex_edited  boolean;
  v_ex_part    text;
  v_ex_title   text;
  v_ex_detail  text;
  v_ex_status  public.task_status;
  v_ex_due     date;
  v_ex_meta    jsonb;
  v_ex_meta_b  jsonb;   -- 기존 metadata 에서 추적 키(migration_batch·first_migration_batch)를 뺀 것
  v_batch      private.migration_batches;
  v_claimed    boolean := false;
  v_rows       integer;
  v_tasks_in   integer := 0;
  v_inserted   integer := 0;
  v_updated    integer := 0;
  v_unchanged  integer := 0;
  v_protected  integer := 0;
  v_deleted    integer := 0;
  v_part_chg   integer := 0;
  v_conflict   integer := 0;
  v_set_wr     integer := 0;
  v_set_prot   integer := 0;
  v_set_same   integer := 0;
  v_summary    jsonb;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  -- (0) 입력 검증
  if p_batch_id is null or pg_catalog.char_length(p_batch_id) not between 1 and 80 then
    raise exception 'invalid_batch_id' using errcode = '22023';
  end if;
  if p_payload is null or pg_catalog.jsonb_typeof(p_payload) <> 'object' then
    raise exception 'invalid_payload: object 필요' using errcode = '22023';
  end if;
  if p_payload ? 'tasks' and pg_catalog.jsonb_typeof(p_payload -> 'tasks') <> 'array' then
    raise exception 'invalid_payload: tasks 는 array' using errcode = '22023';
  end if;

  v_hash := pg_catalog.md5(p_payload::text);

  -- (1) ★ 배치 선점 (TASK A) — 도메인 데이터보다 먼저, 원자적으로
  --     (1-a) 같은 (소유자, batch_id) 동시 실행을 직렬화한다. 트랜잭션 종료와 함께 자동 해제된다.
  --           해시 키는 두 호출이 같은 배치면 같은 값이 된다(충돌해도 직렬화만 되고 결과는 같다).
  perform pg_catalog.pg_advisory_xact_lock(
            pg_catalog.hashtextextended(v_owner::text || ':' || p_batch_id, 0));

  --     (1-b) 장부 행을 **먼저** 만든다. 경쟁이 있으면 한 호출만 1행을 얻는다.
  --           (다른 호출이 커밋 전이면 이 INSERT 는 그 트랜잭션이 끝날 때까지 기다린다.
  --            끝난 뒤 0행이면 "이미 적용된 배치"로 판정한다 → 부분 반영 없음)
  insert into private.migration_batches (owner_id, batch_id, payload_hash, schema_version)
  values (v_owner, p_batch_id, v_hash, p_payload ->> 'schema_version')
  on conflict (owner_id, batch_id) do nothing;

  get diagnostics v_rows = row_count;
  v_claimed := (v_rows = 1);

  --     (1-c) 이제 행은 반드시 있다(내가 만든 행 또는 이미 있던 행). 잠그고 해시를 확인한다.
  select * into v_batch
    from private.migration_batches b
   where b.owner_id = v_owner
     and b.batch_id = p_batch_id
   for update;

  if v_batch.payload_hash is distinct from v_hash then
    raise exception 'batch_payload_mismatch: batch_id=% 는 이미 다른 내용(hash=%)으로 적용되었습니다. 새 batch_id 를 쓰세요.',
      p_batch_id, v_batch.payload_hash
      using errcode = 'P0001';
  end if;

  -- (2) 재실행(replay) — 같은 batch + 같은 hash. tasks·settings 에 아무것도 쓰지 않는다.
  if not v_claimed then
    update private.migration_batches b
       set replay_count = b.replay_count + 1,
           last_seen_at = pg_catalog.now()
     where b.owner_id = v_owner
       and b.batch_id = p_batch_id;

    perform private.log_event(
      v_owner, 'ceo', 'migration.replay', 'task', p_batch_id,
      null,
      pg_catalog.jsonb_build_object('batch_id', p_batch_id, 'payload_hash', v_hash,
                                    'replay_count', v_batch.replay_count + 1),
      p_batch_id || ':replay', pg_catalog.gen_random_uuid()::text, 'web', null
    );

    return pg_catalog.jsonb_build_object(
      'batch_id',          p_batch_id,
      'replayed',          true,
      'claimed',           false,
      'replay_count',      v_batch.replay_count + 1,
      'payload_hash',      v_hash,
      'tasks_in',          v_batch.tasks_in,
      'inserted',          0,
      'updated',           0,
      'unchanged',         0,
      'protected',         0,
      'skipped_deleted',   0,
      'part_changed',      0,
      'conflict',          0,
      'settings_written',  0,
      'settings_protected', 0,
      'settings_unchanged', 0,
      'first_run', pg_catalog.jsonb_build_object(
        'inserted',        v_batch.inserted,
        'updated',         v_batch.updated,
        'protected',       v_batch.protected,
        'skipped_deleted', v_batch.skipped
      ),
      'schema_version',    v_batch.schema_version
    );
  end if;

  -- (3) 설정: 모션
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

  -- (5) 설정: 파트별 메모 7개(빈 문자열도 행을 만든다 — "메모 없음"과 "아직 안 열었음" 구분)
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
  end if;

  -- (6) 업무: legacy_id 기준 멱등 upsert (사용자 편집·삭제 보호)
  if p_payload ? 'tasks' then
    for v_item in
      select e.value
        from pg_catalog.jsonb_array_elements(p_payload -> 'tasks') as e(value)
    loop
      v_tasks_in := v_tasks_in + 1;
      v_task_id  := null;
      v_ex_id    := null;

      v_legacy := pg_catalog.btrim(coalesce(v_item ->> 'legacy_id', ''));
      if v_legacy = '' or pg_catalog.char_length(v_legacy) > 120 then
        raise exception 'invalid_task[%]: legacy_id(1~120자) 필요', v_tasks_in using errcode = '22023';
      end if;

      v_part_id := pg_catalog.upper(pg_catalog.btrim(coalesce(v_item ->> 'part_id', '')));
      if not (v_part_id = any (v_parts)) then
        raise exception 'invalid_task[%]: part_id=%', v_tasks_in, coalesce(v_item ->> 'part_id', 'NULL')
          using errcode = '22023';
      end if;

      v_title := v_item ->> 'title';
      if v_title is null or pg_catalog.char_length(v_title) not between 1 and 500 then
        raise exception 'invalid_task[%]: title 은 1~500자', v_tasks_in using errcode = '22023';
      end if;

      begin
        v_status := coalesce(nullif(v_item ->> 'status', ''), 'open')::public.task_status;
      exception when others then
        raise exception 'invalid_task[%]: status=%', v_tasks_in, coalesce(v_item ->> 'status', 'NULL')
          using errcode = '22023';
      end;

      if v_item ? 'due_date' and nullif(v_item ->> 'due_date', '') is not null then
        begin
          v_due := (v_item ->> 'due_date')::date;
        exception when others then
          raise exception 'invalid_task[%]: due_date=% (YYYY-MM-DD)', v_tasks_in, v_item ->> 'due_date'
            using errcode = '22023';
        end;
      else
        v_due := null;
      end if;

      v_detail := nullif(v_item ->> 'detail', '');

      v_meta := coalesce(v_item -> 'metadata', '{}'::jsonb);
      if pg_catalog.jsonb_typeof(v_meta) <> 'object' then
        raise exception 'invalid_task[%]: metadata 는 object', v_tasks_in using errcode = '22023';
      end if;

      -- 이관 추적 metadata — 원문 보존(due_raw·original_title). 시각값은 넣지 않는다(재실행 해시 동일성).
      v_prov := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                  'migration_batch',       p_batch_id,
                  'due_raw',               v_item ->> 'due_raw',
                  'done_source',           v_item ->> 'done_source',
                  'original_title',        v_item ->> 'original_title',
                  'source_schema_version', p_payload -> 'schema_version'));

      -- 비교용: batch 식별자만 뺀 같은 내용 (TASK B — batch 가 달라도 내용이 같으면 변경 아님)
      v_prov_cmp := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                  'due_raw',               v_item ->> 'due_raw',
                  'done_source',           v_item ->> 'done_source',
                  'original_title',        v_item ->> 'original_title',
                  'source_schema_version', p_payload -> 'schema_version'));
      v_meta_cmp := v_meta || v_prov_cmp;

      -- 기존 행 확인(행 잠금). deleted_at 조건을 붙이지 않는다 — 삭제된 행도 "존재"로 보고 건너뛴다.
      select t.id, t.source, t.deleted_at, t.user_edited, t.part_id, t.title, t.detail,
             t.status, t.due_date, t.metadata
        into v_ex_id, v_ex_source, v_ex_deleted, v_ex_edited, v_ex_part, v_ex_title,
             v_ex_detail, v_ex_status, v_ex_due, v_ex_meta
        from public.tasks t
       where t.owner_id = v_owner
         and t.legacy_id = v_legacy
       for update;

      -- 기존 metadata 중 "내용" 부분 — 추적 키(migration_batch·first_migration_batch)는 비교에서 뺀다.
      v_ex_meta_b := v_ex_meta - 'migration_batch' - 'first_migration_batch';

      if v_ex_id is null then
        -- (6-a) 새 항목
        begin
          insert into public.tasks (
            owner_id, legacy_id, part_id, title, detail, status, due_date, source, metadata
          ) values (
            v_owner, v_legacy, v_part_id, v_title, v_detail, v_status, v_due, 'migration',
            v_meta || v_prov || pg_catalog.jsonb_build_object('first_migration_batch', p_batch_id)
          )
          returning id into v_task_id;

          v_inserted := v_inserted + 1;
        exception when unique_violation then
          -- 동시에 다른 세션이 같은 legacy_id 를 먼저 만들었다(다른 배치): 이번 배치는 손대지 않는다.
          v_conflict := v_conflict + 1;
        end;

      elsif v_ex_deleted is not null then
        -- (6-b) 대표가 지운 항목: 배치가 되살리지 않는다. 복원은 restore_task(사람)로만.
        v_deleted := v_deleted + 1;

      elsif v_ex_edited or v_ex_source <> 'migration' then
        -- (6-c) 대표가 앱에서 만들거나 고친 항목: 덮어쓰지 않는다.
        v_protected := v_protected + 1;

      elsif v_ex_part = v_part_id
            and v_ex_title = v_title
            and v_ex_detail is not distinct from v_detail
            and v_ex_status = v_status
            and v_ex_due is not distinct from v_due
            and v_ex_meta_b = v_meta_cmp then
        -- (6-d) 내용이 같다: UPDATE 하지 않는다(version·updated_at 증가 금지, batch 교체도 하지 않음).
        --       새 batch_id 로 같은 내용을 다시 이관해도 여기서 끝난다 — TASK B 의 핵심.
        v_unchanged := v_unchanged + 1;

      else
        -- (6-e) 이관이 만든 그대로의 행이고 내용이 바뀌었다: 반영한다.
        --        추적 키는 지우고 다시 붙인다(first_migration_batch 는 남긴다 = 최초 출처 보존).
        update public.tasks t
           set part_id  = v_part_id,
               title    = v_title,
               detail   = v_detail,
               status   = v_status,
               due_date = v_due,
               metadata = (t.metadata - 'migration_batch' - 'due_raw' - 'done_source'
                                        - 'original_title' - 'source_schema_version')
                          || v_meta || v_prov
         where t.id = v_ex_id
           and t.user_edited = false
         returning t.id into v_task_id;

        if v_task_id is null then
          v_protected := v_protected + 1;
        else
          v_updated := v_updated + 1;
          if v_ex_part <> v_part_id then
            v_part_chg := v_part_chg + 1;
          end if;
        end if;
      end if;
    end loop;
  end if;

  -- (7) 배치 장부 마감 — (1-b) 에서 만든 행에 결과를 채운다.
  update private.migration_batches b
     set schema_version = coalesce(p_payload ->> 'schema_version', b.schema_version),
         tasks_in       = v_tasks_in,
         inserted       = v_inserted,
         updated        = v_updated,
         protected      = v_protected,
         skipped        = v_deleted,
         last_seen_at   = pg_catalog.now()
   where b.owner_id = v_owner
     and b.batch_id = p_batch_id;

  v_summary := pg_catalog.jsonb_build_object(
    'batch_id',           p_batch_id,
    'replayed',           false,
    'claimed',            true,
    'replay_count',       v_batch.replay_count,
    'payload_hash',       v_hash,
    'tasks_in',           v_tasks_in,
    'inserted',           v_inserted,
    'updated',            v_updated,
    'unchanged',          v_unchanged,
    'protected',          v_protected,
    'skipped_deleted',    v_deleted,
    'part_changed',       v_part_chg,
    'conflict',           v_conflict,
    'settings_written',   v_set_wr,
    'settings_protected', v_set_prot,
    'settings_unchanged', v_set_same,
    'schema_version',     p_payload -> 'schema_version'
  );

  perform private.log_event(
    v_owner, 'ceo', 'migration.import', 'task', p_batch_id,
    null, v_summary,
    p_batch_id, p_batch_id, 'web', null
  );

  return v_summary;
end;
$$;

comment on function public.import_local_backup(text,jsonb) is
  'localStorage 백업 1배치 이관(사람). 장부 선점→해시 확인→적용 순서(부분 반영 0). 같은 batch 재실행은 replay_count 만 올리고 쓰기 0, 내용이 같으면 version 증가 0. user_edited/삭제 보호.';

revoke all on function public.import_local_backup(text, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.import_local_backup(text, jsonb) to authenticated;

-- =============================================================================
-- 2. 벨라(기계)용 RPC — ★ V1.2 비활성 (V1.4 에서 연다)
--    정의는 남긴다(검수·V1.4 준비). EXECUTE 는 **어느 역할에도 주지 않는다**.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 2-1) claim_approval — 원자적 선점. claim_result 로 "신규 선점"과 "기존 상태 조회"를 구분한다.
--      claimed 일 때만 벨라가 외부 실행을 시작한다.
-- -----------------------------------------------------------------------------
create or replace function public.claim_approval(
  p_approval_id     uuid,
  p_idempotency_key text,
  p_token_id        text
) returns table (claim_result text, approval public.approvals)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_row   public.approvals;
begin
  perform private.assert_pickle_caller();

  if p_approval_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;
  if p_idempotency_key is null or pg_catalog.char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key_required' using errcode = '22023';
  end if;

  v_owner := private.owner_id();

  -- (1) 새 선점 시도 — 조건을 모두 만족할 때만 원자적으로 성공한다.
  --     execution_key 전역 unique 로 "같은 키가 다른 결재에 쓰이는" 경우도 막는다.
  begin
    update public.approvals a
       set status               = 'executing',
           execution_key        = p_idempotency_key,
           execution_started_at = pg_catalog.now()
     where a.id = p_approval_id
       and a.owner_id = v_owner
       and a.status = 'approved'
       and a.execution_key is null
       and (a.expires_at is null or a.expires_at > pg_catalog.now())
    returning * into v_row;
  exception when unique_violation then
    v_row := null;  -- 같은 execution_key 를 다른 결재가 이미 쓰고 있다
  end;

  if v_row.id is not null then
    perform private.log_event(
      v_owner, 'pickle', 'approval.claim', 'approval', v_row.id::text,
      null,
      pg_catalog.jsonb_build_object('status', 'executing', 'claim_result', 'claimed'),
      p_idempotency_key, pg_catalog.gen_random_uuid()::text, 'pickle', p_token_id
    );

    return query select 'claimed'::text, v_row;
    return;
  end if;

  -- (2) 선점 실패 사유 분류 — 어느 경우에도 외부 실행을 유도하지 않는다
  select * into v_row
    from public.approvals a
   where a.id = p_approval_id
     and a.owner_id = v_owner;

  if v_row.id is null then
    raise exception 'not_found' using errcode = 'P0002';
  end if;

  if v_row.execution_key = p_idempotency_key then
    return query
      select (case when v_row.status in ('executed', 'failed')
                   then 'already_completed' else 'already_claimed' end)::text, v_row;
    return;
  end if;

  return query select 'not_claimable'::text, v_row;
end;
$$;

comment on function public.claim_approval(uuid,text,text) is
  '결재 선점(벨라 전용, V1.2 비활성 — EXECUTE 권한 없음). claimed / already_claimed / already_completed / not_claimable 를 구분한다.';

revoke all on function public.claim_approval(uuid, text, text) from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 2-2) complete_approval — 실행 결과 기록(실행하는 함수가 아니다)
--      같은 execution_key 재시도는 기록을 중복 생성하지 않고 현재 행을 돌려준다(8.6 "외부 성공 + DB 기록 실패" 대응).
-- -----------------------------------------------------------------------------
create or replace function public.complete_approval(
  p_approval_id   uuid,
  p_execution_key text,
  p_ok            boolean,
  p_result        jsonb,
  p_token_id      text
) returns public.approvals
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_row   public.approvals;
begin
  perform private.assert_pickle_caller();

  if p_approval_id is null or p_execution_key is null or pg_catalog.char_length(p_execution_key) < 8 then
    raise exception 'invalid_argument' using errcode = '22023';
  end if;
  if p_ok is null then
    raise exception 'invalid_argument: p_ok 는 필수' using errcode = '22023';
  end if;

  v_owner := private.owner_id();

  select * into v_row
    from public.approvals a
   where a.id = p_approval_id
     and a.owner_id = v_owner
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;

  if v_row.execution_key is distinct from p_execution_key then
    -- 재실행이 아니라 "상태 조회"로 처리해야 하는 경우
    raise exception 'execution_mismatch: status=%, key=%', v_row.status, coalesce(v_row.execution_key, 'NULL')
      using errcode = 'P0001';
  end if;

  -- 이미 같은 키로 기록이 끝났으면 새 로그 없이 현재 행을 돌려준다(재시도 안전)
  if v_row.status in ('executed', 'failed') then
    return v_row;
  end if;

  if v_row.status not in ('executing', 'reconciling') then
    raise exception 'invalid_state: %', v_row.status using errcode = 'P0001';
  end if;

  update public.approvals a
     set status           = case when p_ok then 'executed' else 'failed' end,
         execution_result = coalesce(p_result, '{}'::jsonb)
   where a.id = p_approval_id
     and a.owner_id = v_owner
  returning * into v_row;

  perform private.log_event(
    v_owner, 'pickle',
    case when p_ok then 'approval.execute' else 'approval.execute_failed' end,
    'approval', p_approval_id::text,
    null,
    coalesce(p_result, '{}'::jsonb),
    p_execution_key, pg_catalog.gen_random_uuid()::text, 'pickle', p_token_id
  );

  return v_row;
end;
$$;

comment on function public.complete_approval(uuid,text,boolean,jsonb,text) is
  '실행 결과 기록(벨라 전용, V1.2 비활성 — EXECUTE 권한 없음). 실행 함수가 아니며 같은 키 재시도는 기록 1건만 남긴다.';

revoke all on function public.complete_approval(uuid, text, boolean, jsonb, text)
  from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 2-3) reconcile_stale_executions — 15분 넘게 executing 에 머문 결재를 reconciling 으로 옮긴다
--      (외부 결과를 아직 모르는 상태. failed 로 단정하지 않는다 — 8.7)
-- -----------------------------------------------------------------------------
create or replace function public.reconcile_stale_executions(
  p_timeout_minutes integer default 15
) returns setof public.approvals
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner   uuid;
  v_timeout integer;
begin
  perform private.assert_pickle_caller();

  v_timeout := coalesce(p_timeout_minutes, 15);
  if v_timeout < 1 then
    raise exception 'invalid_timeout: %', p_timeout_minutes using errcode = '22023';
  end if;

  v_owner := private.owner_id();

  return query
  with moved as (
    update public.approvals a
       set status = 'reconciling',
           execution_result = coalesce(a.execution_result, '{}'::jsonb)
                              || pg_catalog.jsonb_build_object('reconcile', 'timeout',
                                                               'since', a.execution_started_at)
     where a.owner_id = v_owner
       and a.status = 'executing'
       and a.execution_started_at is not null
       and a.execution_started_at < pg_catalog.now() - pg_catalog.make_interval(mins => v_timeout)
    returning a.*
  ), logged as (
    insert into public.activity_logs (
      owner_id, actor, action, entity_type, entity_id, request_id, channel, after
    )
    select m.owner_id, 'system', 'approval.reconcile', 'approval', m.id::text,
           pg_catalog.gen_random_uuid()::text, 'api',
           pg_catalog.jsonb_build_object('status', 'reconciling', 'from', 'executing',
                                         'since', m.execution_started_at)
      from moved m
    returning 1
  )
  select moved.* from moved;
end;
$$;

comment on function public.reconcile_stale_executions(integer) is
  '정합성 점검(벨라/스케줄러, V1.2 비활성 — EXECUTE 권한 없음). executing 15분 초과 → reconciling. 재실행 근거가 아니다.';

revoke all on function public.reconcile_stale_executions(integer) from public, anon, authenticated, service_role;

-- =============================================================================
-- 3. 적용 결과 자기점검 (TASK 05) — 정의 표준·권한이 기대와 다르면 즉시 실패한다
--    · B. Office 함수만 이름으로 지정한다(Supabase 내장 함수와 섞이지 않게).
--    · 함수별·역할별로 확인한다(개수만 세지 않는다).
-- =============================================================================
do $$
declare
  v_people  text[] := array[
    'public.create_task(text,text,text,date,text)',
    'public.update_task(uuid,integer,jsonb)',
    'public.delete_task(uuid,integer)',
    'public.restore_task(uuid,integer)',
    'public.upsert_setting(text,jsonb,integer)',
    'public.create_approval(text,text,jsonb,text,uuid,uuid,timestamptz,text)',
    'public.decide_approval(uuid,text,text)',
    'public.import_local_backup(text,jsonb)'
  ];
  v_machine text[] := array[
    'public.claim_approval(uuid,text,text)',
    'public.complete_approval(uuid,text,boolean,jsonb,text)',
    'public.reconcile_stale_executions(integer)'
  ];
  v_sig     text;
  v_bad     text;
  v_missing text;
begin
  -- (1) 11개가 모두 존재
  select pg_catalog.string_agg(s.sig, ', ')
    into v_missing
    from (select pg_catalog.unnest(v_people || v_machine) as sig) s
   where pg_catalog.to_regprocedure(s.sig) is null;

  if v_missing is not null then
    raise exception 'self_check: 정의 누락 → %', v_missing using errcode = 'P0001';
  end if;

  -- (2) definer 함수는 모두 search_path 가 빈 값으로 고정
  select pg_catalog.string_agg(s.sig, ', ')
    into v_bad
    from (select pg_catalog.unnest(v_people || v_machine) as sig) s
   where not exists (
     select 1
       from pg_catalog.pg_proc p
      where p.oid = pg_catalog.to_regprocedure(s.sig)
        and p.prosecdef
        and exists (
          select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
           where c.cfg = 'search_path=""'
        )
   );

  if v_bad is not null then
    raise exception 'self_check: definer/search_path 위반 → %', v_bad using errcode = 'P0001';
  end if;

  -- (3) 사람용 8개: authenticated 만 실행 가능, anon·service_role 은 불가
  foreach v_sig in array v_people loop
    if not pg_catalog.has_function_privilege('authenticated', v_sig, 'execute') then
      raise exception 'self_check: authenticated 가 실행 불가 → %', v_sig using errcode = 'P0001';
    end if;
    if pg_catalog.has_function_privilege('anon', v_sig, 'execute') then
      raise exception 'self_check: anon 이 실행 가능(금지) → %', v_sig using errcode = 'P0001';
    end if;
    if pg_catalog.has_function_privilege('service_role', v_sig, 'execute') then
      raise exception 'self_check: service_role 이 사람용 RPC 실행 가능(금지) → %', v_sig
        using errcode = 'P0001';
    end if;
  end loop;

  -- (4) 벨라용 3개: V1.2 에서는 **어느 역할도** 실행할 수 없다(정의만 존재)
  foreach v_sig in array v_machine loop
    if pg_catalog.has_function_privilege('anon', v_sig, 'execute')
       or pg_catalog.has_function_privilege('authenticated', v_sig, 'execute')
       or pg_catalog.has_function_privilege('service_role', v_sig, 'execute') then
      raise exception 'self_check: V1.4 RPC 가 활성 상태 → % (V1.2 에서는 EXECUTE 권한 0이어야 함)', v_sig
        using errcode = 'P0001';
    end if;
  end loop;

  -- (5) private 헬퍼: authenticated 는 is_owner() 만 실행 가능
  if not pg_catalog.has_function_privilege('authenticated', 'private.is_owner()', 'execute') then
    raise exception 'self_check: private.is_owner() 실행 불가(RLS 정책 평가 실패)' using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(x.sig, ', ')
    into v_bad
    from (values
      ('private.owner_id()'),
      ('private.assert_human_owner()'),
      ('private.assert_pickle_caller()'),
      ('private.patch_text(jsonb,text,text)'),
      ('private.patch_date(jsonb,text,date)'),
      ('private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)'),
      ('private.import_setting(uuid,text,jsonb)'),
      ('private.caller_role()')
    ) as x(sig)
   where pg_catalog.has_function_privilege('authenticated', x.sig, 'execute')
      or pg_catalog.has_function_privilege('anon', x.sig, 'execute');

  if v_bad is not null then
    raise exception 'self_check: private 헬퍼가 클라이언트에 노출됨 → %', v_bad using errcode = 'P0001';
  end if;

  raise notice 'self_check: ok — RPC 11개(definer·search_path 고정). 사람용 8 = authenticated 전용, 벨라용 3 = V1.2 비활성(실행 권한 0), private 헬퍼 = is_owner 만 노출';
end $$;

-- =============================================================================
-- 끝. 다음: 03_verify_security_and_concurrency.sql (합성 데이터 검증·실패 주입)
--   - 실제 사용자 데이터 이관·운영 배포·유료 기능은 이 파일 범위 밖이다.
--   - V1.4 외부 실행 권한은 이 파일에서도 열지 않는다(권한 0 을 검사만 한다).
-- =============================================================================
