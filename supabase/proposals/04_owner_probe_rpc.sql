# 분리 제안 — 소유자 확인 RPC (`public.whoami`)

- 상태: **제안(미적용)**. 이 파일은 `01_schema.sql`·`02_rpc.sql`·`03_verify_…` 의 일부가 아니다.
- 이유: V1.2 클라이언트는 **기존 RPC 만으로** 소유자 확인을 할 수 있게 구현했다(아래 대체 경로).
  전용 RPC 는 확인 절차를 더 명확히 하고, 오류 로그에 의미 없는 `invalid_id` 를 남기지 않기 위한 개선안이다.
- 적용 방법(CTO 판단): 스테이징에 이 파일 **한 개만** 실행한다. `01`~`03` 전체 재설치가 아니다.
- 되돌리기: `drop function if exists public.whoami();`

## 대체 경로(현재 동작)

클라이언트는 `POST /rest/v1/rpc/whoami` 를 먼저 시도하고, 함수가 없으면(`404 PGRST202`)
`update_task` 를 `p_id = null` 로 호출한다. `update_task` 의 첫 문장이 `private.assert_human_owner()` 이므로

| 호출자 | 응답 | 의미 |
|---|---|---|
| 소유자 | `400 · 22023 invalid_id` | 소유자 확인 통과, 쓰기 없음 |
| 비소유자 | `403 · 42501` | 소유자 아님 |
| 만료 토큰 | `401` | 재로그인 필요 |

이 경로는 쓰기를 만들지 않지만, 매 로그인마다 오류 응답 1건을 만든다. 아래 RPC 를 배포하면 그 대신 정상 200 을 쓴다.

## SQL

```sql
-- 소유자 확인 전용(읽기 전용). 01~03 재실행 없이 이 파일만 적용한다.
create or replace function public.whoami()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if v_uid is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  return pg_catalog.jsonb_build_object(
    'is_owner', private.is_owner(),
    'uid', v_uid
  );
end;
$$;

comment on function public.whoami() is
  '로그인한 사용자가 이 보드의 소유자인지 읽기 전용으로 확인한다(쓰기 없음).';

revoke all on function public.whoami() from public, anon, authenticated, service_role;
grant execute on function public.whoami() to authenticated;
```

## 확인

```sql
-- 소유자 세션에서
select public.whoami();           -- {"is_owner": true, "uid": "..."}
-- 비소유자 세션에서
select public.whoami();           -- {"is_owner": false, "uid": "..."}
```

클라이언트 동작은 배포 여부와 무관하게 같다(있으면 사용, 없으면 대체 경로).
