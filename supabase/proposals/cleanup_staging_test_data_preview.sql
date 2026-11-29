-- =============================================================================
-- B. Office V1.2 — 스테이징 테스트 데이터 **읽기 전용 정리 대상 조회** (J3)
-- -----------------------------------------------------------------------------
-- 이 파일은 읽기 전용이다. SELECT 만 있으며 DELETE·UPDATE·DDL 이 없다.
-- 그대로 실행해도 데이터가 바뀌지 않는다. 스테이징 SQL Editor 에서 실행한다.
--
-- 목적
--   검증하며 만든 테스트 데이터의 **정리 대상 후보를 눈으로 확인**하기 위한 목록이다.
--   실제 정리(삭제)는 이 파일로 하지 않는다. 별도 승인된 정리 절차
--   (`supabase/proposals/cleanup_staging_test_data.sql`, 실행 금지)로만 한다.
--
-- 보호 원칙
--   1) 대표의 실제 업무·메모·설정은 정리 대상이 아니다.
--   2) 소유자 허용목록(private.app_owners)과 인증 계정(auth.users)은 건드리지 않는다.
--   3) 아래 후보는 **여러 조건을 함께** 만족해야 하며, 한 조건이라도 애매하면
--      '보호'로 분류해 목록에 남긴다(지우지 않는다).
--   4) counts 는 실행 시점의 스테이징 상태를 그대로 보여 준다(값을 미리 가정하지 않는다).
--
-- 후보군
--   A. 이관 드라이런 합성 업무 8건   (fixtures/synthetic_backup_v1.json)
--   B. BRAND 예시 업무 5건            (앱의 '기본 체크리스트 예시 추가' 로 만든 행)
--   C. 수동 테스트 업무               (제목이 테스트 문구인 행 — 검토용)
--   D. 테스트 메모                    (memo.* 값이 합성/테스트 문구인 경우 — 값만 확인)
--   E. http.check 설정                (보안 패널 K1 이 만든 설정 행)
--   F. 이관 배치·감사 기록            (합성 배치/검사 회차)
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0) 기준 스냅샷 — 정리 전/후 비교용 (읽기 전용)
-- -----------------------------------------------------------------------------
select
  now()                                                                       as checked_at,
  current_setting('server_version')                                           as pg_version,
  (select count(*) from public.tasks)                                         as tasks_all,
  (select count(*) from public.tasks where deleted_at is null)                as tasks_live,
  (select count(*) from public.settings)                                      as settings_all,
  (select count(*) from public.activity_logs)                                 as logs_all,
  (select count(*) from private.migration_batches)                            as batches_all,
  (select count(*) from private.app_owners)                                   as owners_all;


-- -----------------------------------------------------------------------------
-- A) 이관 드라이런 합성 업무 8건
--    합성 백업의 legacy_id(chief-0 … lab-0)와 제목('합성 업무 …')이 **둘 다** 맞고,
--    대표가 직접 고친 흔적(user_edited)이 없는 행만 후보로 본다.
--    같은 legacy_id 라도 제목이 다르면 실제 데이터일 수 있으므로 '보호'로 표시한다.
-- -----------------------------------------------------------------------------
with synthetic(legacy_id, part_id, title) as (
  values ('chief-0','CHIEF','합성 업무 CHIEF-1'),
         ('chief-1','CHIEF','합성 업무 CHIEF-2'),
         ('business-0','BUSINESS','합성 업무 BUSINESS-1'),
         ('brand-0','BRAND','합성 업무 BRAND-1'),
         ('media-0','MEDIA','합성 업무 MEDIA-1'),
         ('finance-0','FINANCE','합성 업무 FINANCE-1'),
         ('life-0','LIFE','합성 업무 LIFE-1'),
         ('lab-0','LAB','합성 업무 LAB-1')
)
select t.id, t.legacy_id, t.part_id, t.title, t.status, t.source, t.version,
       t.user_edited, t.created_at, t.deleted_at,
       case
         when s.legacy_id is null then '보호(합성 목록에 없음)'
         when t.user_edited then '보호(대표가 수정함)'
         when t.title is distinct from s.title then '보호(제목이 합성과 다름)'
         when t.part_id is distinct from s.part_id then '보호(파트가 합성과 다름)'
         else '정리 후보'
       end as judgement
  from public.tasks t
  left join synthetic s on s.legacy_id = t.legacy_id
 where t.legacy_id in (select legacy_id from synthetic)
    or t.title like '합성 업무 %'
 order by t.created_at;

-- A-2) 합성 8건이 모두 있는지(빠진 항목 확인용)
with synthetic(legacy_id) as (
  values ('chief-0'),('chief-1'),('business-0'),('brand-0'),
         ('media-0'),('finance-0'),('life-0'),('lab-0')
)
select s.legacy_id,
       count(t.id) filter (where t.deleted_at is null and t.title like '합성 업무 %') as live_rows
  from synthetic s
  left join public.tasks t on t.legacy_id = s.legacy_id
 group by s.legacy_id
 order by s.legacy_id;


-- -----------------------------------------------------------------------------
-- B) BRAND 예시 업무 5건 (앱의 예시 추가 버튼)
--    앱이 만든 행은 legacy_id 없이 metadata.local_id = 'brand-s<시각>-<n>',
--    idempotency_key = 'v1:brand-s…' 로 저장된다. 제목이 예시 문구와 같을 때만 후보.
-- -----------------------------------------------------------------------------
with samples(title) as (
  values ('신상품 룩북·카피 정리'),
         ('시즌 기획전 참여 여부·요청 양식 제출'),
         ('품절·판매 저조 상품 정리'),
         ('주력 라인 룩북·상세페이지 보강'),
         ('입점 현황 점검 (온라인 편집숍)')
)
select t.id, t.part_id, t.title, t.status, t.source, t.version, t.user_edited,
       t.metadata ->> 'local_id' as local_id, t.idempotency_key, t.created_at, t.deleted_at,
       case
         when t.user_edited then '보호(대표가 수정함)'
         when t.title not in (select title from samples) then '보호(예시 문구 아님)'
         when coalesce(t.metadata ->> 'local_id', '') not like 'brand-s%'
              and coalesce(t.idempotency_key, '') not like 'v1:brand-s%' then '검토(예시 문구와 같음, 생성 흔적 불명)'
         else '정리 후보'
       end as judgement
  from public.tasks t
 where t.part_id = 'BRAND'
   and (   (t.metadata ->> 'local_id') like 'brand-s%'
        or coalesce(t.idempotency_key, '') like 'v1:brand-s%'
        or t.title in (select title from samples) )
 order by t.created_at;


-- -----------------------------------------------------------------------------
-- C) 수동 테스트 업무 (검토용 — 자동 후보로 쓰지 않는다)
--    제목에 테스트 문구가 있고, 대표가 수정하지 않은 행만 보여 준다.
--    실제 업무일 수 있으므로 이 목록은 **사람이 확인**한 뒤에만 다룬다.
-- -----------------------------------------------------------------------------
select t.id, t.legacy_id, t.part_id, t.title, t.status, t.source, t.user_edited,
       t.created_at, t.deleted_at,
       case when t.user_edited then '보호(대표가 수정함)' else '검토(제목 패턴)' end as judgement
  from public.tasks t
 where t.deleted_at is null
   and (t.title ilike '%테스트%' or t.title ilike '%test%' or t.title ilike '%확인용%'
        or t.title ilike '%http-check%' or t.title ilike '%샘플%' or t.title ilike '%임시%')
 order by t.created_at;


-- -----------------------------------------------------------------------------
-- D) 테스트 메모 (삭제 대상이 아니라 '값 확인'용)
--    메모는 대표의 실제 설정일 수 있다. 합성/테스트 문구가 보이면 대표에게 확인해
--    승인된 RPC(upsert_setting)로 되돌린다. 직접 UPDATE·DELETE 하지 않는다.
-- -----------------------------------------------------------------------------
select s.key, s.value, s.version, s.user_edited, s.updated_at,
       case when (s.value ->> 'text') like '%합성%' or (s.value ->> 'text') like '%테스트%'
                  or (s.value ->> 'text') like '%test%'
            then '검토(테스트 문구)'
            else '보호(일반 값)'
       end as judgement
  from public.settings s
 where s.key like 'memo.%'
 order by s.key;


-- -----------------------------------------------------------------------------
-- E) http.check 설정 (보안 패널 K1 이 만든 행)
-- -----------------------------------------------------------------------------
select s.key, s.value, s.version, s.user_edited, s.created_at, s.updated_at
  from public.settings s
 where s.key = 'http.check';


-- -----------------------------------------------------------------------------
-- F) 이관 배치·감사 기록
--    F-1. 검사·드라이런이 만든 배치: batch_id 접두사로 구분한다.
--         · concdrv-…  (동시성 드라이버)         · httpchk-… (보안 패널)
--         · mig-local:… (앱에서 로컬 JSON 을 이관할 때 자동 생성)
--    F-2. 실제 승인 배치(mig-…)는 드라이런이 만든 'mig-local:…' 과 구분되지만,
--         이름만으로 단정하지 않고 아래 목록을 사람이 확인한다.
-- -----------------------------------------------------------------------------
select batch_id, owner_id, tasks_in, inserted, updated, protected, skipped, restored,
       replay_count, first_applied_at, last_seen_at, schema_version
  from private.migration_batches
 order by first_applied_at;

-- F-3. 배치를 가리키는 감사 기록(참조 순서 확인용)
select id, action, entity_type, entity_id, channel, created_at,
       (after  ->> 'batch_id') as after_batch,
       (before ->> 'batch_id') as before_batch
  from public.activity_logs
 where (after  ->> 'batch_id') is not null
    or (before ->> 'batch_id') is not null
 order by created_at desc
 limit 200;


-- -----------------------------------------------------------------------------
-- G) 판정 요약 — 후보군별 건수 (지우지 않고 세기만 한다)
-- -----------------------------------------------------------------------------
select 'A 합성 업무(정리 후보)' as group_name,
       count(*) as rows
  from public.tasks
 where legacy_id in ('chief-0','chief-1','business-0','brand-0','media-0','finance-0','life-0','lab-0')
   and title like '합성 업무 %'
   and user_edited = false
union all
select 'A 합성 legacy_id 이지만 보호(수정·제목 불일치)',
       count(*)
  from public.tasks
 where legacy_id in ('chief-0','chief-1','business-0','brand-0','media-0','finance-0','life-0','lab-0')
   and (user_edited = true or title not like '합성 업무 %')
union all
select 'B BRAND 예시 업무(정리 후보)',
       count(*)
  from public.tasks
 where part_id = 'BRAND'
   and user_edited = false
   and ((metadata ->> 'local_id') like 'brand-s%' or idempotency_key like 'v1:brand-s%')
union all
select 'C 수동 테스트 업무(검토)',
       count(*)
  from public.tasks
 where deleted_at is null
   and (title ilike '%테스트%' or title ilike '%test%' or title ilike '%확인용%'
        or title ilike '%http-check%' or title ilike '%샘플%' or title ilike '%임시%')
union all
select 'E http.check 설정', count(*) from public.settings where key = 'http.check'
union all
select 'F 이관 배치 전체', count(*) from private.migration_batches
order by group_name;


-- -----------------------------------------------------------------------------
-- 남기는 것 (정리 대상 아님)
-- -----------------------------------------------------------------------------
--   · public.settings 의 memo.*·links.*·ui.motion  → 대표의 실제 설정(값만 확인)
--   · private.app_owners, auth.users               → 소유자·계정
--   · 위 후보군에 걸리지 않은 모든 업무             → 실제 업무
--   · 감사 로그는 보존이 원칙. 정리할 때도 해당 배치를 가리키는 행만 좁혀 다룬다.
--
-- 확인 순서(사람)
--   1) 0) 스냅샷 값을 적어 둔다.
--   2) A·B 목록의 judgement 가 모두 '정리 후보' 인지 본다. '보호'가 섞이면 손대지 않는다.
--   3) C·D 는 실제 업무/설정일 수 있으므로 대표가 직접 확인한다.
--   4) 정리는 별도 승인 뒤 `cleanup_staging_test_data.sql`(실행 금지)로만 한다.
-- =============================================================================
