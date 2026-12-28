-- =============================================================================
-- B. Office V1.3b — 06 롤백 (이 파일이 만든 객체만 지운다)
--
-- 지우는 것
--   · public.ingest_agent_report / public.ingest_agent_approval
--   · public.set_agent_ingest_key / public.revoke_agent_ingest_key
--   · private.resolve_agent_ingest_key
--   · public.reports_owner_source_key_uidx (인덱스)
--   · private.agent_ingest_keys (적재 키 보관소)
--
-- 지우지 않는 것
--   · reports · approvals · activity_logs 의 기존 행(에이전트가 적재한 보고서·승인 요청 포함)
--   · 01·02·04·05 가 만든 객체, private.app_owners
--
-- 주의
--   · private.agent_ingest_keys 를 지우면 등록해 둔 키 해시도 함께 사라진다(토큰 원문은
--     어차피 저장한 적이 없다). 다시 쓰려면 키를 다시 등록해야 한다.
--   · 잠시 기능만 멈추려는 것이면 아래 A안(권장)만 실행하고 B안은 실행하지 않는다.
-- =============================================================================
begin;

-- -----------------------------------------------------------------------------
-- A안(권장) — 기능만 끄고 키·데이터는 남긴다. 이 경우 아래 B안은 실행하지 않는다.
--   · 에이전트 적재(anon·authenticated)와 키 관리(authenticated) 실행 권한을 회수한다.
--   · 이미 적재된 reports·approvals·activity_logs 는 그대로 남는다.
-- -----------------------------------------------------------------------------
-- revoke execute on function public.ingest_agent_report(text, text, text, text, text, date, date, jsonb)
--   from anon, authenticated;
-- revoke execute on function public.ingest_agent_approval(text, text, text, text, jsonb, text, timestamptz)
--   from anon, authenticated;
-- revoke execute on function public.set_agent_ingest_key(text, text, text) from authenticated;
-- revoke execute on function public.revoke_agent_ingest_key(text) from authenticated;

-- -----------------------------------------------------------------------------
-- B안(완전 제거)
-- -----------------------------------------------------------------------------
drop function if exists public.ingest_agent_report(text, text, text, text, text, date, date, jsonb);
drop function if exists public.ingest_agent_approval(text, text, text, text, jsonb, text, timestamptz);
drop function if exists public.set_agent_ingest_key(text, text, text);
drop function if exists public.revoke_agent_ingest_key(text);
drop function if exists private.resolve_agent_ingest_key(text);

drop index if exists public.reports_owner_source_key_uidx;
drop table if exists private.agent_ingest_keys;

commit;
