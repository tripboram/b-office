-- =============================================================================
-- B. Office V1.3a — Executive Desk SQL (05)
--
--   범위
--     ① public.desk_inbox — 붙여넣기 수신함 장부(중복·변경 판정의 정본)
--     ② public.create_report / update_report / delete_report — 업무 보고서 쓰기 RPC
--     ③ public.cancel_approval — 대표가 자기 승인 요청을 철회
--     ④ public.import_desk_item — 수신함 1건 저장(신규/중복/변경/차단을 서버가 판정)
--
--   지키는 것
--     · 테이블 변경 없음: reports·approvals 는 **읽기 전용** 그대로다. 쓰기는 아래 RPC 만.
--     · 모든 함수 security definer + set search_path = '' + 스키마 한정 참조.
--     · 첫 줄 private.assert_human_owner() — 사람(대표) 세션만. 벨라·anon 은 실행 권한 없음.
--     · 같은 dedupe_key + 같은 content_hash → 아무것도 쓰지 않는다(중복 저장 방지).
--     · 같은 dedupe_key + 다른 content_hash → mode='create' 면 blocked_overwrite(덮어쓰기 방지),
--       mode='update' + 맞는 expected_version 일 때만 갱신(변경 반영).
--     · 모든 쓰기는 activity_logs 에 남는다.
--
--   적용 순서: 01_schema.sql → 02_rpc.sql → (04) → 이 파일. 한 트랜잭션이다.
--   롤백: 05_v13_rpc_rollback.sql (이 파일이 만든 객체만 지운다. 기존 데이터는 건드리지 않는다)
--   검증: 05_v13_rpc_verify.sql
-- =============================================================================
begin;

-- -----------------------------------------------------------------------------
-- 0) 전제 — V1.2 객체가 있어야 한다(없으면 전체 롤백)
-- -----------------------------------------------------------------------------
do $$
begin
  if pg_catalog.to_regclass('public.reports') is null
     or pg_catalog.to_regclass('public.approvals') is null
     or pg_catalog.to_regclass('public.activity_logs') is null then
    raise exception 'v12_schema_required: 01_schema.sql / 02_rpc.sql 을 먼저 적용하세요'
      using errcode = 'P0001';
  end if;
  if pg_catalog.to_regprocedure('private.assert_human_owner()') is null then
    raise exception 'v12_owner_guard_required: private.assert_human_owner() 이 없습니다'
      using errcode = 'P0001';
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- 1) 수신함 장부 — (owner, kind, dedupe_key) 하나에 대상 행 하나
--    payload 는 "무엇을 저장하려 했는가"의 사본이고, 판정의 정본은 content_hash 다.
-- -----------------------------------------------------------------------------
create table if not exists public.desk_inbox (
  id             uuid primary key default pg_catalog.gen_random_uuid(),
  owner_id       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  kind           text not null check (kind in ('report', 'approval', 'knowledge')),
  dedupe_key     text not null check (pg_catalog.char_length(dedupe_key) between 8 and 120),
  content_hash   text not null check (content_hash ~ '^[0-9a-f]{16,64}$'),
  department     text check (department is null
                             or department in ('CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB')),
  target_table   text not null check (target_table in ('reports', 'approvals', 'knowledge')),
  target_id      uuid,
  target_version integer,
  status         text not null default 'active' check (status in ('active', 'superseded')),
  payload        jsonb not null default '{}'::jsonb,
  created_at     timestamptz not null default pg_catalog.now(),
  updated_at     timestamptz not null default pg_catalog.now(),
  constraint desk_inbox_owner_kind_key_uniq unique (owner_id, kind, dedupe_key)
);

comment on table public.desk_inbox is
  'V1.3a 붙여넣기 수신함 장부. 같은 dedupe_key 재수신을 신규/중복/변경으로 판정하는 정본. 쓰기는 import_desk_item 만.';
comment on column public.desk_inbox.content_hash is
  '클라이언트가 계산한 내용 해시(16~64 hex). 같으면 쓰지 않고, 다르면 변경으로 본다.';
comment on column public.desk_inbox.target_version is
  '마지막으로 저장한 대상 행의 version. 변경 반영(update) 시 expected_version 비교에 쓴다.';

create index if not exists desk_inbox_owner_updated_idx
  on public.desk_inbox (owner_id, updated_at desc);

alter table public.desk_inbox enable row level security;

drop policy if exists desk_inbox_select_owner on public.desk_inbox;
create policy desk_inbox_select_owner on public.desk_inbox
  for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

revoke all on public.desk_inbox from public, anon, authenticated, service_role;
grant select on public.desk_inbox to authenticated;   -- 쓰기 권한은 주지 않는다(RPC 전용)

-- -----------------------------------------------------------------------------
-- 2) 공통 검증 도우미 — private (호출자 실행 권한 없음)
-- -----------------------------------------------------------------------------
create or replace function private.v13_text(p_value jsonb, p_key text)
returns text
language sql
immutable
set search_path = ''
as $$
  select nullif(pg_catalog.btrim(coalesce(p_value ->> p_key, '')), '');
$$;

create or replace function private.v13_require_title(p_payload jsonb)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_title text := private.v13_text(p_payload, 'title');
begin
  if v_title is null or pg_catalog.char_length(v_title) not between 1 and 200 then
    raise exception 'invalid_title: 제목은 1~200자입니다' using errcode = '22023';
  end if;
  return v_title;
end;
$$;

create or replace function private.v13_require_body(p_payload jsonb, p_min integer, p_max integer)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_body text := coalesce(p_payload ->> 'body_md', '');
begin
  if pg_catalog.char_length(v_body) < p_min then
    raise exception 'invalid_body: 본문이 비어 있습니다' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_body) > p_max then
    raise exception 'invalid_body: 본문은 %자까지입니다', p_max using errcode = '22023';
  end if;
  return v_body;
end;
$$;

create or replace function private.v13_require_department(p_payload jsonb)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_dept text := nullif(pg_catalog.upper(pg_catalog.btrim(coalesce(p_payload ->> 'department', ''))), '');
begin
  if v_dept is null then
    return null;
  end if;
  if not (v_dept = any (array['CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB'])) then
    raise exception 'invalid_department: %', v_dept using errcode = '22023';
  end if;
  return v_dept;
end;
$$;

create or replace function private.v13_require_period(p_payload jsonb, out p_start date, out p_end date)
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_start text := private.v13_text(p_payload, 'period_start');
  v_end   text := private.v13_text(p_payload, 'period_end');
begin
  if v_start is null and v_end is null then
    return;
  end if;
  begin
    p_start := v_start::date;
  exception when others then
    raise exception 'invalid_period: 시작일 형식이 아닙니다(%)', coalesce(v_start, '') using errcode = '22023';
  end;
  if v_end is null then
    p_end := p_start;
    return;
  end if;
  begin
    p_end := v_end::date;
  exception when others then
    raise exception 'invalid_period: 종료일 형식이 아닙니다(%)', v_end using errcode = '22023';
  end;
  if p_end < p_start then
    raise exception 'invalid_period: 시작일이 종료일보다 늦습니다' using errcode = '22023';
  end if;
end;
$$;

revoke all on function private.v13_text(jsonb, text) from public, anon, authenticated, service_role;
revoke all on function private.v13_require_title(jsonb) from public, anon, authenticated, service_role;
revoke all on function private.v13_require_body(jsonb, integer, integer) from public, anon, authenticated, service_role;
revoke all on function private.v13_require_department(jsonb) from public, anon, authenticated, service_role;
revoke all on function private.v13_require_period(jsonb) from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 3) create_report — 업무 보고서 생성(사람)
-- -----------------------------------------------------------------------------
create or replace function public.create_report(
  p_kind         text,
  p_title        text,
  p_body_md      text,
  p_period_start date default null,
  p_period_end   date default null,
  p_source       text default 'ceo',
  p_metadata     jsonb default '{}'::jsonb
) returns public.reports
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_row   public.reports;
  v_dept  text;
  v_meta  jsonb;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_kind is null or p_kind not in ('daily_brief', 'weekly', 'task_report', 'execution_result', 'audit') then
    raise exception 'invalid_kind: %', coalesce(p_kind, '(null)') using errcode = '22023';
  end if;
  if p_title is null or pg_catalog.char_length(pg_catalog.btrim(p_title)) not between 1 and 200 then
    raise exception 'invalid_title' using errcode = '22023';
  end if;
  if p_body_md is null or pg_catalog.char_length(p_body_md) not between 1 and 20000 then
    raise exception 'invalid_body: 본문은 1~20000자입니다' using errcode = '22023';
  end if;
  if p_source is null or p_source not in ('pickle', 'gpt', 'ceo', 'system') then
    raise exception 'invalid_source: %', coalesce(p_source, '(null)') using errcode = '22023';
  end if;
  if p_period_start is not null and p_period_end is not null and p_period_end < p_period_start then
    raise exception 'invalid_period: 시작일이 종료일보다 늦습니다' using errcode = '22023';
  end if;
  if p_metadata is not null and pg_catalog.jsonb_typeof(p_metadata) <> 'object' then
    raise exception 'invalid_metadata' using errcode = '22023';
  end if;

  v_dept := nullif(pg_catalog.upper(pg_catalog.btrim(coalesce(p_metadata ->> 'department', ''))), '');
  v_meta := coalesce(p_metadata, '{}'::jsonb);
  if v_dept is not null then
    v_meta := v_meta || pg_catalog.jsonb_build_object('department', v_dept);
  end if;

  insert into public.reports (owner_id, kind, title, body_md, period_start, period_end, source, metadata)
  values (v_owner, p_kind, pg_catalog.btrim(p_title), p_body_md, p_period_start, p_period_end, p_source, v_meta)
  returning * into v_row;

  perform private.log_event(
    v_owner, 'ceo', 'report.create', 'report', v_row.id::text,
    null,
    pg_catalog.jsonb_build_object('kind', v_row.kind, 'title', v_row.title, 'version', v_row.version),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_row;
end;
$$;

comment on function public.create_report(text,text,text,date,date,text,jsonb) is
  '업무 보고서 생성(대표 세션 전용). reports 테이블은 읽기 전용이고 쓰기는 이 RPC 만.';

revoke all on function public.create_report(text, text, text, date, date, text, jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.create_report(text, text, text, date, date, text, jsonb) to authenticated;

-- -----------------------------------------------------------------------------
-- 4) update_report — 버전 확인 후 부분 수정
-- -----------------------------------------------------------------------------
create or replace function public.update_report(
  p_id               uuid,
  p_expected_version integer,
  p_patch            jsonb
) returns public.reports
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_old   public.reports;
  v_new   public.reports;
  v_title text;
  v_body  text;
  v_kind  text;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;
  if p_expected_version is null or p_expected_version < 1 then
    raise exception 'invalid_expected_version' using errcode = '22023';
  end if;
  if p_patch is null or pg_catalog.jsonb_typeof(p_patch) <> 'object' then
    raise exception 'invalid_patch' using errcode = '22023';
  end if;

  select * into v_old
    from public.reports r
   where r.id = p_id and r.owner_id = v_owner and r.deleted_at is null
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;

  v_title := case when p_patch ? 'title'
                  then pg_catalog.btrim(coalesce(p_patch ->> 'title', ''))
                  else v_old.title end;
  v_body  := case when p_patch ? 'body_md' then coalesce(p_patch ->> 'body_md', '') else v_old.body_md end;
  v_kind  := case when p_patch ? 'kind' then coalesce(p_patch ->> 'kind', '') else v_old.kind end;

  if pg_catalog.char_length(v_title) not between 1 and 200 then
    raise exception 'invalid_title' using errcode = '22023';
  end if;
  if pg_catalog.char_length(v_body) not between 1 and 20000 then
    raise exception 'invalid_body' using errcode = '22023';
  end if;
  if v_kind not in ('daily_brief', 'weekly', 'task_report', 'execution_result', 'audit') then
    raise exception 'invalid_kind' using errcode = '22023';
  end if;

  update public.reports r
     set title        = v_title,
         body_md      = v_body,
         kind         = v_kind,
         period_start = case when p_patch ? 'period_start' then nullif(p_patch ->> 'period_start', '')::date else r.period_start end,
         period_end   = case when p_patch ? 'period_end' then nullif(p_patch ->> 'period_end', '')::date else r.period_end end,
         metadata     = case when p_patch ? 'metadata' and pg_catalog.jsonb_typeof(p_patch -> 'metadata') = 'object'
                             then r.metadata || (p_patch -> 'metadata') else r.metadata end,
         version      = r.version + 1,
         updated_at   = pg_catalog.now()
   where r.id = p_id and r.owner_id = v_owner
  returning * into v_new;

  if v_new.period_start is not null and v_new.period_end is not null and v_new.period_end < v_new.period_start then
    raise exception 'invalid_period: 시작일이 종료일보다 늦습니다' using errcode = '22023';
  end if;

  perform private.log_event(
    v_owner, 'ceo', 'report.update', 'report', v_new.id::text,
    pg_catalog.jsonb_build_object('version', v_old.version, 'title', v_old.title),
    pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.update_report(uuid,integer,jsonb) is
  '보고서 부분 수정(대표 세션 전용). expected_version 불일치는 40001(버전 충돌)로 거부한다.';

revoke all on function public.update_report(uuid, integer, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.update_report(uuid, integer, jsonb) to authenticated;

-- -----------------------------------------------------------------------------
-- 5) delete_report — 소프트 삭제(행은 남는다)
-- -----------------------------------------------------------------------------
create or replace function public.delete_report(
  p_id               uuid,
  p_expected_version integer
) returns public.reports
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_old   public.reports;
  v_new   public.reports;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_id is null then
    raise exception 'invalid_id' using errcode = '22023';
  end if;

  select * into v_old
    from public.reports r
   where r.id = p_id and r.owner_id = v_owner and r.deleted_at is null
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if p_expected_version is not null and v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;

  update public.reports r
     set deleted_at = pg_catalog.now(),
         version    = r.version + 1,
         updated_at = pg_catalog.now()
   where r.id = p_id and r.owner_id = v_owner
  returning * into v_new;

  perform private.log_event(
    v_owner, 'ceo', 'report.delete', 'report', v_new.id::text,
    pg_catalog.jsonb_build_object('version', v_old.version),
    pg_catalog.jsonb_build_object('version', v_new.version, 'deleted_at', v_new.deleted_at),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.delete_report(uuid,integer) is
  '보고서 소프트 삭제(대표 세션 전용). 행을 지우지 않고 deleted_at 만 채운다.';

revoke all on function public.delete_report(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.delete_report(uuid, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- 6) cancel_approval — 대표가 자기 요청 철회(pending → canceled)
-- -----------------------------------------------------------------------------
create or replace function public.cancel_approval(
  p_approval_id      uuid,
  p_expected_version integer default null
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

  select * into v_old
    from public.approvals a
   where a.id = p_approval_id and a.owner_id = v_owner
   for update;

  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if p_expected_version is not null and v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;
  if v_old.status not in ('pending', 'failed') then
    raise exception 'not_cancelable: %', v_old.status using errcode = 'P0001';
  end if;

  update public.approvals a
     set status     = 'canceled',
         updated_at = pg_catalog.now(),
         version    = a.version + 1
   where a.id = p_approval_id and a.owner_id = v_owner
  returning * into v_new;

  perform private.log_event(
    v_owner, 'ceo', 'approval.cancel', 'approval', v_new.id::text,
    pg_catalog.jsonb_build_object('status', v_old.status),
    pg_catalog.jsonb_build_object('status', v_new.status),
    null, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return v_new;
end;
$$;

comment on function public.cancel_approval(uuid,integer) is
  '대표가 자기 승인 요청을 철회한다(pending/failed → canceled). 승인·반려는 decide_approval 만.';

revoke all on function public.cancel_approval(uuid, integer) from public, anon, authenticated, service_role;
grant execute on function public.cancel_approval(uuid, integer) to authenticated;

-- -----------------------------------------------------------------------------
-- 7) import_desk_item — 수신함 1건 저장(신규/중복/변경/차단 판정)
--
--   반환 status
--     created          새로 저장했다
--     unchanged        같은 dedupe_key + 같은 content_hash — 아무것도 쓰지 않았다
--     updated          기존 행을 갱신했다(version +1)
--     blocked_overwrite 기존 내용과 다르고 mode='create' — 덮어쓰지 않았다(사용자 확인 필요)
--     blocked_deleted  기존 대상이 삭제됨 — 되살리지 않는다(restore 는 별도 절차)
-- -----------------------------------------------------------------------------
create or replace function public.import_desk_item(
  p_kind             text,
  p_dedupe_key       text,
  p_content_hash     text,
  p_payload          jsonb,
  p_mode             text default 'create',
  p_expected_version integer default null
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner   uuid;
  v_key     text;
  v_hash    text;
  v_mode    text;
  v_dept    text;
  v_period  record;
  v_ledger  public.desk_inbox;
  v_exists  boolean := false;
  v_report  public.reports;
  v_appr    public.approvals;
  v_id      uuid;
  v_version integer;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  if p_kind is null or p_kind not in ('report', 'approval') then
    raise exception 'invalid_kind: report 또는 approval 입니다(V1.3a)' using errcode = '22023';
  end if;
  v_key := pg_catalog.btrim(coalesce(p_dedupe_key, ''));
  if v_key = '' or pg_catalog.char_length(v_key) not between 8 and 120 then
    raise exception 'invalid_dedupe_key: 8~120자입니다' using errcode = '22023';
  end if;
  v_hash := pg_catalog.lower(pg_catalog.btrim(coalesce(p_content_hash, '')));
  if v_hash !~ '^[0-9a-f]{16,64}$' then
    raise exception 'invalid_content_hash' using errcode = '22023';
  end if;
  v_mode := coalesce(pg_catalog.lower(pg_catalog.btrim(p_mode)), 'create');
  if v_mode not in ('create', 'update') then
    raise exception 'invalid_mode: create 또는 update 입니다' using errcode = '22023';
  end if;
  if p_payload is null or pg_catalog.jsonb_typeof(p_payload) <> 'object' then
    raise exception 'invalid_payload' using errcode = '22023';
  end if;

  v_dept := private.v13_require_department(p_payload);
  select * into v_period from private.v13_require_period(p_payload);

  select * into v_ledger
    from public.desk_inbox d
   where d.owner_id = v_owner and d.kind = p_kind and d.dedupe_key = v_key
   for update;
  v_exists := found;

  if v_exists then
    -- ① 내용이 같다 → 쓰지 않는다(중복 저장 방지)
    if v_ledger.content_hash = v_hash then
      return pg_catalog.jsonb_build_object(
        'status', 'unchanged', 'kind', p_kind, 'dedupe_key', v_key,
        'target_id', v_ledger.target_id, 'target_version', v_ledger.target_version,
        'content_hash', v_ledger.content_hash, 'message', '같은 내용이 이미 저장되어 있습니다'
      );
    end if;

    -- ② 내용이 다르다 → 명시적 update 가 아니면 덮어쓰지 않는다
    if v_mode <> 'update' then
      return pg_catalog.jsonb_build_object(
        'status', 'blocked_overwrite', 'kind', p_kind, 'dedupe_key', v_key,
        'target_id', v_ledger.target_id, 'target_version', v_ledger.target_version,
        'content_hash', v_ledger.content_hash,
        'message', '같은 키에 다른 내용이 있습니다. 변경 반영(update)으로만 덮어쓸 수 있습니다'
      );
    end if;
  elsif v_mode = 'update' then
    raise exception 'not_found: 변경할 기존 항목이 없습니다(%)', v_key using errcode = 'P0002';
  end if;

  -- ③ 대상 저장/갱신
  if p_kind = 'report' then
    if v_exists then
      select * into v_report
        from public.reports r
       where r.id = v_ledger.target_id and r.owner_id = v_owner
       for update;
      if not found then
        return pg_catalog.jsonb_build_object('status', 'blocked_deleted', 'kind', p_kind,
          'dedupe_key', v_key, 'target_id', v_ledger.target_id, 'target_version', v_ledger.target_version,
          'content_hash', v_ledger.content_hash, 'message', '대상 보고서가 없습니다(삭제됨)');
      end if;
      if v_report.deleted_at is not null then
        return pg_catalog.jsonb_build_object('status', 'blocked_deleted', 'kind', p_kind,
          'dedupe_key', v_key, 'target_id', v_ledger.target_id, 'target_version', v_ledger.target_version,
          'content_hash', v_ledger.content_hash, 'message', '삭제된 보고서는 자동으로 되살리지 않습니다');
      end if;
      if p_expected_version is not null and v_report.version <> p_expected_version then
        raise exception 'version_conflict: expected %, current %', p_expected_version, v_report.version
          using errcode = '40001';
      end if;

      v_report := public.update_report(v_ledger.target_id, v_report.version, pg_catalog.jsonb_build_object(
        'title', private.v13_require_title(p_payload),
        'body_md', private.v13_require_body(p_payload, 1, 20000),
        'kind', coalesce(private.v13_text(p_payload, 'report_kind'), v_report.kind),
        'period_start', private.v13_text(p_payload, 'period_start'),
        'period_end', private.v13_text(p_payload, 'period_end'),
        'metadata', pg_catalog.jsonb_build_object('department', v_dept)
      ));
      v_id := v_report.id; v_version := v_report.version;
    else
      v_report := public.create_report(
        coalesce(private.v13_text(p_payload, 'report_kind'), 'task_report'),
        private.v13_require_title(p_payload),
        private.v13_require_body(p_payload, 1, 20000),
        v_period.p_start,
        v_period.p_end,
        'ceo',
        pg_catalog.jsonb_build_object('department', v_dept, 'dedupe_key', v_key, 'entry', 'paste_inbox')
      );
      v_id := v_report.id; v_version := v_report.version;
    end if;
  else
    -- approval
    if v_exists then
      select * into v_appr
        from public.approvals a
       where a.id = v_ledger.target_id and a.owner_id = v_owner
       for update;
      if not found then
        return pg_catalog.jsonb_build_object('status', 'blocked_deleted', 'kind', p_kind,
          'dedupe_key', v_key, 'target_id', v_ledger.target_id, 'target_version', v_ledger.target_version,
          'content_hash', v_ledger.content_hash, 'message', '대상 승인 요청이 없습니다');
      end if;
      if v_appr.status not in ('pending', 'failed') then
        return pg_catalog.jsonb_build_object('status', 'blocked_overwrite', 'kind', p_kind,
          'dedupe_key', v_key, 'target_id', v_ledger.target_id, 'target_version', v_ledger.target_version,
          'content_hash', v_ledger.content_hash, 'message', '이미 결정된 승인 요청은 내용을 바꿀 수 없습니다');
      end if;
      if p_expected_version is not null and v_appr.version <> p_expected_version then
        raise exception 'version_conflict: expected %, current %', p_expected_version, v_appr.version
          using errcode = '40001';
      end if;

      update public.approvals a
         set title        = private.v13_require_title(p_payload),
             summary      = nullif(pg_catalog.btrim(coalesce(p_payload ->> 'summary', '')), ''),
             request_body = case when pg_catalog.jsonb_typeof(p_payload -> 'request_body') = 'object'
                                 then p_payload -> 'request_body' else a.request_body end,
             risk_level   = case when coalesce(p_payload ->> 'risk_level', 'low') in ('low', 'medium', 'high')
                                 then p_payload ->> 'risk_level' else 'low' end,
             expires_at   = case when private.v13_text(p_payload, 'expires_at') is null then a.expires_at
                                 else (p_payload ->> 'expires_at')::timestamptz end,
             version      = a.version + 1,
             updated_at   = pg_catalog.now()
       where a.id = v_appr.id and a.owner_id = v_owner
      returning * into v_appr;
      v_id := v_appr.id; v_version := v_appr.version;
    else
      insert into public.approvals (
        owner_id, title, summary, request_body, risk_level, requested_by, status, expires_at, idempotency_key
      ) values (
        v_owner,
        private.v13_require_title(p_payload),
        nullif(pg_catalog.btrim(coalesce(p_payload ->> 'summary', '')), ''),
        case when pg_catalog.jsonb_typeof(p_payload -> 'request_body') = 'object'
             then p_payload -> 'request_body' else '{}'::jsonb end,
        case when coalesce(p_payload ->> 'risk_level', 'low') in ('low', 'medium', 'high')
             then p_payload ->> 'risk_level' else 'low' end,
        'ceo', 'pending',
        case when private.v13_text(p_payload, 'expires_at') is null then null
             else (p_payload ->> 'expires_at')::timestamptz end,
        v_key
      )
      on conflict (owner_id, idempotency_key) where idempotency_key is not null
      do nothing
      returning * into v_appr;

      if v_appr.id is null then
        raise exception 'idempotent_replay_not_found: 같은 키의 승인 요청을 찾지 못했습니다' using errcode = 'P0002';
      end if;
      v_id := v_appr.id; v_version := v_appr.version;
    end if;
  end if;

  -- ④ 장부 기록(정본)
  if v_exists then
    update public.desk_inbox d
       set content_hash   = v_hash,
           department     = v_dept,
           target_id      = v_id,
           target_version = v_version,
           payload        = p_payload,
           updated_at     = pg_catalog.now()
     where d.id = v_ledger.id;
  else
    insert into public.desk_inbox (
      owner_id, kind, dedupe_key, content_hash, department, target_table, target_id, target_version, payload
    ) values (
      v_owner, p_kind, v_key, v_hash, v_dept,
      case when p_kind = 'report' then 'reports' else 'approvals' end,
      v_id, v_version, p_payload
    );
  end if;

  perform private.log_event(
    v_owner, 'ceo', 'inbox.import', p_kind, v_id::text,
    null,
    pg_catalog.jsonb_build_object('status', case when v_exists then 'updated' else 'created' end,
                                  'dedupe_key', v_key, 'version', v_version),
    v_key, pg_catalog.gen_random_uuid()::text, 'web', null
  );

  return pg_catalog.jsonb_build_object(
    'status', case when v_exists then 'updated' else 'created' end,
    'kind', p_kind, 'dedupe_key', v_key, 'content_hash', v_hash,
    'target_id', v_id, 'target_version', v_version,
    'message', ''
  );
end;
$$;

comment on function public.import_desk_item(text,text,text,jsonb,text,integer) is
  '수신함 1건 저장(대표 세션 전용). 같은 키+같은 해시는 쓰지 않고, 다른 내용은 update 일 때만 덮어쓴다.';

revoke all on function public.import_desk_item(text, text, text, jsonb, text, integer)
  from public, anon, authenticated, service_role;
grant execute on function public.import_desk_item(text, text, text, jsonb, text, integer) to authenticated;

commit;
