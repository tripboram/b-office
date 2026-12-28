-- =============================================================================
-- B. Office V1.3b — Drive → B. Office 자동 적재 SQL (06)
--
-- 대상 프로젝트 : B. Office 운영 Supabase (bjrkiogfrjmdlameaxws, 무료 플랜 0원)
-- 실행 순서     : 01_schema.sql → 02_rpc.sql → (05_v13_rpc.sql) → 이 파일(06)
--                 (05 는 이 파일이 쓰지 않는다. 01·02 객체만 있으면 적용된다)
-- 외부 확장     : 없음. SHA-256 은 PostgreSQL 내장 pg_catalog.sha256 을 쓴다(pgcrypto 불필요).
--
-- 이 파일이 하는 일
--   ① private.agent_ingest_keys — 에이전트 적재 전용 키 보관소(SHA-256 해시만 저장)
--   ② public.set_agent_ingest_key / public.revoke_agent_ingest_key
--        → 대표님 로그인 세션(authenticated) 전용 키 등록·폐기 RPC
--   ③ private.resolve_agent_ingest_key — 토큰 검증 내부 헬퍼(클라이언트 실행 불가)
--   ④ public.ingest_agent_report / public.ingest_agent_approval
--        → 에이전트(Bella·GPT 계열) 호출용. 쓰기·생성 전용의 좁은 권한
--          · reports : source_key(metadata.source_key) 기준 멱등 생성/수정
--          · approvals : status='pending' 으로만 생성. pending 일 때만 내용 갱신
--          · 승인·반려·취소·삭제·복원은 절대 하지 않는다(대표님 로그인 세션 전용)
--   ⑤ public.reports_owner_source_key_uidx — reports.source_key 부분 고유 인덱스
--        (같은 source_key 로 보고서가 두 번 쌓이지 않게 DB 가 직접 막는다)
--
-- 안전 규칙
--   · 모든 함수: security definer + set search_path = '' + 모든 객체 스키마 한정.
--   · 모든 함수에서 owner_id 는 요청 본문이 아니라 키 행(owner_id)에서 나온다.
--   · 평문 토큰은 DB 어디에도 저장하지 않는다(해시 64자 hex 만).
--   · SQL 특수 구문(NULLIF·COALESCE·CAST·CASE 등)은 pg_catalog 로 한정하지 않는다.
--   · 이 파일은 데이터를 넣지 않는다. 한 트랜잭션(begin; ... commit;)이다.
--
-- 롤백 : 06_drive_sync_rpc_rollback.sql (이 파일이 만든 객체만 지운다)
-- 검증 : 06_drive_sync_rpc_verify.sql (읽기 전용)
-- =============================================================================
begin;

-- -----------------------------------------------------------------------------
-- 0) 전제 확인 — 01_schema.sql · 02_rpc.sql 이 먼저 적용되어 있어야 한다
--    없으면 이 파일 전체가 롤백된다(부분 적용 방지).
-- -----------------------------------------------------------------------------
do $$
declare
  v_missing text;
  v_trig    integer;
begin
  if pg_catalog.to_regclass('public.reports') is null
     or pg_catalog.to_regclass('public.approvals') is null
     or pg_catalog.to_regclass('public.activity_logs') is null then
    raise exception 'v12_schema_required: 01_schema.sql 을 먼저 적용하세요(public.reports·approvals·activity_logs 없음)'
      using errcode = 'P0001';
  end if;

  if pg_catalog.to_regclass('private.app_owners') is null then
    raise exception 'v12_schema_required: private.app_owners 가 없습니다 — 01_schema.sql 을 먼저 적용하세요'
      using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(s.sig, ', ' order by s.sig)
    into v_missing
    from pg_catalog.unnest(array[
           'private.assert_human_owner()',
           'private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)'
         ]) as s(sig)
   where pg_catalog.to_regprocedure(s.sig) is null;

  if v_missing is not null then
    raise exception 'v12_rpc_required: % — 01_schema.sql / 02_rpc.sql 을 먼저 적용하세요', v_missing
      using errcode = 'P0001';
  end if;

  if pg_catalog.to_regclass('auth.users') is null then
    raise exception 'missing_schema: auth.users — Supabase 프로젝트의 SQL Editor에서 실행해야 합니다.'
      using errcode = 'P0001';
  end if;

  -- reports · approvals 의 version/updated_at 단일 증가 경로(01_schema 의 touch_row 트리거)가 둘 다 있는지 확인
  select pg_catalog.count(*)
    into v_trig
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and ((c.relname = 'reports'   and t.tgname = 'reports_touch')
          or (c.relname = 'approvals' and t.tgname = 'approvals_touch'))
     and not t.tgisinternal
     and t.tgenabled <> 'D';

  if v_trig <> 2 then
    raise exception 'v12_trigger_required: reports_touch / approvals_touch 가 없습니다 — 01_schema.sql 을 다시 확인하세요'
      using errcode = 'P0001';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 1) 적재 키 보관소 — private.agent_ingest_keys
--    · label 단위로 소유자당 키 하나. actor 는 reports.source / approvals.requested_by /
--      activity_logs.actor 에 그대로 쓰이는 값('pickle' | 'gpt')이다.
--    · key_hash : 평문 토큰의 SHA-256 hex(소문자 64자)만 저장한다. 평문 컬럼은 없다.
--    · 클라이언트(anon·authenticated·service_role)에게는 테이블 권한을 전혀 주지 않는다.
--      접근은 security definer RPC 를 통해서만 가능하다.
-- -----------------------------------------------------------------------------
create table if not exists private.agent_ingest_keys (
  owner_id     uuid not null references auth.users (id) on delete cascade,
  label        text not null check (pg_catalog.char_length(label) between 1 and 80),
  actor        text not null check (actor in ('pickle', 'gpt')),
  key_hash     text not null check (key_hash ~ '^[0-9a-f]{64}$'),
  enabled      boolean not null default true,
  created_at   timestamptz not null default pg_catalog.now(),
  last_used_at timestamptz,
  revoked_at   timestamptz,
  primary key (owner_id, label),
  constraint agent_ingest_keys_key_hash_uniq unique (key_hash)
);

comment on table private.agent_ingest_keys is
  'Drive → B. Office 자동 적재 전용 키. 평문 토큰은 절대 저장하지 않고 SHA-256 해시(64자 hex)만 보관한다. 테이블 권한 없음(RPC 전용).';
comment on column private.agent_ingest_keys.label is
  '대표가 붙이는 키 이름(예: bella-drive). 소유자당 unique. activity_logs.token_id 에도 이 이름이 남는다.';
comment on column private.agent_ingest_keys.actor is
  '이 키로 적재된 보고서·승인 요청의 출처(pickle 또는 gpt). reports.source·approvals.requested_by·activity_logs.actor 에 쓰인다.';
comment on column private.agent_ingest_keys.key_hash is
  '평문 토큰의 SHA-256 hex(소문자 64자). 토큰 원문은 DB 어디에도 저장하지 않는다.';
comment on column private.agent_ingest_keys.enabled is
  'true 이고 revoked_at 이 null 일 때만 토큰이 유효하다.';
comment on column private.agent_ingest_keys.last_used_at is
  '이 키가 마지막으로 유효하게 인증된 시각(resolve_agent_ingest_key 가 갱신).';
comment on column private.agent_ingest_keys.revoked_at is
  '폐기 시각. 폐기된 키는 enabled=false, revoked_at=now() 로 남는다(행은 지우지 않는다).';

revoke all on table private.agent_ingest_keys from public, anon, authenticated, service_role;
alter table private.agent_ingest_keys enable row level security;

-- -----------------------------------------------------------------------------
-- 2) reports.source_key 부분 고유 인덱스
--    · 01_schema 의 reports 에는 source_key 전용 컬럼이 없어 metadata->>'source_key' 로 둔다.
--    · (owner_id, metadata->>'source_key') 가 같으면 한 행만 허용한다(삭제된 행 포함).
--      → 에이전트 적재가 같은 Drive 파일을 두 번 쌓지 못하게 DB 가 최종적으로 막는다.
--    · source_key 가 있는 행만 대상으로 한다(기존 보고서는 metadata 에 source_key 가 없어 영향 없음).
--    · 같은 source_key 의 행은 삭제(deleted_at) 뒤에도 남아 있어, 재동기화가 되살리지 못하고
--      blocked_deleted 로 끝난다.
-- -----------------------------------------------------------------------------
create unique index if not exists reports_owner_source_key_uidx
  on public.reports (owner_id, (metadata ->> 'source_key'))
  where (metadata ->> 'source_key') is not null;

comment on index public.reports_owner_source_key_uidx is
  'reports.source_key(metadata->>source_key) 부분 고유 인덱스. 같은 owner·source_key 보고서 중복 저장 방지(삭제 행 포함).';

-- -----------------------------------------------------------------------------
-- 3) 내부 헬퍼 — 토큰 검증(private.resolve_agent_ingest_key)
--    · 토큰 원문은 인자로만 받고 저장하지 않는다.
--    · 길이 32자 미만/512자 초과 → invalid_ingest_key(P0001).
--    · SHA-256 hex 를 key_hash 와 비교하고 enabled=true & revoked_at is null 인 행만 통과.
--      통과하면 last_used_at 을 now() 로 갱신하며 그 행을 돌려준다.
--    · 실패 사유는 하나로 통일(invalid_ingest_key) — 키 존재 여부/폐기 여부를 노출하지 않는다.
--    · 클라이언트 실행 권한 없음(다른 security definer RPC 안에서만 호출).
-- -----------------------------------------------------------------------------
create or replace function private.resolve_agent_ingest_key(p_token text)
returns private.agent_ingest_keys
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hash text;
  v_key  private.agent_ingest_keys;
begin
  if p_token is null
     or pg_catalog.char_length(p_token) < 32
     or pg_catalog.char_length(p_token) > 512 then
    raise exception 'invalid_ingest_key' using errcode = 'P0001';
  end if;

  v_hash := pg_catalog.encode(
              pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8')),
              'hex');

  update private.agent_ingest_keys k
     set last_used_at = pg_catalog.now()
   where k.key_hash = v_hash
     and k.enabled = true
     and k.revoked_at is null
  returning * into v_key;

  if v_key.owner_id is null then
    raise exception 'invalid_ingest_key' using errcode = 'P0001';
  end if;

  return v_key;
end;
$$;

comment on function private.resolve_agent_ingest_key(text) is
  '에이전트 적재 토큰 검증. SHA-256 해시 비교 + enabled/revoked 확인, last_used_at 갱신. 실패 시 invalid_ingest_key(P0001).';

revoke all on function private.resolve_agent_ingest_key(text) from public, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 4) 키 등록 — public.set_agent_ingest_key (대표님 로그인 세션 전용)
--    · p_token_hash : 평문 토큰의 SHA-256 hex(64자). 소문자로 정규화한 뒤 검증한다.
--      (SQL Editor 에서는 encode(sha256(convert_to('<토큰>','UTF8')),'hex') 로 만든 값)
--    · 같은 label 이 있으면 해시·actor 를 갱신하고 enabled=true, revoked_at=null 로 되살린다.
--      해시가 바뀌면 last_used_at 은 null 로 초기화한다(새 토큰은 아직 안 썼으므로).
--    · 같은 해시가 다른 label 에 이미 있으면 key_hash_in_use 로 거부한다.
--    · 반환 jsonb 에는 해시를 넣지 않는다.
-- -----------------------------------------------------------------------------
create or replace function public.set_agent_ingest_key(
  p_token_hash text,
  p_label      text,
  p_actor      text default 'pickle'
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner  uuid;
  v_hash   text;
  v_label  text;
  v_actor  text;
  v_row    private.agent_ingest_keys;
  v_status text;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  v_hash := pg_catalog.lower(pg_catalog.btrim(coalesce(p_token_hash, '')));
  if v_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'invalid_token_hash: 소문자 64자 hex(SHA-256) 해시가 필요합니다' using errcode = '22023';
  end if;

  v_label := pg_catalog.btrim(coalesce(p_label, ''));
  if pg_catalog.char_length(v_label) not between 1 and 80 then
    raise exception 'invalid_label: 1~80자입니다' using errcode = '22023';
  end if;

  v_actor := pg_catalog.lower(pg_catalog.btrim(coalesce(p_actor, '')));
  if v_actor not in ('pickle', 'gpt') then
    raise exception 'invalid_actor: pickle 또는 gpt 입니다' using errcode = '22023';
  end if;

  -- 같은 해시가 다른 label 에 이미 등록되어 있으면 거부한다(토큰 중복 등록 방지).
  if exists (
    select 1
      from private.agent_ingest_keys k
     where k.key_hash = v_hash
       and (k.owner_id <> v_owner or k.label <> v_label)
  ) then
    raise exception 'key_hash_in_use: 같은 토큰 해시가 다른 label 에 이미 등록되어 있습니다' using errcode = 'P0001';
  end if;

  select * into v_row
    from private.agent_ingest_keys k
   where k.owner_id = v_owner
     and k.label = v_label
   for update;

  if v_row.owner_id is not null then
    update private.agent_ingest_keys k
       set key_hash     = v_hash,
           actor        = v_actor,
           enabled      = true,
           revoked_at   = null,
           last_used_at = case when k.key_hash is distinct from v_hash then null else k.last_used_at end
     where k.owner_id = v_owner
       and k.label = v_label
    returning * into v_row;
    v_status := 'updated';
  else
    insert into private.agent_ingest_keys (owner_id, label, actor, key_hash, enabled)
    values (v_owner, v_label, v_actor, v_hash, true)
    returning * into v_row;
    v_status := 'created';
  end if;

  return pg_catalog.jsonb_build_object(
    'status',       v_status,
    'label',        v_row.label,
    'actor',        v_row.actor,
    'enabled',      v_row.enabled,
    'revoked_at',   v_row.revoked_at,
    'created_at',   v_row.created_at,
    'last_used_at', v_row.last_used_at
  );
end;
$$;

comment on function public.set_agent_ingest_key(text, text, text) is
  'Drive 적재 키 등록/갱신(대표 로그인 세션 전용). token 원문이 아닌 SHA-256 hex(64자)를 받아 해시만 저장한다.';

revoke all on function public.set_agent_ingest_key(text, text, text) from public, anon, authenticated, service_role;
grant execute on function public.set_agent_ingest_key(text, text, text) to authenticated;

-- -----------------------------------------------------------------------------
-- 5) 키 폐기 — public.revoke_agent_ingest_key (대표님 로그인 세션 전용)
--    · enabled=false, revoked_at=now(). 행은 지우지 않는다(이력 보존).
--    · 이미 폐기된 키를 다시 폐기하면 already_revoked 로 현재 상태만 돌려준다.
-- -----------------------------------------------------------------------------
create or replace function public.revoke_agent_ingest_key(p_label text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_label text;
  v_row   private.agent_ingest_keys;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  v_label := pg_catalog.btrim(coalesce(p_label, ''));
  if pg_catalog.char_length(v_label) not between 1 and 80 then
    raise exception 'invalid_label: 1~80자입니다' using errcode = '22023';
  end if;

  select * into v_row
    from private.agent_ingest_keys k
   where k.owner_id = v_owner
     and k.label = v_label
   for update;

  if v_row.owner_id is null then
    raise exception 'not_found: label=% 키가 없습니다', v_label using errcode = 'P0002';
  end if;

  if v_row.enabled = false and v_row.revoked_at is not null then
    return pg_catalog.jsonb_build_object(
      'status',     'already_revoked',
      'label',      v_row.label,
      'actor',      v_row.actor,
      'enabled',    v_row.enabled,
      'revoked_at', v_row.revoked_at
    );
  end if;

  update private.agent_ingest_keys k
     set enabled    = false,
         revoked_at = pg_catalog.now()
   where k.owner_id = v_owner
     and k.label = v_label
  returning * into v_row;

  return pg_catalog.jsonb_build_object(
    'status',     'revoked',
    'label',      v_row.label,
    'actor',      v_row.actor,
    'enabled',    v_row.enabled,
    'revoked_at', v_row.revoked_at
  );
end;
$$;

comment on function public.revoke_agent_ingest_key(text) is
  'Drive 적재 키 폐기(대표 로그인 세션 전용). enabled=false, revoked_at=now(). 이미 폐기된 키는 already_revoked.';

revoke all on function public.revoke_agent_ingest_key(text) from public, anon, authenticated, service_role;
grant execute on function public.revoke_agent_ingest_key(text) to authenticated;

-- -----------------------------------------------------------------------------
-- 6) 에이전트 보고서 적재 — public.ingest_agent_report
--    호출 권한: anon, authenticated (에이전트는 publishable/anon 키 + p_token 으로 호출)
--    동작
--      · p_token 을 private.resolve_agent_ingest_key 로 검증(실패 시 invalid_ingest_key).
--      · p_source_key(예: drive:<file_id>)를 metadata.source_key 에 저장한다.
--        8~200자 필수. 같은 owner·source_key 가 이미 있으면 그 행을 갱신한다.
--      · 기존 행이 deleted_at is not null 이면 되살리지 않고 blocked_deleted 반환.
--      · 내용(kind·title·body_md·period·metadata)이 같으면 UPDATE 하지 않고 unchanged.
--      · 다르면 해당 필드만 UPDATE(version·updated_at 은 reports_touch 트리거가 +1).
--      · 새 행은 created. 모든 실제 쓰기(created/updated)는 activity_logs 에 남는다
--        (actor = 키의 actor, channel = 'api', token_id = 키 label).
--      · 삭제(delete) 권한은 없다. 승인·반려 등 다른 테이블은 건드리지 않는다.
--    반환 status: created | updated | unchanged | blocked_deleted
-- -----------------------------------------------------------------------------
create or replace function public.ingest_agent_report(
  p_token        text,
  p_source_key   text,
  p_kind         text,
  p_title        text,
  p_body_md      text,
  p_period_start date default null,
  p_period_end   date default null,
  p_metadata     jsonb default '{}'::jsonb
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key        private.agent_ingest_keys;
  v_owner      uuid;
  v_actor      text;
  v_source_key text;
  v_kind       text;
  v_title      text;
  v_meta       jsonb;
  v_old        public.reports;
  v_new        public.reports;
begin
  v_key   := private.resolve_agent_ingest_key(p_token);
  v_owner := v_key.owner_id;
  v_actor := v_key.actor;

  -- 입력 검증 (01_schema 의 reports CHECK + 05_v13 create_report 규칙과 같은 기준)
  v_source_key := pg_catalog.btrim(coalesce(p_source_key, ''));
  if pg_catalog.char_length(v_source_key) not between 8 and 200 then
    raise exception 'invalid_source_key: 8~200자입니다' using errcode = '22023';
  end if;

  v_kind := pg_catalog.btrim(coalesce(p_kind, ''));
  if v_kind not in ('daily_brief', 'weekly', 'task_report', 'execution_result', 'audit') then
    raise exception 'invalid_kind: %', coalesce(p_kind, '(null)') using errcode = '22023';
  end if;

  v_title := pg_catalog.btrim(coalesce(p_title, ''));
  if pg_catalog.char_length(v_title) not between 1 and 200 then
    raise exception 'invalid_title: 제목은 1~200자입니다' using errcode = '22023';
  end if;

  if p_body_md is null or pg_catalog.char_length(p_body_md) not between 1 and 20000 then
    raise exception 'invalid_body: 본문은 1~20000자입니다' using errcode = '22023';
  end if;

  if p_period_start is not null and p_period_end is not null and p_period_end < p_period_start then
    raise exception 'invalid_period: 시작일이 종료일보다 늦습니다' using errcode = '22023';
  end if;

  if p_metadata is not null and pg_catalog.jsonb_typeof(p_metadata) <> 'object' then
    raise exception 'invalid_metadata: object 여야 합니다' using errcode = '22023';
  end if;

  -- source_key 는 호출자가 무엇을 넣어도 이 함수가 정한 값으로 덮어쓴다.
  v_meta := (coalesce(p_metadata, '{}'::jsonb) - 'source_key')
            || pg_catalog.jsonb_build_object('source_key', v_source_key);

  -- 같은 owner·source_key 동시 호출을 트랜잭션 범위로 직렬화한다(없는 행 동시 INSERT 경쟁 방지).
  perform pg_catalog.pg_advisory_xact_lock(
            pg_catalog.hashtextextended(v_owner::text || ':report:' || v_source_key, 0));

  -- 기존 행 확인(삭제된 행도 포함해 잠근다 — 되살리지 않기 위해)
  select * into v_old
    from public.reports r
   where r.owner_id = v_owner
     and r.metadata ->> 'source_key' = v_source_key
   order by r.created_at asc, r.id asc
   limit 1
   for update;

  if v_old.id is not null then
    -- 대표가 삭제한 보고서는 되살리지 않는다(복원은 대표 세션 전용 절차).
    if v_old.deleted_at is not null then
      return pg_catalog.jsonb_build_object(
        'status',     'blocked_deleted',
        'report_id',  v_old.id,
        'version',    v_old.version,
        'source_key', v_source_key,
        'kind',       v_old.kind,
        'message',    '삭제된 보고서는 자동으로 되살리지 않습니다'
      );
    end if;

    -- 내용이 같으면 아무것도 쓰지 않는다(version 증가·로그 없음).
    if v_old.kind = v_kind
       and v_old.title = v_title
       and v_old.body_md = p_body_md
       and v_old.period_start is not distinct from p_period_start
       and v_old.period_end is not distinct from p_period_end
       and v_old.source = v_actor
       and v_old.metadata = v_meta then
      return pg_catalog.jsonb_build_object(
        'status',     'unchanged',
        'report_id',  v_old.id,
        'version',    v_old.version,
        'source_key', v_source_key,
        'kind',       v_old.kind,
        'message',    '같은 내용이 이미 저장되어 있습니다'
      );
    end if;

    -- 내용이 바뀐 경우에만 갱신(version·updated_at 은 reports_touch 트리거가 +1).
    update public.reports r
       set kind         = v_kind,
           title        = v_title,
           body_md      = p_body_md,
           period_start = p_period_start,
           period_end   = p_period_end,
           source       = v_actor,
           metadata     = v_meta
     where r.id = v_old.id
       and r.owner_id = v_owner
       and r.deleted_at is null
    returning * into v_new;

    if v_new.id is null then
      return pg_catalog.jsonb_build_object(
        'status',     'blocked_deleted',
        'report_id',  v_old.id,
        'version',    v_old.version,
        'source_key', v_source_key,
        'kind',       v_old.kind,
        'message',    '삭제된 보고서는 자동으로 되살리지 않습니다'
      );
    end if;

    perform private.log_event(
      v_owner,
      v_actor,
      'report.ingest',
      'report',
      v_new.id::text,
      pg_catalog.jsonb_build_object('version', v_old.version, 'title', v_old.title, 'kind', v_old.kind),
      pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title, 'kind', v_new.kind,
                                    'source_key', v_source_key),
      v_source_key || ':v' || v_new.version::text,
      pg_catalog.gen_random_uuid()::text,
      'api',
      v_key.label
    );

    return pg_catalog.jsonb_build_object(
      'status',     'updated',
      'report_id',  v_new.id,
      'version',    v_new.version,
      'source_key', v_source_key,
      'kind',       v_new.kind,
      'message',    '기존 보고서를 갱신했습니다'
    );
  end if;

  -- 신규 보고서
  insert into public.reports (
    owner_id, kind, title, body_md, period_start, period_end, source, metadata
  ) values (
    v_owner, v_kind, v_title, p_body_md, p_period_start, p_period_end, v_actor, v_meta
  )
  returning * into v_new;

  perform private.log_event(
    v_owner,
    v_actor,
    'report.ingest',
    'report',
    v_new.id::text,
    null,
    pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title, 'kind', v_new.kind,
                                  'source_key', v_source_key),
    v_source_key || ':v' || v_new.version::text,
    pg_catalog.gen_random_uuid()::text,
    'api',
    v_key.label
  );

  return pg_catalog.jsonb_build_object(
    'status',     'created',
    'report_id',  v_new.id,
    'version',    v_new.version,
    'source_key', v_source_key,
    'kind',       v_new.kind,
    'message',    '새 보고서로 저장했습니다'
  );
end;
$$;

comment on function public.ingest_agent_report(text, text, text, text, text, date, date, jsonb) is
  '에이전트(anon·authenticated, 토큰 검증) 보고서 적재. source_key 기준 created/updated/unchanged/blocked_deleted. 삭제·승인 불가.';

revoke all on function public.ingest_agent_report(text, text, text, text, text, date, date, jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.ingest_agent_report(text, text, text, text, text, date, date, jsonb)
  to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 7) 에이전트 승인 요청 적재 — public.ingest_agent_approval
--    호출 권한: anon, authenticated (에이전트는 publishable/anon 키 + p_token 으로 호출)
--    동작
--      · p_token 검증(실패 시 invalid_ingest_key).
--      · idempotency_key(예: drive:<file_id>)가 없으면 status='pending',
--        requested_by=키의 actor 로 새 행을 만든다(created).
--      · 기존 행이 pending 이면 내용이 바뀐 경우에만 title·summary·request_body·risk_level·
--        expires_at 을 갱신한다(updated, version+1). 같으면 unchanged(쓰기 0).
--      · 기존 행이 pending 이 아니면(approved·rejected·canceled·expired·executing·executed·
--        failed·reconciling 등) 절대 건드리지 않고 blocked_decided 를 돌려준다.
--      · 승인·반려·취소 전이 코드는 이 파일 어디에도 없다(decide_approval·cancel_approval 은
--        대표 로그인 세션 전용).
--      · 실제 쓰기(created/updated)는 activity_logs(action='approval.ingest_request',
--        actor=키의 actor, channel='api', token_id=키 label)에 남는다.
--    반환 status: created | updated | unchanged | blocked_decided
-- -----------------------------------------------------------------------------
create or replace function public.ingest_agent_approval(
  p_token           text,
  p_idempotency_key text,
  p_title           text,
  p_summary         text default null,
  p_request_body    jsonb default '{}'::jsonb,
  p_risk_level      text default 'low',
  p_expires_at      timestamptz default null
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key     private.agent_ingest_keys;
  v_owner   uuid;
  v_actor   text;
  v_idem    text;
  v_title   text;
  v_summary text;
  v_body    jsonb;
  v_risk    text;
  v_old     public.approvals;
  v_new     public.approvals;
begin
  v_key   := private.resolve_agent_ingest_key(p_token);
  v_owner := v_key.owner_id;
  v_actor := v_key.actor;

  v_idem := pg_catalog.btrim(coalesce(p_idempotency_key, ''));
  if pg_catalog.char_length(v_idem) not between 8 and 200 then
    raise exception 'invalid_idempotency_key: 8~200자입니다' using errcode = '22023';
  end if;

  v_title := pg_catalog.btrim(coalesce(p_title, ''));
  if pg_catalog.char_length(v_title) not between 1 and 200 then
    raise exception 'invalid_title: 제목은 1~200자입니다' using errcode = '22023';
  end if;

  v_summary := nullif(pg_catalog.btrim(coalesce(p_summary, '')), '');

  if p_request_body is not null and pg_catalog.jsonb_typeof(p_request_body) <> 'object' then
    raise exception 'invalid_request_body: object 여야 합니다' using errcode = '22023';
  end if;
  v_body := coalesce(p_request_body, '{}'::jsonb);

  v_risk := pg_catalog.lower(pg_catalog.btrim(coalesce(p_risk_level, '')));
  if v_risk not in ('low', 'medium', 'high') then
    raise exception 'invalid_risk_level: low·medium·high 중 하나입니다' using errcode = '22023';
  end if;

  -- 같은 owner·idempotency_key 동시 호출을 트랜잭션 범위로 직렬화한다.
  perform pg_catalog.pg_advisory_xact_lock(
            pg_catalog.hashtextextended(v_owner::text || ':approval:' || v_idem, 0));

  select * into v_old
    from public.approvals a
   where a.owner_id = v_owner
     and a.idempotency_key = v_idem
   for update;

  if v_old.id is not null then
    -- 이미 대표가 결정했거나 상태가 pending 이 아니면 어떤 필드도 건드리지 않는다.
    if v_old.status <> 'pending' then
      return pg_catalog.jsonb_build_object(
        'status',          'blocked_decided',
        'approval_id',     v_old.id,
        'approval_status', v_old.status,
        'version',         v_old.version,
        'idempotency_key', v_idem,
        'message',         '이미 결정된 승인 요청은 내용을 바꿀 수 없습니다'
      );
    end if;

    if v_old.title = v_title
       and v_old.summary is not distinct from v_summary
       and v_old.request_body = v_body
       and v_old.risk_level = v_risk
       and v_old.expires_at is not distinct from p_expires_at then
      return pg_catalog.jsonb_build_object(
        'status',          'unchanged',
        'approval_id',     v_old.id,
        'approval_status', v_old.status,
        'version',         v_old.version,
        'idempotency_key', v_idem,
        'message',         '같은 내용이 이미 저장되어 있습니다'
      );
    end if;

    -- pending 일 때만 내용 갱신(version·updated_at 은 approvals_touch 트리거가 +1).
    -- status 는 SET 목록에 넣지 않는다(pending 그대로, 전이 없음).
    update public.approvals a
       set title        = v_title,
           summary      = v_summary,
           request_body = v_body,
           risk_level   = v_risk,
           expires_at   = p_expires_at
     where a.id = v_old.id
       and a.owner_id = v_owner
       and a.status = 'pending'
    returning * into v_new;

    if v_new.id is null then
      -- 동시에 결정된 경우: 상태를 다시 읽어 blocked_decided 로 돌려준다.
      select * into v_new
        from public.approvals a
       where a.id = v_old.id
         and a.owner_id = v_owner;
      return pg_catalog.jsonb_build_object(
        'status',          'blocked_decided',
        'approval_id',     v_new.id,
        'approval_status', v_new.status,
        'version',         v_new.version,
        'idempotency_key', v_idem,
        'message',         '이미 결정된 승인 요청은 내용을 바꿀 수 없습니다'
      );
    end if;

    perform private.log_event(
      v_owner,
      v_actor,
      'approval.ingest_request',
      'approval',
      v_new.id::text,
      pg_catalog.jsonb_build_object('version', v_old.version, 'title', v_old.title,
                                    'risk_level', v_old.risk_level),
      pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title,
                                    'risk_level', v_new.risk_level, 'approval_status', v_new.status,
                                    'idempotency_key', v_idem),
      v_idem || ':v' || v_new.version::text,
      pg_catalog.gen_random_uuid()::text,
      'api',
      v_key.label
    );

    return pg_catalog.jsonb_build_object(
      'status',          'updated',
      'approval_id',     v_new.id,
      'approval_status', v_new.status,
      'version',         v_new.version,
      'idempotency_key', v_idem,
      'message',         '대기 중인 승인 요청을 갱신했습니다'
    );
  end if;

  -- 신규는 항상 pending 으로만 만든다. requested_by 는 키의 actor 를 쓴다.
  insert into public.approvals (
    owner_id, title, summary, request_body, risk_level, requested_by, status, expires_at, idempotency_key
  ) values (
    v_owner, v_title, v_summary, v_body, v_risk, v_actor, 'pending', p_expires_at, v_idem
  )
  returning * into v_new;

  perform private.log_event(
    v_owner,
    v_actor,
    'approval.ingest_request',
    'approval',
    v_new.id::text,
    null,
    pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title,
                                  'risk_level', v_new.risk_level, 'approval_status', v_new.status,
                                  'idempotency_key', v_idem),
    v_idem || ':v' || v_new.version::text,
    pg_catalog.gen_random_uuid()::text,
    'api',
    v_key.label
  );

  return pg_catalog.jsonb_build_object(
    'status',          'created',
    'approval_id',     v_new.id,
    'approval_status', v_new.status,
    'version',         v_new.version,
    'idempotency_key', v_idem,
    'message',         '새 승인 요청(pending)으로 저장했습니다'
  );
end;
$$;

comment on function public.ingest_agent_approval(text, text, text, text, jsonb, text, timestamptz) is
  '에이전트(anon·authenticated, 토큰 검증) 승인 요청 적재. pending 생성/갱신만. 결정된 요청은 blocked_decided 로 불변.';

revoke all on function public.ingest_agent_approval(text, text, text, text, jsonb, text, timestamptz)
  from public, anon, authenticated, service_role;
grant execute on function public.ingest_agent_approval(text, text, text, text, jsonb, text, timestamptz)
  to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 8) 적용 결과 자기점검 — 기대와 다르면 여기서 실패하고 전체가 롤백된다
-- -----------------------------------------------------------------------------
do $$
declare
  v_sigs text[] := array[
    'public.set_agent_ingest_key(text,text,text)',
    'public.revoke_agent_ingest_key(text)',
    'public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)',
    'public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)',
    'private.resolve_agent_ingest_key(text)'
  ];
  v_missing text;
  v_bad     text;
  v_sig     text;
begin
  -- (1) 5개 함수가 모두 존재
  select pg_catalog.string_agg(s.sig, ', ' order by s.sig)
    into v_missing
    from pg_catalog.unnest(v_sigs) as s(sig)
   where pg_catalog.to_regprocedure(s.sig) is null;

  if v_missing is not null then
    raise exception 'self_check: 정의 누락 → %', v_missing using errcode = 'P0001';
  end if;

  -- (2) 모두 security definer + search_path 고정
  select pg_catalog.string_agg(s.sig, ', ' order by s.sig)
    into v_bad
    from pg_catalog.unnest(v_sigs) as s(sig)
    join pg_catalog.pg_proc p on p.oid = pg_catalog.to_regprocedure(s.sig)
   where not (
     p.prosecdef
     and exists (
       select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
        where c.cfg = 'search_path=""'
     )
   );

  if v_bad is not null then
    raise exception 'self_check: definer/search_path 위반 → %', v_bad using errcode = 'P0001';
  end if;

  -- (3) 키 등록/폐기: authenticated 만 실행 가능
  foreach v_sig in array array[
    'public.set_agent_ingest_key(text,text,text)',
    'public.revoke_agent_ingest_key(text)'
  ] loop
    if not pg_catalog.has_function_privilege('authenticated', v_sig, 'EXECUTE') then
      raise exception 'self_check: authenticated 가 실행 불가 → %', v_sig using errcode = 'P0001';
    end if;
    if pg_catalog.has_function_privilege('anon', v_sig, 'EXECUTE')
       or pg_catalog.has_function_privilege('service_role', v_sig, 'EXECUTE') then
      raise exception 'self_check: 키 관리 RPC 가 anon/service_role 에 열려 있음 → %', v_sig
        using errcode = 'P0001';
    end if;
  end loop;

  -- (4) 에이전트 적재: anon·authenticated 만 실행 가능
  foreach v_sig in array array[
    'public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)',
    'public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)'
  ] loop
    if not pg_catalog.has_function_privilege('anon', v_sig, 'EXECUTE')
       or not pg_catalog.has_function_privilege('authenticated', v_sig, 'EXECUTE') then
      raise exception 'self_check: 에이전트 적재 RPC 실행 권한 누락 → %', v_sig using errcode = 'P0001';
    end if;
    if pg_catalog.has_function_privilege('service_role', v_sig, 'EXECUTE') then
      raise exception 'self_check: 에이전트 적재 RPC 가 service_role 에 열려 있음 → %', v_sig
        using errcode = 'P0001';
    end if;
  end loop;

  -- (5) 내부 헬퍼는 클라이언트(anon·authenticated·service_role) 실행 불가
  if pg_catalog.has_function_privilege('anon', 'private.resolve_agent_ingest_key(text)', 'EXECUTE')
     or pg_catalog.has_function_privilege('authenticated', 'private.resolve_agent_ingest_key(text)', 'EXECUTE')
     or pg_catalog.has_function_privilege('service_role', 'private.resolve_agent_ingest_key(text)', 'EXECUTE') then
    raise exception 'self_check: private.resolve_agent_ingest_key 가 클라이언트에 노출됨' using errcode = 'P0001';
  end if;

  -- (6) 키 테이블: 존재 + RLS 켜짐 + 클라이언트 테이블 권한 0
  if not exists (
    select 1
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'private'
       and c.relname = 'agent_ingest_keys'
       and c.relkind = 'r'
       and c.relrowsecurity
  ) then
    raise exception 'self_check: private.agent_ingest_keys 가 없거나 RLS 가 꺼져 있음' using errcode = 'P0001';
  end if;

  if pg_catalog.has_table_privilege('anon', 'private.agent_ingest_keys', 'SELECT')
     or pg_catalog.has_table_privilege('anon', 'private.agent_ingest_keys', 'INSERT')
     or pg_catalog.has_table_privilege('authenticated', 'private.agent_ingest_keys', 'SELECT')
     or pg_catalog.has_table_privilege('authenticated', 'private.agent_ingest_keys', 'INSERT')
     or pg_catalog.has_table_privilege('service_role', 'private.agent_ingest_keys', 'SELECT')
     or pg_catalog.has_table_privilege('service_role', 'private.agent_ingest_keys', 'INSERT') then
    raise exception 'self_check: private.agent_ingest_keys 에 클라이언트 테이블 권한이 있음' using errcode = 'P0001';
  end if;

  -- (7) source_key 부분 고유 인덱스 존재
  if pg_catalog.to_regclass('public.reports_owner_source_key_uidx') is null then
    raise exception 'self_check: public.reports_owner_source_key_uidx 가 없음' using errcode = 'P0001';
  end if;

  raise notice 'self_check: ok — functions=5(definer·search_path 고정), key table=private.agent_ingest_keys(RLS, 클라이언트 권한 0), ingest=anon+authenticated, report source_key unique index=ok';
end $$;

commit;
