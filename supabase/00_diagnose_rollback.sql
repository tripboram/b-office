-- =============================================================================
-- B. Office — V1.2 / 00_diagnose_rollback.sql      ★ 읽기 전용 진단 (ROLLBACK 확인)
-- 대상 프로젝트: b-office-staging 전용  ★ 운영(production) DB 에서 실행하지 않는다
--
-- 목적
--   01_schema.sql 첫 실행이 self_check 에서 멈춘 뒤, **스키마가 실제로 롤백되었는지**
--   (01 이 만든 객체가 하나도 남지 않았는지)를 DB 에 물어 확인한다.
--   CEO 가 "지금 상태"를 판단해 다음 행동(01 재실행 / 02 진행 / 원인 조사)을 고르는 근거다.
--
-- 이 파일이 하는 일 / 하지 않는 일
--   · 하는 일   : 카탈로그(pg_namespace·pg_class·pg_proc·pg_policy·pg_trigger·pg_type)와
--                 행 수를 **SELECT 로만** 읽어 표 한 장으로 보여 준다.
--   · 하지 않는 일: DDL(CREATE/ALTER/DROP)·DML(INSERT/UPDATE/DELETE)·TRUNCATE·VACUUM·
--                 ROLLBACK/COMMIT·set role 등 **어떤 상태 변경도 없다**. 임시 표도 만들지 않는다.
--   · 표를 직접 `select ... from public.tasks` 로 읽지 않고 `query_to_xml(format(...))` 로
--     **존재하는 표만** 읽는다. 그래서 01 이 롤백된 상태(표가 없음)에서도 오류 없이 끝난다.
--
-- 실행 방법
--   Supabase SQL Editor(b-office-staging)에 이 파일 전체를 붙여 넣고 한 번 실행한다.
--   결과는 표 한 장. **첫 줄이 종합 판정**이고, 아래가 항목별 근거다.
--
-- 결과 읽는 법
--   ROLLED_BACK — 01 이 만든 객체가 하나도 없다. **고친 01_schema.sql 을 처음부터 다시 실행하면 된다**
--                 (부분 적용이 남아 있지 않으므로 정리 작업이 필요 없다).
--   APPLIED     — 01 이 정상 적용된 상태다. 02_rpc.sql → 03_verify... 순서로 진행한다.
--   PARTIAL     — 일부만 존재한다. 아래 항목에서 무엇이 있고 무엇이 없는지 확인한 뒤
--                 01 재실행 여부를 판단한다(01 은 if not exists / create or replace 로 재실행 안전).
--   이 파일은 아무것도 바꾸지 않으므로 **몇 번을 실행해도 안전하다.**
-- =============================================================================

with
-- 01 이 만드는 public 도메인 테이블 7개
dom as (
  select c.relname, c.relrowsecurity
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relkind = 'r'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports',
                       'knowledge', 'activity_logs', 'settings')
),
-- 01 이 만드는 private 테이블 2개
priv as (
  select c.relname
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'private'
     and c.relkind = 'r'
     and c.relname in ('app_owners', 'migration_batches')
),
-- RLS 정책(테이블별 개수)
pol as (
  select c.relname as tbl, pg_catalog.count(*) as n
    from pg_catalog.pg_policy p
    join pg_catalog.pg_class c on c.oid = p.polrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports',
                       'knowledge', 'activity_logs', 'settings')
   group by c.relname
),
-- 트리거(테이블별 개수, 내부 트리거 제외)
trg as (
  select c.relname as tbl, pg_catalog.count(*) as n
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and not t.tgisinternal
     and c.relname in ('tasks', 'projects', 'approvals', 'reports',
                       'knowledge', 'activity_logs', 'settings')
   group by c.relname
),
-- 01 이 만드는 함수 11개
fn01 as (
  select pg_catalog.count(*) as n
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where (n.nspname = 'private' and p.proname in ('caller_role', 'is_owner', 'owner_id',
                                                  'assert_human_owner', 'assert_pickle_caller',
                                                  'patch_text', 'patch_date', 'log_event'))
      or (n.nspname = 'public'  and p.proname in ('touch_row', 'task_guard', 'approval_transition_guard'))
),
-- 02 가 추가로 만드는 함수 12개(참고용 — 01 롤백 판정에는 쓰지 않는다)
fn02 as (
  select pg_catalog.count(*) as n
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where (n.nspname = 'private' and p.proname = 'import_setting')
      or (n.nspname = 'public'  and p.proname in ('create_task', 'update_task', 'delete_task',
                                                  'restore_task', 'upsert_setting', 'create_approval',
                                                  'decide_approval', 'import_local_backup',
                                                  'claim_approval', 'complete_approval',
                                                  'reconcile_stale_executions'))
),
-- 존재하는 표만 행 수를 읽는다(표가 없으면 이 목록에 행이 없다 → 오류 없음)
tab as (
  select 'public.' || c.relname as obj,
         (pg_catalog.xpath('/row/c/text()',
            pg_catalog.query_to_xml(
              pg_catalog.format('select count(*) as c from %I.%I', 'public', c.relname),
              false, true, '')))[1]::text::bigint as n
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relkind = 'r'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports',
                       'knowledge', 'activity_logs', 'settings')
  union all
  select 'private.' || c.relname,
         (pg_catalog.xpath('/row/c/text()',
            pg_catalog.query_to_xml(
              pg_catalog.format('select count(*) as c from %I.%I', 'private', c.relname),
              false, true, '')))[1]::text::bigint
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'private'
     and c.relkind = 'r'
     and c.relname in ('app_owners', 'migration_batches')
  union all
  select 'auth.users',
         (pg_catalog.xpath('/row/c/text()',
            pg_catalog.query_to_xml('select count(*) as c from auth.users', false, true, '')))[1]::text::bigint
   where pg_catalog.to_regclass('auth.users') is not null
),
-- 종합 판정 (01 이 만든 객체의 유무만 본다)
verdict as (
  select case
           when (select pg_catalog.count(*) from dom) = 0
            and (select pg_catalog.count(*) from priv) = 0
            and (select coalesce(sum(n), 0) from pol) = 0
            and (select coalesce(sum(n), 0) from trg) = 0
            and pg_catalog.to_regnamespace('private') is null
             then 'ROLLED_BACK — 01 이 만든 객체가 하나도 없다'
           when (select pg_catalog.count(*) from dom) = 7
            and (select pg_catalog.count(*) from priv) = 2
            and (select coalesce(sum(n), 0) from pol) = 25
            and (select coalesce(sum(n), 0) from trg) = 7
             then 'APPLIED — 01 이 정상 적용된 상태'
           else 'PARTIAL — 일부만 존재한다(아래 항목 확인)'
         end as v
)
select ord, section, item, actual, judge
  from (
        -- 0) 종합 판정
        select 0 as ord,
               '0. 종합' as section,
               '01_schema.sql 적용 상태' as item,
               (select v from verdict) as actual,
               case when (select v from verdict) like 'ROLLED_BACK%' then '정리 불필요 — 01 재실행'
                    when (select v from verdict) like 'APPLIED%'     then '02 로 진행'
                    else '원인 확인 필요' end as judge

        union all
        -- 1) 스키마 객체
        select 10, '1. 스키마', 'private 스키마 존재 (기대 1)', a.actual,
               case when a.actual = '1' then 'OK' else '없음' end
          from (select pg_catalog.count(*)::text as actual
                  from pg_catalog.pg_namespace where nspname = 'private') a

        union all
        select 11, '1. 스키마', 'public 도메인 테이블 (기대 7)', a.actual,
               case when a.actual = '7' then 'OK' else '다름' end
          from (select pg_catalog.count(*)::text as actual from dom) a

        union all
        select 12, '1. 스키마', 'private 테이블 (기대 2: app_owners·migration_batches)', a.actual,
               case when a.actual = '2' then 'OK' else '다름' end
          from (select pg_catalog.count(*)::text as actual from priv) a

        union all
        select 13, '1. 스키마', 'public.task_status enum (기대 1)', a.actual,
               case when a.actual = '1' then 'OK' else '없음' end
          from (select pg_catalog.count(*)::text as actual
                  from pg_catalog.pg_type t
                  join pg_catalog.pg_namespace n on n.oid = t.typnamespace
                 where n.nspname = 'public' and t.typname = 'task_status') a

        union all
        select 14, '1. 스키마', '01 헬퍼·가드 함수 (기대 11)', a.actual,
               case when a.actual = '11' then 'OK' else '다름' end
          from (select n::text as actual from fn01) a

        union all
        select 15, '1. 스키마', '02 RPC·이관 함수 (참고 — 01 판정과 무관)', a.actual, '-'
          from (select n::text as actual from fn02) a

        union all
        select 16, '1. 스키마', 'RLS 켜진 도메인 테이블 (기대 7)', a.actual,
               case when a.actual = '7' then 'OK' else '다름' end
          from (select pg_catalog.count(*)::text as actual from dom where relrowsecurity) a

        union all
        select 17, '1. 스키마', 'RLS 정책 (기대 25)', a.actual,
               case when a.actual = '25' then 'OK' else '다름' end
          from (select coalesce(sum(n), 0)::text as actual from pol) a

        union all
        select 18, '1. 스키마', '트리거 (기대 7)', a.actual,
               case when a.actual = '7' then 'OK' else '다름' end
          from (select coalesce(sum(n), 0)::text as actual from trg) a

        union all
        select 19, '1. 스키마', 'public.settings 기본 시드 행 (기대 3)', a.actual,
               case when a.actual = '3' then 'OK'
                    when a.actual = '표 없음' then '표 없음'
                    else '다름' end
          from (select coalesce((select t.n::text from tab t where t.obj = 'public.settings'), '표 없음')
                  as actual) a

        union all
        -- 2) 행 수 (존재하는 표만 나온다)
        select 100 + pg_catalog.row_number() over (order by t.obj) as ord,
               '2. 행 수' as section,
               t.obj || ' 행 수' as item,
               t.n::text as actual,
               case when t.obj = 'auth.users' then '참고' else '참고' end as judge
          from tab t

        union all
        -- 3) 다음 단계
        select 900, '3. 다음 단계', '권장 순서', a.actual, ''
          from (select case when (select v from verdict) like 'ROLLED_BACK%'
                              then '01_schema.sql(고친 판) → 02_rpc.sql → 03_verify_security_and_concurrency.sql'
                            when (select v from verdict) like 'APPLIED%'
                              then '02_rpc.sql → 03_verify_security_and_concurrency.sql'
                            else '01_schema.sql 재실행(재실행 안전) → 02 → 03'
                       end as actual) a
       ) r
 order by ord;
