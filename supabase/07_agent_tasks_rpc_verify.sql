-- =============================================================================
-- B. Office V1.3b — 07 적용 후 확인(읽기 전용)
--   실행 결과를 그대로 복사해 보고에 붙인다. 아무것도 쓰지 않는다.
--   (토큰 해시·평문 토큰은 출력하지 않는다)
-- =============================================================================

-- 1) 객체 존재 여부
with expected(sig) as (
  values
    ('public.ingest_agent_task(text,text,text,text,text,smallint,text,date,jsonb)')
)
select 'objects' as check,
       pg_catalog.string_agg(e.sig, ', ' order by e.sig)
         filter (where pg_catalog.to_regprocedure(e.sig) is null) is null as pass,
       pg_catalog.count(*) filter (where pg_catalog.to_regprocedure(e.sig) is null) as missing_count,
       pg_catalog.count(*) as expected_count
  from expected e;

-- 2) definer + search_path='' 고정
with expected(sig) as (
  values
    ('public.ingest_agent_task(text,text,text,text,text,smallint,text,date,jsonb)')
)
select 'definer_search_path' as check,
       pg_catalog.string_agg(e.sig, ', ' order by e.sig)
         filter (where p.oid is null
                    or not p.prosecdef
                    or not exists (
                         select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
                          where c.cfg = 'search_path=""'
                       )) is null as pass
  from expected e
  left join pg_catalog.pg_proc p on p.oid = pg_catalog.to_regprocedure(e.sig);

-- 3) 함수별 실행 권한(역할별) — 기대값과 실제
with expected(sig, role_name, can_execute) as (
  values
    ('public.ingest_agent_task(text,text,text,text,text,smallint,text,date,jsonb)', 'anon', true),
    ('public.ingest_agent_task(text,text,text,text,text,smallint,text,date,jsonb)', 'authenticated', true),
    ('public.ingest_agent_task(text,text,text,text,text,smallint,text,date,jsonb)', 'service_role', false),
    ('private.resolve_agent_ingest_key(text)', 'anon', false),
    ('private.resolve_agent_ingest_key(text)', 'authenticated', false),
    ('private.resolve_agent_ingest_key(text)', 'service_role', false)
),
actual as (
  select e.sig, e.role_name, e.can_execute as expected,
         coalesce(pg_catalog.has_function_privilege(e.role_name, e.sig, 'EXECUTE'), false) as actual
    from expected e
)
select 'function_grants' as check,
       bool_and(expected = actual) as pass,
       pg_catalog.string_agg(sig || ' / ' || role_name || ' (기대=' || expected || ', 실제=' || actual || ')',
                             ' ‖ ' order by sig, role_name)
         filter (where expected <> actual) as mismatches
  from actual;

-- 4) 도메인 테이블은 읽기 전용 유지(클라이언트 쓰기 권한 0)
select 'tasks_read_only' as check,
       (not pg_catalog.has_table_privilege('anon', 'public.tasks', 'INSERT')
        and not pg_catalog.has_table_privilege('anon', 'public.tasks', 'SELECT')
        and not pg_catalog.has_table_privilege('authenticated', 'public.tasks', 'INSERT')
        and not pg_catalog.has_table_privilege('authenticated', 'public.tasks', 'UPDATE')
        and not pg_catalog.has_table_privilege('authenticated', 'public.tasks', 'DELETE')) as pass;

-- 5) 멱등 인덱스·적재 키 테이블(06) 확인
select 'idem_index' as check,
       (pg_catalog.to_regclass('public.tasks_owner_idem_uidx') is not null) as exists,
       (select pg_catalog.pg_get_indexdef(c.oid)
          from pg_catalog.pg_class c
         where c.oid = pg_catalog.to_regclass('public.tasks_owner_idem_uidx')) as index_def;

select 'ingest_keys' as check,
       (pg_catalog.to_regclass('private.agent_ingest_keys') is not null) as exists,
       (pg_catalog.to_regprocedure('private.resolve_agent_ingest_key(text)') is not null) as resolver_exists,
       (select pg_catalog.count(*) from private.agent_ingest_keys) as keys,
       (select pg_catalog.count(*) from private.agent_ingest_keys
         where enabled = true and revoked_at is null) as active_keys;

-- 6) 현재 상태 요약(읽기 전용 · 토큰 해시 없음)
select 'counts' as check,
       (select pg_catalog.count(*) from public.tasks) as tasks,
       (select pg_catalog.count(*) from public.tasks where idempotency_key is not null) as tasks_with_idem_key,
       (select pg_catalog.count(*) from public.tasks where user_edited = true) as tasks_user_edited,
       (select pg_catalog.count(*) from public.tasks where deleted_at is not null) as tasks_deleted,
       (select pg_catalog.count(*) from public.activity_logs where action = 'task.ingest') as task_ingest_logs;

-- 7) 에이전트 체크리스트 적재 이력(최근 10건)
select 'recent_task_ingest_logs' as check,
       created_at, actor, action, entity_type, ('id:' || pg_catalog.left(entity_id, 8)) as entity_ref,
       channel, token_id
  from public.activity_logs
 where action = 'task.ingest'
 order by created_at desc
 limit 10;

-- 8) 에이전트가 적재한 체크리스트 항목 요약(최근 10건)
select 'recent_ingested_tasks' as check,
       created_at, updated_at, part_id, title, status, priority, assignee, due_date,
       source, case when user_edited then 'Y' else 'N' end as user_edited,
       case when deleted_at is not null then 'Y' else 'N' end as deleted,
       version, idempotency_key
  from public.tasks
 where idempotency_key is not null
 order by created_at desc
 limit 10;
