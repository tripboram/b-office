-- =============================================================================
-- B. Office V1.2 — 스테이징 테스트 데이터 정리 "방안" (실행 금지 · 검토용)
-- -----------------------------------------------------------------------------
-- 목적
--   스테이징(`b-office-staging`)에서 검증하며 만든 합성 업무·이관 장부·감사 로그를
--   나중에 **범위를 좁혀** 정리하기 위한 절차와 SQL 초안이다.
--
-- 절대 원칙
--   1) 이 파일은 실행하지 않는다. CTO 검수 + CEO 승인 뒤, **스테이징에서만** 실행한다.
--   2) 광범위 DELETE(예: legacy_id like 'verify-%', tasks 전체 삭제)를 쓰지 않는다.
--      대상은 **실행별 접두사**로만 한정한다(동시성 드라이버가 출력하는 정리 SQL 과 같은 방식).
--   3) 실제 업무 데이터(대표가 만든 행)는 어떤 경우에도 지우지 않는다.
--      삭제 전후 행 수를 비교하고, 대상 건수가 미리보기와 다르면 전체 롤백한다.
--   4) 설정(ui.motion, links.*, memo.*)은 대표의 실제 설정이다.
--      테스트가 값을 바꿨다면 **삭제하지 않고** 승인된 RPC(upsert_setting)로 되돌린다(3절).
--   5) 감사 로그는 보존이 원칙이다. 정리가 꼭 필요할 때만 해당 run 접두사로 한정해 지운다.
--
-- 실행 방법(승인 후, 스테이징 SQL Editor 또는 psql)
--   · `v_run_prefix` 를 실제 실행 회차 접두사로 바꾼다.
--       - concurrency_driver: 'concdrv-<timestamp>' (스크립트가 출력한 값)
--       - http_security_check 패널: 'httpchk-<run>' (패널 결과의 run 값)
--   · psql 이면 아래 `\set` 을 쓰고, SQL Editor 면 `:'v_run_prefix'` 를
--     문자열 리터럴(예: 'concdrv-20261129T101530Z')로 바꾼다.
--   · 1절(미리보기) → 2절(정리, 트랜잭션) 순서로 실행한다.
--   · `mig-…` 는 **실제 승인 배치**일 수 있으므로 이 파일의 대상에서 제외한다.
-- =============================================================================

-- psql 전용 (SQL Editor 에서는 아래 :'v_run_prefix' 를 리터럴로 바꾼다)
\set v_run_prefix 'concdrv-20261129T101530Z'

-- -----------------------------------------------------------------------------
-- 1) 미리보기 — 읽기 전용
-- -----------------------------------------------------------------------------
-- 1-1. 합성 업무(접두사로만 한정)
select id, legacy_id, title, source, created_at, deleted_at
  from public.tasks
 where legacy_id like :'v_run_prefix' || '%'
 order by created_at;

-- 1-2. 그 업무를 가리키는 감사 로그 (after/before jsonb 의 batch_id 포함)
select id, action, entity_type, entity_id, channel, created_at
  from public.activity_logs
 where entity_id like :'v_run_prefix' || '%'
    or (after  ->> 'batch_id') like :'v_run_prefix' || '%'
    or (before ->> 'batch_id') like :'v_run_prefix' || '%'
 order by created_at;

-- 1-3. 이관 장부(합성 배치)
select batch_id, owner_id, tasks_in, inserted, updated, protected, skipped, first_applied_at
  from private.migration_batches
 where batch_id like :'v_run_prefix' || '%'
 order by first_applied_at;

-- 1-4. 안전 확인: 전체 행 수(정리 전 스냅샷) — 이 값을 적어 둔다
select
  (select count(*) from public.tasks)                          as tasks_all,
  (select count(*) from public.tasks where deleted_at is null) as tasks_live,
  (select count(*) from public.activity_logs)                  as logs_all,
  (select count(*) from private.migration_batches)             as batches_all,
  (select count(*) from public.settings)                       as settings_all;

-- -----------------------------------------------------------------------------
-- 2) 정리 — 트랜잭션 + 대상 고정 + 건수 대조 실패 시 전체 롤백
-- -----------------------------------------------------------------------------
begin;

-- 2-1. 대상 id 를 먼저 고정한다.
create temp table _cleanup_tasks on commit drop as
select id from public.tasks
 where legacy_id like :'v_run_prefix' || '%';

-- 2-2. 미리보기(1-1)에서 확인한 건수를 적는다. 다르면 아무것도 지우지 않고 중단한다.
do $$
declare
  v_expected integer := 0;   -- ← 1-1 결과 건수로 바꾼다
  v_actual   integer;
begin
  select count(*) into v_actual from _cleanup_tasks;
  if v_actual <> v_expected then
    raise exception 'cleanup_aborted: 예상 %건, 실제 %건', v_expected, v_actual;
  end if;
  -- K5 — 상한과 보호 조건 (대표가 쓴 행·이상 건수는 절대 지우지 않는다)
  if v_actual > 200 then
    raise exception 'cleanup_aborted: 대상 %건이 상한(200)을 넘음 — 접두사를 확인하세요', v_actual;
  end if;
  if exists (
    select 1 from public.tasks t join _cleanup_tasks c on c.id = t.id
     where t.user_edited is true
        or t.source not in ('migration', 'web')
        or t.deleted_at is not null
  ) then
    raise exception 'cleanup_aborted: 대상에 대표가 고친 행·이미 삭제된 행이 섞여 있음';
  end if;
  if exists (select 1 from _cleanup_tasks) and coalesce(:'v_run_prefix', '') = '' then
    raise exception 'cleanup_aborted: v_run_prefix 가 비었습니다';
  end if;
end $$;

-- 2-3. 참조 순서대로 지운다(감사 로그 → 장부 → 업무).
delete from public.activity_logs
 where entity_id in (select id::text from _cleanup_tasks)
    or (after  ->> 'batch_id') like :'v_run_prefix' || '%'
    or (before ->> 'batch_id') like :'v_run_prefix' || '%';

delete from private.migration_batches
 where batch_id like :'v_run_prefix' || '%';

delete from public.tasks
 where id in (select id from _cleanup_tasks);

-- 2-4. 정리 후 확인: 1-4 스냅샷과 비교한다.
select
  (select count(*) from public.tasks)                          as tasks_all,
  (select count(*) from public.tasks where deleted_at is null) as tasks_live,
  (select count(*) from public.activity_logs)                  as logs_all,
  (select count(*) from private.migration_batches)             as batches_all,
  (select count(*) from public.settings)                       as settings_all;

-- 확인 후 하나만 남긴다.
-- commit;
rollback;

-- -----------------------------------------------------------------------------
-- 3) 설정(ui.motion·links·memo)을 테스트가 바꾼 경우 — "삭제"가 아니라 "복구"
-- -----------------------------------------------------------------------------
-- 설정 행은 대표의 실제 값이다. 직접 update 하지 않는다(낙관적 잠금·감사 로그 우회).
-- 테스트 전 값을 백업해 두었다면 승인된 RPC 로 되돌린다.
--
--   select public.upsert_setting('ui.motion', '{"enabled": true}'::jsonb, <현재 version>);
--
-- 백업이 없으면 값을 추정해 덮지 않고, 대표에게 현재 값을 확인해 달라고 요청한다.

-- -----------------------------------------------------------------------------
-- 4) 남겨야 하는 것 (정리 대상 아님)
-- -----------------------------------------------------------------------------
--   · public.settings 전체(대표의 실제 설정)
--   · 실제 업무(대표가 만든 행) — 접두사에 걸리지 않으므로 위 쿼리에서 제외된다
--   · private.app_owners(소유자 허용목록), auth.users(대표 계정)
--   · 04 적용/롤백 이력은 DB 에 남지 않는다(함수 정의만 바뀐다)
--   · 이 파일의 2-2 가드(K5): 건수 불일치·200건 초과·대표 수정 행·이미 삭제된 행·빈 접두사
--     중 하나라도 걸리면 전체 문장이 중단되고 아무 것도 지우지 않는다(트랜잭션은 rollback 에서 끝난다).

-- -----------------------------------------------------------------------------
-- 5) 정리 후 검증
-- -----------------------------------------------------------------------------
--   select count(*) from public.tasks where legacy_id like 'httpchk-%';  -- 0
--   패널 http_security_check.html 의 N9(합성 정리)를 다시 실행해 남은 행 0 확인
--   python3 supabase/tools/local_pg_verify.py   (로컬, SQL 무결성)
-- =============================================================================
