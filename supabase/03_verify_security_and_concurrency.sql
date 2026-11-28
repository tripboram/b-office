-- =============================================================================
-- B. Office — V1.2 / 03_verify_security_and_concurrency.sql
-- 대상 프로젝트: b-office-staging 전용  ★ 운영(production) DB 에서 실행 금지
-- 기준 문서   : docs/SUPABASE_DESIGN.md 6.2 · 12.1 · 12.2
--               docs/V1.2_MIGRATION_AND_TEST_PLAN.md
-- 작성        : CHIEF & COO Bella (dev 브랜치 전용, Pre-SQL 준비 단계)
--
-- 실행 전제
--   · 01_schema.sql → 02_rpc.sql 이 먼저 적용되어 있어야 한다.
--   · private.app_owners 에 소유자 1행이 있어야 한다.
--   · Supabase SQL Editor(postgres 역할)에서 실행한다.
--
-- ★ 이번 판에서 바뀐 안전 설계 (TASK 03 · TASK 05)
--   1) **실행마다 고유 run_id(uuid)** 를 만든다. 합성 행·로그·설정 키·배치 ID 는 모두
--      'verify-<run_id>-…' 로만 식별되며, 정리는 **이 run_id 로 만든 것만** 지운다.
--      이전 판의 "action = 'migration.import' 전체 삭제", "legacy_id like 'verify-%'" 같은
--      **광범위 삭제를 제거**했다. 실제 이관 로그·행을 건드릴 수 있는 경로가 없다.
--   2) 실행 전/정리 후의 **사전 상태 스냅샷**을 비교한다(Z01). 기존 업무·결재·설정·로그의
--      행 수와 내용 해시가 그대로여야 PASS. 합성 데이터가 남으면 FAIL 로 드러난다.
--   3) SKIP 은 **통과가 아니다.** 요약 줄이 PASS/FAIL/SKIP 을 따로 세고, SKIP 이 남아 있으면
--      "자동 검증 통과"라고 쓰지 않는다(수동 확인 항목을 문서 12.2 에서 확인해야 한다).
--   4) V1.4 외부 실행 RPC 3개는 **어느 역할도 실행할 수 없어야** 한다(S10). 로직 검증(B17~B21)은
--      소유자(postgres) 권한으로만 수행한다 — "권한은 닫혀 있고 로직은 맞다"를 함께 확인하는 방식.
--
-- Supabase SQL Editor 의 트랜잭션 동작 (문서화)
--   · SQL Editor 는 스크립트 전체를 **하나의 암묵적 트랜잭션**으로 보낸다.
--       - 중간에 예외가 나면 그때까지의 모든 변경이 **자동 롤백**된다(이 파일은 각 검사를
--         예외 없이 결과 행으로 남기므로, 예상 밖 오류가 아니면 끝까지 진행된다).
--       - 정상 종료하면 그 트랜잭션이 **커밋**되므로, 합성 데이터는 6절 정리가 반드시 지워야 한다.
--   · 그래서 이 파일은 "정리 + 사전/사후 스냅샷 비교"로 흔적 0 을 **검사 가능한 형태로** 만든다.
--     (BEGIN … ROLLBACK 으로 끝내면 결과 표가 함께 롤백되어 화면에 남길 수 없다. Supabase
--      SQL Editor 에서는 CALL 로 프로시저 내부 COMMIT 을 쓰는 것도 암묵적 트랜잭션 때문에 막힌다.
--      그래서 "정리 후 자기검증" 방식을 택했다.)
--   · 흔적을 남기지 않고 한 번만 훑고 싶으면, 스테이징 스냅샷을 뜬 뒤
--     `begin;` … 이 파일 … `rollback;` 으로 실행해도 된다. 단 그때는 마지막 SELECT 결과가
--     화면에 남지 않으므로 판정은 사람이 SQLSTATE/notice 로 확인해야 한다.
--
-- 결과 읽는 법
--   마지막 SELECT 의 첫 줄이 요약(FAIL/SKIP/PASS 개수), 그 아래가 항목별 결과다.
--   FAIL 이 있으면 12.2 해당 항목을 고친 뒤 다시 실행한다. SKIP 은 이 환경에서 자동 확인이
--   불가능한 항목이며, 통과로 계산하지 않는다.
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
     or pg_catalog.to_regprocedure('public.restore_task(uuid,integer)') is null
     or pg_catalog.to_regprocedure('public.claim_approval(uuid,text,text)') is null then
    raise exception 'verify precondition: 02_rpc.sql 이 먼저 적용되어야 합니다.' using errcode = 'P0001';
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 1. 이번 실행의 식별자·결과 기록·사전 스냅샷 (모두 세션 한정 임시 객체)
-- -----------------------------------------------------------------------------
drop table if exists verify_run;
create temp table verify_run (run_id text not null, prefix text not null);

insert into verify_run (run_id, prefix)
select u, 'verify-' || u || '-'
  from (select pg_catalog.gen_random_uuid()::text as u) s;

-- run_id = 이번 실행의 uuid, prefix = 'verify-<uuid>-'.
-- 모든 합성 값(제목·legacy_id·설정 키·배치 ID·멱등키)은 이 접두사로만 식별하고, 정리도 같은 접두사·ID 로만 한다.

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

drop table if exists verify_batches;
create temp table verify_batches (batch_id text primary key);

-- 사전 스냅샷: 기존 데이터의 행 수 + 내용 해시 (정리 후 Z01 에서 다시 계산해 비교한다)
drop table if exists verify_pretest;
create temp table verify_pretest as
select
  (select pg_catalog.count(*) from public.tasks)         as tasks_n,
  (select pg_catalog.count(*) from public.approvals)     as approvals_n,
  (select pg_catalog.count(*) from public.settings)      as settings_n,
  (select pg_catalog.count(*) from public.activity_logs) as logs_n,
  (select coalesce(pg_catalog.md5(pg_catalog.string_agg(
             pg_catalog.concat_ws('|', t.id::text, t.version::text,
                                  coalesce(t.title, ''), t.status::text,
                                  t.user_edited::text,
                                  coalesce(t.deleted_at::text, '')),
             E'\n' order by t.id)), '')
     from public.tasks t)                                 as tasks_hash,
  (select coalesce(pg_catalog.md5(pg_catalog.string_agg(
             pg_catalog.concat_ws('|', a.id::text, a.version::text, a.status),
             E'\n' order by a.id)), '')
     from public.approvals a)                             as approvals_hash,
  (select coalesce(pg_catalog.md5(pg_catalog.string_agg(
             pg_catalog.concat_ws('|', s.owner_id::text, s.key, s.value::text),
             E'\n' order by s.key)), '')
     from public.settings s)                              as settings_hash;

-- 기존 설정의 원본 사본 — ① 이 실행이 만든 키만 지우기 ② 기존 행 값 복원의 근거
--   (version 은 트리거가 증가시키므로 되돌리지 않는다. 대신 Z02 가 "기존 version 이 오르면 FAIL" 로 잡아낸다.)
drop table if exists verify_pretest_settings;
create temp table verify_pretest_settings as
  select s.owner_id, s.key, s.value, s.version, s.user_edited, s.user_modified_at
    from public.settings s;

-- =============================================================================
-- 2. 구조·권한 검사 (S 시리즈) — 카탈로그만 보므로 역할 전환 없이 안전하다
--    ★ B. Office 객체만 이름으로 지정한다(Supabase 내장 테이블·함수와 섞이지 않게).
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

-- S02) 필수 컬럼 존재(설계 5절 + TASK 02 의 user_edited/user_modified_at)
do $$
declare
  v_missing text;
  v_total   integer;
begin
  select pg_catalog.count(*) into v_total
    from (values
      ('tasks','id'), ('tasks','owner_id'), ('tasks','legacy_id'), ('tasks','project_id'),
      ('tasks','part_id'), ('tasks','title'), ('tasks','detail'), ('tasks','status'),
      ('tasks','priority'), ('tasks','assignee'), ('tasks','due_date'), ('tasks','completed_at'),
      ('tasks','done_changed_at'), ('tasks','source'), ('tasks','idempotency_key'),
      ('tasks','user_edited'), ('tasks','user_modified_at'),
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
      ('settings','key'), ('settings','value'), ('settings','version'),
      ('settings','user_edited'), ('settings','user_modified_at')
    ) as e(tbl, col);

  select pg_catalog.string_agg(e.tbl || '.' || e.col, ', ' order by e.tbl, e.col)
    into v_missing
    from (values
      ('tasks','id'), ('tasks','owner_id'), ('tasks','legacy_id'), ('tasks','project_id'),
      ('tasks','part_id'), ('tasks','title'), ('tasks','detail'), ('tasks','status'),
      ('tasks','priority'), ('tasks','assignee'), ('tasks','due_date'), ('tasks','completed_at'),
      ('tasks','done_changed_at'), ('tasks','source'), ('tasks','idempotency_key'),
      ('tasks','user_edited'), ('tasks','user_modified_at'),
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
      ('settings','key'), ('settings','value'), ('settings','version'),
      ('settings','user_edited'), ('settings','user_modified_at')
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
  values ('S02', '구조', '필수 컬럼 ' || v_total || '개 존재(이관 보호 컬럼 포함)',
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

-- S04) 7개 테이블 RLS 활성화 (개별 확인)
do $$
declare v_off text;
begin
  select pg_catalog.string_agg(x.tbl, ', ' order by x.tbl)
    into v_off
    from pg_catalog.unnest(array['tasks', 'projects', 'approvals', 'reports',
                                 'knowledge', 'activity_logs', 'settings']) as x(tbl)
   where not exists (
     select 1
       from pg_catalog.pg_class c
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public' and c.relname = x.tbl and c.relrowsecurity
   );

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
     and p.polcmd::text <> 'r';   -- r = SELECT ("char" 비교는 text 로 캐스팅)

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S05', '감사로그', 'activity_logs 에 select 외 정책 없음(insert/update/delete 정책 0)',
          case when v_n = 0 then 'PASS' else 'FAIL' end,
          'select 외 정책 ' || v_n || '개');
end $$;

-- S06) anon 은 7개 테이블에 아무 권한도 없다 (테이블별·권한별)
do $$
declare v_bad text;
begin
  select pg_catalog.string_agg(x.tbl || ':' || x.priv, ', ' order by x.tbl, x.priv)
    into v_bad
    from (values
      ('tasks','SELECT'), ('tasks','INSERT'), ('tasks','UPDATE'), ('tasks','DELETE'), ('tasks','TRUNCATE'),
      ('projects','SELECT'), ('projects','INSERT'), ('projects','UPDATE'), ('projects','DELETE'),
      ('approvals','SELECT'), ('approvals','INSERT'), ('approvals','UPDATE'), ('approvals','DELETE'),
      ('reports','SELECT'), ('reports','INSERT'), ('reports','UPDATE'), ('reports','DELETE'),
      ('knowledge','SELECT'), ('knowledge','INSERT'), ('knowledge','UPDATE'), ('knowledge','DELETE'),
      ('settings','SELECT'), ('settings','INSERT'), ('settings','UPDATE'), ('settings','DELETE'),
      ('activity_logs','SELECT'), ('activity_logs','INSERT'), ('activity_logs','UPDATE'),
      ('activity_logs','DELETE'), ('activity_logs','TRUNCATE')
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
  v_select_bad text;
  v_bad        text;
begin
  select pg_catalog.string_agg(x.tbl, ', ')
    into v_select_bad
    from pg_catalog.unnest(array['tasks', 'projects', 'approvals', 'reports',
                                 'knowledge', 'activity_logs', 'settings']) as x(tbl)
   where not pg_catalog.has_table_privilege('authenticated', 'public.' || x.tbl, 'SELECT');

  select pg_catalog.string_agg(x.tbl || ':' || x.priv, ', ')
    into v_bad
    from (values
      ('tasks','INSERT'), ('tasks','UPDATE'), ('tasks','DELETE'), ('tasks','TRUNCATE'),
      ('projects','INSERT'), ('projects','UPDATE'), ('projects','DELETE'),
      ('approvals','INSERT'), ('approvals','UPDATE'), ('approvals','DELETE'),
      ('reports','INSERT'), ('reports','UPDATE'), ('reports','DELETE'),
      ('knowledge','INSERT'), ('knowledge','UPDATE'), ('knowledge','DELETE'),
      ('settings','INSERT'), ('settings','UPDATE'), ('settings','DELETE'),
      ('activity_logs','INSERT'), ('activity_logs','UPDATE'), ('activity_logs','DELETE'),
      ('activity_logs','TRUNCATE')
    ) as x(tbl, priv)
   where pg_catalog.has_table_privilege('authenticated', 'public.' || x.tbl, x.priv);

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S07', '권한', 'authenticated = select 만 (직접 insert/update/delete 0)',
          case when v_select_bad is null and v_bad is null then 'PASS' else 'FAIL' end,
          'select 누락: ' || coalesce(v_select_bad, '없음') || ' / 쓰기권한: ' || coalesce(v_bad, '없음'));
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

-- S09) anon 은 어떤 RPC 도 실행할 수 없다 (11개 개별 확인)
do $$
declare v_bad text;
begin
  select pg_catalog.string_agg(e.sig, ', ')
    into v_bad
    from pg_catalog.unnest(array[
      'public.create_task(text,text,text,date,text)',
      'public.update_task(uuid,integer,jsonb)',
      'public.delete_task(uuid,integer)',
      'public.restore_task(uuid,integer)',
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
  values ('S09', '권한', 'anon 은 RPC 11개 실행 불가',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('실행 가능: ' || v_bad, '전부 불가'));
end $$;

-- S10) 사람용/벨라용 RPC 경로 분리 — ★ 벨라용 3개는 V1.2 에서 누구도 실행 불가
do $$
declare
  v_people_bad  text;
  v_machine_bad text;
  v_detail      text;
begin
  select pg_catalog.string_agg(e.sig, ', ')
    into v_people_bad
    from pg_catalog.unnest(array[
      'public.create_task(text,text,text,date,text)',
      'public.update_task(uuid,integer,jsonb)',
      'public.delete_task(uuid,integer)',
      'public.restore_task(uuid,integer)',
      'public.upsert_setting(text,jsonb,integer)',
      'public.create_approval(text,text,jsonb,text,uuid,uuid,timestamptz,text)',
      'public.decide_approval(uuid,text,text)',
      'public.import_local_backup(text,jsonb)'
    ]) as e(sig)
   where not pg_catalog.has_function_privilege('authenticated', e.sig, 'EXECUTE')
      or pg_catalog.has_function_privilege('anon', e.sig, 'EXECUTE')
      or pg_catalog.has_function_privilege('service_role', e.sig, 'EXECUTE');

  select pg_catalog.string_agg(e.sig || ':' ||
           (case when pg_catalog.has_function_privilege('anon', e.sig, 'EXECUTE') then 'anon ' else '' end) ||
           (case when pg_catalog.has_function_privilege('authenticated', e.sig, 'EXECUTE') then 'authenticated ' else '' end) ||
           (case when pg_catalog.has_function_privilege('service_role', e.sig, 'EXECUTE') then 'service_role' else '' end),
           ', ')
    into v_machine_bad
    from pg_catalog.unnest(array[
      'public.claim_approval(uuid,text,text)',
      'public.complete_approval(uuid,text,boolean,jsonb,text)',
      'public.reconcile_stale_executions(integer)'
    ]) as e(sig)
   where pg_catalog.has_function_privilege('anon', e.sig, 'EXECUTE')
      or pg_catalog.has_function_privilege('authenticated', e.sig, 'EXECUTE')
      or pg_catalog.has_function_privilege('service_role', e.sig, 'EXECUTE');

  v_detail := '사람용 위반: ' || coalesce(v_people_bad, '없음')
              || ' / V1.4 RPC 실행 가능 역할: ' || coalesce(v_machine_bad, '없음(정상)');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S10', '권한', '사람용 8 = authenticated 전용, V1.4 RPC 3 = 모든 역할 실행 불가',
          case when v_people_bad is null and v_machine_bad is null then 'PASS' else 'FAIL' end,
          v_detail);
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

-- S12) 부분 고유 인덱스 — ON CONFLICT 추론에 쓰이는 정의가 그대로인지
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

-- S13) definer 함수 11개 = security definer + search_path 빈 값 고정
do $$
declare
  v_bad text;
begin
  select pg_catalog.string_agg(e.sig, ', ' order by e.sig)
    into v_bad
    from pg_catalog.unnest(array[
      'public.create_task(text,text,text,date,text)',
      'public.update_task(uuid,integer,jsonb)',
      'public.delete_task(uuid,integer)',
      'public.restore_task(uuid,integer)',
      'public.upsert_setting(text,jsonb,integer)',
      'public.create_approval(text,text,jsonb,text,uuid,uuid,timestamptz,text)',
      'public.decide_approval(uuid,text,text)',
      'public.import_local_backup(text,jsonb)',
      'public.claim_approval(uuid,text,text)',
      'public.complete_approval(uuid,text,boolean,jsonb,text)',
      'public.reconcile_stale_executions(integer)'
    ]) as e(sig)
   where not exists (
     select 1
       from pg_catalog.pg_proc p
      where p.oid = pg_catalog.to_regprocedure(e.sig)
        and p.prosecdef
        and exists (
          select 1 from pg_catalog.unnest(p.proconfig) as c(cfg)
           where c.cfg = 'search_path=""'
        )
   );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S13', '권한', 'RPC 11개 = security definer + search_path 빈 값 고정',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('위반: ' || v_bad, '11개 모두 고정'));
end $$;

-- S14) 새 함수의 기본 EXECUTE 가 anon/PUBLIC 에 붙지 않는다(ALTER DEFAULT PRIVILEGES)
do $$
declare v_bad text;
begin
  select pg_catalog.string_agg(d.defaclobjtype || ':' || d.defaclacl::text, ' | ')
    into v_bad
    from pg_catalog.pg_default_acl d
    join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace
   where n.nspname in ('public', 'private')
     and d.defaclobjtype = 'f'
     and d.defaclrole = 'postgres'::regrole   -- 01_schema.sql 9절이 건 기본권한만 본다(Supabase 자체 기본값은 별개)
     and d.defaclacl::text like '%anon=X%';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S14', '권한', '기본 권한: 새 함수에 anon EXECUTE 자동 부여 없음',
          case when v_bad is null then 'PASS' else 'FAIL' end,
          coalesce('자동 부여: ' || v_bad, '자동 부여 없음'));
end $$;

-- S15) owner_id 는 not null 이고 auth.users 를 참조한다(모든 도메인 테이블, 개별 확인)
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

-- S16) private 테이블(app_owners·migration_batches): 클라이언트 권한 0 + RLS on
do $$
declare
  v_bad text;
begin
  select pg_catalog.string_agg(x.tbl, ', ' order by x.tbl)
    into v_bad
    from pg_catalog.unnest(array['app_owners', 'migration_batches']) as x(tbl)
   where pg_catalog.has_table_privilege('authenticated', 'private.' || x.tbl, 'SELECT')
      or pg_catalog.has_table_privilege('authenticated', 'private.' || x.tbl, 'INSERT')
      or pg_catalog.has_table_privilege('authenticated', 'private.' || x.tbl, 'UPDATE')
      or pg_catalog.has_table_privilege('anon', 'private.' || x.tbl, 'SELECT');

  select coalesce(v_bad || ' / ', '') || coalesce((
           select pg_catalog.string_agg(x.tbl, ', ' order by x.tbl)
             from pg_catalog.unnest(array['app_owners', 'migration_batches']) as x(tbl)
            where not exists (
              select 1
                from pg_catalog.pg_class c
                join pg_catalog.pg_namespace n on n.oid = c.relnamespace
               where n.nspname = 'private' and c.relname = x.tbl and c.relrowsecurity
            )), '')
    into v_bad;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S16', '권한', 'private 테이블 = 클라이언트 권한 0 + RLS on',
          case when v_bad is null or v_bad = '' then 'PASS' else 'FAIL' end,
          coalesce(nullif(v_bad, ''), '전부 충족(권한 0, RLS on)'));
end $$;

-- S17) private 헬퍼 함수: authenticated 는 is_owner() 만 실행 가능
do $$
declare
  v_bad text;
begin
  select pg_catalog.string_agg(x.sig, ', ')
    into v_bad
    from (values
      ('private.owner_id()'),
      ('private.assert_human_owner()'),
      ('private.assert_pickle_caller()'),
      ('private.caller_role()'),
      ('private.patch_text(jsonb,text,text)'),
      ('private.patch_date(jsonb,text,date)'),
      ('private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)'),
      ('private.import_setting(uuid,text,jsonb)')
    ) as x(sig)
   where pg_catalog.has_function_privilege('authenticated', x.sig, 'EXECUTE')
      or pg_catalog.has_function_privilege('anon', x.sig, 'EXECUTE');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S17', '권한', 'private 헬퍼는 is_owner() 만 authenticated 실행 가능',
          case when v_bad is null
                and pg_catalog.has_function_privilege('authenticated', 'private.is_owner()', 'EXECUTE')
               then 'PASS' else 'FAIL' end,
          coalesce('노출: ' || v_bad, '노출 없음')
          || ' / is_owner 실행권=' ||
             pg_catalog.has_function_privilege('authenticated', 'private.is_owner()', 'EXECUTE')::text);
end $$;

-- S18) 정책 25개를 객체별로 확인(이름·명령·역할·정책식) — 개수만 세지 않는다
do $$
declare
  v_n   integer;
  v_bad text;
  v_extra text;
begin
  select pg_catalog.count(*) into v_n
    from pg_catalog.pg_policy p
    join pg_catalog.pg_class c on c.oid = p.polrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings');

  select pg_catalog.string_agg(e.name, ', ' order by e.name)
    into v_bad
    from (values
      ('tasks', 'tasks_select_owner', 'r'), ('tasks', 'tasks_insert_owner', 'a'),
      ('tasks', 'tasks_update_owner', 'w'), ('tasks', 'tasks_delete_owner', 'd'),
      ('projects', 'projects_select_owner', 'r'), ('projects', 'projects_insert_owner', 'a'),
      ('projects', 'projects_update_owner', 'w'), ('projects', 'projects_delete_owner', 'd'),
      ('approvals', 'approvals_select_owner', 'r'), ('approvals', 'approvals_insert_owner', 'a'),
      ('approvals', 'approvals_update_owner', 'w'), ('approvals', 'approvals_delete_owner', 'd'),
      ('reports', 'reports_select_owner', 'r'), ('reports', 'reports_insert_owner', 'a'),
      ('reports', 'reports_update_owner', 'w'), ('reports', 'reports_delete_owner', 'd'),
      ('knowledge', 'knowledge_select_owner', 'r'), ('knowledge', 'knowledge_insert_owner', 'a'),
      ('knowledge', 'knowledge_update_owner', 'w'), ('knowledge', 'knowledge_delete_owner', 'd'),
      ('settings', 'settings_select_owner', 'r'), ('settings', 'settings_insert_owner', 'a'),
      ('settings', 'settings_update_owner', 'w'), ('settings', 'settings_delete_owner', 'd'),
      ('activity_logs', 'logs_select_owner', 'r')
    ) as e(tbl, name, cmd)
   where not exists (
     select 1
       from pg_catalog.pg_policy p
       join pg_catalog.pg_class c on c.oid = p.polrelid
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public'
        and c.relname = e.tbl
        and p.polname = e.name
        and p.polcmd::text = e.cmd
        and p.polroles = array['authenticated'::regrole::oid]
        and coalesce(p.polqual::text, '') like '%is_owner%'
        and (p.polcmd::text not in ('a', 'w')
             or coalesce(p.polwithcheck::text, '') like '%is_owner%')
   );

  -- 기대 목록에 없는 정책(예: anon 정책이 몰래 생긴 경우)
  select pg_catalog.string_agg(p.polname, ', ')
    into v_extra
    from pg_catalog.pg_policy p
    join pg_catalog.pg_class c on c.oid = p.polrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public'
     and c.relname in ('tasks', 'projects', 'approvals', 'reports', 'knowledge', 'activity_logs', 'settings')
     and p.polname not in (
       'tasks_select_owner', 'tasks_insert_owner', 'tasks_update_owner', 'tasks_delete_owner',
       'projects_select_owner', 'projects_insert_owner', 'projects_update_owner', 'projects_delete_owner',
       'approvals_select_owner', 'approvals_insert_owner', 'approvals_update_owner', 'approvals_delete_owner',
       'reports_select_owner', 'reports_insert_owner', 'reports_update_owner', 'reports_delete_owner',
       'knowledge_select_owner', 'knowledge_insert_owner', 'knowledge_update_owner', 'knowledge_delete_owner',
       'settings_select_owner', 'settings_insert_owner', 'settings_update_owner', 'settings_delete_owner',
       'logs_select_owner'
     );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S18', 'RLS', '정책 25개 = 객체별 이름·명령·역할(authenticated)·정책식 일치',
          case when v_n = 25 and v_bad is null and v_extra is null then 'PASS' else 'FAIL' end,
          '정책 수=' || v_n || ' / 불일치: ' || coalesce(v_bad, '없음')
          || ' / 기대 밖 정책: ' || coalesce(v_extra, '없음'));
end $$;

-- S19) 이관 장부 테이블(private.migration_batches) 존재 + 필수 컬럼
do $$
declare
  v_missing text;
begin
  select pg_catalog.string_agg(e.col, ', ')
    into v_missing
    from (values ('owner_id'), ('batch_id'), ('payload_hash'), ('tasks_in'),
                 ('inserted'), ('updated'), ('protected'), ('skipped')) as e(col)
   where not exists (
     select 1
       from pg_catalog.pg_attribute a
       join pg_catalog.pg_class c on c.oid = a.attrelid
       join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'private' and c.relname = 'migration_batches'
        and a.attname = e.col and a.attnum > 0 and not a.attisdropped
   );

  insert into verify_results (test_id, area, expected, status, detail)
  values ('S19', '이관', 'private.migration_batches(batch_id·payload_hash 장부) 존재',
          case when v_missing is null then 'PASS' else 'FAIL' end,
          coalesce('누락 컬럼: ' || v_missing, '필수 컬럼 존재'));
end $$;

-- =============================================================================
-- 3. 동작·동시성·멱등성 검사 (B 시리즈)
--    호출자 검증은 JWT claim(request.jwt.claims)으로 재현한다. 실제 역할 전환은 4절(C 시리즈).
--    모든 합성 값은 'verify-<run_id>-' 접두사를 쓰고, 만든 ID 는 임시 표에 모아 정리에 쓴다.
-- =============================================================================

-- B01) create_task — 생성·기본값·로그
do $$
declare
  v_run   text;
  v_owner uuid;
  v_row   public.tasks;
  v_logs  integer;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('CHIEF', v_run || 'B01 업무', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_row.id::text and l.action = 'task.create';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B01', '정상흐름', 'create_task → status=open, version=1, source=web, user_edited=false, 로그 1건',
          case when v_row.id is not null and v_row.status = 'open' and v_row.version = 1
                and v_row.source = 'web' and v_row.user_edited = false and v_logs = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('status=%s version=%s source=%s user_edited=%s logs=%s',
                            v_row.status, v_row.version, v_row.source, v_row.user_edited, v_logs));
end $$;

-- B02) 같은 idempotency_key 재요청 → 같은 행 1개
do $$
declare
  v_run   text;
  v_owner uuid;
  v_key   text;
  v_a     public.tasks;
  v_b     public.tasks;
  v_n     integer;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_key := v_run || 'b02-key-0001';
  v_a := public.create_task('CHIEF', v_run || 'B02 멱등', null, null, v_key);
  v_b := public.create_task('CHIEF', v_run || 'B02 멱등', null, null, v_key);
  insert into verify_tasks (id) values (v_a.id) on conflict do nothing;

  select pg_catalog.count(*) into v_n
    from public.tasks t
   where t.owner_id = v_owner and t.idempotency_key = v_key;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B02', '멱등성', '같은 idempotency_key 2회 → 행 1개, 같은 id 반환',
          case when v_n = 1 and v_a.id = v_b.id then 'PASS' else 'FAIL' end,
          pg_catalog.format('rows=%s same_id=%s', v_n, v_a.id = v_b.id));
end $$;

-- B03) 낙관적 잠금 — 틀린 version 은 40001
do $$
declare
  v_run   text;
  v_owner uuid;
  v_row   public.tasks;
  v_state text;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('BRAND', v_run || 'B03 잠금', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  begin
    perform public.update_task(v_row.id, v_row.version + 5,
                               pg_catalog.jsonb_build_object('title', v_run || 'B03 변경'));
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B03', '동시성', 'version 불일치 수정 → SQLSTATE 40001',
          case when v_state = '40001' then 'PASS' else 'FAIL' end,
          'SQLSTATE=' || v_state);
end $$;

-- B04) 정상 수정 — version +1, 필드 반영, user_edited=true
do $$
declare
  v_run   text;
  v_owner uuid;
  v_row   public.tasks;
  v_new   public.tasks;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('MEDIA', v_run || 'B04 수정', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_new := public.update_task(v_row.id, v_row.version,
                              pg_catalog.jsonb_build_object('title', v_run || 'B04 수정됨', 'priority', 1));

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B04', '정상흐름', 'update_task → version+1, title/priority 반영, user_edited=true',
          case when v_new.version = v_row.version + 1
                and v_new.title = v_run || 'B04 수정됨'
                and v_new.priority = 1
                and v_new.user_edited = true
                and v_new.user_modified_at is not null then 'PASS' else 'FAIL' end,
          pg_catalog.format('v%s→v%s title=%s priority=%s user_edited=%s',
                            v_row.version, v_new.version, v_new.title, v_new.priority, v_new.user_edited));
end $$;

-- B05) patch 의미 — 키 생략 = 유지, 명시적 null = NULL
do $$
declare
  v_run   text;
  v_owner uuid;
  v_row   public.tasks;
  v_due   public.tasks;
  v_kept  public.tasks;
  v_ok    boolean;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('LIFE', v_run || 'B05 patch', '상세 원문', date '2026-12-05', null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_kept := public.update_task(v_row.id, v_row.version,
                               pg_catalog.jsonb_build_object('title', v_run || 'B05 제목만'));
  v_due  := public.update_task(v_row.id, v_kept.version,
                               pg_catalog.jsonb_build_object('due_date', null));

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

-- B06) 허용 밖 필드·enum 밖 상태값 거부
do $$
declare
  v_run     text;
  v_owner   uuid;
  v_row     public.tasks;
  v_unknown text;
  v_todo    text;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('LAB', v_run || 'B06 검증', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  begin
    perform public.update_task(v_row.id, v_row.version,
      pg_catalog.jsonb_build_object('owner_id', '00000000-0000-0000-0000-000000000000'));
    v_unknown := 'NO_ERROR';
  exception when others then
    v_unknown := SQLSTATE;
  end;

  begin
    perform public.update_task(v_row.id, v_row.version,
      pg_catalog.jsonb_build_object('status', 'todo'));
    v_todo := 'NO_ERROR';
  exception when others then
    v_todo := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B06', '우회시도', '허용 밖 필드 22023, todo 상태 22023 (enum 거부)',
          case when v_unknown = '22023' and v_todo = '22023' then 'PASS' else 'FAIL' end,
          'owner_id필드=' || v_unknown || ' / status=todo ' || v_todo);
end $$;

-- B07) 상태 전이·완료 시각·로그
do $$
declare
  v_run   text;
  v_owner uuid;
  v_row   public.tasks;
  v_done  public.tasks;
  v_back  public.tasks;
  v_logs  integer;
  v_ok    boolean;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('FINANCE', v_run || 'B07 전이', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_done := public.update_task(v_row.id, v_row.version,
                               pg_catalog.jsonb_build_object('status', 'done'));
  v_back := public.update_task(v_row.id, v_done.version,
                               pg_catalog.jsonb_build_object('status', 'open'));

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

-- B08) delete_task — 소프트 삭제 + 삭제 후 수정 불가 + user_edited
do $$
declare
  v_run   text;
  v_owner uuid;
  v_row   public.tasks;
  v_del   public.tasks;
  v_state text;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_row := public.create_task('BUSINESS', v_run || 'B08 삭제', null, null, null);
  insert into verify_tasks (id) values (v_row.id) on conflict do nothing;

  v_del := public.delete_task(v_row.id, v_row.version);

  begin
    perform public.update_task(v_row.id, v_del.version,
                               pg_catalog.jsonb_build_object('title', v_run || 'B08 삭제후수정'));
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B08', '정상흐름', 'delete_task → deleted_at 설정+user_edited, 삭제 후 수정은 not_found(P0002)',
          case when v_del.deleted_at is not null and v_del.user_edited and v_state = 'P0002'
               then 'PASS' else 'FAIL' end,
          'deleted_at=' || (v_del.deleted_at is not null)::text
          || ' user_edited=' || v_del.user_edited::text
          || ' / 수정시도=' || v_state);
end $$;

-- B09) upsert_setting — 생성·수정·version 충돌
do $$
declare
  v_run   text;
  v_owner uuid;
  v_key   text;
  v_a     public.settings;
  v_b     public.settings;
  v_state text;
  v_ok    boolean;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_key := replace(v_run, 'verify-', 'verify.') || 'setting';
  insert into verify_settings_keys (key) values (v_key) on conflict do nothing;

  v_a := public.upsert_setting(v_key, pg_catalog.jsonb_build_object('n', 1), null);
  v_b := public.upsert_setting(v_key, pg_catalog.jsonb_build_object('n', 2), v_a.version);

  begin
    perform public.upsert_setting(v_key, pg_catalog.jsonb_build_object('n', 3), v_a.version);
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  v_ok := v_a.version = 1 and v_b.version = 2
          and (v_b.value ->> 'n') = '2'
          and v_b.user_edited = true
          and v_state = '40001';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B09', '정상흐름', 'upsert_setting 생성v1→수정v2(user_edited), 오래된 version 은 40001',
          case when v_ok then 'PASS' else 'FAIL' end,
          pg_catalog.format('v%s→v%s value=%s user_edited=%s stale=%s',
                            v_a.version, v_b.version, v_b.value, v_b.user_edited, v_state));
end $$;

-- B10) 이관 1회 — 건수·7개 메모·기한 원문·완료 상태 보존
do $$
declare
  v_run     text;
  v_owner   uuid;
  v_batch   text;
  v_result  jsonb;
  v_memos   integer;
  v_tasks   integer;
  v_due_raw integer;
  v_done    integer;
  v_comp    integer;
  v_motion  boolean;
begin
  select prefix into v_run from verify_run;
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  -- 기존 ui.motion 값과 같은 값을 보낸다 → 사전 데이터를 건드리지 않는다(사후 스냅샷 Z01 보호)
  select coalesce((
           select case when pg_catalog.jsonb_typeof(s.value -> 'enabled') = 'boolean'
                       then (s.value ->> 'enabled')::boolean else true end
             from public.settings s
            where s.owner_id = v_owner and s.key = 'ui.motion'), true)
    into v_motion;

  insert into verify_settings_keys (key) values
    ('ui.motion'), ('links.chatgpt'), ('links.hixfield'),
    ('memo.CHIEF'), ('memo.BUSINESS'), ('memo.BRAND'), ('memo.MEDIA'),
    ('memo.FINANCE'), ('memo.LIFE'), ('memo.LAB')
  on conflict do nothing;

  insert into verify_batches (batch_id) values (v_batch || 'b10');

  v_result := public.import_local_backup(v_batch || 'b10', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'motion', v_motion,
    'links', pg_catalog.jsonb_build_object('chatgpt', 'https://chatgpt.com', 'hixfield', ''),
    'memos', pg_catalog.jsonb_build_object(
      'CHIEF', '검증용 총괄 메모', 'BUSINESS', '', 'BRAND', '', 'MEDIA', '',
      'FINANCE', '', 'LIFE', '', 'LAB', ''),
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'chief-0', 'part_id', 'CHIEF',
        'title', '이관 검증 항목 A', 'detail', null, 'status', 'open',
        'due_date', '2026-12-05', 'due_raw', '12/05', 'done_source', 'localStorage'),
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'brand-0', 'part_id', 'BRAND',
        'title', '이관 검증 항목 B', 'detail', '상세', 'status', 'done',
        'due_date', null, 'due_raw', '', 'done_source', 'localStorage'),
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'life-0', 'part_id', 'LIFE',
        'title', '이관 검증 항목 C', 'detail', null, 'status', 'open',
        'due_date', null, 'due_raw', '', 'done_source', 'localStorage')
    )));

  insert into verify_tasks (id)
    select t.id from public.tasks t
     where t.owner_id = v_owner and t.legacy_id like v_batch || '%'
    on conflict do nothing;

  select pg_catalog.count(*) into v_memos
    from public.settings s
   where s.owner_id = v_owner and s.key like 'memo.%';

  select pg_catalog.count(*) into v_tasks
    from public.tasks t
   where t.owner_id = v_owner and t.metadata ->> 'migration_batch' = v_batch || 'b10';

  select pg_catalog.count(*) into v_due_raw
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'chief-0'
     and t.metadata ->> 'due_raw' = '12/05' and t.due_date = date '2026-12-05';

  select pg_catalog.count(*) into v_done
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'brand-0' and t.status = 'done';

  select pg_catalog.count(*) into v_comp
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'brand-0' and t.completed_at is null;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B10', '이관', '1회 이관: 3건 inserted, 메모 7행, due_raw 보존, done 이관(completed_at NULL), 로그 1건',
          case when (v_result ->> 'inserted')::integer = 3
                and (v_result ->> 'replayed')::boolean = false
                and v_memos = 7 and v_tasks = 3 and v_due_raw = 1 and v_done = 1 and v_comp = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('inserted=%s memos=%s tasks=%s due_raw=%s done=%s completed_at_null=%s',
                            v_result ->> 'inserted', v_memos, v_tasks, v_due_raw, v_done, v_comp));
end $$;

-- B11) 같은 배치 2회 import — 아무것도 쓰지 않고 이전 결과 반환(replayed=true)
do $$
declare
  v_batch  text;
  v_owner  uuid;
  v_r2     jsonb;
  v_n1     integer;
  v_n2     integer;
  v_hash1  text;
  v_hash2  text;
  v_ver1   text;
  v_ver2   text;
  v_motion boolean;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select coalesce((
           select case when pg_catalog.jsonb_typeof(s.value -> 'enabled') = 'boolean'
                       then (s.value ->> 'enabled')::boolean else true end
             from public.settings s
            where s.owner_id = v_owner and s.key = 'ui.motion'), true)
    into v_motion;

  select pg_catalog.count(*),
         pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', t.legacy_id, t.part_id, t.title, t.status::text,
                                coalesce(t.due_date::text, ''), t.metadata::text, t.version::text),
           E'\n' order by t.legacy_id)),
         pg_catalog.md5(pg_catalog.string_agg(t.version::text, ',' order by t.legacy_id))
    into v_n1, v_hash1, v_ver1
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id like v_batch || '%';

  v_r2 := public.import_local_backup(v_batch || 'b10', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'motion', v_motion,
    'links', pg_catalog.jsonb_build_object('chatgpt', 'https://chatgpt.com', 'hixfield', ''),
    'memos', pg_catalog.jsonb_build_object(
      'CHIEF', '검증용 총괄 메모', 'BUSINESS', '', 'BRAND', '', 'MEDIA', '',
      'FINANCE', '', 'LIFE', '', 'LAB', ''),
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'chief-0', 'part_id', 'CHIEF',
        'title', '이관 검증 항목 A', 'detail', null, 'status', 'open',
        'due_date', '2026-12-05', 'due_raw', '12/05', 'done_source', 'localStorage'),
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'brand-0', 'part_id', 'BRAND',
        'title', '이관 검증 항목 B', 'detail', '상세', 'status', 'done',
        'due_date', null, 'due_raw', '', 'done_source', 'localStorage'),
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'life-0', 'part_id', 'LIFE',
        'title', '이관 검증 항목 C', 'detail', null, 'status', 'open',
        'due_date', null, 'due_raw', '', 'done_source', 'localStorage')
    )));

  select pg_catalog.count(*),
         pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', t.legacy_id, t.part_id, t.title, t.status::text,
                                coalesce(t.due_date::text, ''), t.metadata::text, t.version::text),
           E'\n' order by t.legacy_id)),
         pg_catalog.md5(pg_catalog.string_agg(t.version::text, ',' order by t.legacy_id))
    into v_n2, v_hash2, v_ver2
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id like v_batch || '%';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B11', '이관', '같은 배치 2회 → replayed=true, 행수·내용·version 동일(새 행 0)',
          case when (v_r2 ->> 'replayed')::boolean
                and (v_r2 ->> 'inserted')::integer = 0
                and v_n1 = v_n2 and v_hash1 = v_hash2 and v_ver1 = v_ver2
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('rows %s→%s, hash %s→%s, version %s→%s',
                            v_n1, v_n2, pg_catalog.left(v_hash1, 8), pg_catalog.left(v_hash2, 8),
                            pg_catalog.left(v_ver1, 8), pg_catalog.left(v_ver2, 8)));
end $$;

-- B12) 같은 batch_id + 다른 내용 → 적용하지 않고 거부(batch_payload_mismatch)
do $$
declare
  v_batch  text;
  v_owner  uuid;
  v_state  text;
  v_before integer;
  v_after  integer;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select pg_catalog.count(*) into v_before
    from public.tasks t where t.owner_id = v_owner and t.legacy_id like v_batch || '%';

  begin
    perform public.import_local_backup(v_batch || 'b10', pg_catalog.jsonb_build_object(
      'schema_version', 1,
      'tasks', pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('legacy_id', v_batch || 'new-0', 'part_id', 'CHIEF',
          'title', '배치 ID 재사용 시도', 'status', 'open'))));
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  select pg_catalog.count(*) into v_after
    from public.tasks t where t.owner_id = v_owner and t.legacy_id like v_batch || '%';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B12', '이관', '같은 batch_id 다른 payload → 계속 거부(P0001), 부분 반영 0',
          case when v_state = 'P0001' and v_before = v_after then 'PASS' else 'FAIL' end,
          pg_catalog.format('SQLSTATE=%s rows %s→%s', v_state, v_before, v_after));
end $$;

-- B13) 이관 후 삭제 → 재이관이 되살리지 않음 → restore_task 로만 복원
do $$
declare
  v_batch   text;
  v_owner   uuid;
  v_res     jsonb;
  v_id      uuid;
  v_ver     integer;
  v_deleted timestamptz;
  v_after   jsonb;
  v_rest    public.tasks;
  v_final   jsonb;
  v_title   text;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  -- (1) 이관으로 만든 항목 1건을 대표가 삭제
  select t.id, t.version into v_id, v_ver
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'life-0';

  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  perform public.delete_task(v_id, v_ver);

  -- (2) 같은 legacy_id 를 새 배치로 다시 이관 → 되살리면 안 된다
  insert into verify_batches (batch_id) values (v_batch || 'b13');
  v_res := public.import_local_backup(v_batch || 'b13', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'life-0', 'part_id', 'LIFE',
        'title', '이관 검증 항목 C', 'status', 'open',
        'due_raw', '', 'done_source', 'localStorage'))));

  select t.deleted_at, t.version into v_deleted, v_ver
    from public.tasks t where t.id = v_id;

  -- (3) 대표가 명시적으로 복원
  v_rest := public.restore_task(v_id, v_ver);

  -- (4) 다시 이관해도 편집된 행은 덮어쓰지 않는다
  v_final := public.import_local_backup(v_batch || 'b13-rev', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'life-0', 'part_id', 'LIFE',
        'title', '배치가 덮어쓰려는 제목', 'status', 'open'))));
  insert into verify_batches (batch_id) values (v_batch || 'b13-rev');

  select t.title into v_title from public.tasks t where t.id = v_id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B13', '이관', '삭제된 항목은 재이관으로 되살아나지 않고(skipped_deleted=1), restore_task 로만 복원',
          case when (v_res ->> 'skipped_deleted')::integer = 1
                and v_deleted is not null
                and v_rest.deleted_at is null
                and v_rest.user_edited = true
                and (v_final ->> 'protected')::integer = 1
                and v_title = '이관 검증 항목 C'
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('skipped_deleted=%s deleted_after_import=%s restored=%s protected_after_restore=%s title=%s',
                            v_res ->> 'skipped_deleted',
                            v_deleted is not null,
                            v_rest.deleted_at is null,
                            v_final ->> 'protected', v_title));
end $$;

-- B14) 이관 후 대표가 수정한 항목을 재이관이 덮어쓰지 않는다(user_edited 보호)
do $$
declare
  v_batch   text;
  v_owner   uuid;
  v_res     jsonb;
  v_id      uuid;
  v_ver     integer;
  v_edited  public.tasks;
  v_res2    jsonb;
  v_title   text;
  v_source  text;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  -- (1) 이관으로 만든 항목을 대표가 수정 (source 는 'migration' 그대로, user_edited 만 true)
  select t.id, t.version into v_id, v_ver
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'chief-0';

  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  v_edited := public.update_task(v_id, v_ver,
                                 pg_catalog.jsonb_build_object('title', '대표가 고친 제목'));

  -- (2) 예전 내용으로 다시 이관 → 덮어쓰면 안 된다
  insert into verify_batches (batch_id) values (v_batch || 'b14');
  v_res2 := public.import_local_backup(v_batch || 'b14', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'chief-0', 'part_id', 'CHIEF',
        'title', '이관 검증 항목 A', 'detail', null, 'status', 'open',
        'due_date', '2026-12-05', 'due_raw', '12/05', 'done_source', 'localStorage'))));

  select t.title, t.source into v_title, v_source
    from public.tasks t where t.id = v_id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B14', '이관', '이관 후 대표가 고친 항목(user_edited)은 재이관이 덮어쓰지 않음(protected=1)',
          case when (v_res2 ->> 'protected')::integer = 1
                and v_title = '대표가 고친 제목'
                and v_source = 'migration'
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('protected=%s title=%s source=%s',
                            v_res2 ->> 'protected', v_title, v_source));
end $$;

-- B15) 내용이 같은 항목은 UPDATE 하지 않는다(version 무변화) — no-op 생략
do $$
declare
  v_batch  text;
  v_owner  uuid;
  v_id     uuid;
  v_ver    integer;
  v_res    jsonb;
  v_ver2   integer;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select t.id, t.version into v_id, v_ver
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'brand-0';

  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  -- 같은 내용을 새 배치 ID 로 한 번 더 (배치 태그만 다름)
  insert into verify_batches (batch_id) values (v_batch || 'b15');
  v_res := public.import_local_backup(v_batch || 'b15', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'brand-0', 'part_id', 'BRAND',
        'title', '이관 검증 항목 B', 'detail', '상세', 'status', 'done',
        'due_date', null, 'due_raw', '', 'done_source', 'localStorage'))));

  select t.version into v_ver2 from public.tasks t where t.id = v_id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B15', '이관', '내용이 같은 재이관 → unchanged=1, version 무변화(UPDATE 생략)',
          case when (v_res ->> 'unchanged')::integer = 1 and v_ver2 = v_ver then 'PASS' else 'FAIL' end,
          pg_catalog.format('unchanged=%s version %s→%s', v_res ->> 'unchanged', v_ver, v_ver2));
end $$;

-- B16) part_id 변경은 조용히 무시하지 않고 반영·보고한다
do $$
declare
  v_batch   text;
  v_owner   uuid;
  v_id      uuid;
  v_ver     integer;
  v_res     jsonb;
  v_part    text;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select t.id, t.version into v_id, v_ver
    from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'brand-0';

  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  insert into verify_batches (batch_id) values (v_batch || 'b16');
  v_res := public.import_local_backup(v_batch || 'b16', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'tasks', pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('legacy_id', v_batch || 'brand-0', 'part_id', 'MEDIA',
        'title', '이관 검증 항목 B', 'detail', '상세', 'status', 'done',
        'due_date', null, 'due_raw', '', 'done_source', 'localStorage'))));

  select t.part_id into v_part from public.tasks t where t.id = v_id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B16', '이관', 'part_id 변경(BRAND→MEDIA) → 반영 + part_changed=1',
          case when v_part = 'MEDIA' and (v_res ->> 'part_changed')::integer = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('part=%s part_changed=%s updated=%s',
                            v_part, v_res ->> 'part_changed', v_res ->> 'updated'));
end $$;

-- B17) 설정 보호 — 대표가 바꾼 설정(user_edited)은 재이관이 되돌리지 않는다
do $$
declare
  v_batch  text;
  v_owner  uuid;
  v_res    jsonb;
  v_res2   jsonb;
  v_key    text;
  v_text   text;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_key := 'memo.LAB';

  -- (1) 이관이 메모를 채운다
  insert into verify_batches (batch_id) values (v_batch || 'b17a');
  v_res := public.import_local_backup(v_batch || 'b17a', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'memos', pg_catalog.jsonb_build_object('LAB', '이관이 넣은 메모')));

  -- (2) 대표가 앱에서 메모를 고친다
  perform public.upsert_setting(v_key, pg_catalog.jsonb_build_object('text', '대표가 고친 메모'), null);

  -- (3) 예전 백업으로 다시 이관 → 되돌리면 안 된다
  insert into verify_batches (batch_id) values (v_batch || 'b17b');
  v_res2 := public.import_local_backup(v_batch || 'b17b', pg_catalog.jsonb_build_object(
    'schema_version', 1,
    'memos', pg_catalog.jsonb_build_object('LAB', '이관이 넣은 메모')));

  select s.value ->> 'text' into v_text
    from public.settings s where s.owner_id = v_owner and s.key = v_key;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B17', '이관', '대표가 바꾼 설정은 재이관이 덮어쓰지 않음(settings_protected=1)',
          case when (v_res ->> 'settings_written')::integer = 1
                and (v_res2 ->> 'settings_protected')::integer = 1
                and v_text = '대표가 고친 메모'
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('first_written=%s protected=%s text=%s',
                            v_res ->> 'settings_written', v_res2 ->> 'settings_protected', v_text));
end $$;

-- B18) 불량 배치(필수 필드 누락) — 전체 거부, 부분 반영 없음
do $$
declare
  v_batch  text;
  v_owner  uuid;
  v_before integer;
  v_after  integer;
  v_state  text;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select pg_catalog.count(*) into v_before
    from public.tasks t where t.owner_id = v_owner and t.legacy_id like v_batch || 'bad%';

  begin
    perform public.import_local_backup(v_batch || 'b18', pg_catalog.jsonb_build_object(
      'schema_version', 1,
      'tasks', pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('legacy_id', v_batch || 'bad-0', 'part_id', 'CHIEF',
                                      'title', '정상 항목', 'status', 'open'),
        pg_catalog.jsonb_build_object('part_id', 'CHIEF', 'title', 'legacy_id 누락',
                                      'status', 'open'))));
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  select pg_catalog.count(*) into v_after
    from public.tasks t where t.owner_id = v_owner and t.legacy_id like v_batch || 'bad%';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B18', '이관', '불량 1건 포함 배치 → 전체 거부(22023), 부분 반영 0',
          case when v_state = '22023' and v_before = v_after then 'PASS' else 'FAIL' end,
          pg_catalog.format('SQLSTATE=%s rows %s→%s', v_state, v_before, v_after));
end $$;

-- B19) restore_task — 삭제되지 않은 업무에는 not_found
do $$
declare
  v_batch  text;
  v_owner  uuid;
  v_id     uuid;
  v_state  text;
begin
  select prefix into v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  select t.id into v_id from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_batch || 'brand-0';

  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  begin
    perform public.restore_task(v_id, 1);
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B19', '우회시도', '삭제되지 않은 업무 restore → not_found(P0002)',
          case when v_state = 'P0002' then 'PASS' else 'FAIL' end,
          'SQLSTATE=' || v_state);
end $$;

-- B20) 결재 요청 → 승인 (사람 경로)
do $$
declare
  v_run   text;
  v_owner uuid;
  v_key   text;
  v_ap    public.approvals;
  v_dec   public.approvals;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);

  v_key := v_run || 'b20-ap-0001';
  v_ap := public.create_approval(v_run || 'B20 결재', '검증용 요약',
                                 pg_catalog.jsonb_build_object('amount', 0),
                                 'low', null, null, null, v_key);
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;

  v_dec := public.decide_approval(v_ap.id, 'approved', '검증 승인');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B20', '정상흐름', 'create_approval → pending, decide_approval → approved + decided_at',
          case when v_ap.status = 'pending' and v_dec.status = 'approved'
                and v_dec.decided_at is not null then 'PASS' else 'FAIL' end,
          pg_catalog.format('%s → %s, decided_at=%s', v_ap.status, v_dec.status,
                            v_dec.decided_at is not null));
end $$;

-- B21) V1.4 실행 흐름 로직 — claim → already_claimed → not_claimable → complete → already_completed
--      ★ 권한은 닫혀 있고(S10), 소유자(postgres)로만 로직을 검증한다.
do $$
declare
  v_run   text;
  v_owner uuid;
  v_key   text;
  v_ap    public.approvals;
  v_c1    record;
  v_c2    record;
  v_c3    record;
  v_done  public.approvals;
  v_c4    record;
  v_logs  integer;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_key := v_run || 'b21-ap-0001';
  v_ap := public.create_approval(v_run || 'B21 실행 결재', null, '{}'::jsonb, 'low',
                                 null, null, null, v_key);
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);

  select * into v_c1 from public.claim_approval(v_ap.id, v_run || 'b21-exec-0001', 'pk_verify');
  select * into v_c2 from public.claim_approval(v_ap.id, v_run || 'b21-exec-0001', 'pk_verify');
  select * into v_c3 from public.claim_approval(v_ap.id, v_run || 'b21-other-0001', 'pk_verify');

  v_done := public.complete_approval(v_ap.id, v_run || 'b21-exec-0001', true,
                                     pg_catalog.jsonb_build_object('external_id', 'verify-0001'),
                                     'pk_verify');
  select * into v_c4 from public.claim_approval(v_ap.id, v_run || 'b21-exec-0001', 'pk_verify');

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_ap.id::text
     and l.action = 'approval.execute';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B21', '멱등성', 'V1.4 로직: claimed → already_claimed → not_claimable → executed → already_completed',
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

-- B22) complete_approval 재시도(같은 키) — 기록 1건 유지
do $$
declare
  v_run   text;
  v_owner uuid;
  v_key   text;
  v_ap    public.approvals;
  v_a     public.approvals;
  v_b     public.approvals;
  v_logs  integer;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_key := v_run || 'b22-ap-0001';
  v_ap := public.create_approval(v_run || 'B22 재시도 결재', null, '{}'::jsonb, 'low',
                                 null, null, null, v_key);
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  perform public.claim_approval(v_ap.id, v_run || 'b22-exec-0001', 'pk_verify');

  v_a := public.complete_approval(v_ap.id, v_run || 'b22-exec-0001', true,
                                  '{"ok": true}'::jsonb, 'pk_verify');
  v_b := public.complete_approval(v_ap.id, v_run || 'b22-exec-0001', true,
                                  '{"ok": true}'::jsonb, 'pk_verify');

  select pg_catalog.count(*) into v_logs
    from public.activity_logs l
   where l.owner_id = v_owner and l.entity_id = v_ap.id::text and l.action = 'approval.execute';

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B22', '멱등성', 'complete_approval 같은 키 2회 → 결과 1건, execute 로그 1건',
          case when v_a.status = 'executed' and v_b.status = 'executed' and v_logs = 1
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('status=%s/%s execute로그=%s', v_a.status, v_b.status, v_logs));
end $$;

-- B23) 틀린 실행 키 완료 기록 → execution_mismatch
do $$
declare
  v_run   text;
  v_owner uuid;
  v_ap    public.approvals;
  v_state text;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval(v_run || 'B23 키불일치', null, '{}'::jsonb, 'low',
                                 null, null, null, v_run || 'b23-ap-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  perform public.claim_approval(v_ap.id, v_run || 'b23-exec-0001', 'pk_verify');

  begin
    perform public.complete_approval(v_ap.id, v_run || 'b23-wrong-0001', true, '{}'::jsonb, 'pk_verify');
    v_state := 'NO_ERROR';
  exception when others then
    v_state := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B23', '우회시도', '틀린 execution_key 완료 기록 → execution_mismatch(P0001)',
          case when v_state = 'P0001' then 'PASS' else 'FAIL' end,
          'SQLSTATE=' || v_state);
end $$;

-- B24) 승인 전(pending) 선점 시도 → not_claimable
do $$
declare
  v_run   text;
  v_owner uuid;
  v_ap    public.approvals;
  v_c     record;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval(v_run || 'B24 미승인', null, '{}'::jsonb, 'low',
                                 null, null, null, v_run || 'b24-ap-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  select * into v_c from public.claim_approval(v_ap.id, v_run || 'b24-exec-0001', 'pk_verify');

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B24', '우회시도', '승인 전 결재 선점 → not_claimable (외부 실행 금지)',
          case when v_c.claim_result = 'not_claimable' then 'PASS' else 'FAIL' end,
          'claim_result=' || v_c.claim_result);
end $$;

-- B25) 정합성 점검 — 15분 초과 executing → reconciling
do $$
declare
  v_run   text;
  v_owner uuid;
  v_ap    public.approvals;
  v_n     integer;
  v_row   public.approvals;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  v_ap := public.create_approval(v_run || 'B25 정합성', null, '{}'::jsonb, 'low',
                                 null, null, null, v_run || 'b25-ap-0001');
  insert into verify_approvals (id) values (v_ap.id) on conflict do nothing;
  perform public.decide_approval(v_ap.id, 'approved', null);

  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  perform public.claim_approval(v_ap.id, v_run || 'b25-exec-0001', 'pk_verify');

  -- 워커가 죽은 상황을 흉내낸다: 선점 시각을 20분 전으로 민다(관리자 작업)
  update public.approvals a
     set execution_started_at = pg_catalog.now() - interval '20 minutes'
   where a.id = v_ap.id;

  select pg_catalog.count(*) into v_n
    from public.reconcile_stale_executions(15) r
   where r.id = v_ap.id;

  select * into v_row from public.approvals a where a.id = v_ap.id;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B25', '동시성', 'executing 20분 경과 → reconcile 이 reconciling 으로 전환(실행 완료 아님)',
          case when v_n = 1 and v_row.status = 'reconciling' then 'PASS' else 'FAIL' end,
          pg_catalog.format('moved=%s status=%s', v_n, v_row.status));
end $$;

-- B26) 사람/기계 경로 교차 호출 차단
do $$
declare
  v_run   text;
  v_owner uuid;
  v_id    uuid;
  v_s1    text;
  v_s2    text;
begin
  select prefix into v_run from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;
  select t.id into v_id from public.tasks t
   where t.owner_id = v_owner and t.legacy_id = v_run || 'chief-0';

  insert into verify_tasks (id) values (v_id) on conflict do nothing;

  -- (1) service_role 세션으로 사람용 RPC 호출 → human_session_required
  perform set_config('request.jwt.claims', '{"role": "service_role"}'::text, true);
  begin
    perform public.update_task(v_id, 1, pg_catalog.jsonb_build_object('title', v_run || 'B26'));
    v_s1 := 'NO_ERROR';
  exception when others then
    v_s1 := SQLSTATE;
  end;

  -- (2) authenticated 세션으로 벨라용 RPC 호출 → service_role_required
  perform set_config('request.jwt.claims',
                     pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
  begin
    perform public.claim_approval(pg_catalog.gen_random_uuid(), v_run || 'b26-exec-0001', 'pk_verify');
    v_s2 := 'NO_ERROR';
  exception when others then
    v_s2 := SQLSTATE;
  end;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('B26', '우회시도', 'service_role→사람용 42501, authenticated→벨라용 42501',
          case when v_s1 = '42501' and v_s2 = '42501' then 'PASS' else 'FAIL' end,
          '사람용호출=' || v_s1 || ' / 벨라용호출=' || v_s2);
end $$;

-- =============================================================================
-- 4. 실제 역할 전환 검사 (C 시리즈) — RLS 가 정말 행을 가르는지
--    SQL Editor 에서 SET ROLE 이 허용되지 않는 환경이면 **SKIP** 으로 남는다(FAIL 아님, PASS 아님).
--    SKIP 이면 12.2 의 HTTP(anon·비소유자 로그인) 테스트로 반드시 보완한다.
-- =============================================================================
do $$
declare
  v_owner    uuid;
  v_run      text;
  v_status   text := 'SKIP';
  v_detail   text := 'SET ROLE 불가';
  v_switched boolean := false;
  v_n        integer;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  select prefix into v_run from verify_run;

  begin
    execute 'set local role authenticated';
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE;
  end;

  if v_switched then
    begin
      perform set_config('request.jwt.claims',
                         pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
      select pg_catalog.count(*) into v_n from public.tasks t where t.title like v_run || '%';
      v_status := case when v_n >= 1 then 'PASS' else 'FAIL' end;
      v_detail := '소유자 세션에서 보이는 verify 행 ' || v_n || '개';
    exception when others then
      v_status := 'FAIL';
      v_detail := SQLSTATE || ' ' || SQLERRM;
    end;

    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end if;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('C01', 'RLS 실제', '소유자(authenticated) 세션에서 본인 행이 보인다', v_status, v_detail);
end $$;

do $$
declare
  v_other    uuid := '00000000-0000-4000-8000-0000000000ff';
  v_run      text;
  v_status   text := 'SKIP';
  v_detail   text := 'SET ROLE 불가';
  v_switched boolean := false;
  v_n        integer;
begin
  select prefix into v_run from verify_run;

  begin
    execute 'set local role authenticated';
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE;
  end;

  if v_switched then
    begin
      perform set_config('request.jwt.claims',
                         pg_catalog.json_build_object('sub', v_other::text, 'role', 'authenticated')::text, true);
      select pg_catalog.count(*) into v_n from public.tasks t where t.title like v_run || '%';
      v_status := case when v_n = 0 then 'PASS' else 'FAIL' end;
      v_detail := '허용목록 밖 계정이 본 verify 행 ' || v_n || '개 (0이어야 함 — 실제로는 RLS 로 0행)';
    exception when others then
      v_status := 'FAIL';
      v_detail := SQLSTATE || ' ' || SQLERRM;
    end;

    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end if;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('C02', 'RLS 실제', '허용목록 밖 계정 → 0행', v_status, v_detail);
end $$;

do $$
declare
  v_owner    uuid;
  v_status   text := 'SKIP';
  v_detail   text := 'SET ROLE 불가';
  v_switched boolean := false;
  v_state    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  begin
    execute 'set local role authenticated';
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE;
  end;

  if v_switched then
    begin
      perform set_config('request.jwt.claims',
                         pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
      insert into public.tasks (owner_id, part_id, title)
      values (v_owner, 'CHIEF', 'verify-C03 직접 insert 시도');
      v_state := 'NO_ERROR';
    exception when others then
      v_state := SQLSTATE;
    end;

    v_status := case when v_state = '42501' then 'PASS' else 'FAIL' end;
    v_detail := '직접 insert SQLSTATE=' || v_state;

    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end if;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('C03', '우회시도', 'PostgREST 직접 insert → 42501 권한 없음', v_status, v_detail);
end $$;

do $$
declare
  v_owner    uuid;
  v_status   text := 'SKIP';
  v_detail   text := 'SET ROLE 불가';
  v_switched boolean := false;
  v_state    text;
  v_run      text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;
  select prefix into v_run from verify_run;

  begin
    execute 'set local role authenticated';
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE;
  end;

  if v_switched then
    begin
      perform set_config('request.jwt.claims',
                         pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
      update public.tasks t set title = v_run || 'C04 직접 update 시도'
       where t.title like v_run || 'B01%';
      v_state := 'NO_ERROR';
    exception when others then
      v_state := SQLSTATE;
    end;

    v_status := case when v_state = '42501' then 'PASS' else 'FAIL' end;
    v_detail := '직접 update SQLSTATE=' || v_state;

    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end if;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('C04', '우회시도', 'version 없이 직접 update → 42501', v_status, v_detail);
end $$;

do $$
declare
  v_owner    uuid;
  v_status   text := 'SKIP';
  v_detail   text := 'SET ROLE 불가';
  v_switched boolean := false;
  v_state    text;
begin
  select o.user_id into v_owner from private.app_owners o limit 1;

  begin
    execute 'set local role authenticated';
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE;
  end;

  if v_switched then
    begin
      perform set_config('request.jwt.claims',
                         pg_catalog.json_build_object('sub', v_owner::text, 'role', 'authenticated')::text, true);
      insert into public.activity_logs (owner_id, actor, action, entity_type)
      values (v_owner, 'ceo', 'verify.forged', 'task');
      v_state := 'NO_ERROR';
    exception when others then
      v_state := SQLSTATE;
    end;

    v_status := case when v_state = '42501' then 'PASS' else 'FAIL' end;
    v_detail := '감사로그 직접 insert SQLSTATE=' || v_state;

    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end if;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('C05', '감사로그', 'activity_logs 직접 insert → 42501', v_status, v_detail);
end $$;

do $$
declare
  v_status   text := 'SKIP';
  v_detail   text := 'SET ROLE 불가';
  v_switched boolean := false;
  v_n        integer;
begin
  begin
    execute 'set local role authenticated';
    v_switched := true;
  exception when others then
    v_detail := 'SET ROLE 불가: ' || SQLSTATE;
  end;

  if v_switched then
    begin
      select pg_catalog.count(*) into v_n from private.app_owners a;
      v_status := case when v_n = 0 then 'PASS' else 'FAIL' end;
      v_detail := 'authenticated 세션이 읽은 private.app_owners 행 ' || v_n || '개 (0이어야 함)';
    exception when others then
      -- 권한 오류도 정상(테이블 권한 0). 오류 코드를 남긴다.
      v_status := case when SQLSTATE = '42501' then 'PASS' else 'FAIL' end;
      v_detail := 'private.app_owners 조회 → ' || SQLSTATE || ' ' || SQLERRM;
    end;

    begin
      execute 'reset role';
    exception when others then
      null;
    end;
  end if;

  insert into verify_results (test_id, area, expected, status, detail)
  values ('C06', '권한', 'private.app_owners 는 authenticated 세션에서 읽히지 않는다', v_status, v_detail);
end $$;

-- =============================================================================
-- 5. 정리 — **이번 실행(run_id)이 만든 것만** 지운다 (광범위 삭제 없음)
--    (여기까지 왔다면 스크립트가 끝까지 실행된 것이다. 중간 예외 시에는 전체가 롤백된다)
-- =============================================================================
do $$
declare
  v_run   text;
  v_batch text;
  v_owner uuid;
  v_n_l   integer;
  v_n_t   integer;
  v_n_a   integer;
  v_n_s   integer;
  v_n_b   integer;
begin
  select run_id, prefix into v_run, v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  -- 이관으로 생긴 합성 업무도 이 실행의 접두사로만 식별해 모은다
  insert into verify_tasks (id)
    select t.id from public.tasks t
     where t.owner_id = v_owner
       and (t.legacy_id like v_batch || '%' or t.title like v_batch || '%')
    on conflict do nothing;

  -- (1) 감사 로그: 이 실행이 만든 엔터티·설정 키·배치에 붙은 행만
  delete from public.activity_logs l
   where l.owner_id = v_owner
     and (
       l.entity_id in (select t.id::text from verify_tasks t)
       or l.entity_id in (select a.id::text from verify_approvals a)
       or (l.entity_type = 'settings' and l.entity_id in (select k.key from verify_settings_keys k))
       or (l.action in ('migration.import', 'migration.replay')
           and l.entity_id in (select b.batch_id from verify_batches b))
     );
  get diagnostics v_n_l = row_count;

  -- (2) 합성 업무·결재 (ID 로만)
  delete from public.tasks t where t.id in (select id from verify_tasks);
  get diagnostics v_n_t = row_count;

  delete from public.approvals a where a.id in (select id from verify_approvals);
  get diagnostics v_n_a = row_count;

  -- (3) 이 실행이 만든 설정 키 — **사전에 없던 키만** 지운다(기존 행은 절대 지우지 않는다)
  delete from public.settings s
   where s.owner_id = v_owner
     and s.key in (select k.key from verify_settings_keys k)
     and not exists (
       select 1 from verify_pretest_settings p
        where p.owner_id = s.owner_id and p.key = s.key
     );
  get diagnostics v_n_s = row_count;

  -- (3-b) 사전에 있던 설정이 실수로 바뀌었다면 값만이라도 원복한다(version 은 트리거 특성상 남는다 → Z02 가 FAIL 로 알린다)
  update public.settings s
     set value            = p.value,
         user_edited      = p.user_edited,
         user_modified_at = p.user_modified_at
    from verify_pretest_settings p
   where s.owner_id = p.owner_id
     and s.key = p.key
     and (s.value is distinct from p.value
          or s.user_edited is distinct from p.user_edited);

  -- (4) 이관 배치 장부: 이 실행의 배치 ID 만
  delete from private.migration_batches b
   where b.owner_id = v_owner
     and b.batch_id in (select x.batch_id from verify_batches x);
  get diagnostics v_n_b = row_count;

  raise notice 'cleanup: logs=%, tasks=%, approvals=%, new_settings=%, batches=%',
    v_n_l, v_n_t, v_n_a, v_n_s, v_n_b;
end $$;

-- =============================================================================
-- 6. 정리 후 사전 상태 비교 (Z 시리즈) — 합성 데이터가 남지 않았음을 증명한다
-- =============================================================================
do $$
declare
  v_run     text;
  v_batch   text;
  v_owner   uuid;
  v_tasks_n integer;
  v_appr_n  integer;
  v_set_n   integer;
  v_logs_n  integer;
  v_tasks_h text;
  v_appr_h  text;
  v_set_h   text;
  v_left_t  integer;
  v_left_s  integer;
  v_left_b  integer;
  v_ver_chg integer;
begin
  select run_id, prefix into v_run, v_batch from verify_run;
  select o.user_id into v_owner from private.app_owners o limit 1;

  select pg_catalog.count(*) into v_tasks_n from public.tasks;
  select pg_catalog.count(*) into v_appr_n  from public.approvals;
  select pg_catalog.count(*) into v_set_n   from public.settings;
  select pg_catalog.count(*) into v_logs_n  from public.activity_logs;

  select coalesce(pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', t.id::text, t.version::text,
                                coalesce(t.title, ''), t.status::text,
                                t.user_edited::text,
                                coalesce(t.deleted_at::text, '')),
           E'\n' order by t.id)), '')
    into v_tasks_h from public.tasks t;

  select coalesce(pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', a.id::text, a.version::text, a.status),
           E'\n' order by a.id)), '')
    into v_appr_h from public.approvals a;

  select coalesce(pg_catalog.md5(pg_catalog.string_agg(
           pg_catalog.concat_ws('|', s.owner_id::text, s.key, s.value::text),
           E'\n' order by s.key)), '')
    into v_set_h from public.settings s;

  select pg_catalog.count(*) into v_left_t
    from public.tasks t
   where t.owner_id = v_owner
     and (t.legacy_id like v_batch || '%' or t.title like v_batch || '%');

  select pg_catalog.count(*) into v_left_s
    from public.settings s
   where s.owner_id = v_owner
     and s.key in (select k.key from verify_settings_keys k);

  -- 사전에 있던 설정의 version 이 하나라도 올랐는지(이 스크립트는 기존 설정을 쓰지 않는다)
  select pg_catalog.count(*) into v_ver_chg
    from public.settings s
    join verify_pretest_settings p on p.owner_id = s.owner_id and p.key = s.key
   where s.version <> p.version;

  select pg_catalog.count(*) into v_left_b
    from private.migration_batches b
   where b.owner_id = v_owner
     and b.batch_id in (select x.batch_id from verify_batches x);

  insert into verify_results (test_id, area, expected, status, detail)
  values ('Z01', '안전성', '정리 후 기존 데이터 불변: 행 수·내용 해시가 실행 전과 동일',
          case when (select tasks_n from verify_pretest) = v_tasks_n
                and (select approvals_n from verify_pretest) = v_appr_n
                and (select logs_n from verify_pretest) = v_logs_n
                and (select tasks_hash from verify_pretest) = v_tasks_h
                and (select approvals_hash from verify_pretest) = v_appr_h
                and v_left_t = 0 and v_left_b = 0
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('tasks %s→%s, approvals %s→%s, logs %s→%s, 남은 합성 업무=%s, 남은 배치=%s',
            (select tasks_n from verify_pretest), v_tasks_n,
            (select approvals_n from verify_pretest), v_appr_n,
            (select logs_n from verify_pretest), v_logs_n, v_left_t, v_left_b));

  insert into verify_results (test_id, area, expected, status, detail)
  values ('Z02', '안전성', '설정: 사전 설정 행 수·값 불변 + 사전 설정 version 무변화(합성 키만 정리)',
          case when (select settings_n from verify_pretest) = v_set_n
                and (select settings_hash from verify_pretest) = v_set_h
                and v_left_s = 0
                and v_ver_chg = 0
               then 'PASS' else 'FAIL' end,
          pg_catalog.format('settings %s→%s, 남은 합성 설정=%s, 기존 설정 version 변경=%s',
            (select settings_n from verify_pretest), v_set_n, v_left_s, v_ver_chg));
end $$;

-- =============================================================================
-- 7. 결과 보고 — 이 SELECT 결과가 화면에 보이는 최종 출력이다
--    SKIP 은 통과가 아니다. SKIP 이 있으면 요약이 그 사실을 명시한다.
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
               case when pg_catalog.count(*) filter (where status = 'FAIL') > 0
                    then 'FAIL 항목을 먼저 조치하고 이 스크립트를 다시 실행한다.'
                    when pg_catalog.count(*) filter (where status = 'SKIP') > 0
                    then '자동 검증은 FAIL 없이 끝났지만 SKIP 이 남아 있다 — SKIP 은 통과가 아니다. '
                         || '문서 12.2 의 수동/HTTP 테스트로 그 항목을 반드시 확인한다.'
                    else '자동 검증 통과(FAIL 0, SKIP 0). HTTP·브라우저 확인은 12.2 를 따른다.'
               end as detail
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
--   · 운영 DB 실행 금지  · 실제 사용자 데이터 사용 금지
--   · 합성 데이터는 이 실행의 run_id 로만 식별해 정리한다(5절)  · 정리 결과는 Z01·Z02 로 확인한다
-- =============================================================================
