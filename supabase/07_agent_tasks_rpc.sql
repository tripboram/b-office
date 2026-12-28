-- =============================================================================
-- B. Office V1.3b — 에이전트 체크리스트(업무) 적재 SQL (07)
--
-- 대상 프로젝트 : B. Office Supabase (스테이징 우선, 운영은 대표 승인 후)
-- 실행 순서     : 01_schema.sql → 02_rpc.sql → (05_v13_rpc.sql) → 06_drive_sync_rpc.sql → 이 파일(07)
--                 (06 의 private.resolve_agent_ingest_key 를 인증에 재사용한다. pgcrypto 불필요)
-- 외부 확장     : 없음.
--
-- 이 파일이 하는 일
--   ① public.ingest_agent_task — 에이전트가 체크리스트 항목(public.tasks) 하나를 적재한다.
--        · 인증: p_token 을 06 의 private.resolve_agent_ingest_key(p_token) 로 검증한다.
--                (실패 시 invalid_ingest_key — 06 과 같은 오류)
--        · owner_id 는 요청 본문이 아니라 키 행(owner_id)에서 나온다.
--        · source 는 키의 actor('pickle' | 'gpt')로만 정해진다(요청자가 바꿀 수 없다).
--        · idempotency_key(예: drive:<file_id>:task:1) 기준 멱등 생성/갱신:
--            - 없으면 INSERT (status='open', user_edited=false, version=1)  → created
--            - 대표가 삭제한 행(deleted_at is not null)은 되살리지 않는다     → blocked_deleted
--            - 대표가 앱에서 고치거나 체크한 행(user_edited = true)은
--              어떤 필드도 덮어쓰지 않는다                                   → blocked_user_edited
--            - user_edited=false 인 살아 있는 행은 내용이 바뀐 경우에만
--              title·detail·priority·due_date·assignee·metadata·source 를 갱신 → updated
--              내용이 같으면 아무것도 쓰지 않는다                            → unchanged
--        · status 는 건드리지 않는다. INSERT 는 항상 'open' 으로만 만든다.
--          완료 체크(status='done')·수정·삭제는 대표 로그인 세션의 update_task /
--          delete_task 로만 일어나며, 그 순간 user_edited=true 가 되어 이후 적재가 막힌다.
--        · 승인(approvals)·보고서(reports)·설정(settings)·소유자(app_owners)는 건드리지 않는다.
--        · 실제 쓰기(created/updated)는 activity_logs
--          (action='task.ingest', actor=키의 actor, channel='api', token_id=키 label)에 남는다.
--   ② 적용 결과 자기점검 (8절) — 기대와 다르면 이 파일 전체가 롤백된다.
--   ③ 이 파일은 새 테이블·인덱스를 만들지 않는다. 01 의 tasks_owner_idem_uidx 를 그대로 쓴다.
--
-- 안전 규칙
--   · security definer + set search_path = '' + 모든 객체 스키마 한정.
--   · SQL 특수 구문(NULLIF·COALESCE·CASE 등)은 pg_catalog 로 한정하지 않는다.
--   · 한 트랜잭션(begin; ... commit;)이다.
--   · 실행 권한은 anon, authenticated 에만 준다(service_role 불가 — 06 적재 키 체계와 동일).
--
-- 롤백 : 07_agent_tasks_rpc_rollback.sql (이 파일이 만든 함수만 지운다. tasks·로그 데이터는 남긴다)
-- 검증 : 07_agent_tasks_rpc_verify.sql (읽기 전용)
-- =============================================================================
begin;

-- -----------------------------------------------------------------------------
-- 0) 전제 확인 — 01_schema.sql 과 06_drive_sync_rpc.sql 이 먼저 적용되어 있어야 한다
--    없으면 이 파일 전체가 롤백된다(부분 적용 방지).
-- -----------------------------------------------------------------------------
do $$
declare
  v_missing text;
  v_trig    integer;
begin
  if pg_catalog.to_regclass('public.tasks') is null
     or pg_catalog.to_regclass('public.activity_logs') is null then
    raise exception 'v12_schema_required: 01_schema.sql 을 먼저 적용하세요(public.tasks·activity_logs 없음)'
      using errcode = 'P0001';
  end if;

  if pg_catalog.to_regclass('private.app_owners') is null then
    raise exception 'v12_schema_required: private.app_owners 가 없습니다 — 01_schema.sql 을 먼저 적용하세요'
      using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(s.sig, ', ' order by s.sig)
    into v_missing
    from pg_catalog.unnest(array[
           'private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)'
         ]) as s(sig)
   where pg_catalog.to_regprocedure(s.sig) is null;

  if v_missing is not null then
    raise exception 'v12_rpc_required: % — 01_schema.sql / 02_rpc.sql 을 먼저 적용하세요', v_missing
      using errcode = 'P0001';
  end if;

  -- 06 (적재 키 보관소·토큰 검증 헬퍼)이 먼저 있어야 한다.
  if pg_catalog.to_regclass('private.agent_ingest_keys') is null
     or pg_catalog.to_regprocedure('private.resolve_agent_ingest_key(text)') is null then
    raise exception 'v13b_06_required: 06_drive_sync_rpc.sql 을 먼저 적용하세요(private.agent_ingest_keys / resolve_agent_ingest_key 없음)'
      using errcode = 'P0001';
  end if;

  -- 같은 idempotency_key 로 두 번 쌓이지 않게 하는 부분 고유 인덱스(01_schema 가 만든다)
  if pg_catalog.to_regclass('public.tasks_owner_idem_uidx') is null then
    raise exception 'v12_index_required: public.tasks_owner_idem_uidx 가 없습니다 — 01_schema.sql 을 다시 확인하세요'
      using errcode = 'P0001';
  end if;

  -- tasks 의 version·updated_at 단일 증가 경로(task_guard)가 활성인지 확인
  select pg_catalog.count(*)
    into v_trig
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname = 'tasks'
     and t.tgname = 'tasks_guard'
     and not t.tgisinternal
     and t.tgenabled <> 'D';

  if v_trig <> 1 then
    raise exception 'v12_trigger_required: tasks_guard 가 없습니다 — 01_schema.sql 을 다시 확인하세요'
      using errcode = 'P0001';
  end if;

  if pg_catalog.to_regclass('auth.users') is null then
    raise exception 'missing_schema: auth.users — Supabase 프로젝트의 SQL Editor에서 실행해야 합니다.'
      using errcode = 'P0001';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 1) 에이전트 체크리스트 적재 — public.ingest_agent_task
--
--    호출 권한: anon, authenticated (에이전트는 publishable/anon 키 + p_token 으로 호출)
--    인자
--      p_token           : 06 에서 등록한 적재 토큰 원문(DB 에 저장하지 않는다)
--      p_idempotency_key : 예) drive:<file_id>:task:1 — 8~200자(앞뒤 공백 제거)
--      p_part_id         : CHIEF | BUSINESS | BRAND | MEDIA | FINANCE | LIFE | LAB
--      p_title           : 1~500자
--      p_detail          : 선택(null 허용)
--      p_priority        : 1~3 (기본 2)
--      p_assignee        : ceo | pickle | gpt | unassigned (기본 'ceo')
--      p_due_date        : date, 선택(null 허용)
--      p_metadata        : jsonb object (기본 '{}'). 예: {"agent":"muse"} 등 자유.
--                          metadata.source_key 는 쓰지 않는다(tasks 에는 source_key 개념이 없다).
--    반환
--      status : created | updated | unchanged | blocked_user_edited | blocked_deleted
--      + task_id, version, idempotency_key, part_id, assignee, message
--
--    ★ 이 함수가 절대 하지 않는 일
--      · 대표가 체크(status='done')·수정한 행(user_edited=true) 덮어쓰기
--      · 삭제(soft delete: deleted_at)된 행 복원 / 어떤 행도 삭제
--      · status 변경(항상 INSERT 는 'open', UPDATE 는 status 를 SET 목록에 넣지 않는다)
--      · 승인·반려·취소, 보고서·설정·소유자 변경
-- -----------------------------------------------------------------------------
create or replace function public.ingest_agent_task(
  p_token           text,
  p_idempotency_key text,
  p_part_id         text,
  p_title           text,
  p_detail          text default null,
  p_priority        smallint default 2,
  p_assignee        text default 'ceo',
  p_due_date        date default null,
  p_metadata        jsonb default '{}'::jsonb
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_key      private.agent_ingest_keys;
  v_owner    uuid;
  v_actor    text;
  v_idem     text;
  v_part     text;
  v_title    text;
  v_detail   text;
  v_priority smallint;
  v_assignee text;
  v_meta     jsonb;
  v_old      public.tasks;
  v_new      public.tasks;
begin
  -- 1) 토큰 검증 — 실패 시 invalid_ingest_key(P0001). owner·actor 는 키 행에서만 나온다.
  v_key   := private.resolve_agent_ingest_key(p_token);
  v_owner := v_key.owner_id;
  v_actor := v_key.actor;

  if v_actor not in ('pickle', 'gpt') then
    raise exception 'invalid_ingest_key' using errcode = 'P0001';
  end if;

  -- 2) 입력 검증 (01_schema 의 tasks CHECK + update_task 규칙과 같은 기준)
  v_idem := pg_catalog.btrim(coalesce(p_idempotency_key, ''));
  if pg_catalog.char_length(v_idem) not between 8 and 200 then
    raise exception 'invalid_idempotency_key: 8~200자입니다' using errcode = '22023';
  end if;

  v_part := pg_catalog.upper(pg_catalog.btrim(coalesce(p_part_id, '')));
  if v_part not in ('CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB') then
    raise exception 'invalid_part_id: % — CHIEF·BUSINESS·BRAND·MEDIA·FINANCE·LIFE·LAB 중 하나입니다',
      coalesce(p_part_id, '(null)') using errcode = '22023';
  end if;

  v_title := pg_catalog.btrim(coalesce(p_title, ''));
  if pg_catalog.char_length(v_title) not between 1 and 500 then
    raise exception 'invalid_title: 제목은 1~500자입니다' using errcode = '22023';
  end if;

  v_detail := nullif(pg_catalog.btrim(coalesce(p_detail, '')), '');

  if p_priority is null or p_priority not between 1 and 3 then
    raise exception 'invalid_priority: % — 1~3 사이의 정수입니다', coalesce(p_priority::text, '(null)')
      using errcode = '22023';
  end if;
  v_priority := p_priority;

  v_assignee := pg_catalog.lower(pg_catalog.btrim(coalesce(p_assignee, '')));
  if v_assignee not in ('ceo', 'pickle', 'gpt', 'unassigned') then
    raise exception 'invalid_assignee: % — ceo·pickle·gpt·unassigned 중 하나입니다',
      coalesce(p_assignee, '(null)') using errcode = '22023';
  end if;

  if p_metadata is not null and pg_catalog.jsonb_typeof(p_metadata) <> 'object' then
    raise exception 'invalid_metadata: object 여야 합니다' using errcode = '22023';
  end if;
  v_meta := coalesce(p_metadata, '{}'::jsonb);

  -- 3) 같은 owner·idempotency_key 동시 호출을 트랜잭션 범위로 직렬화한다(없는 행 동시 INSERT 경쟁 방지).
  perform pg_catalog.pg_advisory_xact_lock(
            pg_catalog.hashtextextended(v_owner::text || ':task:' || v_idem, 0));

  -- 4) 기존 행 확인 — 삭제된 행도 포함해 잠근다(되살리지 않기 위해).
  --    tasks_owner_idem_uidx (owner_id, idempotency_key) 가 같은 키의 행을 하나만 허용한다.
  select * into v_old
    from public.tasks t
   where t.owner_id = v_owner
     and t.idempotency_key = v_idem
   order by t.created_at asc, t.id asc
   limit 1
   for update;

  if v_old.id is not null then
    -- 4-1) 대표가 삭제한 항목은 되살리지 않는다(복원은 대표 세션 전용 restore_task).
    --      삭제는 user_edited=true 도 함께 세우므로 삭제 확인을 먼저 한다.
    if v_old.deleted_at is not null then
      return pg_catalog.jsonb_build_object(
        'status',          'blocked_deleted',
        'task_id',         v_old.id,
        'version',         v_old.version,
        'idempotency_key', v_idem,
        'part_id',         v_old.part_id,
        'assignee',        v_old.assignee,
        'message',         '대표가 삭제한 항목은 자동으로 되살리지 않습니다'
      );
    end if;

    -- 4-2) 대표가 앱에서 직접 고치거나 체크한 항목은 어떤 필드도 건드리지 않는다.
    if v_old.user_edited then
      return pg_catalog.jsonb_build_object(
        'status',          'blocked_user_edited',
        'task_id',         v_old.id,
        'version',         v_old.version,
        'idempotency_key', v_idem,
        'part_id',         v_old.part_id,
        'assignee',        v_old.assignee,
        'message',         '대표가 직접 수정·체크한 항목은 자동으로 덮어쓰지 않습니다'
      );
    end if;

    -- 4-3) 내용이 같으면 아무것도 쓰지 않는다(version 증가 없음·로그 없음).
    --      비교 대상: title·detail·priority·due_date·assignee·metadata + 키의 actor(source).
    if v_old.title = v_title
       and v_old.detail is not distinct from v_detail
       and v_old.priority = v_priority
       and v_old.due_date is not distinct from p_due_date
       and v_old.assignee = v_assignee
       and v_old.metadata = v_meta
       and v_old.source = v_actor then
      return pg_catalog.jsonb_build_object(
        'status',          'unchanged',
        'task_id',         v_old.id,
        'version',         v_old.version,
        'idempotency_key', v_idem,
        'part_id',         v_old.part_id,
        'assignee',        v_old.assignee,
        'message',         '같은 내용이 이미 저장되어 있습니다'
      );
    end if;

    -- 4-4) 내용이 바뀐 경우에만 갱신(version·updated_at 은 tasks_guard 트리거가 +1).
    --      status·completed_at·user_edited·deleted_at 은 SET 목록에 넣지 않는다.
    --      part_id 는 키(항목)를 만든 이후에 바꾸지 않는다(파트 이동은 대표가 앱에서).
    update public.tasks t
       set title    = v_title,
           detail   = v_detail,
           priority = v_priority,
           due_date = p_due_date,
           assignee = v_assignee,
           metadata = v_meta,
           source   = v_actor
     where t.id = v_old.id
       and t.owner_id = v_owner
       and t.deleted_at is null
       and t.user_edited = false
       and t.idempotency_key = v_idem
    returning * into v_new;

    if v_new.id is null then
      -- 동시에 대표가 고치거나 삭제한 경우: 상태를 다시 읽어 blocked_* 로 돌려준다.
      select * into v_new
        from public.tasks t
       where t.id = v_old.id
         and t.owner_id = v_owner;

      if v_new.deleted_at is not null then
        return pg_catalog.jsonb_build_object(
          'status',          'blocked_deleted',
          'task_id',         v_new.id,
          'version',         v_new.version,
          'idempotency_key', v_idem,
          'part_id',         v_new.part_id,
          'assignee',        v_new.assignee,
          'message',         '대표가 삭제한 항목은 자동으로 되살리지 않습니다'
        );
      end if;

      return pg_catalog.jsonb_build_object(
        'status',          'blocked_user_edited',
        'task_id',         v_new.id,
        'version',         v_new.version,
        'idempotency_key', v_idem,
        'part_id',         v_new.part_id,
        'assignee',        v_new.assignee,
        'message',         '대표가 직접 수정·체크한 항목은 자동으로 덮어쓰지 않습니다'
      );
    end if;

    perform private.log_event(
      v_owner,
      v_actor,
      'task.ingest',
      'task',
      v_new.id::text,
      pg_catalog.jsonb_build_object('version', v_old.version, 'title', v_old.title,
                                    'priority', v_old.priority, 'assignee', v_old.assignee,
                                    'due_date', v_old.due_date),
      pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title,
                                    'priority', v_new.priority, 'assignee', v_new.assignee,
                                    'due_date', v_new.due_date,
                                    'idempotency_key', v_idem),
      v_idem || ':v' || v_new.version::text,
      pg_catalog.gen_random_uuid()::text,
      'api',
      v_key.label
    );

    return pg_catalog.jsonb_build_object(
      'status',          'updated',
      'task_id',         v_new.id,
      'version',         v_new.version,
      'idempotency_key', v_idem,
      'part_id',         v_new.part_id,
      'assignee',        v_new.assignee,
      'message',         '기존 항목을 갱신했습니다'
    );
  end if;

  -- 5) 신규 항목 — 항상 status='open', user_edited=false, source=키의 actor 로 만든다.
  insert into public.tasks (
    owner_id, part_id, title, detail, status, priority, assignee, due_date,
    source, idempotency_key, user_edited, metadata
  ) values (
    v_owner, v_part, v_title, v_detail, 'open', v_priority, v_assignee, p_due_date,
    v_actor, v_idem, false, v_meta
  )
  returning * into v_new;

  perform private.log_event(
    v_owner,
    v_actor,
    'task.ingest',
    'task',
    v_new.id::text,
    null,
    pg_catalog.jsonb_build_object('version', v_new.version, 'title', v_new.title,
                                  'priority', v_new.priority, 'assignee', v_new.assignee,
                                  'due_date', v_new.due_date,
                                  'idempotency_key', v_idem),
    v_idem || ':v' || v_new.version::text,
    pg_catalog.gen_random_uuid()::text,
    'api',
    v_key.label
  );

  return pg_catalog.jsonb_build_object(
    'status',          'created',
    'task_id',         v_new.id,
    'version',         v_new.version,
    'idempotency_key', v_idem,
    'part_id',         v_new.part_id,
    'assignee',        v_new.assignee,
    'message',         '새 체크리스트 항목으로 저장했습니다'
  );
end;
$$;

comment on function public.ingest_agent_task(text, text, text, text, text, smallint, text, date, jsonb) is
  '에이전트(anon·authenticated, 토큰 검증) 체크리스트 적재. idempotency_key 기준 created/updated/unchanged/blocked_user_edited/blocked_deleted. 대표 수정·체크·삭제 보호, status 변경·삭제 불가.';

revoke all on function public.ingest_agent_task(text, text, text, text, text, smallint, text, date, jsonb)
  from public, anon, authenticated, service_role;
grant execute on function public.ingest_agent_task(text, text, text, text, text, smallint, text, date, jsonb)
  to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 2) 적용 결과 자기점검 — 기대와 다르면 여기서 실패하고 전체가 롤백된다
-- -----------------------------------------------------------------------------
do $$
declare
  v_sig text := 'public.ingest_agent_task(text,text,text,text,text,smallint,text,date,jsonb)';
  v_oid oid;
  v_def boolean;
  v_sp  boolean;
begin
  -- (1) 함수 존재
  v_oid := pg_catalog.to_regprocedure(v_sig);
  if v_oid is null then
    raise exception 'self_check: public.ingest_agent_task 정의 누락' using errcode = 'P0001';
  end if;

  -- (2) security definer + search_path='' 고정
  select p.prosecdef,
         exists (
           select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
            where c.cfg = 'search_path=""'
         )
    into v_def, v_sp
    from pg_catalog.pg_proc p
   where p.oid = v_oid;

  if v_def is not true or v_sp is not true then
    raise exception 'self_check: ingest_agent_task definer/search_path 위반(definer=%, search_path_fixed=%)',
      v_def, v_sp using errcode = 'P0001';
  end if;

  -- (3) 실행 권한: anon·authenticated 만 가능, service_role 불가
  if not pg_catalog.has_function_privilege('anon', v_sig, 'EXECUTE')
     or not pg_catalog.has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'self_check: ingest_agent_task 실행 권한 누락(anon·authenticated)' using errcode = 'P0001';
  end if;

  if pg_catalog.has_function_privilege('service_role', v_sig, 'EXECUTE') then
    raise exception 'self_check: ingest_agent_task 가 service_role 에 열려 있음' using errcode = 'P0001';
  end if;

  -- (4) 인증 헬퍼(06)는 클라이언트에 노출되지 않는다
  if pg_catalog.has_function_privilege('anon', 'private.resolve_agent_ingest_key(text)', 'EXECUTE')
     or pg_catalog.has_function_privilege('authenticated', 'private.resolve_agent_ingest_key(text)', 'EXECUTE')
     or pg_catalog.has_function_privilege('service_role', 'private.resolve_agent_ingest_key(text)', 'EXECUTE') then
    raise exception 'self_check: private.resolve_agent_ingest_key 가 클라이언트에 노출됨' using errcode = 'P0001';
  end if;

  -- (5) 도메인 테이블은 여전히 클라이언트 쓰기 권한 0 (읽기 전용 A안)
  if pg_catalog.has_table_privilege('anon', 'public.tasks', 'INSERT')
     or pg_catalog.has_table_privilege('authenticated', 'public.tasks', 'INSERT')
     or pg_catalog.has_table_privilege('authenticated', 'public.tasks', 'UPDATE')
     or pg_catalog.has_table_privilege('authenticated', 'public.tasks', 'DELETE') then
    raise exception 'self_check: public.tasks 에 클라이언트 쓰기 권한이 있음' using errcode = 'P0001';
  end if;

  -- (6) 멱등 인덱스 존재
  if pg_catalog.to_regclass('public.tasks_owner_idem_uidx') is null then
    raise exception 'self_check: public.tasks_owner_idem_uidx 가 없음' using errcode = 'P0001';
  end if;

  raise notice 'self_check: ok — function=ingest_agent_task(definer·search_path 고정), grants=anon+authenticated(service_role 불가), tasks read-only 유지, idem index=ok';
end $$;

commit;
