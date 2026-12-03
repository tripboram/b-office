-- =============================================================================
-- B. Office V1.2 — 04 적용 전/후 확인 (읽기 전용) — H4
--
--   이 파일은 **아무것도 바꾸지 않는다**(SELECT + RAISE NOTICE 만). 함수·권한·데이터를 수정하지 않는다.
--
--   실행 방법
--     1) 04 적용 **전**에 실행 → STATE · DEFINITION_MD5 · DATA 지문을 기록(복사)한다.
--     2) 04_v12_import_concurrency_protection.sql 실행.
--     3) 이 파일을 다시 실행 → STATE=APPLIED 이고 DATA 지문이 1)과 같은지 확인한다.
--        (04 는 테이블을 바꾸지 않으므로 데이터 지문이 달라지면 그 자체가 이상 신호다)
--     4) 적용이 실패했다고 곧바로 롤백하지 말고 **이 파일로 실제 상태부터** 확인한다.
--        · STATE=PARTIAL     → 04 의 일부만 들어갔다. 롤백으로 02 정의까지 되돌린 뒤 다시 적용한다.
--        · STATE=APPLIED     → 이미 정상 적용. 다시 실행해도 안전(멱등).
--        · STATE=ROLLED_BACK → 02 상태. 필요하면 04 를 적용한다.
--
--   STATE 판정
--     APPLIED      public.import_local_backup 이 04 정의(expected_version 가드)이고 헬퍼가 있다
--     PARTIAL      둘 중 하나만 있다(부분 설치) — 반드시 정리한다
--     ROLLED_BACK  02 정의(가드 없음)이고 헬퍼도 없다
--     UNKNOWN      01/02 가 아직 적용되지 않아 판정할 수 없다
-- =============================================================================
with
flag as (
  select
    pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') as oid,
    pg_catalog.to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') as helper,
    case when pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') is null then null
         else pg_catalog.pg_get_functiondef(pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)'))
    end as src
),
d as (
  select f.oid, f.helper, f.src,
         case when f.src is null then null else pg_catalog.md5(f.src) end as sum,
         (f.src is not null and pg_catalog.strpos(f.src, 'expected_version') > 0) as has_version_guard,
         (f.src is not null and pg_catalog.strpos(f.src, 'concurrent_create') > 0) as has_h2_race_guard,
         (f.src is not null and pg_catalog.strpos(f.src, 'setting_versions 필수') > 0) as has_h3_require
    from flag f
)
select 1 as seq, 'STATE' as item,
       case
         when pg_catalog.to_regclass('public.tasks') is null then 'UNKNOWN — 01_schema.sql 이 아직 적용되지 않았습니다'
         when d.oid is null then 'UNKNOWN — public.import_local_backup 이 없습니다(02 미적용)'
         when d.has_version_guard and d.has_h2_race_guard and d.helper is not null then 'APPLIED'
         when d.has_version_guard or d.helper is not null then 'PARTIAL — 04 의 일부만 적용됨(롤백 후 재적용 권장)'
         else 'ROLLED_BACK — 02 정의(04 미적용)'
       end as value
  from d
union all
select 2, 'DEFINITION_MD5', coalesce(d.sum, '(없음)') from d
union all
select 3, 'GUARD', case
         when d.src is null then '(없음)'
         else 'expected_version=' || d.has_version_guard::text
              || ' · h2_race=' || d.has_h2_race_guard::text
              || ' · h3_require=' || d.has_h3_require::text
       end from d
union all
select 4, 'HELPER(private.import_setting_guarded)',
       case when d.helper is null then '없음' else '있음(' || d.helper::text || ')' end
  from d
union all
select 5, 'EXECUTE(authenticated/anon/service_role)',
       case when d.oid is null then '(함수 없음)'
            else pg_catalog.has_function_privilege('authenticated', d.oid, 'execute')::text
                 || ' / ' || pg_catalog.has_function_privilege('anon', d.oid, 'execute')::text
                 || ' / ' || pg_catalog.has_function_privilege('service_role', d.oid, 'execute')::text
       end
  from d
union all
select 6, 'DEFINER/SEARCH_PATH',
       case when d.oid is null then '(함수 없음)'
            when exists (select 1 from pg_catalog.pg_proc p
                          where p.oid = d.oid
                            and p.prosecdef
                            and exists (select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
                                         where c.cfg = 'search_path=""'))
            then 'ok(security definer · search_path 고정)'
            else '다름 — 확인 필요'
       end
  from d
order by seq;

-- -----------------------------------------------------------------------------
-- 데이터 불변 확인 — 테이블이 있으면 행 수와 내용 지문(md5)을 NOTICE 로 남긴다.
--   같은 값을 적용 전/후에 비교한다. 테이블이 없으면(01 미적용) 건너뛴다.
-- -----------------------------------------------------------------------------
do $$
declare
  v_t text;
  v_n bigint;
  v_sum text;
  r   record;
begin
  for r in
    select * from (values ('public.tasks'), ('public.settings'), ('public.activity_logs')) as x(t)
  loop
    if pg_catalog.to_regclass(r.t) is null then
      raise notice 'DATA %: (테이블 없음)', r.t;
      continue;
    end if;

    execute pg_catalog.format('select count(*) from %s', r.t) into v_n;
    execute pg_catalog.format(
      'select coalesce(pg_catalog.md5(pg_catalog.string_agg(x::text, %L order by x.ctid)), %L) from %s x',
      '|', 'empty', r.t) into v_sum;

    raise notice 'DATA %: rows=% md5=%', r.t, v_n, v_sum;
  end loop;

  if pg_catalog.to_regclass('public.tasks') is not null then
    execute 'select count(*) from public.tasks where deleted_at is not null' into v_n;
    raise notice 'DATA public.tasks(deleted): rows=%', v_n;
  end if;
end $$;
