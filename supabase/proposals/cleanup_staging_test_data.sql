-- =============================================================================
-- B. Office V1.2 — 스테이징 테스트 데이터 정리 "실행 파일" (실행 금지 · 승인 뒤 스테이징에서만)
-- -----------------------------------------------------------------------------
-- 이 파일은 **Supabase SQL Editor 에 그대로 붙여 실행할 수 있는 표준 SQL** 이다.
--   · psql 전용 문법(`\set`, `:변수`, `\gexec`, `\copy`)을 쓰지 않는다.
--   · 값은 0) 의 임시 설정 표(_cleanup_cfg) 한 곳에서만 고친다.
--   · 1) 은 읽기 전용이다. 2) 만 데이터를 지운다(기본 rollback).
--
-- 절대 원칙
--   1) 이 파일은 CTO 검수 + CEO 승인 뒤 **스테이징에서만** 실행한다. 운영 DB 에서 실행하지 않는다.
--   2) 광범위 DELETE 를 쓰지 않는다. 대상은 **실행 회차 접두사(run_prefix)** 로만 한정한다.
--      `mig-`/`mig-local:` 로 시작하는 접두사는 실제 승인 배치일 수 있으므로 **거부**한다.
--   3) 대표가 고친 행(user_edited) · 이미 삭제된 행 · 정리 대상이 아닌 출처(source) 는 지우지 않는다.
--      하나라도 섞여 있으면 전체가 중단되고 아무것도 지우지 않는다.
--   4) **감사 로그는 보존이 기본**이다. 정리해도 activity_logs 는 그대로 두고,
--      정리 사실 자체를 activity_logs 에 1건 기록한다(action='cleanup_test_data').
--      로그까지 지우려면 delete_audit_logs 를 true 로 **명시**해야 한다(권장하지 않음).
--   5) 설정(ui.motion·links.*·memo.*)은 대표의 실제 값이다. 지우지 않고 4) 의 RPC 복구만 쓴다.
--
-- 실행 순서 (SQL Editor)
--   0) 설정 표를 만든다 → run_prefix / expected_tasks 값을 채운다.
--   1) 미리보기를 실행해 **대상 ID 와 건수**를 확인하고 expected_tasks 에 그 건수를 적는다.
--   2) 실행 블록을 실행한다(begin → do → 사후 대조 → rollback 기본).
--   3) 사후 대조 값이 맞으면 rollback 을 commit 으로 바꿔 다시 실행한다.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0) 설정 — 이 두 값만 고친다 (표준 SQL, SQL Editor 호환)
-- -----------------------------------------------------------------------------
drop table if exists _cleanup_cfg;
create temp table _cleanup_cfg (
  run_prefix        text    not null,   -- 실행 회차 접두사 (예: concdrv-20261129T101530Z, httpchk-run12)
  expected_tasks    integer not null,   -- 1) 미리보기에서 확인한 업무 건수. 다르면 실행이 중단된다
  delete_audit_logs boolean not null default false   -- 감사 로그까지 지우려면 true (기본 false = 보존)
);
insert into _cleanup_cfg (run_prefix, expected_tasks, delete_audit_logs)
values ('concdrv-20261129T101530Z', 0, false);        -- ← 실행할 때 이 줄의 값만 바꾼다


-- -----------------------------------------------------------------------------
-- 1) 미리보기 — 읽기 전용. 대상 ID 와 건수를 여기서 확정한다
-- -----------------------------------------------------------------------------
-- 1-1. 지울 업무의 **정확한 ID 목록**
select t.id, t.legacy_id, t.part_id, t.title, t.status, t.source,
       t.user_edited, t.created_at, t.deleted_at
  from public.tasks t, _cleanup_cfg c
 where t.legacy_id like c.run_prefix || '%'
 order by t.created_at, t.id;

-- 1-2. 건수와 **중단 사유별 분류** — '차단'이 0 이어야 실행할 수 있다
select
  (select count(*) from public.tasks t, _cleanup_cfg c where t.legacy_id like c.run_prefix || '%') as 대상_전체,
  (select count(*) from public.tasks t, _cleanup_cfg c
    where t.legacy_id like c.run_prefix || '%' and t.user_edited is false
      and t.deleted_at is null and t.source in ('migration', 'web')) as 지울수있음,
  (select count(*) from public.tasks t, _cleanup_cfg c
    where t.legacy_id like c.run_prefix || '%' and t.user_edited is true) as 차단_대표가수정,
  (select count(*) from public.tasks t, _cleanup_cfg c
    where t.legacy_id like c.run_prefix || '%' and t.deleted_at is not null) as 차단_이미삭제,
  (select count(*) from public.tasks t, _cleanup_cfg c
    where t.legacy_id like c.run_prefix || '%' and t.source not in ('migration', 'web')) as 차단_출처,
  (select count(*) from private.migration_batches b, _cleanup_cfg c
    where b.batch_id like c.run_prefix || '%') as 정리할_배치장부,
  (select count(*) from public.activity_logs l, _cleanup_cfg c
    where (l.after ->> 'batch_id') like c.run_prefix || '%'
       or (l.before ->> 'batch_id') like c.run_prefix || '%') as 참조_감사로그_보존,
  (select c.run_prefix from _cleanup_cfg c) as 접두사;

-- 1-3. 지울 업무를 가리키는 감사 로그(참조 확인용 — 기본은 보존)
select l.id, l.action, l.entity_type, l.entity_id, l.channel, l.created_at
  from public.activity_logs l, _cleanup_cfg c
 where l.entity_id in (select t.id::text from public.tasks t where t.legacy_id like c.run_prefix || '%')
 order by l.created_at;

-- 1-4. 정리 전 스냅샷 — 이 값을 적어 둔다(3) 에서 비교)
select now() as checked_at,
  (select count(*) from public.tasks)                          as tasks_all,
  (select count(*) from public.tasks where deleted_at is null)  as tasks_live,
  (select count(*) from public.activity_logs)                   as logs_all,
  (select count(*) from private.migration_batches)              as batches_all,
  (select count(*) from public.settings)                        as settings_all;


-- -----------------------------------------------------------------------------
-- 2) 실행 — 트랜잭션 + 대상 고정 + 건수·안전 가드(실패 시 전체 중단)
-- -----------------------------------------------------------------------------
begin;

-- 2-1. 대상 고정(이 표에 들어간 ID 만 지운다)
drop table if exists _cleanup_tasks;
create temp table _cleanup_tasks as
select t.id, t.owner_id
  from public.tasks t, _cleanup_cfg c
 where t.legacy_id like c.run_prefix || '%';

-- 2-2. 가드 + 삭제 + 감사 기록 (한 블록)
do $$
declare
  v_prefix   text;
  v_expected integer;
  v_del_logs boolean;
  v_actual   integer;
  v_owner    uuid;
  v_batches  integer := 0;
  v_logs     integer := 0;
  v_task     integer := 0;
begin
  select run_prefix, expected_tasks, delete_audit_logs
    into v_prefix, v_expected, v_del_logs
    from _cleanup_cfg;

  -- (1) 접두사 자체 점검 — 비었거나 너무 짧으면 광범위 삭제가 된다
  if v_prefix is null or btrim(v_prefix) = '' then
    raise exception 'cleanup_aborted: run_prefix 가 비었습니다';
  end if;
  if char_length(btrim(v_prefix)) < 8 then
    raise exception 'cleanup_aborted: run_prefix 가 너무 짧습니다(8자 이상 필요): %', v_prefix;
  end if;
  -- (2) 실제 승인 배치는 이 파일의 대상이 아니다
  if v_prefix like 'mig-%' then
    raise exception 'cleanup_aborted: % 는 실제 승인 배치일 수 있어 정리하지 않습니다', v_prefix;
  end if;

  select count(*) into v_actual from _cleanup_tasks;

  -- (3) 미리보기 건수와 다르면 중단(사이에 데이터가 바뀐 경우 포함)
  if v_expected <= 0 then
    raise exception 'cleanup_aborted: expected_tasks 를 1) 미리보기 건수로 먼저 채우세요(현재 %)', v_expected;
  end if;
  if v_actual <> v_expected then
    raise exception 'cleanup_aborted: 예상 %건, 실제 %건 — 미리보기를 다시 확인하세요', v_expected, v_actual;
  end if;
  -- (4) 상한
  if v_actual > 200 then
    raise exception 'cleanup_aborted: 대상 %건이 상한(200)을 넘습니다 — 접두사를 확인하세요', v_actual;
  end if;
  -- (5) 보호 조건: 대표가 고친 행·이미 삭제된 행·정리 대상이 아닌 출처
  if exists (
    select 1 from public.tasks t join _cleanup_tasks c on c.id = t.id
     where t.user_edited is true
        or t.deleted_at is not null
        or t.source not in ('migration', 'web')
  ) then
    raise exception 'cleanup_aborted: 대상에 보호 행(대표가 고침·이미 삭제·다른 출처)이 섞여 있습니다';
  end if;

  select owner_id into v_owner from _cleanup_tasks limit 1;

  -- (6) 감사 로그 — 기본은 보존. 명시적으로 요청한 경우에만 그 회차의 로그를 지운다
  if v_del_logs then
    delete from public.activity_logs l
     where l.entity_id in (select id::text from _cleanup_tasks)
        or (l.after  ->> 'batch_id') like v_prefix || '%'
        or (l.before ->> 'batch_id') like v_prefix || '%';
    get diagnostics v_logs = row_count;
  end if;

  -- (7) 이관 장부(합성 회차)
  delete from private.migration_batches b where b.batch_id like v_prefix || '%';
  get diagnostics v_batches = row_count;

  -- (8) 업무
  delete from public.tasks t where t.id in (select id from _cleanup_tasks);
  get diagnostics v_task = row_count;

  -- (9) 정리 사실을 감사 로그에 1건 남긴다(보존 원칙: 원본 로그는 그대로, 정리만 기록)
  insert into public.activity_logs (owner_id, actor, action, entity_type, entity_id, after, channel)
  values (v_owner, 'system', 'cleanup_test_data', 'task', v_prefix,
          jsonb_build_object('run_prefix', v_prefix, 'deleted_tasks', v_task,
                             'deleted_batches', v_batches, 'deleted_audit_logs', v_logs,
                             'at', now(), 'by', 'cleanup_staging_test_data.sql'), 'api');

  raise notice 'cleanup: 접두사 % · 업무 %건 · 장부 %건 · 감사로그 %건 삭제(로그 보존 설정 %)',
    v_prefix, v_task, v_batches, v_logs, (case when v_del_logs then 'ON' else 'OFF' end);
end $$;

-- 2-3. 사후 대조 — 1-4 스냅샷과 비교한다(업무·장부는 줄고, 감사 로그는 그대로 또는 +1)
select
  (select count(*) from public.tasks t, _cleanup_cfg c where t.legacy_id like c.run_prefix || '%') as 남은_대상업무,
  (select count(*) from private.migration_batches b, _cleanup_cfg c where b.batch_id like c.run_prefix || '%') as 남은_배치장부,
  (select count(*) from public.tasks)                          as tasks_all,
  (select count(*) from public.tasks where deleted_at is null)  as tasks_live,
  (select count(*) from public.activity_logs)                   as logs_all,
  (select count(*) from private.migration_batches)              as batches_all,
  (select count(*) from public.settings)                        as settings_all,
  (select count(*) from public.activity_logs l, _cleanup_cfg c
    where l.action = 'cleanup_test_data' and l.entity_id = c.run_prefix) as 정리감사기록;

-- 확인 뒤 하나만 남긴다.
rollback;
-- commit;


-- -----------------------------------------------------------------------------
-- 3) 되돌리기 한계 (정리 전에 읽어 둔다)
-- -----------------------------------------------------------------------------
--   · 2) 는 업무·장부를 **실제로 DELETE** 한다. rollback 전에는 되돌릴 수 있지만 commit 뒤에는
--     이 파일로 되돌릴 수 없다. 필요하면 정리 전에 대상 행을 백업한다:
--       copy (select * from public.tasks where legacy_id like '<prefix>%')
--         to '/tmp/cleanup_backup.csv' with (format csv, header true);
--       (SQL Editor 에서는 copy ... to file 이 막히므로, 1-1 결과를 CSV 로 내려받아 보관한다)
--   · 감사 로그를 지운 경우(delete_audit_logs=true)는 복구 수단이 없다 — 그래서 기본이 보존이다.
--   · 설정 행은 이 파일이 지우지 않는다(4절).


-- -----------------------------------------------------------------------------
-- 4) 설정(ui.motion·links·memo) — "삭제"가 아니라 승인된 RPC 로 "복구"
-- -----------------------------------------------------------------------------
--   · 설정 행은 대표의 실제 값이다. 직접 update/delete 하지 않는다(낙관적 잠금·감사 로그 우회).
--   · 테스트가 값을 바꿨다면 테스트 전 값을 백업해 두고 승인된 RPC 로 되돌린다:
--       select public.upsert_setting('ui.motion', '{"enabled": true}'::jsonb, <현재 version>);
--   · 백업이 없으면 값을 추정해 덮지 않고 대표에게 현재 값을 확인한다.


-- -----------------------------------------------------------------------------
-- 5) 남기는 것 (정리 대상 아님)
-- -----------------------------------------------------------------------------
--   · public.settings 전체(대표의 실제 설정)
--   · 접두사에 걸리지 않는 모든 업무(대표가 만든 실제 업무)
--   · private.app_owners(소유자 허용목록), auth.users(대표 계정)
--   · activity_logs — 기본 보존. 정리 사실 1건이 추가된다
--   · 이 파일은 01~04 스키마·함수를 바꾸지 않는다
-- =============================================================================
