-- =============================================================================
-- B. Office — V1.2 / 03_verify_security_and_concurrency.sql
-- 대상 프로젝트: b-office-staging 전용  ★ 운영(production) DB 에서 실행 금지
-- 기준 문서   : docs/SUPABASE_DESIGN.md 6.2 · 12.1 · 12.2 (A~D)
--               docs/V1.2_MIGRATION_AND_TEST_PLAN.md
-- 작성        : CHIEF & COO Bella (dev 브랜치 전용, Pre-SQL 준비 단계)
--
-- 실행 전제
--   · 01_schema.sql → 02_rpc.sql 이 먼저 적용되어 있어야 한다.
--   · private.app_owners 에 소유자 1행이 있어야 한다(16.2 5단계 후).
--   · Supabase SQL Editor(postgres 역할)에서 실행한다.
--
-- 안전장치(스테이징을 깨끗하게 유지)
--   · 합성 데이터만 쓴다(제목·ID 모두 'verify-' 접두사). 실제 업무 데이터는 만들지 않는다.
--   · 스크립트 전체가 하나의 트랜잭션이다. 중간에 예상 밖 오류로 멈추면 전부 롤백되어 아무것도 남지 않는다.
--   · 정상 종료 시 마지막 "정리" 단계가 합성 업무·결재·설정·로그를 삭제하고, 이관 테스트가 덮어쓴 기존 설정 값은
--     백업본으로 되돌린다(version 숫자는 트리거 특성상 증가한 채로 남는다 — 값은 원복).
--   · 결과는 세션 임시 테이블(verify_results)에만 쌓인다. 실제 스키마에 검증용 객체를 만들지 않는다.
--
-- 결과 읽는 법
--   마지막 SELECT 의 첫 줄이 요약(FAIL/SKIP/PASS 개수), 그 아래가 항목별 결과다.
--   FAIL 이 있으면 12.2 해당 항목을 고친 뒤 다시 실행한다. SKIP 은 이 환경에서 자동 확인이 불가능한 항목이다.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. 전제 확인 — 소유자가 등록되어 있지 않으면 검증할 대상이 없다
-- -----------------------------------------------------------------------------
do $$
declare
  v_n integer;
begin
  select pg_catalog.count(*) into v_n from private.app_owners;
  if v_n <> 1 then
    raise exception 'verify precondition: private.app_owners 가 %행입니다. 소유자 1명을 등록한 뒤 다시 실행하세요.', v_n
      using errcode = 'P0001';
  end if;
  if pg_catalog.to_regprocedure('public.update_task(uuid,integer,jsonb)') is null
     or pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') is null
     or pg_catalog.to_regprocedure('public.claim_approval(uuid,text,text)') is null then
    raise exception 'verify precondition: 02_rpc.sql 이 먼저 적용되어야 합니다.' using errcode = 'P0001';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 1. 결과 기록용 임시 객체(세션 한정 — 실제 스키마에 남지 않는다)
-- -----------------------------------------------------------------------------
drop table if exists verify_results;
create temp table verify_results (
  test_id    text primary key,
  area       text not null,
  expected   text not null,
  status     text not null check (status in ('PASS', 'FAIL', 'SKIP')),
  detail     text,
  checked_at timestamptz not null default pg_catalog.now()
);

drop table if exists verify_tasks;
create temp table verify_tasks (id uuid primary key);

drop table if exists verify_approvals;
create temp table verify_approvals (id uuid primary key);

drop table if exists verify_settings_keys;
create temp table verify_settings_keys (key text primary key);

drop table if exists verify_settings_backup;
create temp table verify_settings_backup as
  select owner_id, key, value, version from public.settings;

-- =============================================================================
-- 2. 구조·권한 검사 (S 시리즈) — 카탈로그만 보므로 역할 전환 없이 안전하다
-- =============================================================================

-- S01) 7개 테이블 존재
do $$
declare v_n integer;
begin
  select pg_catalog.count(*) into v_n
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relkind = 'r'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S01', '구조', '도메인 7개 테이블 존재',
          case when v_n = 7 then 'PASS' else 'FAIL' end,
          '실제 ' || v_n || '개');
end $$;

-- S02) 필수 컬럼 존재(설계 5절)
do $$
declare
  v_missing text;
begin
  select pg_catalog.string_agg(e.tbl || '.' || e.col, ', ' order by e.tbl, e.col)
    into v_missing
    from (values
      ('tasks','id'), ('tasks','owner_id'), ('tasks','legacy_id'), ('tasks','project_id'),
      ('tasks','part_id'), ('tasks','title'), ('tasks','detail'), ('tasks','status'),
      ('tasks','priority'), ('tasks','assignee'), ('tasks','due_date'), ('tasks','completed_at'),
      ('tasks','done_changed_at'), ('tasks','source'), ('tasks','idempotency_key'),
      ('tasks','metadata'), ('tasks','version'), ('tasks','created_at'), ('tasks','updated_at'),
      ('tasks','deleted_at'),
      ('projects','code'), ('projects','name'), ('projects','status'), ('projects','lead_part'),
      ('approvals','task_id'), ('approvals','project_id'), ('approvals','title'), ('approvals','summary'),
      ('approvals','request_body'), ('approvals','risk_level'), ('approvals','requested_by'),
      ('approvals','status'), ('approvals','decided_at'), ('approvals','decided_note'),
      ('approvals','expires_at'), ('approvals','execution_key'), ('approvals','execution_started_at'),
      ('approvals','execution_result'), ('approvals','idempotency_key'),
      ('reports','kind'), ('reports','title'), ('reports','body_md'), ('reports','published_at'),
      ('knowledge','topic'), ('knowledge','title'), ('knowledge','body_md'), ('knowledge','tags'),
      ('knowledge','confidence'), ('knowledge','pinned'), ('knowledge','search'),
      ('activity_logs','actor'), ('activity_logs','action'), ('activity_logs','entity_type'),
      ('activity_logs','entity_id'), ('activity_logs','before'), ('activity_logs','after'),
      ('activity_logs','idempotency_key'), ('activity_logs','request_id'), ('activity_logs','channel'),
      ('activity_logs','token_id'),
      ('settings','key'), ('settings','value'), ('settings','version')
    ) as e(tbl, col)
   where not exists (
     select 1
       from pg_catalog.pg_attribute a
       join pg_catalog.pg_class c on c.oid = a.attrelid
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public'
        and c.relname = e.tbl
        and a.attname = e.col
        and a.attnum > 0
        and not a.attisdropped
   );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S02', '구조', '필수 컬럼 63개 존재',
          case when v_missing is null then 'PASS' else 'FAIL' end,
          coalesce('누락: ' || v_missing, '누락 없음'));
end $$;

-- S03) 상태값 enum — 정확히 5개, todo/doing 없음
do $$
declare
  v_labels text;
  v_n      integer;
begin
  select pg_catalog.string_agg(e.v::text, ',' order by e.v), pg_catalog.count(*)
    into v_labels, v_n
    from pg_catalog.unnest(pg_catalog.enum_range(null::public.task_status)) as e(v);

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S03', '구조', 'task_status = open,in_progress,blocked,done,archived (5개, todo/doing 없음)',
          case when v_n = 5
                and v_labels = 'open,in_progress,blocked,done,archived'
                and v_labels not like '%todo%' and v_labels not like '%doing%'
               then 'PASS' else 'FAIL' end,
          coalesce(v_labels, 'enum 없음'));
end $$;

-- S04) 7개 테이블 RLS 활성화
do $$
declare v_off text;
begin
  select pg_catalog.string_agg(c.relname, ', ' order by c.relname)
    into v_off
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relkind = 'r'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings')
     and not c.relrowsecurity;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S04', 'RLS', '7개 테이블 row level security = on',
          case when v_off is null then 'PASS' else 'FAIL' end,
          coalesce('RLS 꺼짐: ' || v_off, '전부 on'));
end $$;

-- S05) activity_logs 쓰기 정책 부재(추가 전용)
do $$
declare v_n integer;
begin
  select pg_catalog.count(*) into v_n
    from pg_catalog.pg_policy p
   where p.polrelid = 'public.activity_logs'::regclass
     and p.polcmd <> 'r';   -- r = SELECT

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S05', '감사로그', 'activity_logs 에 select 외 정책 없음(insert/update/delete 정책 0)',
          case when v_n = 0 then 'PASS' else 'FAIL' end,
          'select 외 정책 ' || v_n || '개');
end $$;

-- S06) anon 은 7개 테이블에 아무 권한도 없다
do $$
declare v_bad text;
begin
  select pg_catalog.string_agg(x.tbl || ':' || x.priv, ', ')
    into v_bad
    from (values
      ('tasks','SELECT'), ('tasks','INSERT'), ('tasks','UPDATE'), ('tasks','DELETE'),
      ('projects','SELECT'), ('approvals','SELECT'), ('reports','SELECT'),
      ('knowledge','SELECT'), ('settings','SELECT'),
      ('activity_logs','SELECT'), ('activity_logs','INSERT'), ('activity_logs','UPDATE'), ('activity_logs','DELETE')
    ) as x(tbl, priv)
   where pg_catalog.has_table_privilege('anon', 'public.' || x.tbl, x.priv);

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S06', 'RLS', 'anon 은 7개 테이블 권한 0 (비로그인 접근 차단)',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('부여됨: ' || v_bad, '전부 없음'));
end $$;

-- S07) authenticated 는 select 만 (직접 쓰기 차단 = 6.4 A안)
do $$
declare
  v_select_ok boolean;
  v_bad       text;
begin
  select bool_and(pg_catalog.has_table_privilege('authenticated', 'public.' || t.n, 'SELECT'))
    into v_select_ok
    from pg_catalog.unnest(array['tasks', 'projects', 'approvals', 'reports', 'knowledge',
                                 'activity_logs', 'settings']) as t(n);

  select pg_catalog.string_agg(x.tbl || ':' || x.priv, ', ')
    into v_bad
    from (values
      ('tasks','INSERT'), ('tasks','UPDATE'), ('tasks','DELETE'),
      ('projects','INSERT'), ('projects','UPDATE'), ('projects','DELETE'),
      ('approvals','INSERT'), ('approvals','UPDATE'), ('approvals','DELETE'),
      ('reports','INSERT'), ('reports','UPDATE'), ('reports','DELETE'),
      ('knowledge','INSERT'), ('knowledge','UPDATE'), ('knowledge','DELETE'),
      ('settings','INSERT'), ('settings','UPDATE'), ('settings','DELETE'),
      ('activity_logs','INSERT'), ('activity_logs','UPDATE'), ('activity_logs','DELETE')
    ) as x(tbl, priv)
   where pg_catalog.has_table_privilege('authenticated', 'public.' || x.tbl, x.priv);

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S07', '권한', 'authenticated = select 만 (직접 insert/update/delete 0)',
          case when v_select_ok and v_bad is null then 'PASS' else 'FAIL' end,
          'select=' || coalesce(v_select_ok::text, 'null') || ' / 쓰기권한: ' || coalesce(v_bad, '없음'));
end $$;

-- S08) anon 은 private 스키마에 USAGE 조차 없다
do $$
declare v_usage boolean;
begin
  v_usage := pg_catalog.has_schema_privilege('anon', 'private', 'USAGE');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S08', '권한', 'anon 은 private 스키마 USAGE 없음',
          case when v_usage then 'FAIL' else 'PASS' end,
          'has_schema_privilege=' || v_usage::text);
end $$;

-- S09) anon 은 어떤 RPC 도 실행할 수 없다
do $$
declare v_bad text;
begin
  select pg_catalog.string_agg(e.sig, ', ')
    into v_bad
    from pg_catalog.unnest(array[
      'public.create_task(text,text,text,date,text)',
      'public.update_task(uuid,integer,jsonb)',
      'public.delete_task(uuid,integer)',
      'public.upsert_setting(text,jsonb,integer)',
      'public.create_approval(text,text,jsonb,text,uuid,uuid,timestamptz,text)',
      'public.decide_approval(uuid,text,text)',
      'public.import_local_backup(text,jsonb)',
      'public.claim_approval(uuid,text,text)',
      'public.complete_approval(uuid,text,boolean,jsonb,text)',
      'public.reconcile_stale_executions(integer)'
    ]) as e(sig)
   where pg_catalog.has_function_privilege('anon', e.sig, 'EXECUTE');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S09', '권한', 'anon 은 RPC 10개 실행 불가',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('실행 가능: ' || v_bad, '전부 불가'));
end $$;

-- S10) 사람용/벨라용 RPC 경로 분리 (교차 실행 차단)
do $$
declare
  v_people  boolean;
  v_machine boolean;
  v_detail  text := '';
  v_ok      boolean := true;
begin
  -- 사람용: authenticated 만 실행 가능, anon 은 불가
  v_people := pg_catalog.has_function_privilege('authenticated',
                'public.update_task(uuid,integer,jsonb)', 'EXECUTE')
              and pg_catalog.has_function_privilege('authenticated',
                'public.import_local_backup(text,jsonb)', 'EXECUTE')
              and pg_catalog.has_function_privilege('authenticated',
                'public.decide_approval(uuid,text,text)', 'EXECUTE')
              and not pg_catalog.has_function_privilege('anon',
                'public.update_task(uuid,integer,jsonb)', 'EXECUTE');

  -- 벨라용: service_role 만 실행 가능, authenticated 는 불가(브라우저에서 선점 호출 차단)
  v_machine := pg_catalog.has_function_privilege('service_role',
                 'public.claim_approval(uuid,text,text)', 'EXECUTE')
               and pg_catalog.has_function_privilege('service_role',
                 'public.complete_approval(uuid,text,boolean,jsonb,text)', 'EXECUTE')
               and pg_catalog.has_function_privilege('service_role',
                 'public.reconcile_stale_executions(integer)', 'EXECUTE')
               and not pg_catalog.has_function_privilege('authenticated',
                 'public.claim_approval(uuid,text,text)', 'EXECUTE')
               and not pg_catalog.has_function_privilege('anon',
                 'public.claim_approval(uuid,text,text)', 'EXECUTE');

  v_ok := v_people and v_machine;
  v_detail := '사람용=authenticated만 ' || v_people::text || ' / 벨라용=service_role만 ' || v_machine::text
              || ' / service_role 사람용 EXECUTE 상속='
              || pg_catalog.has_function_privilege('service_role',
                   'public.update_task(uuid,integer,jsonb)', 'EXECUTE')::text
              || ' (상속되어도 함수 첫 줄 assert_human_owner() 가 42501 로 거부)';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S10', '권한', '사람용=authenticated, 벨라용=service_role (교차 실행 불가)',
          case when v_ok then 'PASS' else 'FAIL' end, v_detail);
end $$;

-- S11) 트리거 7개 활성 + tasks 에는 task_guard 하나만(version 이중 증가 방지)
do $$
declare
  v_n        integer;
  v_tasks_tr text;
begin
  select pg_catalog.count(*) into v_n
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and not t.tgisinternal
     and t.tgenabled <> 'D'
     and t.tgname in ('tasks_guard', 'projects_touch', 'approvals_transition',
                      'approvals_touch', 'reports_touch', 'knowledge_touch', 'settings_touch');

  select pg_catalog.string_agg(t.tgname, ',' order by t.tgname)
    into v_tasks_tr
    from pg_catalog.pg_trigger t
   where t.tgrelid = 'public.tasks'::regclass
     and not t.tgisinternal
     and (t.tgtype & 2) = 2          -- BEFORE
     and (t.tgtype & 16) = 16;       -- UPDATE

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S11', '동시성', '트리거 7개 활성, tasks BEFORE UPDATE = tasks_guard 하나',
          case when v_n = 7 and v_tasks_tr = 'tasks_guard' then 'PASS' else 'FAIL' end,
          '활성 ' || v_n || '개 / tasks BEFORE UPDATE = ' || coalesce(v_tasks_tr, '없음'));
end $$;

-- S12) 부분 고유 인덱스 — ON CONFLICT 추론에 쓰이는 정의가 그대로인지(11.4 · F7)
do $$
declare
  v_bad text;
begin
  select pg_catalog.string_agg(e.idx, ', ' order by e.idx)
    into v_bad
    from (values
      ('tasks_owner_legacy_uidx',        'public.tasks',        '(owner_id, legacy_id)',        'legacy_id IS NOT NULL'),
      ('tasks_owner_idem_uidx',          'public.tasks',        '(owner_id, idempotency_key)',  'idempotency_key IS NOT NULL'),
      ('approvals_owner_idem_uidx',      'public.approvals',    '(owner_id, idempotency_key)',  'idempotency_key IS NOT NULL'),
      ('approvals_execution_key_uidx',   'public.approvals',    '(execution_key)',              'execution_key IS NOT NULL'),
      ('activity_logs_idem_uidx',        'public.activity_logs','(owner_id, idempotency_key, action)', 'idempotency_key IS NOT NULL'),
      ('projects_owner_code_uidx',       'public.projects',     '(owner_id, code)',             'deleted_at IS NULL')
    ) as e(idx, tbl, cols, pred)
   where not exists (
     select 1
       from pg_catalog.pg_index i
       join pg_catalog.pg_class c on c.oid = i.indexrelid
      where c.relname = e.idx
        and i.indisunique
        and i.indrelid = e.tbl::regclass
        and pg_catalog.pg_get_indexdef(i.indexrelid) like '%' || e.cols || '%'
        and pg_catalog.pg_get_indexdef(i.indexrelid) like '%' || e.pred || '%'
   );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S12', '이관', '부분 고유 인덱스 6개 정의 일치(조건 포함)',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('불일치/누락: ' || v_bad, '6개 일치'));
end $$;

-- S13) definer 함수는 모두 search_path 고정 + security definer
do $$
declare
  v_bad text;
begin
  select pg_catalog.string_agg(p.proname, ', ' order by p.proname)
    into v_bad
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('create_task', 'update_task', 'delete_task', 'upsert_setting',
                       'create_approval', 'decide_approval', 'import_local_backup',
                       'claim_approval', 'complete_approval', 'reconcile_stale_executions')
     and (
       not p.prosecdef
       or not exists (
         select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
          where c.cfg like 'search_path=%'
            and pg_catalog.replace(c.cfg, '"', '') = 'search_path='
       )
     );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S13', '권한', 'RPC 10개 = security definer + search_path 빈 값 고정',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('위반: ' || v_bad, '10개 모두 고정'));
end $$;

-- S14) 새 함수의 기본 EXECUTE 가 PUBLIC 에 붙지 않는다(ALTER DEFAULT PRIVILEGES)
do $$
declare v_bad text;
begin
  select pg_catalog.string_agg(d.defaclobjtype || ':' || d.defaclacl::text, ' | ')
    into v_bad
    from pg_catalog.pg_default_acl d
    join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace
   where n.nspname in ('public', 'private')
     and d.defaclobjtype = 'f'
     and d.defaclacl::text like '%anon=%'
     and d.defaclacl::text like '%anon=X%';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S14', '권한', '기본 권한: 새 함수에 anon EXECUTE 자동 부여 없음',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('자동 부여: ' || v_bad, '자동 부여 없음'));
end $$;

-- S15) owner_id 는 not null 이고 auth.users 를 참조한다(모든 도메인 테이블)
do $$
declare
  v_bad text;
begin
  select pg_catalog.string_agg(x.tbl, ', ' order by x.tbl)
    into v_bad
    from pg_catalog.unnest(array['tasks', 'projects', 'approvals', 'reports', 'knowledge',
                                 'activity_logs', 'settings']) as x(tbl)
   where not exists (
     select 1
       from pg_catalog.pg_attribute a
       join pg_catalog.pg_class c on c.oid = a.attrelid
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public'
        and c.relname = x.tbl
        and a.attname = 'owner_id'
        and a.attnotnull
        and not a.attisdropped
   )
   or not exists (
     select 1
       from pg_catalog.pg_constraint con
       join pg_catalog.pg_class c on c.oid = con.conrelid
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public'
        and c.relname = x.tbl
        and con.contype = 'f'
        and con.confrelid = 'auth.users'::regclass
   );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S15', '구조', '7개 테이블 owner_id not null + auth.users FK',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('위반: ' || v_bad, '7개 모두 충족'));
end $$;

-- =============================================================================
-- 3. 동작·동시성·멱등성 검사 (B 시리즈)
--    호출자 검증은 JWT claim(request.jwt.claims)으로 재현한다. 실제 역할 전환은 4절(C 시리즈)에서 한다.
-- =============================================================================

-- B01) create_task — 생성·기본값·로그
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_logs  integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('CHIEF', 'verify-B01 업무', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_row.id::text and l.action = 'task.create';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B01', '정상흐름', 'create_task → status=open, version=1, source=web, 로그 1건',
          case when v_row.id is not null and v_row.status = 'open' and v_row.version = 1
                and v_row.source = 'web' and v_logs = 1 then 'PASS' else 'FAIL' end,
          pg_catalog.format('status=%s version=%s source=%s logs=%s',
                            v_row.status, v_row.version, v_row.source, v_logs));
end $$;

-- B02) 같은 idempotency_key 재요청 → 같은 행 1개(A6)
do $$
declare
  v_owner uuid;
  v_a     public.tasks;
  v_b     public.tasks;
  v_n     integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_a := public.create_task('CHIEF', 'verify-B02 멱등', null, null, 'verify-b02-key-0001');
  v_b := public.create_task('CHIEF', 'verify-B02 멱등', null, null, 'verify-b02-key-0001');
  insert into verify_tasks (id) values (v_a.id) on conflict do nothing;

  select pg_catalog.count(*) into v_n
    from public.tasks t
   where t.owner_id = v_owner and t.idempotency_key = 'verify-b02-key-0001';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B02', '멱등성', '같은 idempotency_key 2회 → 행 1개, 같은 id 반환',
          case when v_n = 1 and v_a.id = v_b.id then 'PASS' else 'FAIL' end,
          pg_catalog.format('rows=%s same_id=%s', v_n, v_a.id = v_b.id));
end $$;

-- B03) 낙관적 잠금 — 틀린 version 은 40001
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_state text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('BRAND', 'verify-B03 잠금', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  begin
    perform public.update_task(v_row.id, v_row.version + 5, '{"title": "verify-B03 변경"}'::jsonb);
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B03', '동시성', 'version 불일치 수정 → SQLSTATE 40001',
          case when v_state = '40001' then 'PASS' else 'FAIL' end,
          'SQLSTATE=' || v_state);
end $$;

-- B04) 정상 수정 — version +1, 필드 반영
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_new   public.tasks;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('MEDIA', 'verify-B04 수정', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_new := public.update_task(v_row.id, v_row.version, '{"title": "verify-B04 수정됨", "priority": 1}'::jsonb);

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B04', '정상흐름', 'update_task → version+1, title/priority 반영',
          case when v_new.version = v_row.version + 1
                and v_new.title = 'verify-B04 수정됨'
                and v_new.priority = 1 then 'PASS' else 'FAIL' end,
          pg_catalog.format('v%s→v%s title=%s priority=%s',
                            v_row.version, v_new.version, v_new.title, v_new.priority));
end $$;

-- B05) patch 의미 — 키 생략 = 유지, 명시적 null = NULL (C19)
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_due   public.tasks;
  v_kept  public.tasks;
  v_ok    boolean;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('LIFE', 'verify-B05 patch', '상세 원문', date '2026-12-05', null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  -- 키 생략: 제목만 바꾸면 detail/due_date 는 그대로
  v_kept := public.update_task(v_row.id, v_row.version, '{"title": "verify-B05 제목만"}'::jsonb);

  -- 명시적 null: due_date 삭제
  v_due := public.update_task(v_row.id, v_kept.version, '{"due_date": null}'::jsonb);

  v_ok := v_kept.detail = '상세 원문'
          and v_kept.due_date = date '2026-12-05'
          and v_due.due_date is null
          and v_due.detail = '상세 원문';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B05', '정상흐름', '키 생략=변경 없음, {"due_date": null}=NULL 로 삭제',
          case when v_ok then 'PASS' else 'FAIL' end,
          pg_catalog.format('생략후 detail=%s due=%s / null후 due=%s',
                            v_kept.detail, v_kept.due_date, v_due.due_date));
end $$;

-- B06) 허용 밖 필드·enum 밖 상태값 거부 (C18·C3)
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_unknown text;
  v_todo    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('LAB', 'verify-B06 검증', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  begin
    perform public.update_task(v_row.id, v_row.version, '{"owner_id": "00000000-0000-0000-0000-000000000000"}'::jsonb);
    v_unknown := 'NO_ERROR';
  exception when others then
    v_unknown := SQLSTATE;
  end;

  begin
    perform public.update_task(v_row.id, v_row.version, '{"status": "todo"}'::jsonb);
    v_todo := 'NO_ERROR';
  exception when others then
    v_todo := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B06', '우회시도', '허용 밖 필드 22023, todo 상태 22023 (enum 거부)',
          case when v_unknown = '22023' and v_todo = '22023' then 'PASS' else 'FAIL' end,
          'owner_id필드=' || v_unknown || ' / status=todo ' || v_todo);
end $$;

-- B07) 상태 전이·완료 시각·로그 (A3·A4)
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_done  public.tasks;
  v_back  public.tasks;
  v_logs  integer;
  v_ok    boolean;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('FINANCE', 'verify-B07 전이', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_done := public.update_task(v_row.id, v_row.version, '{"status": "done"}'::jsonb);
  v_back := public.update_task(v_row.id, v_done.version, '{"status": "open"}'::jsonb);

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_row.id::text and l.action = 'task.status_change';

  v_ok := v_done.status = 'done'
          and v_done.completed_at is not null
          and v_done.done_changed_at is not null
          and v_back.status = 'open'
          and v_back.completed_at is null
          and v_back.done_changed_at >= v_done.done_changed_at
          and v_logs = 2;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B07', '정상흐름', 'open→done(completed_at 기록)→open(해제), status_change 로그 2건',
          case when v_ok then 'PASS' else 'FAIL' end,
          pg_catalog.format('done.completed_at=%s back.completed_at=%s logs=%s',
                            v_done.completed_at is not null, v_back.completed_at, v_logs));
end $$;

-- B08) delete_task — 소프트 삭제 + 삭제 후 수정 불가
do $$
declare
  v_owner uuid;
  v_row   public.tasks;
  v_del   public.tasks;
  v_state text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('BUSINESS', 'verify-B08 삭제', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_del := public.delete_task(v_row.id, v_row.version);

  begin
    perform public.update_task(v_row.id, v_del.version, '{"title": "verify-B08 삭제후수정"}'::jsonb);
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B08', '정상흐름', 'delete_task → deleted_at 설정, 삭제 후 수정은 not_found(P0002)',
          case when v_del.deleted_at is not null and v_state = 'P0002' then 'PASS' else 'FAIL' end,
          'deleted_at=' || (v_del.deleted_at is not null)::text || ' / 수정시도=' || v_state);
end $$;

-- B09) upsert_setting — 생성·수정·version 충돌
do $$
declare
  v_owner uuid;
  v_a     public.settings;
  v_b     public.settings;
  v_state text;
  v_ok    boolean;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  insert into verify_settings_keys (key) values ('verify.setting') on conflict do nothing;

  v_a := public.upsert_setting('verify.setting', '{"n": 1}'::jsonb, null);
  v_b := public.upsert_setting('verify.setting', '{"n": 2}'::jsonb, v_a.version);

  begin
    perform public.upsert_setting('verify.setting', '{"n": 3}'::jsonb, v_a.version);  -- 오래된 version
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  v_ok := v_a.version = 1 and v_b.version = 2 and (v_b.value ->> 'n') = '2' and v_state = '40001';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B09', '정상흐름', 'upsert_setting 생성v1→수정v2, 오래된 version 은 40001',
          case when v_ok then 'PASS' else 'FAIL' end,
          pg_catalog.format('v%s→v%s value=%s stale=%s', v_a.version, v_b.version, v_b.value, v_state));
end $$;

-- B10) 이관 1회 — 건수·7개 메모·기한 원문·완료 상태 보존 (11.5 V4·V5·V8·V12)
do $$
declare
  v_owner   uuid;
  v_result  jsonb;
  v_memos   integer;
  v_tasks   integer;
  v_due_raw integer;
  v_done    integer;
  v_comp    integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  insert into verify_settings_keys (key) values
    ('ui.motion'), ('links.chatgpt'), ('links.hixfield'),
    ('memo.CHIEF'), ('memo.BUSINESS'), ('memo.BRAND'), ('memo.MEDIA'),
    ('memo.FINANCE'), ('memo.LIFE'), ('memo.LAB')
  on conflict do nothing;

  v_result := public.import_local_backup('verify-batch-0001', $json$
  {
    "schema_version": 1,
    "motion": false,
    "links": { "chatgpt": "https://chatgpt.com", "hixfield": "" },
    "memos": {
      "CHIEF": "검증용 총괄 메모",
      "BUSINESS": "",
      "BRAND": "", "MEDIA": "", "FINANCE": "", "LIFE": "", "LAB": ""
    },
    "tasks": [
      { "legacy_id": "verify-chief-0", "part_id": "CHIEF", "title": "이관 검증 항목 A",
        "detail": null, "status": "open", "due_date": "2026-12-05", "due_raw": "12/05",
        "done_source": "localStorage" },
      { "legacy_id": "verify-brand-0", "part_id": "BRAND", "title": "이관 검증 항목 B",
        "detail": "상세", "status": "done", "due_date": null, "due_raw": "",
        "done_source": "localStorage" },
      { "legacy_id": "verify-life-0", "part_id": "LIFE", "title": "이관 검증 항목 C",
        "detail": null, "status": "open", "due_date": null, "due_raw": "",
        "done_source": "localStorage" }
    ]
  }
  $json$::jsonb);

  insert into verify_tasks (id)
    select t.id from public.tasks t
     where t.owner_id = v_owner and t.legacy_id like 'verify-%-0'
    on conflict do nothing;

  select pg_catalog.count(*) into v_memos
    from public.settings s
   where s.owner_id = v_owner and s.key like 'memo.%';

  select pg_catalog.count(*) into v_tasks
    from public.tasks t
   where t.owner_id = v_owner and t.metadata ->> 'migration_batch' = 'verify-batch-0001';

  select pg_catalog.count(*) into v_due_raw
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = 'verify-chief-0'
     and t.metadata ->> 'due_raw' = '12/05' and t.due_date = date '2026-12-05';

  select pg_catalog.count(*) into v_done
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = 'verify-brand-0' and t.status = 'done';

  select pg_catalog.count(*) into v_comp
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = 'verify-brand-0' and t.completed_at is null;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B10', '이관', '드라이런: 3건 이관, 메모 7행, due_raw 보존, done 이관(completed_at NULL)',
          case when (v_result ->> 'inserted')::integer = 3
                and v_memos = 7 and v_tasks = 3 and v_due_raw = 1 and v_done = 1 and v_comp = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('inserted=%s memos=%s tasks=%s due_raw=%s done=%s completed_at_null=%s',
                            v_result ->> 'inserted', v_memos, v_tasks, v_due_raw, v_done, v_comp));
end $$;

-- B11) 같은 배치 2회 import — 행수·해시 동일 (F2 · V10)
do $$
declare
  v_owner  uuid;
  v_r1     jsonb;
  v_r2     jsonb;
  v_n1     integer;
  v_n2     integer;
  v_hash1  text;
  v_hash2  text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select pg_catalog.count(*),
         pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', t.legacy_id, t.part_id, t.title, t.status,
                                coalesce(t.due_date::text, ''), t.metadata::text),
           E'\n' order by t.legacy_id))
    into v_n1, v_hash1
    from public.tasks t
   where t.owner_id = v_owner and t.metadata ->> 'migration_batch' = 'verify-batch-0001';

  v_r2 := public.import_local_backup('verify-batch-0001', $json$
  {
    "schema_version": 1,
    "motion": false,
    "links": { "chatgpt": "https://chatgpt.com", "hixfield": "" },
    "memos": {
      "CHIEF": "검증용 총괄 메모",
      "BUSINESS": "", "BRAND": "", "MEDIA": "", "FINANCE": "", "LIFE": "", "LAB": ""
    },
    "tasks": [
      { "legacy_id": "verify-chief-0", "part_id": "CHIEF", "title": "이관 검증 항목 A",
        "detail": null, "status": "open", "due_date": "2026-12-05", "due_raw": "12/05",
        "done_source": "localStorage" },
      { "legacy_id": "verify-brand-0", "part_id": "BRAND", "title": "이관 검증 항목 B",
        "detail": "상세", "status": "done", "due_date": null, "due_raw": "",
        "done_source": "localStorage" },
      { "legacy_id": "verify-life-0", "part_id": "LIFE", "title": "이관 검증 항목 C",
        "detail": null, "status": "open", "due_date": null, "due_raw": "",
        "done_source": "localStorage" }
    ]
  }
  $json$::jsonb);

  select pg_catalog.count(*),
         pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', t.legacy_id, t.part_id, t.title, t.status,
                                coalesce(t.due_date::text, ''), t.metadata::text),
           E'\n' order by t.legacy_id))
    into v_n2, v_hash2
    from public.tasks t
   where t.owner_id = v_owner and t.metadata ->> 'migration_batch' = 'verify-batch-0001';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B11', '이관', '같은 배치 2회 → 행수·내용 해시 동일(새 행 0)',
          case when v_n1 = v_n2 and v_hash1 = v_hash2 and (v_r2 ->> 'inserted')::integer = 0
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('rows %s→%s, hash %s→%s, inserted=%s',
                            v_n1, v_n2, pg_catalog.left(v_hash1, 8), pg_catalog.left(v_hash2, 8),
                            v_r2 ->> 'inserted'));
end $$;

-- B12) 소프트 삭제된 legacy_id 재이관 → 새 행 없이 복원 (F3)
do $$
declare
  v_owner uuid;
  v_id    uuid;
  v_before integer;
  v_after  integer;
  v_del    timestamptz;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select t.id into v_id from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = 'verify-life-0';

  update public.tasks t set deleted_at = pg_catalog.now() where t.id = v_id;

  select pg_catalog.count(*) into v_before
    from public.tasks t where t.owner_id = v_owner and t.legacy_id = 'verify-life-0';

  perform public.import_local_backup('verify-batch-0002', $json$
  {
    "schema_version": 1,
    "tasks": [
      { "legacy_id": "verify-life-0", "part_id": "LIFE", "title": "이관 검증 항목 C",
        "status": "open", "due_raw": "", "done_source": "localStorage" }
    ]
  }
  $json$::jsonb);

  select pg_catalog.count(*), pg_catalog.max(t.deleted_at)
    into v_after, v_del
    from public.tasks t where t.owner_id = v_owner and t.legacy_id = 'verify-life-0';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B12', '이관', '삭제된 legacy_id 재이관 → 행 1개 유지 + deleted_at 해제(복원)',
          case when v_before = 1 and v_after = 1 and v_del is null then 'PASS' else 'FAIL' end,
          pg_catalog.format('rows %s→%s, deleted_at=%s', v_before, v_after, coalesce(v_del::text, 'NULL')));
end $$;

-- B13) 사용자 편집 행 보호 — source<>'migration' 은 배치가 덮어쓰지 않는다
do $$
declare
  v_owner uuid;
  v_id    uuid;
  v_title text;
  v_res   jsonb;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  -- 앱에서 직접 만든 것과 같은 행(source='web')을 만들고 같은 legacy_id 로 이관을 시도한다
  insert into public.tasks (owner_id, legacy_id, part_id, title, status, source)
  values (v_owner, 'verify-manual-0', 'LAB', '사용자가 직접 만든 항목', 'open', 'web')
  returning id into v_id;
  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  v_res := public.import_local_backup('verify-batch-0003', $json$
  {
    "schema_version": 1,
    "tasks": [
      { "legacy_id": "verify-manual-0", "part_id": "LAB", "title": "배치가 덮어쓰려는 제목",
        "status": "open", "due_raw": "", "done_source": "localStorage" }
    ]
  }
  $json$::jsonb);

  select t.title into v_title from public.tasks t where t.id = v_id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B13', '이관', 'source=web 행은 이관 배치가 덮어쓰지 않음(protected)',
          case when (v_res ->> 'protected')::integer = 1 and v_title = '사용자가 직접 만든 항목'
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('protected=%s title=%s', v_res ->> 'protected', v_title));
end $$;

-- B14) 불량 배치(필수 필드 누락) — 전체 거부, 부분 반영 없음 (F4)
do $$
declare
  v_owner  uuid;
  v_before integer;
  v_after  integer;
  v_state  text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select pg_catalog.count(*) into v_before
    from public.tasks t where t.owner_id = v_owner and t.legacy_id like 'verify-bad%';

  begin
    perform public.import_local_backup('verify-batch-0004', $json$
    {
      "schema_version": 1,
      "tasks": [
        { "legacy_id": "verify-bad-0", "part_id": "CHIEF", "title": "정상 항목", "status": "open" },
        { "part_id": "CHIEF", "title": "legacy_id 누락", "status": "open" }
      ]
    }
    $json$::jsonb);
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  select pg_catalog.count(*) into v_after
    from public.tasks t where t.owner_id = v_owner and t.legacy_id like 'verify-bad%';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B14', '이관', '불량 1건 포함 배치 → 전체 거부(22023), 부분 반영 0',
          case when v_state = '22023' and v_before = v_after then 'PASS' else 'FAIL' end,
          pg_catalog.format('SQLSTATE=%s rows %s→%s', v_state, v_before, v_after));
end $$;

-- B15) 결재 요청 → 승인 (사람 경로)
do $$
declare
  v_owner uuid;
  v_ap    public.approvals;
  v_dec   public.approvals;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_ap := public.create_approval('verify-B15 결재', '검증용 요약', '{"amount": 0}'::jsonb,
                                 'low', null, null, null, 'verify-b15-approval-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;

  v_dec := public.decide_approval(v_ap.id, 'approved', '검증 승인');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B15', '정상흐름', 'create_approval → pending, decide_approval → approved + decided_at',
          case when v_ap.status = 'pending' and v_dec.status = 'approved'
                and v_dec.decided_at is not null then 'PASS' else 'FAIL' end,
          pg_catalog.format('%s → %s, decided_at=%s', v_ap.status, v_dec.status,
                            v_dec.decided_at is not null));
end $$;

-- B16) 결재 실행 흐름 — claim → already_claimed → complete → already_completed (A5·A6·C20·D6)
do $$
declare
  v_owner uuid;
  v_ap    public.approvals;
  v_c1    record;
  v_c2    record;
  v_c3    record;
  v_done  public.approvals;
  v_c4    record;
  v_logs  integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval('verify-B16 실행 결재', null, '{}'::jsonb, 'low', null, null, null,
                                 'verify-b16-approval-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);

  select * into v_c1 from public.claim_approval(v_ap.id, 'verify-b16-exec-key-0001', 'pk_verify');
  select * into v_c2 from public.claim_approval(v_ap.id, 'verify-b16-exec-key-0001', 'pk_verify');
  select * into v_c3 from public.claim_approval(v_ap.id, 'verify-b16-other-key-0001', 'pk_verify');

  v_done := public.complete_approval(v_ap.id, 'verify-b16-exec-key-0001', true,
                                     '{"external_id": "verify-0001"}'::jsonb, 'pk_verify');
  select * into v_c4 from public.claim_approval(v_ap.id, 'verify-b16-exec-key-0001', 'pk_verify');

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_ap.id::text
     and l.action in ('approval.execute');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B16', '멱등성', 'claim=claimed → 같은키 already_claimed → 다른키 not_claimable → 완료 → already_completed',
          case when v_c1.claim_result = 'claimed'
                and v_c2.claim_result = 'already_claimed'
                and v_c3.claim_result = 'not_claimable'
                and v_done.status = 'executed'
                and v_c4.claim_result = 'already_completed'
                and v_logs = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('%s/%s/%s/%s/execute로그=%s',
                            v_c1.claim_result, v_c2.claim_result, v_c3.claim_result,
                            v_c4.claim_result, v_logs));
end $$;

-- B17) complete_approval 재시도(같은 키) — 기록 1건 유지 (D7)
do $$
declare
  v_owner uuid;
  v_ap    public.approvals;
  v_a     public.approvals;
  v_b     public.approvals;
  v_logs  integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval('verify-B17 재시도 결재', null, '{}'::jsonb, 'low', null, null, null,
                                 'verify-b17-approval-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  perform public.claim_approval(v_ap.id, 'verify-b17-exec-key-0001', 'pk_verify');

  v_a := public.complete_approval(v_ap.id, 'verify-b17-exec-key-0001', true, '{"ok": true}'::jsonb, 'pk_verify');
  v_b := public.complete_approval(v_ap.id, 'verify-b17-exec-key-0001', true, '{"ok": true}'::jsonb, 'pk_verify');

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_ap.id::text and l.action = 'approval.execute';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B17', '멱등성', 'complete_approval 같은 키 2회 → 결과 1건, execute 로그 1건',
          case when v_a.status = 'executed' and v_b.status = 'executed' and v_logs = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('status=%s/%s execute로그=%s', v_a.status, v_b.status, v_logs));
end $$;

-- B18) 틀린 실행 키 완료 기록 → execution_mismatch (C8)
do $$
declare
  v_owner uuid;
  v_ap    public.approvals;
  v_state text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval('verify-B18 키불일치', null, '{}'::jsonb, 'low', null, null, null,
                                 'verify-b18-approval-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  perform public.claim_approval(v_ap.id, 'verify-b18-exec-key-0001', 'pk_verify');

  begin
    perform public.complete_approval(v_ap.id, 'verify-b18-wrong-key-0001', true, '{}'::jsonb, 'pk_verify');
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B18', '우회시도', '틀린 execution_key 완료 기록 → execution_mismatch(P0001)',
          case when v_state = 'P0001' then 'PASS' else 'FAIL' end,
          'SQLSTATE=' || v_state);
end $$;

-- B19) 승인 전(pending) 선점 시도 → not_claimable (C6)
do $$
declare
  v_owner uuid;
  v_ap    public.approvals;
  v_c     record;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval('verify-B19 미승인', null, '{}'::jsonb, 'low', null, null, null,
                                 'verify-b19-approval-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  select * into v_c from public.claim_approval(v_ap.id, 'verify-b19-exec-key-0001', 'pk_verify');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B19', '우회시도', '승인 전 결재 선점 → not_claimable (외부 실행 금지)',
          case when v_c.claim_result = 'not_claimable' then 'PASS' else 'FAIL' end,
          'claim_result=' || v_c.claim_result);
end $$;

-- B20) 정합성 점검 — 15분 초과 executing → reconciling (D4)
do $$
declare
  v_owner uuid;
  v_ap    public.approvals;
  v_n     integer;
  v_row   public.approvals;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval('verify-B20 정합성', null, '{}'::jsonb, 'low', null, null, null,
                                 'verify-b20-approval-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  perform public.claim_approval(v_ap.id, 'verify-b20-exec-key-0001', 'pk_verify');

  -- 워커가 죽은 상황을 흉내낸다: 선점 시각을 20분 전으로 민다(관리자 작업)
  update public.approvals a
     set execution_started_at = pg_catalog.now() - interval '20 minutes'
   where a.id = v_ap.id;

  select pg_catalog.count(*) into v_n
    from public.reconcile_stale_executions(15) r
   where r.id = v_ap.id;

  select * into v_row from public.approvals a where a.id = v_ap.id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B20', '동시성', 'executing 20분 경과 → reconcile 이 reconciling 으로 전환(실행 완료 아님)',
          case when v_n = 1 and v_row.status = 'reconciling' then 'PASS' else 'FAIL' end,
          pg_catalog.format('moved=%s status=%s', v_n, v_row.status));
end $$;

-- B21) 사람/기계 경로 교차 호출 차단 (C16·C17)
do $$
declare
  v_owner uuid;
  v_id    uuid;
  v_s1    text;
  v_s2    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  select t.id into v_id from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = 'verify-chief-0';

  -- (1) service_role 세션으로 사람용 RPC 호출 → human_session_required
  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  begin
    perform public.update_task(v_id, 1, '{"title": "verify-B21"}'::jsonb);
    v_s1 := 'NO_ERROR';
  exception when others then
    v_s1 := SQLSTATE;
  end;

  -- (2) authenticated 세션으로 벨라용 RPC 호출 → service_role_required
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  begin
    perform public.claim_approval(gen_random_uuid(), 'verify-b21-exec-key-0001', 'pk_verify');
    v_s2 := 'NO_ERROR';
  exception when others then
    v_s2 := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B21', '우회시도', 'service_role→사람용 42501, authenticated→벨라용 42501',
          case when v_s1 = '42501' and v_s2 = '42501' then 'PASS' else 'FAIL' end,
          '사람용호출=' || v_s1 || ' / 벨라용호출=' || v_s2);
end $$;

-- =============================================================================
-- 4. 실제 역할 전환 검사 (C 시리즈) — RLS 가 정말 행을 가르는지
--    SQL Editor 에서 SET ROLE 이 허용되지 않는 환경이면 SKIP 으로 남는다(FAIL 아님).
-- =============================================================================
do $$
declare
  v_owner   uuid;
  v_other   uuid := '00000000-0000-4000-8000-0000000000ff';
  v_status  text := 'SKIP';
  v_detail  text := '역할 전환 불가';
  v_switched boolean := false;
  v_n       integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  begin
    perform set_config('role', 'authenticated', true);
    perform set_config('request.jwt.claims',
                       pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE || ' ' || SQLERRM;
  end;

  if v_switched then
    begin
      select pg_catalog.count(*) into v_n
        from public.tasks t
       where t.legacy_id like 'verify-%';

      v_status := case when v_n >= 1 then 'PASS' else 'FAIL' end;
      v_detail := '소유자 세션에서 보이는 verify 행 ' || v_n || '개';
    exception when others then
      v_status := 'FAIL';
      v_detail := SQLSTATE || ' ' || SQLERRM;
    end;
  end if;

  begin
    perform set_config('role', 'none', true);
  exception when others then
    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end;

  begin
    insert into verify_results (test_id, area, expected, status, detail)
    values ('C01', 'RLS 실제', '소유자(authenticated) 세션에서 본인 행이 보인다', v_status, v_detail);
  exception when others then
    raise notice 'C01 결과 기록 실패: % %', SQLSTATE, SQLERRM;
  end;
end $$;

do $$
declare
  v_other    uuid := '00000000-0000-4000-8000-0000000000ff';
  v_status   text := 'SKIP';
  v_detail   text := '역할 전환 불가';
  v_switched boolean := false;
  v_n        integer;
begin
  begin
    perform set_config('role', 'authenticated', true);
    perform set_config('request.jwt.claims',
                       pg_catalog.json_build_object('sub', v_other::text, 'role', 'authenticated')::text, true);
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE || ' ' || SQLERRM;
  end;

  if v_switched then
    begin
      select pg_catalog.count(*) into v_n
        from public.tasks t
       where t.legacy_id like 'verify-%';

      v_status := case when v_n = 0 then 'PASS' else 'FAIL' end;
      v_detail := '허용목록 밖 계정이 본 verify 행 ' || v_n || '개 (0이어야 함)';
    exception when others then
      v_status := 'FAIL';
      v_detail := SQLSTATE || ' ' || SQLERRM;
    end;
  end if;

  begin
    perform set_config('role', 'none', true);
  exception when others then
    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end;

  begin
    insert into verify_results (test_id, area, expected, status, detail)
    values ('C02', 'RLS 실제', '허용목록 밖 계정 → 0행 (B2)', v_status, v_detail);
  exception when others then
    raise notice 'C02 결과 기록 실패: % %', SQLSTATE, SQLERRM;
  end;
end $$;

do $$
declare
  v_owner    uuid;
  v_status   text := 'SKIP';
  v_detail   text := '역할 전환 불가';
  v_switched boolean := false;
  v_state    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  begin
    perform set_config('role', 'authenticated', true);
    perform set_config('request.jwt.claims',
                       pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE || ' ' || SQLERRM;
  end;

  if v_switched then
    begin
      insert into public.tasks (owner_id, part_id, title)
      values (v_owner, 'CHIEF', 'verify-C03 직접 insert 시도');
      v_state := 'NO_ERROR';
    exception when others then
      v_state := SQLSTATE;
    end;

    v_status := case when v_state = '42501' then 'PASS' else 'FAIL' end;
    v_detail := '직접 insert SQLSTATE=' || v_state;
  end if;

  begin
    perform set_config('role', 'none', true);
  exception when others then
    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end;

  begin
    insert into verify_results (test_id, area, expected, status, detail)
    values ('C03', '우회시도', 'PostgREST 직접 insert → 42501 권한 없음 (C1)', v_status, v_detail);
  exception when others then
    raise notice 'C03 결과 기록 실패: % %', SQLSTATE, SQLERRM;
  end;
end $$;

do $$
declare
  v_owner    uuid;
  v_status   text := 'SKIP';
  v_detail   text := '역할 전환 불가';
  v_switched boolean := false;
  v_state    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  begin
    perform set_config('role', 'authenticated', true);
    perform set_config('request.jwt.claims',
                       pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE || ' ' || SQLERRM;
  end;

  if v_switched then
    begin
      update public.tasks t set title = 'verify-C04 직접 update 시도'
       where t.legacy_id = 'verify-chief-0';
      v_state := 'NO_ERROR';
    exception when others then
      v_state := SQLSTATE;
    end;

    v_status := case when v_state = '42501' then 'PASS' else 'FAIL' end;
    v_detail := '직접 update SQLSTATE=' || v_state;
  end if;

  begin
    perform set_config('role', 'none', true);
  exception when others then
    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end;

  begin
    insert into verify_results (test_id, area, expected, status, detail)
    values ('C04', '우회시도', 'version 없이 직접 update → 42501 (C2)', v_status, v_detail);
  exception when others then
    raise notice 'C04 결과 기록 실패: % %', SQLSTATE, SQLERRM;
  end;
end $$;

do $$
declare
  v_owner    uuid;
  v_status   text := 'SKIP';
  v_detail   text := '역할 전환 불가';
  v_switched boolean := false;
  v_state    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  begin
    perform set_config('role', 'authenticated', true);
    perform set_config('request.jwt.claims',
                       pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE || ' ' || SQLERRM;
  end;

  if v_switched then
    begin
      insert into public.activity_logs (owner_id, actor, action, entity_type)
      values (v_owner, 'ceo', 'verify.forged', 'task');
      v_state := 'NO_ERROR';
    exception when others then
      v_state := SQLSTATE;
    end;

    v_status := case when v_state = '42501' then 'PASS' else 'FAIL' end;
    v_detail := '감사로그 직접 insert SQLSTATE=' || v_state;
  end if;

  begin
    perform set_config('role', 'none', true);
  exception when others then
    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end;

  begin
    insert into verify_results (test_id, area, expected, status, detail)
    values ('C05', '감사로그', 'activity_logs 직접 insert → 42501 (C9)', v_status, v_detail);
  exception when others then
    raise notice 'C05 결과 기록 실패: % %', SQLSTATE, SQLERRM;
  end;
end $$;

-- =============================================================================
-- 5. 정리 — 합성 데이터 삭제 + 이관 테스트가 덮어쓴 기존 설정 값 복원
--    (여기까지 왔다면 스크립트가 끝까지 실행된 것이다. 중간 실패 시에는 전체가 롤백되어 이 단계에 오지 않는다)
-- =============================================================================
do $$
declare
  v_owner uuid;
  v_n_t   integer;
  v_n_a   integer;
  v_n_l   integer;
  v_n_s   integer;
  v_n_r   integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  -- 이관으로 생긴 합성 업무도 정리 대상에 포함한다
  insert into verify_tasks (id)
    select t.id from public.tasks t
     where t.owner_id = v_owner
       and (t.legacy_id like 'verify-%' or t.title like 'verify-%')
    on conflict do nothing;

  -- (1) 감사 로그: 합성 업무·결재·설정·이관 배치가 만든 행만
  delete from public.activity_logs l
   where l.owner_id = v_owner
     and (
       l.entity_id in (select t.id::text from verify_tasks t)
       or l.entity_id in (select a.id::text from verify_approvals a)
       or (l.entity_type = 'settings' and l.entity_id in (select key from verify_settings_keys))
       or l.action = 'migration.import'
     );
  get diagnostics v_n_l = row_count;

  -- (2) 합성 업무·결재
  delete from public.tasks t where t.id in (select id from verify_tasks);
  get diagnostics v_n_t = row_count;

  delete from public.approvals a where a.id in (select id from verify_approvals);
  get diagnostics v_n_a = row_count;

  -- (3) 검증으로 새로 생긴 설정 키 삭제(원래 없던 것만)
  delete from public.settings s
   where s.owner_id = v_owner
     and s.key in (select key from verify_settings_keys)
     and not exists (
       select 1 from verify_settings_backup b
        where b.owner_id = s.owner_id and b.key = s.key
     );
  get diagnostics v_n_s = row_count;

  -- (4) 기존에 있던 설정 값 복원(값만. version 은 트리거 특성상 증가한 채로 남는다)
  update public.settings s
     set value = b.value
    from verify_settings_backup b
   where s.owner_id = b.owner_id
     and s.key = b.key
     and s.value is distinct from b.value;
  get diagnostics v_n_r = row_count;

  raise notice 'cleanup: logs=%, tasks=%, approvals=%, new_settings=%, restored_settings=%',
    v_n_l, v_n_t, v_n_a, v_n_s, v_n_r;
end $$;

-- =============================================================================
-- 6. 결과 보고 — 이 SELECT 결과가 화면에 보이는 최종 출력이다
-- =============================================================================
select s.ord,
       s.test_id,
       s.area,
       s.expected,
       s.detail
  from (
        select 0 as ord,
               'SUMMARY'::text as test_id,
               '전체'::text as area,
               (pg_catalog.count(*) filter (where status = 'FAIL'))::text || ' FAIL / '
               || (pg_catalog.count(*) filter (where status = 'SKIP'))::text || ' SKIP / '
               || (pg_catalog.count(*) filter (where status = 'PASS'))::text || ' PASS' as expected,
               case when pg_catalog.count(*) filter (where status = 'FAIL') = 0
                    then '자동 검증 통과. SKIP 항목은 12.2 의 수동 확인(실제 anon 키 HTTP 요청·브라우저 회귀)으로 보완한다.'
                    else 'FAIL 항목을 먼저 조치하고 이 스크립트를 다시 실행한다.' end as detail
          from verify_results

        union all

        select 1 as ord,
               r.test_id,
               r.area,
               r.status || ' — ' || r.expected,
               r.detail
          from verify_results r
       ) s
 order by s.ord, s.test_id;

-- =============================================================================
-- 끝. 이 파일은 스테이징 전용이다.
--   · 운영 DB 실행 금지  · 실제 사용자 데이터 사용 금지  · 이 스크립트가 만든 것은 모두 정리된다
-- =============================================================================
