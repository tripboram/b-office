-- =============================================================================
-- B. Office V1.2 — 04 롤백 (이관 동시성 보호 되돌리기) + H4
--
--   04_v12_import_concurrency_protection.sql 을 적용하기 **전** 상태로 되돌린다.
--   · public.import_local_backup 을 02_rpc.sql 의 원래 정의로 되돌린다(아래 본문은 02 와 같다)
--   · 04 에서 추가한 private.import_setting_guarded 를 제거한다
--   · 테이블·데이터는 건드리지 않는다(04 가 만든 데이터가 없다)
--
--   ★ 실행 전에 반드시 04_v12_import_concurrency_protection_verify.sql 로 **실제 적용 상태**를 확인한다.
--     무조건 롤백하지 않는다. STATE 가 APPLIED 인데 문제가 없다면 롤백할 이유도 없다.
--     PARTIAL/UNKNOWN 이면 이 파일로 02 정의까지 되돌린 뒤 04 를 다시 적용한다(재적용은 멱등).
--
--   ★ 이 파일도 **하나의 트랜잭션**이다(BEGIN … COMMIT). 마지막 자기점검이 실패하면 되돌림 자체가
--     취소되므로 "롤백하다가 더 망가지는" 상태가 생기지 않는다.
--
--   실행 뒤 앱(index.html)은 expected_version 을 계속 보내도 된다 — 02 정의는 그 필드를 무시한다(오류 없음).
-- =============================================================================

begin;

drop function if exists private.import_setting_guarded(uuid, text, jsonb, integer);

-- =============================================================================
-- public.import_local_backup — 02_rpc.sql 원문 복원 (02 와 같은 정의)
-- =============================================================================
-- -----------------------------------------------------------------------------
-- 1-8) import_local_backup — localStorage 백업 이관 (11.4 / TASK A·B 재설계)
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

  -- (3) 설정: 모션
  if p_payload ? 'motion' then
    if pg_catalog.jsonb_typeof(p_payload -> 'motion') <> 'boolean' then
      raise exception 'invalid_payload: motion 은 boolean' using errcode = '22023';
    end if;
    v_set_status := private.import_setting(
      v_owner, 'ui.motion',
      pg_catalog.jsonb_build_object('enabled', (p_payload -> 'motion')::boolean));
    if v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
    elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
    else v_set_wr := v_set_wr + 1;
    end if;
  end if;

  -- (4) 설정: 작업실 링크 2개(빈 문자열도 보존)
  if p_payload ? 'links' then
    if pg_catalog.jsonb_typeof(p_payload -> 'links') <> 'object' then
      raise exception 'invalid_payload: links 는 object' using errcode = '22023';
    end if;
    foreach v_key in array array['chatgpt', 'hixfield'] loop
      if p_payload -> 'links' ? v_key then
        v_set_status := private.import_setting(
          v_owner, 'links.' || v_key,
          pg_catalog.jsonb_build_object('url', coalesce(p_payload -> 'links' ->> v_key, '')));
        if v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
        elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
        else v_set_wr := v_set_wr + 1;
        end if;
      end if;
    end loop;
  end if;

  -- (5) 설정: 파트별 메모 7개(빈 문자열도 행을 만든다 — "메모 없음"과 "아직 안 열었음" 구분)
  if p_payload ? 'memos' then
    if pg_catalog.jsonb_typeof(p_payload -> 'memos') <> 'object' then
      raise exception 'invalid_payload: memos 는 object' using errcode = '22023';
    end if;
    foreach v_part in array v_parts loop
      if p_payload -> 'memos' ? v_part then
        v_set_status := private.import_setting(
          v_owner, 'memo.' || v_part,
          pg_catalog.jsonb_build_object('text', coalesce(p_payload -> 'memos' ->> v_part, '')));
        if v_set_status = 'protected' then v_set_prot := v_set_prot + 1;
        elsif v_set_status = 'unchanged' then v_set_same := v_set_same + 1;
        else v_set_wr := v_set_wr + 1;
        end if;
      end if;
    end loop;
  end if;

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
             t.status, t.due_date, t.metadata
        into v_ex_id, v_ex_source, v_ex_deleted, v_ex_edited, v_ex_part, v_ex_title,
             v_ex_detail, v_ex_status, v_ex_due, v_ex_meta
        from public.tasks t
       where t.owner_id = v_owner
         and t.legacy_id = v_legacy
       for update;

      -- 기존 metadata 중 "내용" 부분 — 추적 키(migration_batch·first_migration_batch)는 비교에서 뺀다.
      v_ex_meta_b := v_ex_meta - 'migration_batch' - 'first_migration_batch';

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
  'localStorage 백업 1배치 이관(사람). 장부 선점→해시 확인→적용 순서(부분 반영 0). 같은 batch 재실행은 replay_count 만 올리고 쓰기 0, 내용이 같으면 version 증가 0. user_edited/삭제 보호.';

revoke all on function public.import_local_backup(text, jsonb) from public, anon, authenticated, service_role;
grant execute on function public.import_local_backup(text, jsonb) to authenticated;

-- =============================================================================
-- H4-R1) 롤백 자기점검 — 02 상태로 실제로 돌아갔는지 확인하고, 아니면 전체를 되돌린다.
-- =============================================================================
do $$
declare
  v_src  text;
  v_bad  text;
begin
  if pg_catalog.to_regprocedure('private.import_setting_guarded(uuid,text,jsonb,integer)') is not null then
    raise exception 'h_rollback_check: private.import_setting_guarded 가 아직 남아 있습니다' using errcode = 'P0001';
  end if;

  if pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)') is null then
    raise exception 'h_rollback_check: public.import_local_backup 이 없습니다' using errcode = 'P0001';
  end if;

  if not pg_catalog.has_function_privilege('authenticated', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'h_rollback_check: authenticated 실행 권한이 복원되지 않았습니다' using errcode = 'P0001';
  end if;

  if pg_catalog.has_function_privilege('anon', 'public.import_local_backup(text,jsonb)', 'execute')
     or pg_catalog.has_function_privilege('service_role', 'public.import_local_backup(text,jsonb)', 'execute') then
    raise exception 'h_rollback_check: anon/service_role 실행 권한이 남아 있습니다' using errcode = 'P0001';
  end if;

  select p.prosrc into v_src
    from pg_catalog.pg_proc p
   where p.oid = pg_catalog.to_regprocedure('public.import_local_backup(text,jsonb)');

  v_bad := '';
  if pg_catalog.strpos(v_src, 'expected_version') > 0 then v_bad := v_bad || ' [04 expected_version 흔적]'; end if;
  if pg_catalog.strpos(v_src, 'import_setting_guarded') > 0 then v_bad := v_bad || ' [04 헬퍼 호출 흔적]'; end if;
  if v_bad <> '' then
    raise exception 'h_rollback_check: 02 정의로 돌아가지 않았습니다 →%', v_bad using errcode = 'P0001';
  end if;

  raise notice 'h_rollback_check: ok — 04 롤백 완료(02 정의·권한 복원, 데이터 변경 없음)';
end $$;

commit;
