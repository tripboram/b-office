-- =============================================================================
-- B. Office V1.3b — 06 적용 후 확인(읽기 전용)
--   실행 결과를 그대로 복사해 보고에 붙인다. 아무것도 쓰지 않는다.
--   (토큰 해시·평문 토큰은 출력하지 않는다)
-- =============================================================================

-- 1) 객체 5개 함수 존재 여부
with expected(sig) as (
  values
    ('public.set_agent_ingest_key(text,text,text)'),
    ('public.revoke_agent_ingest_key(text)'),
    ('public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)'),
    ('public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)'),
    ('private.resolve_agent_ingest_key(text)')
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
    ('public.set_agent_ingest_key(text,text,text)'),
    ('public.revoke_agent_ingest_key(text)'),
    ('public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)'),
    ('public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)'),
    ('private.resolve_agent_ingest_key(text)')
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
    ('public.set_agent_ingest_key(text,text,text)', 'anon', false),
    ('public.set_agent_ingest_key(text,text,text)', 'authenticated', true),
    ('public.set_agent_ingest_key(text,text,text)', 'service_role', false),
    ('public.revoke_agent_ingest_key(text)', 'anon', false),
    ('public.revoke_agent_ingest_key(text)', 'authenticated', true),
    ('public.revoke_agent_ingest_key(text)', 'service_role', false),
    ('public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)', 'anon', true),
    ('public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)', 'authenticated', true),
    ('public.ingest_agent_report(text,text,text,text,text,date,date,jsonb)', 'service_role', false),
    ('public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)', 'anon', true),
    ('public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)', 'authenticated', true),
    ('public.ingest_agent_approval(text,text,text,text,jsonb,text,timestamptz)', 'service_role', false),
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

-- 4) 키 테이블·RLS·클라이언트 권한·인덱스
select 'key_table' as check,
       (pg_catalog.to_regclass('private.agent_ingest_keys') is not null) as exists,
       coalesce((select c.relrowsecurity
                   from pg_catalog.pg_class c
                   join pg_catalog.pg_namespace n on n.oid = c.relnamespace
                  where n.nspname = 'private' and c.relname = 'agent_ingest_keys'), false) as rls,
       (not pg_catalog.has_table_privilege('anon', 'private.agent_ingest_keys', 'SELECT')
        and not pg_catalog.has_table_privilege('anon', 'private.agent_ingest_keys', 'INSERT')
        and not pg_catalog.has_table_privilege('authenticated', 'private.agent_ingest_keys', 'SELECT')
        and not pg_catalog.has_table_privilege('authenticated', 'private.agent_ingest_keys', 'INSERT')
        and not pg_catalog.has_table_privilege('service_role', 'private.agent_ingest_keys', 'SELECT')) as no_client_privilege;

select 'source_key_index' as check,
       (pg_catalog.to_regclass('public.reports_owner_source_key_uidx') is not null) as exists,
       (select pg_catalog.pg_get_indexdef(c.oid)
          from pg_catalog.pg_class c
         where c.oid = pg_catalog.to_regclass('public.reports_owner_source_key_uidx')) as index_def;

-- 5) 현재 상태 요약(읽기 전용 · 토큰 해시 없음)
select 'counts' as check,
       (select pg_catalog.count(*) from public.reports) as reports,
       (select pg_catalog.count(*) from public.approvals) as approvals,
       (select pg_catalog.count(*) from public.activity_logs) as activity_logs,
       (select pg_catalog.count(*) from private.agent_ingest_keys) as ingest_keys,
       (select pg_catalog.count(*) from private.agent_ingest_keys
         where enabled = true and revoked_at is null) as active_keys;

select 'ingest_keys_state' as check,
       label, actor, enabled, created_at, last_used_at, revoked_at
  from private.agent_ingest_keys
 order by created_at asc, label asc;

-- 6) 에이전트 적재 이력(최근 10건)
select 'recent_ingest_logs' as check,
       created_at, actor, action, entity_type, entity_id, token_id
  from public.activity_logs
 where action in ('report.ingest', 'approval.ingest_request')
 order by created_at desc
 limit 10;
