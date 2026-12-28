-- =============================================================================
-- B. Office V1.3a — 05 적용 후 확인(읽기 전용)
--   실행 결과를 그대로 복사해 보고에 붙인다. 아무것도 쓰지 않는다.
-- =============================================================================
select 'objects' as check, pg_catalog.count(*)::text as value
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
 where (n.nspname = 'public' and p.proname in
        ('create_report', 'update_report', 'delete_report', 'cancel_approval', 'import_desk_item'))
    or (n.nspname = 'private' and p.proname like 'v13\_%')
having pg_catalog.count(*) = 10;

select 'desk_inbox' as check,
       (pg_catalog.to_regclass('public.desk_inbox') is not null)::text as exists,
       coalesce((select relrowsecurity from pg_catalog.pg_class where oid = 'public.desk_inbox'::regclass)::text, '-') as rls;

select 'grants' as check, p.proname, r.rolname,
       pg_catalog.has_function_privilege(r.rolname, p.oid, 'EXECUTE') as can_execute
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  cross join (values ('anon'), ('authenticated'), ('service_role')) as r(rolname)
 where n.nspname = 'public'
   and p.proname in ('create_report', 'update_report', 'delete_report', 'cancel_approval', 'import_desk_item')
 order by p.proname, r.rolname;

select 'counts' as check,
       (select pg_catalog.count(*) from public.reports) as reports,
       (select pg_catalog.count(*) from public.approvals) as approvals,
       (select pg_catalog.count(*) from public.desk_inbox) as inbox,
       (select pg_catalog.count(*) from public.activity_logs) as logs;
