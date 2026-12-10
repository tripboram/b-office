-- =============================================================================
-- B. Office V1.3a — 05 롤백 (이 파일이 만든 객체만 지운다)
--
--   지우는 것: public.import_desk_item, cancel_approval, delete_report, update_report,
--              create_report, public.desk_inbox(장부), private.v13_* 도우미
--   지우지 않는 것: reports·approvals·activity_logs 의 기존 행, 01~04 객체, owner 등록
--
--   주의: desk_inbox 는 "무엇을 이미 수신했는가"의 장부다. 이 표를 지우면 다음 수신에서
--         같은 내용도 '신규'로 판정되어 **중복 저장될 수 있다**. 되도록 지우지 말고
--         쓰기 RPC 만 회수(revoke)해 멈추는 편이 안전하다. 필요하면 아래 주석의 A안을 쓴다.
-- =============================================================================
begin;

-- A안(권장) — 기능만 끄고 장부는 남긴다. 이 경우 아래 drop 은 실행하지 않는다.
-- revoke execute on function public.import_desk_item(text, text, text, jsonb, text, integer) from authenticated;
-- revoke execute on function public.create_report(text, text, text, date, date, text, jsonb) from authenticated;
-- revoke execute on function public.update_report(uuid, integer, jsonb) from authenticated;
-- revoke execute on function public.delete_report(uuid, integer) from authenticated;
-- revoke execute on function public.cancel_approval(uuid, integer) from authenticated;

-- B안(완전 제거)
drop function if exists public.import_desk_item(text, text, text, jsonb, text, integer);
drop function if exists public.cancel_approval(uuid, integer);
drop function if exists public.delete_report(uuid, integer);
drop function if exists public.update_report(uuid, integer, jsonb);
drop function if exists public.create_report(text, text, text, date, date, text, jsonb);

drop table if exists public.desk_inbox;

drop function if exists private.v13_require_period(jsonb);
drop function if exists private.v13_require_department(jsonb);
drop function if exists private.v13_require_body(jsonb, integer, integer);
drop function if exists private.v13_require_title(jsonb);
drop function if exists private.v13_text(jsonb, text);

commit;
