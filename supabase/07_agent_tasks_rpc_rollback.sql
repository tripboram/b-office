-- =============================================================================
-- B. Office V1.3b — 07 롤백 (이 파일이 만든 함수만 지운다)
--
-- 지우는 것
--   · public.ingest_agent_task(text, text, text, text, text, smallint, text, date, jsonb)
--
-- 지우지 않는 것
--   · tasks·activity_logs 의 기존 행(에이전트가 적재한 체크리스트 항목·로그 포함)
--   · 06 이 만든 적재 키(private.agent_ingest_keys)와 ingest_agent_report / ingest_agent_approval
--   · 01·02·05 가 만든 객체, private.app_owners
--
-- 주의
--   · 잠시 기능만 멈추려는 것이면 아래 A안(권장)만 실행하고 B안은 실행하지 않는다.
--   · 이 함수를 다시 만들면(07 재적용) idempotency_key 가 같은 기존 항목은 그대로 이어서
--     갱신·보호된다(이미 적재된 항목은 중복 생성되지 않는다).
-- =============================================================================
begin;

-- -----------------------------------------------------------------------------
-- A안(권장) — 기능만 끄고 데이터는 남긴다. 이 경우 아래 B안은 실행하지 않는다.
--   · 에이전트 체크리스트 적재(anon·authenticated) 실행 권한을 회수한다.
--   · 이미 적재된 tasks·activity_logs 는 그대로 남는다.
-- -----------------------------------------------------------------------------
-- revoke execute on function public.ingest_agent_task(text, text, text, text, text, smallint, text, date, jsonb)
--   from anon, authenticated;

-- -----------------------------------------------------------------------------
-- B안(완전 제거)
-- -----------------------------------------------------------------------------
drop function if exists public.ingest_agent_task(text, text, text, text, text, smallint, text, date, jsonb);

commit;
