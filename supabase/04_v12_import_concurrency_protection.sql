-- =============================================================================
-- B. Office V1.2 — 04. 이관 동시성 보호 (G6 / N4) — **증분 마이그레이션**
--
--   대상: 이미 01_schema.sql · 02_rpc.sql 이 적용된 스테이징(b-office-staging)
--   원칙
--     · 01~03 을 다시 실행하지 않는다. 이 파일만 추가로 실행한다.
--     · 테이블·데이터를 바꾸지 않는다(신규 컬럼·마이그레이션 없음).
--     · 함수 정의만 CREATE OR REPLACE 하고, 되돌리기는 04_..._rollback.sql 로 한다.
--     · 운영 프로젝트·운영 데이터에는 CTO 검수와 CEO 승인 전 실행하지 않는다.
--
--   고치는 것
--     N4 — 사용자가 업무를 고치는 동안 이관(import_local_backup)이 같은 행에 닿을 때
--          ① 이관이 사용자의 최신 수정을 조용히 덮어쓰던 경로
--          ② 그 반대로 사용자의 수정이 version 불일치(40001 → HTTP 500)로 실패했는데
--             앱이 그것을 '일시 장애'로 보고 재시도하던 경로
--        → 승인(미리보기) 당시 version 을 payload 에 실어 보내고, 서버는 행을 FOR UPDATE 로 잠근 뒤
--          현재 version 과 대조한다. 다르면 **쓰지 않고 보존**하고 conflicts 로 돌려준다.
--          앱은 그 항목을 '충돌 검토'로 띄우고, 대표가 [승인한 값 유지]/[서버 값 사용]을 고른다.
--
--   payload 확장(없으면 02 와 동일하게 동작 — 하위 호환)
--     tasks[].expected_version       integer (선택)  승인 당시 업무 version — 0 은 "미리보기에 행이 없던 신규"
--                                   (0 인데 서버에 이미 행이 있으면 다른 기기가 먼저 만든 것 → 충돌로 보존)
--     setting_versions               object  (선택)  { "memo.CHIEF": 3, ... } 승인 당시 설정 version
--
--   반환 요약에 추가되는 키
--     version_conflict   integer  version 불일치로 쓰지 않은 항목 수
--     conflicts          array    [{type, legacy_id|key, id, expected_version, server_version}]
--
--   실행 순서
--     1) 대표/CTO: 스테이징 SQL 편집기에서 이 파일 전체 실행
--     2) 앱(index.html)은 04 적용 전에도 02 규칙으로 동작한다(보내는 필드만 무시된다)
--     3) 문제가 생기면 04_v12_import_concurrency_protection_rollback.sql 실행
-- =============================================================================

-- -----------------------------------------------------------------------------
-- G6-1) private.import_setting_guarded — 설정 1건을 version 검증과 함께 쓴다
--      · p_expected_version 이 오면 지금 version 과 같을 때만 쓴다(다르면 conflict, 행은 그대로)
--      · user_edited(대표가 직접 쓴 값)는 덮지 않는다 (02 private.import_setting 과 같은 규칙)
--      · 값이 같으면 UPDATE 하지 않는다(version 증가 금지)
--      반환: status(inserted/updated/unchanged/protected/conflict) + server_version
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
  v_row public.settings;
begin
  if p_owner is null or p_key is null or p_value is null
     or pg_catalog.jsonb_typeof(p_value) <> 'object' then
    raise exception 'invalid_argument' using errcode = '22023';
  end if;

  -- 행 잠금: 이관과 사용자 수정(upsert_setting)이 같은 설정에 동시에 닿으면 여기서 직렬화된다.
  select * into v_row
    from public.settings s
   where s.owner_id = p_owner
     and s.key = p_key
   for update;

  if v_row.id is null then
    insert into public.settings (owner_id, key, value, user_edited, user_modified_at)
    values (p_owner, p_key, p_value, false, null)
    returning * into v_row;

    status := 'inserted';
    server_version := v_row.version;
    return;
  end if;

  server_version := v_row.version;

  if p_expected_version is not null and v_row.version <> p_expected_version then
    status := 'conflict';       -- 승인 뒤 서버가 바뀜 — 쓰지 않는다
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
  '이관 배치용 설정 쓰기(G6). p_expected_version 이 오면 현재 version 과 원자적으로 대조하고, 불일치는 conflict 로 보존한다. user_edited 보호·같은 값 미기록은 02 private.import_setting 과 같다.';

revoke all on function private.import_setting_guarded(uuid, text, jsonb, integer)
  from public, anon, authenticated, service_role;

-- =============================================================================
-- G6-2) public.import_local_backup — 02 정의 + version 대조(위 주석 ⑩~⑫)
-- =============================================================================
-- -----------------------------------------------------------------------------
-- 1-8) import_local_backup — localStorage 백업 이관 (11.4 / TASK A·B 재설계 + G6 동시성 보호)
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
--     ⑫ version 이 오지 않는 기존 payload 는 02 와 똑같이 동작한다(하위 호환).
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
  v_exp        integer;               -- 승인 당시 업무 version(없으면 null)
  v_ex_version integer;               -- 현재 서버 업무 version
  v_conf_ver   integer := 0;          -- version 불일치로 쓰지 않은 항목 수
  v_conf_json  jsonb := '[]'::jsonb;  -- 그 항목들의 근거(legacy_id/key·양쪽 version)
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

  -- (3) 설정(모션·링크·메모) — 승인 당시 version 이 오면 원자적으로 대조한다(G6 ⑪)
  --     · setting_versions[key] 가 있으면 현재 version 과 같을 때만 쓴다(다르면 conflict — 보존)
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
  if p_payload ? 'setting_versions'
     and pg_catalog.jsonb_typeof(p_payload -> 'setting_versions') <> 'object' then
    raise exception 'invalid_payload: setting_versions 는 object' using errcode = '22023';
  end if;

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
      if v_set_exp < 1 then
        raise exception 'invalid_payload: setting_versions[%] 는 1 이상', v_key using errcode = '22023';
      end if;
    end if;

    select g.status, g.server_version into v_set_status, v_set_cur
      from private.import_setting_guarded(v_owner, v_key, v_set -> 'value', v_set_exp) as g;

    if v_set_status = 'conflict' then
      v_conf_ver  := v_conf_ver + 1;
      v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('type', 'setting', 'key', v_key,
          'expected_version', v_set_exp, 'server_version', v_set_cur));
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

      -- 승인(미리보기) 당시 version — 없으면 02 와 똑같이 동작한다(하위 호환).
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
        -- (6-a) 새 항목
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
          -- 동시에 다른 세션이 같은 legacy_id 를 먼저 만들었다(다른 배치): 이번 배치는 손대지 않는다.
          v_conflict := v_conflict + 1;
        end;

      elsif v_ex_deleted is not null then
        -- (6-b) 대표가 지운 항목: 배치가 되살리지 않는다. 복원은 restore_task(사람)로만.
        v_deleted := v_deleted + 1;

      elsif v_exp is not null and v_ex_version is distinct from v_exp then
        -- (6-b2) ★ G6 — 승인(미리보기) 뒤 서버 version 이 바뀌었다.
        --        덮어쓰지 않고 그대로 보존한 뒤, 근거와 함께 충돌로 돌려준다(대표가 다시 검토).
        v_conf_ver  := v_conf_ver + 1;
        v_conf_json := v_conf_json || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('type', 'task', 'legacy_id', v_legacy, 'id', v_ex_id,
            'expected_version', v_exp, 'server_version', v_ex_version));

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
  'localStorage 백업 1배치 이관(사람). 장부 선점→해시 확인→적용 순서(부분 반영 0). 같은 batch 재실행은 replay_count 만 올리고 쓰기 0, 내용이 같으면 version 증가 0. user_edited/삭제 보호. G6 — expected_version/setting_versions 로 승인 뒤 서버 변경을 원자적으로 대조하고, 불일치는 덮지 않고 conflicts 로 돌려준다.';

revoke all on function public.import_local_backup(text, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.import_local_backup(text, jsonb) to authenticated;

-- =============================================================================
-- G6-3) 적용 결과 자기점검 — 정의·권한이 기대와 다르면 즉시 실패한다
-- =============================================================================
do $$
declare
  v_bad text;
begin
  if pg_catalog.to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') is null then
    raise exception 'g6_self_check: private.import_setting_guarded 정의 누락' using errcode = 'P0001';
  end if;

  if pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') is null then
    raise exception 'g6_self_check: public.import_local_backup 정의 누락' using errcode = 'P0001';
  end if;

  if not pg_catalog.has_function_privilege('authenticated', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'g6_self_check: authenticated 가 import_local_backup 을 실행할 수 없음' using errcode = 'P0001';
  end if;

  if pg_catalog.has_function_privilege('anon', 'public.import_local_backup(text,jsonb)', 'execute')
     or pg_catalog.has_function_privilege('service_role', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'g6_self_check: anon/service_role 이 import_local_backup 을 실행할 수 있음(금지)' using errcode = 'P0001';
  end if;

  select pg_catalog.string_agg(x.sig, ', ') into v_bad
    from (values ('private.import_setting_guarded(uuid,text,jsonb,integer)'),
                 ('private.import_setting(uuid,text,jsonb)'),
                 ('private.log_event(uuid,text,text,text,text,jsonb,jsonb,text,text,text,text)')) as x(sig)
   where pg_catalog.has_function_privilege('authenticated', x.sig, 'execute')
      or pg_catalog.has_function_privilege('anon', x.sig, 'execute');
  if v_bad is not null then
    raise exception 'g6_self_check: private 헬퍼가 클라이언트에 노출됨 → %', v_bad using errcode = 'P0001';
  end if;

  if not exists (
    select 1 from pg_catalog.pg_proc p
     where p.oid = pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)')
       and p.prosecdef
       and exists (select 1 from pg_catalog.unnest(p.proconfig) as c(cfg) where c.cfg = 'search_path=""')
  ) then
    raise exception 'g6_self_check: import_local_backup 의 definer/search_path 설정이 바뀜' using errcode = 'P0001';
  end if;

  raise notice 'g6_self_check: ok — 04 증분 마이그레이션 적용됨(설정/업무 이관 version 대조, 충돌 보존)';
end $$;
