-- =============================================================================
-- B. Office V1.2 — 04. 이관 동시성 보호 (G6 / N4 + H1~H4) — **증분 마이그레이션**
--
--   대상: 이미 01_schema.sql · 02_rpc.sql 이 적용된 스테이징(b-office-staging)
--   원칙
--     · 01~03 을 다시 실행하지 않는다. 이 파일만 추가로 실행한다.
--     · 테이블·데이터를 바꾸지 않는다(신규 컬럼·마이그레이션 없음).
--     · 함수 정의만 CREATE OR REPLACE 하고, 되돌리기는 04_..._rollback.sql 로 한다.
--     · 운영 프로젝트·운영 데이터에는 CTO 검수와 CEO 승인 전 실행하지 않는다.
--
--   ★ 실행 단위(H4) — 이 파일은 **하나의 트랜잭션**이다.
--     BEGIN … COMMIT 안에 [함수 변경 + 권한 변경 + 자기점검] 이 모두 들어 있다.
--     중간에 하나라도 실패하면(자기점검 포함) COMMIT 에 도달하지 못해 **아무것도 적용되지 않는다**.
--     → 부분 설치(함수만 바뀌고 권한이 안 바뀐 상태)가 생기지 않는다.
--
--   ★ 적용 전/후 확인(H4)
--     1) 적용 전: 04_v12_import_concurrency_protection_verify.sql 을 실행해 STATE·FINGERPRINT 를 기록한다.
--     2) 이 파일 실행: 마지막에 `h_self_check: ok — …` notice 가 나오면 적용 완료.
--     3) 적용 후: 같은 verify 파일을 다시 실행해 STATE=APPLIED, FINGERPRINT 가 1)과 같은지 확인한다.
--        (04 는 테이블을 바꾸지 않으므로 데이터 지문이 달라지면 그 자체가 이상 신호다)
--     4) 실패했다고 곧바로 롤백하지 말고 **먼저 verify 로 실제 상태를 확인**한다.
--        STATE 가 PARTIAL/UNKNOWN 이면 롤백(04_..._rollback.sql)으로 02 정의까지 되돌린 뒤 재적용한다.
--
--   고치는 것
--     N4 — 사용자가 업무를 고치는 동안 이관(import_local_backup)이 같은 행에 닿을 때
--          ① 이관이 사용자의 최신 수정을 조용히 덮어쓰던 경로
--          ② 그 반대로 사용자의 수정이 version 불일치(40001 → HTTP 500)로 실패했는데
--             앱이 그것을 '일시 장애'로 보고 재시도하던 경로
--        → 승인(미리보기) 당시 version 을 payload 에 실어 보내고, 서버는 행을 FOR UPDATE 로 잠근 뒤
--          현재 version 과 대조한다. 다르면 **쓰지 않고 보존**하고 conflicts 로 돌려준다.
--
--     H1 — 신규 설정 동시 생성: 두 세션이 같은 (owner, key) 를 동시에 만들면 진 쪽의 INSERT 는
--          unique_violation 이 된다. 이것을 서버 오류로 넘기지 않고, 이긴 설정을 보존한 채 conflict 로 돌려준다.
--          expected_version = 0 은 "신규"이며, 0 보다 큰 값인데 행이 없으면 **만들지 않는다**.
--     H2 — 신규 업무 동시 생성: 같은 legacy_id 동시 생성(unique_violation)을 conflict + version_conflict +
--          conflicts[](승자 id·양쪽 version)로 돌려준다. expected_version > 0 인데 행이 없으면 만들지 않는다
--          (삭제된 업무 자동 복원 금지 유지). 배치 장부는 그대로 두고, 앱이 충돌 항목을 확인하기 전에는
--          이전 완료로 마감하지 않는다.
--     H3 — 서버 수준 강제: 04 적용 뒤에는 version 없는 payload 를 받지 않는다(22023). 02 의 무검증
--          덮어쓰기로 돌아가는 하위 호환 우회 경로를 제거한다. 이미 끝난 배치의 replay 는 검증 전에 끝나 유지된다.
--     H4 — 적용·롤백 안전성: BEGIN … COMMIT 단일 트랜잭션 + 자기점검(정의·권한·가드 문구).
--
--   payload 계약 (04 적용 뒤 — H3)
--     tasks[].expected_version   integer  **필수**  0 이상. 0 = 미리보기에 행이 없던 신규
--     setting_versions           object   **필수**  payload 가 담은 설정 키마다 { "memo.CHIEF": 3, "ui.motion": 0 }
--     (둘 중 하나라도 빠지면 22023 invalid_payload 로 거부되고 아무것도 쓰이지 않는다)
--     같은 batch_id + 같은 payload 재실행(replay)은 version 검증 전에 끝나므로 예전 payload 도 그대로 동작한다.
--
--   반환 요약에 추가되는 키
--     version_conflict   integer  version 대조로 쓰지 않은 항목 수(신규 동시 생성 포함)
--     conflicts          array    [{type:'task'|'setting', legacy_id|key, id, expected_version, server_version, reason}]
--                                 reason = version_mismatch | new_row_exists | concurrent_create | row_missing
--     · conflict(기존 키)는 "생성 경쟁으로 쓰지 않은 업무" 수다. version_conflict 와 겹칠 수 있으므로
--       **항목 수는 conflicts[] 길이로 센다**(앱도 그렇게 한다).
--
--   실행 순서
--     1) 대표/CTO: (전) verify → 이 파일 전체 실행 → (후) verify
--     2) 앱(index.html)은 04 적용 전에도 02 규칙으로 동작한다(보내는 필드는 무시된다)
--     3) 문제가 생기면 먼저 verify 로 상태 확인 → 필요하면 04_v12_import_concurrency_protection_rollback.sql
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- H1-G1) private.import_setting_guarded — 설정 1건을 version 검증과 함께 쓴다
--      · p_expected_version = 0  : "미리보기에 행이 없던 신규"라는 뜻. 행이 없으면 만들고,
--                                  다른 세션이 먼저 만들었으면(unique_violation) 만들지 않고 conflict 로 돌려준다.
--      · p_expected_version > 0  : 행이 있어야 한다. 없으면 **만들지 않고** conflict(row_missing).
--      · p_expected_version 생략  : 02 와 같은 규칙(무검증). 04 의 이관 경로는 항상 값을 넘긴다(H3).
--      · user_edited(대표가 직접 쓴 값)는 덮지 않는다 (02 private.import_setting 과 같은 규칙)
--      · 값이 같으면 UPDATE 하지 않는다(version 증가 금지)
--      반환: status(inserted/updated/unchanged/protected/conflict) + server_version(없는 행이면 null)
-- -----------------------------------------------------------------------------
create or replace function private.import_setting_guarded(
  p_owner            uuid,
  p_key              text,
  p_value            jsonb,
  p_expected_version integer,
  out status         text,
  out server_version integer
) returns record
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row    public.settings;
  v_winner public.settings;
begin
  if p_owner is null or p_key is null or p_value is null
     or pg_catalog.jsonb_typeof(p_value) <> 'object' then
    raise exception 'invalid_argument' using errcode = '22023';
  end if;

  if p_expected_version is not null and p_expected_version < 0 then
    raise exception 'invalid_argument: p_expected_version 은 0 이상(0 = 새 설정)' using errcode = '22023';
  end if;

  -- 행 잠금: 이관과 사용자 수정(upsert_setting)이 같은 설정에 동시에 닿으면 여기서 직렬화된다.
  select * into v_row
    from public.settings s
   where s.owner_id = p_owner
     and s.key = p_key
   for update;

  if v_row.id is null then
    -- (a) 행이 없다 — expected_version 이 0(또는 생략)일 때만 만든다.
    if p_expected_version is not null and p_expected_version > 0 then
      -- 승인 때는 있었는데 지금 없다(사라짐). 자동으로 만들지 않는다.
      status := 'conflict';
      server_version := null;
      return;
    end if;

    begin
      insert into public.settings (owner_id, key, value, user_edited, user_modified_at)
      values (p_owner, p_key, p_value, false, null)
      returning * into v_row;

      status := 'inserted';
      server_version := v_row.version;
      return;
    exception when unique_violation then
      -- ★ H1 — 다른 세션이 같은 (owner, key) 를 먼저 만들었다. 예외로 트랜잭션을 죽이지 않고
      --        (이 블록은 서브트랜잭션이다) 이긴 행을 다시 읽어 충돌로 돌려준다.
      null;
    end;

    v_winner := null;
    select * into v_winner
      from public.settings s
     where s.owner_id = p_owner
       and s.key = p_key;

    status := 'conflict';
    server_version := v_winner.version;   -- 이긴 설정의 version(보이지 않으면 null)
    return;
  end if;

  server_version := v_row.version;

  if p_expected_version is not null and v_row.version <> p_expected_version then
    status := 'conflict';       -- 승인 뒤 서버가 바뀜(또는 0 으로 보냈는데 다른 기기가 먼저 만듦) — 쓰지 않는다
    return;
  end if;

  if v_row.user_edited then
    status := 'protected';
    return;
  end if;

  if v_row.value = p_value then
    status := 'unchanged';
    return;
  end if;

  update public.settings s
     set value            = p_value,
         user_edited      = false,
         user_modified_at = null
   where s.id = v_row.id
  returning * into v_row;

  status := 'updated';
  server_version := v_row.version;
  return;
end;
$$;

comment on function private.import_setting_guarded(uuid,text,jsonb,integer) is
  '이관 배치용 설정 쓰기(G6·H1). p_expected_version(0=신규)을 현재 version 과 원자적으로 대조하고, 신규 INSERT 경쟁(unique_violation)은 이긴 행을 보존한 채 conflict 로 돌려준다. expected>0 인데 행이 없으면 만들지 않는다. user_edited 보호·같은 값 미기록은 02 private.import_setting 과 같다.';

revoke all on function private.import_setting_guarded(uuid, text, jsonb, integer)
  from public, anon, authenticated, service_role;

-- =============================================================================
-- H2-G2) public.import_local_backup — 02 정의 + version 대조 + 신규 동시 생성/행 소실 보호
-- =============================================================================
-- -----------------------------------------------------------------------------
-- 1-8) import_local_backup — localStorage 백업 이관 (11.4 / TASK A·B 재설계 + G6·H2 동시성 보호)
--
--   TASK A — 배치 선점은 **도메인 데이터를 만지기 전에, 원자적으로**
--     ① 같은 (소유자, batch_id) 의 동시 호출을 트랜잭션 범위 advisory lock 으로 직렬화한다.
--     ② 장부(private.migration_batches)에 `insert ... on conflict do nothing` 으로 **먼저** 행을 만든다.
--        · 1행 삽입에 성공한 호출 = 이 배치를 선점한 호출(적용 책임을 진다)
--        · 0행이면 = 이미 다른 호출이 커밋한 배치 → 재실행(replay) 경로로 간다
--     ③ payload_hash 비교는 tasks·settings 를 만지기 **전**에 끝난다.
--        같은 batch_id + 다른 hash  → RAISE EXCEPTION. 함수 전체가 롤백되므로 부분 쓰기가 0 이다.
--        같은 batch_id + 같은 hash  → replay_count +1, tasks/settings 쓰기 0, replayed=true 반환
--        (replay_count 의 정의는 private.migration_batches 컬럼 주석에 있다 — 01_schema.sql)
--
--   TASK B — 업무 필드와 이관 추적 metadata 를 분리한다
--     ④ "내용이 같은가" 판정은 part_id·title·detail·status·due_date + payload 의 metadata 로만 한다.
--        migration_batch / first_migration_batch 는 **판정에서 제외**한다.
--        → 새 batch_id 로 같은 내용을 다시 이관해도 UPDATE 도 version 증가도 없다(0 writes).
--     ⑤ 실제 내용이 바뀐 경우에만 UPDATE 한다. metadata 에는 그때 적용한 batch 를
--        migration_batch 로, 처음 만든 batch 를 first_migration_batch 로 남긴다.
--        source('migration') 는 최초 값 그대로다(앱에서 고치면 user_edited=true 가 이후 이관을 막는다).
--     ⑥ 이력의 정본은 private.migration_batches(배치 단위 장부) + public.activity_logs(호출 단위 감사)다.
--        tasks.metadata 의 batch 값은 화면·디버깅용 사본이며, 덮어써도 위 두 곳의 이력은 남는다.
--
--   G6 — 이관과 사용자 수정의 동시성 보호 (04 증분 마이그레이션에서 추가)
--     ⑩ payload 의 업무 항목에 `expected_version`(승인·미리보기 당시 version, 신규는 0)이 오면,
--        행을 FOR UPDATE 로 잠근 뒤 **현재 version 과 원자적으로 대조**한다.
--        · 다르면 쓰지 않는다(보존). summary.conflicts 에 legacy_id·expected_version·server_version 을 남긴다.
--        · 대표는 충돌 검토에서 [승인한 값 유지] / [서버 값 사용] 을 직접 고른다(자동 덮어쓰기 금지).
--     ⑪ 설정도 payload.setting_versions {key: version} 로 같은 검증을 한다(private.import_setting_guarded).
--
--   H2 — 신규 업무 동시 생성 보호 (04 개정에서 추가)
--     ⑫ expected_version = 0 인 신규 업무를 두 세션이 동시에 만들면, 진 쪽은 서버 오류(unique_violation)가 아니라
--        **충돌**로 돌려준다. 승자 행은 그대로 두고, conflicts[] 에 legacy_id·승자 id·양쪽 version·reason 을 남긴다
--        (conflict + version_conflict 를 함께 올린다 — 두 카운터는 겹칠 수 있으므로 항목 수는 conflicts[] 길이로 센다).
--     ⑬ expected_version > 0 인데 그 업무 행이 서버에 없으면(사라짐) **만들지 않는다**. 충돌(row_missing)로 돌려준다.
--        → 삭제된 업무의 자동 복원 금지(6-b)와 같은 원칙: 이관은 사람이 승인한 대상만, 있던 자리에만 쓴다.
--
--   H3 — 필수 version 검증 (04 개정에서 추가)
--     ⑭ 04 적용 뒤에는 payload 에 version 이 없으면 02 의 무검증 덮어쓰기로 돌아가지 않는다.
--        tasks[].expected_version(정수 0 이상) 과, 설정을 담은 payload 의 setting_versions[key] 가 없으면
--        `22023 invalid_payload` 로 **거부**한다(쓰기 0).
--     ⑮ 이미 완료된 배치의 같은 payload 재실행(replay)은 이 검증 **전에** 끝난다 — 예전 payload 도 replay 는 그대로 동작한다.
--
--   공통 보호 규칙(그대로 유지)
--     ⑦ 대표가 앱에서 만들거나 고친 항목(user_edited)은 덮어쓰지 않는다.
--     ⑧ 대표가 지운 항목(deleted_at)은 되살리지 않는다. 복원은 restore_task(사람)로만.
--     ⑨ 설정(모션·링크·메모)도 user_edited 로 보호하고, 값이 같으면 쓰지 않는다.
--
--   반환 요약(jsonb)의 카운터
--     tasks_in / inserted / updated / unchanged / protected / skipped_deleted / part_changed / conflict
--     settings_written / settings_protected / settings_unchanged
--     replayed / claimed / replay_count / payload_hash / batch_id
-- -----------------------------------------------------------------------------
create or replace function public.import_local_backup(
  p_batch_id text,
  p_payload  jsonb
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_parts      constant text[] := array['CHIEF', 'BUSINESS', 'BRAND', 'MEDIA', 'FINANCE', 'LIFE', 'LAB'];
  v_owner      uuid;
  v_item       jsonb;
  v_key        text;
  v_part       text;
  v_legacy     text;
  v_part_id    text;
  v_title      text;
  v_detail     text;
  v_status     public.task_status;
  v_due        date;
  v_meta       jsonb;   -- payload 의 business metadata
  v_meta_cmp   jsonb;   -- 비교용 metadata(추적 키 제외)
  v_prov       jsonb;   -- 이관 추적 metadata(현재 batch 포함)
  v_prov_cmp   jsonb;   -- 이관 추적 metadata( batch 제외)
  v_hash       text;
  v_task_id    uuid;
  v_set_status text;
  v_ex_id      uuid;
  v_ex_source  text;
  v_ex_deleted timestamptz;
  v_ex_edited  boolean;
  v_ex_part    text;
  v_ex_title   text;
  v_ex_detail  text;
  v_ex_status  public.task_status;
  v_ex_due     date;
  v_ex_meta    jsonb;
  v_ex_meta_b  jsonb;   -- 기존 metadata 에서 추적 키(migration_batch·first_migration_batch)를 뺀 것
  v_batch      private.migration_batches;
  v_claimed    boolean := false;
  v_rows       integer;
  v_tasks_in   integer := 0;
  v_inserted   integer := 0;
  v_updated    integer := 0;
  v_unchanged  integer := 0;
  v_protected  integer := 0;
  v_deleted    integer := 0;
  v_part_chg   integer := 0;
  v_conflict   integer := 0;
  v_set_wr     integer := 0;
  v_set_prot   integer := 0;
  v_set_same   integer := 0;
  v_set_pairs  jsonb := '[]'::jsonb;   -- (key, value) 목록 — 설정을 한 번에 검증·적용한다
  v_set        jsonb;
  v_set_exp    integer;               -- 승인 당시 설정 version(없으면 null)
  v_set_cur    integer;               -- 현재 서버 version
  v_set_keys   text[] := array[]::text[];  -- payload 가 담은 설정 키(H3 필수 검증용)
  v_exp        integer;               -- 승인 당시 업무 version(없으면 null)
  v_ex_version integer;               -- 현재 서버 업무 version
  v_scan       integer := 0;          -- H3 사전 검증용 순번
  v_winner_id  uuid;                  -- H2: 동시 생성 경쟁에서 이긴 행의 id
  v_winner_ver integer;               -- H2: 그 행의 version
  v_cf_reason  text;                  -- 충돌 근거 구분값
  v_conf_ver   integer := 0;          -- version 대조로 쓰지 않은 항목 수
  v_conf_json  jsonb := '[]'::jsonb;  -- 그 항목들의 근거(legacy_id/key·양쪽 version·reason)
  v_summary    jsonb;
begin
  perform private.assert_human_owner();
  v_owner := (select auth.uid());

  -- (0) 입력 검증
  if p_batch_id is null or pg_catalog.char_length(p_batch_id) not between 1 and 80 then
    raise exception 'invalid_batch_id' using errcode = '22023';
  end if;
  if p_payload is null or pg_catalog.jsonb_typeof(p_payload) <> 'object' then
    raise exception 'invalid_payload: object 필요' using errcode = '22023';
  end if;
  if p_payload ? 'tasks' and pg_catalog.jsonb_typeof(p_payload -> 'tasks') <> 'array' then
    raise exception 'invalid_payload: tasks 는 array' using errcode = '22023';
  end if;

  v_hash := pg_catalog.md5(p_payload::text);

  -- (1) ★ 배치 선점 (TASK A) — 도메인 데이터보다 먼저, 원자적으로
  --     (1-a) 같은 (소유자, batch_id) 동시 실행을 직렬화한다. 트랜잭션 종료와 함께 자동 해제된다.
  --           해시 키는 두 호출이 같은 배치면 같은 값이 된다(충돌해도 직렬화만 되고 결과는 같다).
  perform pg_catalog.pg_advisory_xact_lock(
            pg_catalog.hashtextextended(v_owner::text || ':' || p_batch_id, 0));

  --     (1-b) 장부 행을 **먼저** 만든다. 경쟁이 있으면 한 호출만 1행을 얻는다.
  --           (다른 호출이 커밋 전이면 이 INSERT 는 그 트랜잭션이 끝날 때까지 기다린다.
  --            끝난 뒤 0행이면 "이미 적용된 배치"로 판정한다 → 부분 반영 없음)
  insert into private.migration_batches (owner_id, batch_id, payload_hash, schema_version)
  values (v_owner, p_batch_id, v_hash, p_payload ->> 'schema_version')
  on conflict (owner_id, batch_id) do nothing;

  get diagnostics v_rows = row_count;
  v_claimed := (v_rows = 1);

  --     (1-c) 이제 행은 반드시 있다(내가 만든 행 또는 이미 있던 행). 잠그고 해시를 확인한다.
  select * into v_batch
    from private.migration_batches b
   where b.owner_id = v_owner
     and b.batch_id = p_batch_id
   for update;

  if v_batch.payload_hash is distinct from v_hash then
    raise exception 'batch_payload_mismatch: batch_id=% 는 이미 다른 내용(hash=%)으로 적용되었습니다. 새 batch_id 를 쓰세요.',
      p_batch_id, v_batch.payload_hash
      using errcode = 'P0001';
  end if;

  -- (2) 재실행(replay) — 같은 batch + 같은 hash. tasks·settings 에 아무것도 쓰지 않는다.
  if not v_claimed then
    update private.migration_batches b
       set replay_count = b.replay_count + 1,
           last_seen_at = pg_catalog.now()
     where b.owner_id = v_owner
       and b.batch_id = p_batch_id;

    perform private.log_event(
      v_owner, 'ceo', 'migration.replay', 'task', p_batch_id,
      null,
      pg_catalog.jsonb_build_object('batch_id', p_batch_id, 'payload_hash', v_hash,
                                    'replay_count', v_batch.replay_count + 1),
      p_batch_id || ':replay', pg_catalog.gen_random_uuid()::text, 'web', null
    );

    return pg_catalog.jsonb_build_object(
      'batch_id',          p_batch_id,
      'replayed',          true,
      'claimed',           false,
      'replay_count',      v_batch.replay_count + 1,
      'payload_hash',      v_hash,
      'tasks_in',          v_batch.tasks_in,
      'inserted',          0,
      'updated',           0,
      'unchanged',         0,
      'protected',         0,
      'skipped_deleted',   0,
      'part_changed',      0,
      'conflict',          0,
      'version_conflict',  0,
      'conflicts',         '[]'::jsonb,
      'settings_written',  0,
      'settings_protected', 0,
      'settings_unchanged', 0,
      'first_run', pg_catalog.jsonb_build_object(
        'inserted',        v_batch.inserted,
        'updated',         v_batch.updated,
        'protected',       v_batch.protected,
        'skipped_deleted', v_batch.skipped
      ),
      'schema_version',    v_batch.schema_version
    );
  end if;

  -- (2-b) ★ H3 — 필수 version 검증 (쓰기 0). 04 적용 뒤에는 version 없는 payload 로 02 규칙에 돌아가지 않는다.
  --        재실행(replay)은 위 (2) 에서 이미 끝났으므로, 예전 payload 의 replay 멱등성은 그대로다.
  if p_payload ? 'tasks' then
    v_scan := 0;
    for v_item in
      select e.value from pg_catalog.jsonb_array_elements(p_payload -> 'tasks') as e(value)
    loop
      v_scan := v_scan + 1;
      if not (v_item ? 'expected_version')
         or nullif(v_item ->> 'expected_version', '') is null then
        raise exception 'invalid_task[%]: expected_version 필수 — 승인(미리보기) 당시 version(신규는 0)', v_scan
          using errcode = '22023';
      end if;
      begin
        v_exp := (v_item ->> 'expected_version')::integer;
      exception when others then
        raise exception 'invalid_task[%]: expected_version 은 정수', v_scan using errcode = '22023';
      end;
      if v_exp < 0 then
        raise exception 'invalid_task[%]: expected_version 은 0 이상(0 = 미리보기에 없던 신규)', v_scan
          using errcode = '22023';
      end if;
    end loop;
  end if;

  if p_payload ? 'motion' and pg_catalog.jsonb_typeof(p_payload -> 'motion') <> 'boolean' then
    raise exception 'invalid_payload: motion 은 boolean' using errcode = '22023';
  end if;
  if p_payload ? 'links' and pg_catalog.jsonb_typeof(p_payload -> 'links') <> 'object' then
    raise exception 'invalid_payload: links 는 object' using errcode = '22023';
  end if;
  if p_payload ? 'memos' and pg_catalog.jsonb_typeof(p_payload -> 'memos') <> 'object' then
    raise exception 'invalid_payload: memos 는 object' using errcode = '22023';
  end if;

  -- 이 payload 가 실제로 담은 설정 키를 모은다(모션·링크·메모)
  v_set_keys := array[]::text[];
  if p_payload ? 'motion' then
    v_set_keys := v_set_keys || 'ui.motion'::text;
  end if;
  if p_payload ? 'links' then
    foreach v_key in array array['chatgpt', 'hixfield'] loop
      if p_payload -> 'links' ? v_key then
        v_set_keys := v_set_keys || ('links.' || v_key);
      end if;
    end loop;
  end if;
  if p_payload ? 'memos' then
    foreach v_part in array v_parts loop
      if p_payload -> 'memos' ? v_part then
        v_set_keys := v_set_keys || ('memo.' || v_part);
      end if;
    end loop;
  end if;

  if pg_catalog.cardinality(v_set_keys) > 0 then
    if not (p_payload ? 'setting_versions')
       or pg_catalog.jsonb_typeof(p_payload -> 'setting_versions') <> 'object' then
      raise exception 'invalid_payload: setting_versions 필수 — 이 payload 의 설정 %건의 승인 당시 version(신규는 0)',
        pg_catalog.cardinality(v_set_keys) using errcode = '22023';
    end if;
    foreach v_key in array v_set_keys loop
      if not (p_payload -> 'setting_versions' ? v_key) then
        raise exception 'invalid_payload: setting_versions[%] 필수 — 승인 당시 version(신규는 0)', v_key
          using errcode = '22023';
      end if;
      begin
        v_set_exp := ((p_payload -> 'setting_versions') ->> v_key)::integer;
      exception when others then
        raise exception 'invalid_payload: setting_versions[%] 는 정수', v_key using errcode = '22023';
      end;
      if v_set_exp is null or v_set_exp < 0 then
        raise exception 'invalid_payload: setting_versions[%] 는 0 이상(0 = 새 설정)', v_key using errcode = '22023';
      end if;
    end loop;
  end if;

  -- (3) 설정(모션·링크·메모) — 승인 당시 version 이 오면 원자적으로 대조한다(G6 ⑪)
  --     · setting_versions[key] 가 현재 version 과 같을 때만 쓴다(다르면 conflict — 보존)
  --     · user_edited 보호·값이 같으면 쓰지 않음은 02 와 그대로다
  if p_payload ? 'motion' then
    if pg_catalog.jsonb_typeof(p_payload -> 'motion') <> 'boolean' then
      raise exception 'invalid_payload: motion 은 boolean' using errcode = '22023';
    end if;
    v_set_pairs := v_set_pairs || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('key', 'ui.motion',
        'value', pg_catalog.jsonb_build_object('enabled', (p_payload -> 'motion')::boolean)));
  end if;

  -- (4) 작업실 링크 2개(빈 문자열도 보존)
  if p_payload ? 'links' then
    if pg_catalog.jsonb_typeof(p_payload -> 'links') <> 'object' then
      raise exception 'invalid_payload: links 는 object' using errcode = '22023';
    end if;
    foreach v_key in array array['chatgpt', 'hixfield'] loop
      if p_payload -> 'links' ? v_key then
        v_set_pairs := v_set_pairs || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('key', 'links.' || v_key,
            'value', pg_catalog.jsonb_build_object('url', coalesce(p_payload -> 'links' ->> v_key, ''))));
      end if;
    end loop;
  end if;

  -- (5) 파트별 메모 7개(빈 문자열도 행을 만든다 — "메모 없음"과 "아직 안 열었음" 구분)
  if p_payload ? 'memos' then
    if pg_catalog.jsonb_typeof(p_payload -> 'memos') <> 'object' then
      raise exception 'invalid_payload: memos 는 object' using errcode = '22023';
    end if;
    foreach v_part in array v_parts loop
      if p_payload -> 'memos' ? v_part then
        v_set_pairs := v_set_pairs || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('key', 'memo.' || v_part,
            'value', pg_catalog.jsonb_build_object('text', coalesce(p_payload -> 'memos' ->> v_part, ''))));
      end if;
    end loop;
  end if;

  -- (5-b) 모은 설정을 하나씩 검증·적용
  for v_set in
    select e.value from pg_catalog.jsonb_array_elements(v_set_pairs) as e(value)
  loop
    v_key     := v_set ->> 'key';
    v_set_exp := null;

    if p_payload ? 'setting_versions' and p_payload -> 'setting_versions' ? v_key then
      begin
        v_set_exp := ((p_payload -> 'setting_versions') ->> v_key)::integer;
      exception when others then
        raise exception 'invalid_payload: setting_versions[%] 는 정수', v_key using errcode = '22023';
      end;
      if v_set_exp < 0 then
        raise exception 'invalid_payload: setting_versions[%] 는 0 이상(0 = 새 설정)', v_key using errcode = '22023';
      end if;
    end if;

    select g.status, g.server_version into v_set_status, v_set_cur
      from private.import_setting_guarded(v_owner, v_key, v_set -> 'value', v_set_exp) as g;

    if v_set_status = 'conflict' then
      v_conf_ver  := v_conf_ver + 1;
      if v_set_cur is null then
        v_cf_reason := 'row_missing';     -- expected_version>0 인데 행이 없다 — 만들지 않았다
      elsif v_set_exp = 0 then
        v_cf_reason := 'new_row_exists';  -- 신규(0)로 보냈는데 다른 기기가 먼저 만들었다 — 승자 보존
      else
        v_cf_reason := 'version_mismatch';
      end if;
      v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('type', 'setting', 'key', v_key,
          'expected_version', v_set_exp, 'server_version', v_set_cur, 'reason', v_cf_reason));
    elsif v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
    elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
    else v_set_wr := v_set_wr + 1;
    end if;
  end loop;

  -- (6) 업무: legacy_id 기준 멱등 upsert (사용자 편집·삭제 보호)
  if p_payload ? 'tasks' then
    for v_item in
      select e.value
        from pg_catalog.jsonb_array_elements(p_payload -> 'tasks') as e(value)
    loop
      v_tasks_in := v_tasks_in + 1;
      v_task_id  := null;
      v_ex_id    := null;

      v_legacy := pg_catalog.btrim(coalesce(v_item ->> 'legacy_id', ''));
      if v_legacy = '' or pg_catalog.char_length(v_legacy) > 120 then
        raise exception 'invalid_task[%]: legacy_id(1~120자) 필요', v_tasks_in using errcode = '22023';
      end if;

      v_part_id := pg_catalog.upper(pg_catalog.btrim(coalesce(v_item ->> 'part_id', '')));
      if not (v_part_id = any (v_parts)) then
        raise exception 'invalid_task[%]: part_id=%', v_tasks_in, coalesce(v_item ->> 'part_id', 'NULL')
          using errcode = '22023';
      end if;

      v_title := v_item ->> 'title';
      if v_title is null or pg_catalog.char_length(v_title) not between 1 and 500 then
        raise exception 'invalid_task[%]: title 은 1~500자', v_tasks_in using errcode = '22023';
      end if;

      begin
        v_status := coalesce(nullif(v_item ->> 'status', ''), 'open')::public.task_status;
      exception when others then
        raise exception 'invalid_task[%]: status=%', v_tasks_in, coalesce(v_item ->> 'status', 'NULL')
          using errcode = '22023';
      end;

      if v_item ? 'due_date' and nullif(v_item ->> 'due_date', '') is not null then
        begin
          v_due := (v_item ->> 'due_date')::date;
        exception when others then
          raise exception 'invalid_task[%]: due_date=% (YYYY-MM-DD)', v_tasks_in, v_item ->> 'due_date'
            using errcode = '22023';
        end;
      else
        v_due := null;
      end if;

      v_detail := nullif(v_item ->> 'detail', '');

      v_meta := coalesce(v_item -> 'metadata', '{}'::jsonb);
      if pg_catalog.jsonb_typeof(v_meta) <> 'object' then
        raise exception 'invalid_task[%]: metadata 는 object', v_tasks_in using errcode = '22023';
      end if;

      -- 이관 추적 metadata — 원문 보존(due_raw·original_title). 시각값은 넣지 않는다(재실행 해시 동일성).
      v_prov := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                  'migration_batch',       p_batch_id,
                  'due_raw',               v_item ->> 'due_raw',
                  'done_source',           v_item ->> 'done_source',
                  'original_title',        v_item ->> 'original_title',
                  'source_schema_version', p_payload -> 'schema_version'));

      -- 비교용: batch 식별자만 뺀 같은 내용 (TASK B — batch 가 달라도 내용이 같으면 변경 아님)
      v_prov_cmp := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                  'due_raw',               v_item ->> 'due_raw',
                  'done_source',           v_item ->> 'done_source',
                  'original_title',        v_item ->> 'original_title',
                  'source_schema_version', p_payload -> 'schema_version'));
      v_meta_cmp := v_meta || v_prov_cmp;

      -- 기존 행 확인(행 잠금). deleted_at 조건을 붙이지 않는다 — 삭제된 행도 "존재"로 보고 건너뛴다.
      select t.id, t.source, t.deleted_at, t.user_edited, t.part_id, t.title, t.detail,
             t.status, t.due_date, t.metadata, t.version
        into v_ex_id, v_ex_source, v_ex_deleted, v_ex_edited, v_ex_part, v_ex_title,
             v_ex_detail, v_ex_status, v_ex_due, v_ex_meta, v_ex_version
        from public.tasks t
       where t.owner_id = v_owner
         and t.legacy_id = v_legacy
       for update;

      -- 기존 metadata 중 "내용" 부분 — 추적 키(migration_batch·first_migration_batch)는 비교에서 뺀다.
      v_ex_meta_b := v_ex_meta - 'migration_batch' - 'first_migration_batch';

      -- 승인(미리보기) 당시 version — 04 에서는 필수다(H3). 값 자체는 위 (2-b) 에서 이미 검증했다.
      v_exp := null;
      if v_item ? 'expected_version' and nullif(v_item ->> 'expected_version', '') is not null then
        begin
          v_exp := (v_item ->> 'expected_version')::integer;
        exception when others then
          raise exception 'invalid_task[%]: expected_version 은 정수', v_tasks_in using errcode = '22023';
        end;
        if v_exp < 0 then
          raise exception 'invalid_task[%]: expected_version 은 0 이상(0 = 미리보기에 없던 신규)', v_tasks_in using errcode = '22023';
        end if;
      end if;

      if v_ex_id is null then
        -- (6-a-1) ★ H2 — 승인 때 있던 행( expected_version > 0 )이 지금 없다: 만들지 않는다(자동 복원 금지).
        if v_exp is not null and v_exp > 0 then
          v_conf_ver  := v_conf_ver + 1;
          v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('type', 'task', 'legacy_id', v_legacy, 'id', null,
              'expected_version', v_exp, 'server_version', null, 'reason', 'row_missing'));

        -- (6-a-2) 새 항목
        else
          begin
            insert into public.tasks (
              owner_id, legacy_id, part_id, title, detail, status, due_date, source, metadata
            ) values (
              v_owner, v_legacy, v_part_id, v_title, v_detail, v_status, v_due, 'migration',
              v_meta || v_prov || pg_catalog.jsonb_build_object('first_migration_batch', p_batch_id)
            )
            returning id into v_task_id;

            v_inserted := v_inserted + 1;
          exception when unique_violation then
            -- ★ H2 — 동시에 다른 세션이 같은 legacy_id 를 먼저 만들었다(다른 배치·다른 기기).
            --        서버 오류로 넘기지 않고, 이긴 행을 보존한 채 근거와 함께 충돌로 돌려준다.
            v_conflict   := v_conflict + 1;
            v_conf_ver   := v_conf_ver + 1;
            v_winner_id  := null;
            v_winner_ver := null;
            select t.id, t.version
              into v_winner_id, v_winner_ver
              from public.tasks t
             where t.owner_id = v_owner
               and t.legacy_id = v_legacy
             order by t.created_at asc, t.id asc
             limit 1;
            v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object('type', 'task', 'legacy_id', v_legacy,
                'id', v_winner_id, 'expected_version', coalesce(v_exp, 0),
                'server_version', v_winner_ver, 'reason', 'concurrent_create'));
          end;
        end if;

      elsif v_ex_deleted is not null then
        -- (6-b) 대표가 지운 항목: 배치가 되살리지 않는다. 복원은 restore_task(사람)로만.
        v_deleted := v_deleted + 1;

      elsif v_exp is not null and v_ex_version is distinct from v_exp then
        -- (6-b2) ★ G6 — 승인(미리보기) 뒤 서버 version 이 바뀌었다.
        --        덮어쓰지 않고 그대로 보존한 뒤, 근거와 함께 충돌로 돌려준다(대표가 다시 검토).
        --        expected_version=0 인데 행이 있다 = 다른 기기가 먼저 만든 신규(new_row_exists).
        v_conf_ver  := v_conf_ver + 1;
        v_cf_reason := case when v_exp = 0 then 'new_row_exists' else 'version_mismatch' end;
        v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('type', 'task', 'legacy_id', v_legacy, 'id', v_ex_id,
            'expected_version', v_exp, 'server_version', v_ex_version, 'reason', v_cf_reason));

      elsif v_ex_edited or v_ex_source <> 'migration' then
        -- (6-c) 대표가 앱에서 만들거나 고친 항목: 덮어쓰지 않는다.
        v_protected := v_protected + 1;

      elsif v_ex_part = v_part_id
            and v_ex_title = v_title
            and v_ex_detail is not distinct from v_detail
            and v_ex_status = v_status
            and v_ex_due is not distinct from v_due
            and v_ex_meta_b = v_meta_cmp then
        -- (6-d) 내용이 같다: UPDATE 하지 않는다(version·updated_at 증가 금지, batch 교체도 하지 않음).
        --       새 batch_id 로 같은 내용을 다시 이관해도 여기서 끝난다 — TASK B 의 핵심.
        v_unchanged := v_unchanged + 1;

      else
        -- (6-e) 이관이 만든 그대로의 행이고 내용이 바뀌었다: 반영한다.
        --        추적 키는 지우고 다시 붙인다(first_migration_batch 는 남긴다 = 최초 출처 보존).
        update public.tasks t
           set part_id  = v_part_id,
               title    = v_title,
               detail   = v_detail,
               status   = v_status,
               due_date = v_due,
               metadata = (t.metadata - 'migration_batch' - 'due_raw' - 'done_source'
                                        - 'original_title' - 'source_schema_version')
                          || v_meta || v_prov
         where t.id = v_ex_id
           and t.user_edited = false
         returning t.id into v_task_id;

        if v_task_id is null then
          v_protected := v_protected + 1;
        else
          v_updated := v_updated + 1;
          if v_ex_part <> v_part_id then
            v_part_chg := v_part_chg + 1;
          end if;
        end if;
      end if;
    end loop;
  end if;

  -- (7) 배치 장부 마감 — (1-b) 에서 만든 행에 결과를 채운다.
  update private.migration_batches b
     set schema_version = coalesce(p_payload ->> 'schema_version', b.schema_version),
         tasks_in       = v_tasks_in,
         inserted       = v_inserted,
         updated        = v_updated,
         protected      = v_protected,
         skipped        = v_deleted,
         last_seen_at   = pg_catalog.now()
   where b.owner_id = v_owner
     and b.batch_id = p_batch_id;

  v_summary := pg_catalog.jsonb_build_object(
    'batch_id',           p_batch_id,
    'replayed',           false,
    'claimed',            true,
    'replay_count',       v_batch.replay_count,
    'payload_hash',       v_hash,
    'tasks_in',           v_tasks_in,
    'inserted',           v_inserted,
    'updated',            v_updated,
    'unchanged',          v_unchanged,
    'protected',          v_protected,
    'skipped_deleted',    v_deleted,
    'part_changed',       v_part_chg,
    'conflict',           v_conflict,
    'version_conflict',   v_conf_ver,
    'conflicts',          v_conf_json,
    'settings_written',   v_set_wr,
    'settings_protected', v_set_prot,
    'settings_unchanged', v_set_same,
    'schema_version',     p_payload -> 'schema_version'
  );

  perform private.log_event(
    v_owner, 'ceo', 'migration.import', 'task', p_batch_id,
    null, v_summary,
    p_batch_id, p_batch_id, 'web', null
  );

  return v_summary;
end;
$$;

comment on function public.import_local_backup(text,jsonb) is
  'localStorage 백업 1배치 이관(사람). 장부 선점→해시 확인→적용 순서(부분 반영 0). 같은 batch 재실행은 replay_count 만 올리고 쓰기 0, 내용이 같으면 version 증가 0. user_edited/삭제 보호. G6·H1~H3 — expected_version/setting_versions 를 서버가 필수로 검증하고, 승인 뒤 서버 변경·신규 동시 생성·행 소실은 덮거나 만들지 않고 conflicts 로 돌려준다.';

revoke all on function public.import_local_backup(text, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.import_local_backup(text, jsonb) to authenticated;

-- =============================================================================
-- H4-G3) 적용 결과 자기점검 — 정의·권한·가드가 기대와 다르면 **즉시 실패**한다.
--   · 이 DO 블록이 예외를 던지면 위 BEGIN … COMMIT 전체가 롤백되어 부분 설치가 남지 않는다.
--   · 문구 검사(strpos)는 "다른 버전의 함수 본문이 올라간" 드리프트를 잡기 위한 것이다.
-- =============================================================================
do $$
declare
  v_bad    text;
  v_src    text;
  v_miss   text := '';
begin
  if pg_catalog.to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') is null then
    raise exception 'h_self_check: private.import_setting_guarded 정의 누락' using errcode = 'P0001';
  end if;

  if pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') is null then
    raise exception 'h_self_check: public.import_local_backup 정의 누락' using errcode = 'P0001';
  end if;

  if not pg_catalog.has_function_privilege('authenticated', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'h_self_check: authenticated 가 import_local_backup 을 실행할 수 없음' using errcode = 'P0001';
  end if;

  if pg_catalog.has_function_privilege('anon', 'public.import_local_backup(text,jsonb)', 'execute')
     or pg_catalog.has_function_privilege('service_role', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'h_self_check: anon/service_role 이 import_local_backup 을 실행할 수 있음(금지)' using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(x.sig, ', ') into v_bad
    from (values ('private.import_setting_guarded(uuid,text,jsonb,integer)'),
                 ('private.import_setting(uuid,text,jsonb)'),
                 ('private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)')) as x(sig)
   where pg_catalog.has_function_privilege('authenticated', x.sig, 'execute')
      or pg_catalog.has_function_privilege('anon', x.sig, 'execute');
  if v_bad is not null then
    raise exception 'h_self_check: private 헬퍼가 클라이언트에 노출됨 → %', v_bad using errcode = 'P0001';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_proc p
     where p.oid = pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)')
       and p.prosecdef
       and exists (select 1 from pg_catalog.unnest(p.proconfig) as c(cfg) where c.cfg = 'search_path=""')
  ) then
    raise exception 'h_self_check: import_local_backup 의 definer/search_path 설정이 바뀜' using errcode = 'P0001';
  end if;

  -- 본문 드리프트 검사: H1~H3 가드가 실제로 들어간 정의인가
  select p.prosrc into v_src
    from pg_catalog.pg_proc p
   where p.oid = pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)');

  if pg_catalog.strpos(v_src, 'expected_version 필수') = 0 then v_miss := v_miss || ' [H3 task 필수 version]'; end if;
  if pg_catalog.strpos(v_src, 'setting_versions 필수') = 0 then v_miss := v_miss || ' [H3 setting 필수 version]'; end if;
  if pg_catalog.strpos(v_src, 'concurrent_create') = 0      then v_miss := v_miss || ' [H2 동시 생성]'; end if;
  if pg_catalog.strpos(v_src, 'row_missing') = 0            then v_miss := v_miss || ' [H2 행 소실]'; end if;

  select p.prosrc into v_src
    from pg_catalog.pg_proc p
   where p.oid = pg_catalog.to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)');

  if pg_catalog.strpos(v_src, 'unique_violation') = 0 then v_miss := v_miss || ' [H1 설정 동시 생성]'; end if;

  if v_miss <> '' then
    raise exception 'h_self_check: 함수 본문이 기대와 다릅니다 →%', v_miss using errcode = 'P0001';
  end if;

  raise notice 'h_self_check: ok — 04(H1~H4) 적용됨 (설정/업무 version 대조, 신규 동시 생성·행 소실은 충돌 보존, 필수 version)';
end $$;

commit;
