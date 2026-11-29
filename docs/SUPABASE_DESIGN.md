# Supabase 연동 사전 설계 (V1.2 대비)

- 문서 상태: **설계 문서**. 이 단계에서 DB 생성·연결·실제 사용자 데이터 이전은 하지 않는다.
- 대상: B. Office V1.2(로그인·동기화) ~ V1.4(Bella 연동)
- 관련 문서: `ARCHITECTURE.md` 4절, `AGENTS.md` 5·8절
- 최종 갱신: 2026-11-28 (CTO & CSO V1.2 설계 보완 지시서 TASK 01~06 반영)
- 구성: **CEO**(대표) · **CHIEF & COO** Bella(벨라) · **CTO & CSO** Celeste(셀레스테, Cel)

---

## 1. 목적과 범위

| 구분 | 내용 |
|---|---|
| 이번 설계의 목적 | V1.2에서 구현할 데이터 구조, 접근 제어, 동시성·멱등성, 기존 데이터 이관·롤백 절차를 미리 확정 |
| 범위 안 | 7개 테이블 스키마, 인증·RLS, 키 분리, 피클 최소 권한, 이관 설계 |
| 범위 밖 | 프로젝트 생성, 실제 마이그레이션 실행, 데이터 업로드, 유료 기능 도입 |
| 전제 | 사용자 1인(대표) 전용. 공개 서비스 아님. 무료 티어로 운영 |

### 1.1 이번 개정 반영 내역 (CTO & CSO V1.2 설계 보완 TASK 01~06)

CTO & CSO 지시서(2026-11-28, 5절)의 6개 보완 항목과 이 문서에서 바꾼 곳이다. 실제 SQL 실행 검증은 아직 없다(프로젝트 미생성).

| TASK | 요구 | 반영 위치 | 무엇을 바꿨나 |
|---|---|---|---|
| 01 | 데이터 모델 일관성 | 5.1·5.2·5.2.1·6.4·12.2 | `public.task_status` enum 하나로 통일(`todo`/`doing` 제거), `done_changed_at` 추가, `completed_at` 진입·해제 규칙을 단일 트리거로 강제, 수정 요청의 **키 생략 vs 명시적 `NULL`** 구분 규칙 확정 |
| 02 | RPC·감사 로그 일원화 | 6.3·7.1 | 6.3과 7.1에 중복 정의된 `update_task`를 **7.1 한 곳**으로 통합. 소유자 검증·입력 검증·낙관적 잠금·`version` 증가·같은 트랜잭션 로그를 모든 쓰기 RPC 공통 골격으로 고정 |
| 03 | 인증·권한 검증 | 3.3·6.1·6.5·8.3·9.2 | `SECURITY DEFINER` 함수마다 명시적 호출자 검증(`private.assert_human_owner()` / `private.assert_pickle_caller()`), `search_path=''` + 스키마 명시 참조, 기본 `EXECUTE` 회수 후 역할별 부여, 사람용/벨라용 RPC 분리 |
| 04 | 기존 데이터 완전 보존 | 11.1·11.2·11.3 | `localStorage` **전 필드 매핑표**(7개 메모·링크·모션·업무 상태·기한·편집 항목) 작성, 같은 제목·기한 자동 중복 제거 금지, 한쪽 기기에만 있는 항목은 충돌 검토로 이관 |
| 05 | 마이그레이션·롤백 | 11.4·11.5·11.6·12.1 | 원본 백업 불변(해시 기록), 가상 데이터만 사용, 건수·내용·해시 검증, 부분 고유 인덱스와 `ON CONFLICT` 추론 호환성 확인 절차, 이관 후 수정분 보존 롤백 |
| 06 | Bella 실행 시스템(V1.4) | 8.3·8.5·8.6·8.7 | 같은 `idempotency_key` 재요청 시 **신규 선점과 기존 상태 조회를 구분해 반환**, 외부 실행 성공 후 DB 기록 실패 처리, 타임아웃·상태 불명·재시도·외부 대조 절차, DB 선점과 외부 멱등키의 역할 분리 |

**Cel CTO 2차 리뷰(`dev @ 5814368`) 반영 — TASK A~E · Section 9**

| TASK | 요구 | 반영 위치 | 무엇을 바꿨나 |
|---|---|---|---|
| A | 동시 이관 시 배치 선점 | 11.4 · `02_rpc.sql` 1-8 · `01_schema.sql` 2-2 | 장부 행을 **도메인 쓰기 전에** advisory lock + `insert … on conflict do nothing` 으로 원자적 선점. hash 불일치는 쓰기 전 `P0001` 거부, 같은 배치 재실행은 `replay_count` +1 후 쓰기 0으로 `replayed=true` 반환. 동시성은 별도 세션 시험으로 확인(`supabase/tools/verify_import_concurrency.sh`) |
| B | 무변경 이관·metadata 처리 | 11.4 · `02_rpc.sql` 1-8 | "내용이 같은가" 판정에서 `migration_batch`·`first_migration_batch` 를 **제외**. 새 `batch_id` + 같은 내용 = UPDATE 0·`version` 증가 0. `first_migration_batch`·`source` 로 최초 출처를 보존하고 이력의 정본은 `migration_batches` + `activity_logs` 로 유지 |
| C | 검증 스크립트 실행 안전성 | 12.1 · `03_verify_security_and_concurrency.sql` | 검증 본문 전체를 **단일 트랜잭션**으로 묶고 끝에서 **항상 롤백**(sentinel 예외). 정리 단계를 없애고, 롤백 **뒤에** tasks·settings·approvals·activity_logs 의 행 수·내용·version 해시를 실행 전과 비교하는 Z01 을 붙였다 |
| D | 소유자 UUID·실행 SQL 관리 | 3.3 · `01_schema.sql` 10절 · `docs/CEO_STAGING_SQL_GUIDE.md` | `<CEO_TEST_USER_UUID>` 자리표시자 유지(dev 에 실제 UUID 커밋 금지) + 미교체·형식오류·`auth.users` 부재 시 안전 중단, 이메일 미확인 경고 NOTICE. 실행 순서·자리표시자 교체·성공 기준·실패 복구를 별도 안내서로 분리 |
| E | 향후 클라우드 조회·데이터 보존 | 11.8 · 12.2 F8 | Data API 1,000행 한도 → 페이지네이션/keyset, 부분 응답으로 "전체 동기화 완료" 금지, 네트워크 실패 시 로컬 보존, 오프라인 충돌은 `version` 으로 판정, 새 객체 권한은 명시 부여 |

---

## 2. 설계 원칙

1. **단일 소유자**: 계정은 대표 1개. 공개 가입은 차단하고, 가입 경로 자체를 만들지 않는다.
2. **행 단위 격리**: 모든 도메인 테이블에 `owner_id`를 두고 RLS로 본인 행만 보이게 한다. 클라이언트 필터에 의존하지 않는다.
3. **키 최소 노출**: 클라이언트에는 `SUPABASE_URL` + `anon` 키만. `service_role`은 Edge Function 시크릿에만.
4. **덮어쓰기 방지**: 모든 수정은 `version` 기반 낙관적 잠금. "마지막 저장이 이긴다"를 금지한다.
5. **중복 실행 방지**: 승인 업무 실행은 `idempotency_key` + 상태 전이 가드 + 선점(claim)으로 한 번만 실행된다.
6. **추적 가능**: 모든 승인·실행·상태 변경은 `activity_logs`에 추가 전용으로 남긴다.
7. **되돌릴 수 있게**: 삭제는 소프트 삭제, 이관은 배치 단위 롤백, 원본 `localStorage`는 검증 후에도 보존.
8. **개인정보는 코드 밖**: 스키마·정책·템플릿만 저장소에 두고, 실제 값은 DB에만 둔다.
9. **서버가 신뢰 경계**: 권한 검증·상태 전이·감사 기록은 클라이언트 코드가 아니라 DB 제약·트리거·`security definer` RPC에서 강제한다. 클라이언트가 우회할 수 있는 경로를 남기지 않는다.
10. **감사 로그는 신뢰된 서버만 쓴다**: `activity_logs`는 클라이언트가 직접 insert/update/delete할 수 없고, RPC 내부에서만 생성된다.

---

## 3. 인증 설계 (단일 소유자)

### 3.1 방식

- Supabase Auth에서 **이메일 매직링크(OTP)** 를 기본으로 쓴다. 비밀번호를 저장·관리하지 않아 유출면이 줄어든다.
- 보조 수단으로 Google OAuth를 허용할 수 있다. 단, 허용 계정은 대표 1개로 제한한다.
- 세션은 브라우저 `localStorage`(supabase-js 기본)에 저장된다. 공용 기기에서는 로그아웃한다.

### 3.2 공개 가입 차단

| 설정 | 값 | 이유 |
|---|---|---|
| `auth.enable_signup` (Email provider) | **비활성** | 신규 가입 경로 제거 |
| `auth.disable_signup` (프로젝트 설정) | **true** | API 직접 호출로도 가입 불가 |
| 허용 리디렉션 URL | 운영 URL + 로컬 URL만 | 매직링크 악용·오픈 리디렉트 방지 |
| 익명 로그인 | 비활성 | 소유자 외 세션 차단 |
| 소유자 계정 | Auth 대시보드에서 수동 생성 후 초대 | 가입이 아니라 "초대"로만 계정 생성 |

### 3.3 방어적 소유자 확인

공개 가입이 막혀 있어도, 운영 실수로 계정이 생길 수 있다. 이를 막기 위해 소유자 허용목록을 둔다.

```sql
-- 인증 인프라 스키마(도메인 7개 테이블과 별개). 일반 사용자는 접근 불가.
create table if not exists private.app_owners (
  user_id uuid primary key references auth.users(id) on delete cascade,
  note text,
  created_at timestamptz not null default now()
);

create or replace function private.is_owner()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from private.app_owners o where o.user_id = (select auth.uid())
  );
$$;

revoke all on function private.is_owner() from public;
grant execute on function private.is_owner() to authenticated;
```

- 모든 RLS 정책은 `private.is_owner() and owner_id = (select auth.uid())` 형태로 이중 확인한다.
- `anon` 에는 `private` 스키마 권한을 전혀 주지 않는다(`grant usage` 미부여).
- **`authenticated` 에는 `USAGE` 만 부여한다**(테이블·함수 권한은 회수). 이유: PostgreSQL 은 스키마 안의 함수를 호출하려면 그 스키마의 `USAGE` 가 필요하고, RLS 정책식이 `private.is_owner()` 를 호출한다. `USAGE` 가 없으면 정책 평가 시 `permission denied for schema private` 로 **조회 자체가 실패**한다. 이 조정은 `supabase/01_schema.sql` 1절에 반영되어 있다(2026-11-29).

**소유자 등록 방식 (TASK 04 — 자동 등록 금지)**

초안은 "`auth.users` 가 정확히 1행이면 그 계정을 소유자로 자동 등록"이었다. 이 방식은 ① 가입 설정이 꺼져 있다는 사실을 SQL 이 확인하지 못하고, ② 운영 실수로 생긴 다른 계정 하나를 조용히 대표로 승격시키며, ③ 나중에 두 번째 계정이 생겨도 아무도 모른다. 그래서 **사람이 UUID 를 직접 적는 방식**으로 바꿨다.

```sql
-- 01_schema.sql 10절 (요지)
do $$
declare
  c_owner text := '<CEO_TEST_USER_UUID>';   -- ← 실행 직전에 SQL Editor 안에서만 바꾼다(dev 커밋 금지)
  v_owner uuid;
begin
  if c_owner is null or c_owner = '' or c_owner = '<CEO_TEST_USER_UUID>'
     or c_owner = '@@CEO_OWNER_UUID@@' then
    raise exception 'owner_uuid_required: … 자동 등록하지 않습니다' using errcode = 'P0001';
  end if;
  if c_owner !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'owner_uuid_invalid' using errcode = 'P0001';
  end if;
  v_owner := c_owner::uuid;
  if not exists (select 1 from auth.users u where u.id = v_owner) then
    raise exception 'owner_uuid_not_found' using errcode = 'P0001';
  end if;
  -- 이미 다른 소유자가 등록되어 있으면 조용히 바꾸지 않고 멈춘다
  insert into private.app_owners (user_id, note) values (v_owner, 'explicit CEO uuid')
  on conflict (user_id) do nothing;
end $$;
```

- 자리표시자(`<CEO_TEST_USER_UUID>`)가 남아 있으면 이 파일 **전체가 롤백**된다(절반만 적용된 상태를 만들지 않는다). 실행 순서·자리표시자를 바꾸는 방법·실패 복구는 `docs/CEO_STAGING_SQL_GUIDE.md` 에 단계별로 있다.
- 이메일 확인(`email_confirmed_at`)이 NULL 이면 **경고 NOTICE** 를 남긴다("Confirm email" 이 ON 이면 그 계정은 로그인할 수 없다 — 막지는 않고 원인을 알린다).
- 사전 조건: Authentication → Providers → Email 의 **Allow new users to sign up = OFF**, Users → Add user 로 대표 계정 1개.
- `private` 스키마의 접근 범위(TASK 04): 테이블 2개(`app_owners`, `migration_batches`)는 **클라이언트 권한 0 + RLS on**, 함수 중 `authenticated` 가 실행할 수 있는 것은 `is_owner()` **하나뿐**이다(RLS 정책 평가에 필요). 나머지 헬퍼는 `REVOKE ALL` 이고 definer RPC 내부(소유자 권한)에서만 호출된다.

> 구현 확정(2026-11-29): 위 설계는 `supabase/01_schema.sql`·`02_rpc.sql` 로 실행 파일화되었고, 검증은 `supabase/03_verify_security_and_concurrency.sql` 로 한다. 이관 절차는 `docs/V1.2_MIGRATION_AND_TEST_PLAN.md`. **아직 스테이징에 실행하지 않았다**(Cel CTO 검수 전).

---

## 4. 키·시크릿 격리

### 4.1 키별 위험도

| 키 | 공개성 | 권한 | 두는 곳 | 유출 시 |
|---|---|---|---|---|
| `SUPABASE_URL` | 공개 가능 | 없음(주소) | 클라이언트 | 위험 낮음 |
| publishable 키(`sb_publishable_…`, 구 `anon`) | 공개 가능 | RLS가 허용한 범위(`anon` = 비로그인) | 클라이언트 | RLS가 막으면 데이터 접근 불가 |
| secret 키(`sb_secret_…`, 구 `service_role`) | **절대 비공개** | RLS 우회, 전체 권한 | Edge Function 시크릿 | **전체 데이터 유출** |
| 피클 연동 토큰 | 비공개 | 화이트리스트 RPC만 | 피클 측 시크릿 저장소 | 제한된 범위 오용 가능 |

- 2026-11-28 확인: Supabase는 새 키 체계(`sb_publishable_…`/`sb_secret_…`)를 쓰고 구 `anon`/`service_role`은 **2027년 초 폐기 예정**이다(둘 다 당분간 동시 사용 가능). 이 문서의 `anon`은 “publishable 키”, `service_role`은 “secret 키”를 뜻한다.
- secret 키는 브라우저(User-Agent)에서 오면 `401`을 돌려준다. 그래도 **클라이언트에 넣지 않는 것이 원칙**이다(서버·Edge Function 전용).
- 새 프로젝트는 publishable 키를 쓰는 것을 전제로 한다(4.2의 `anonKey` 자리는 publishable 키 값).

### 4.2 클라이언트 코드

```html
<!-- index.html: 공개되어도 되는 값만 -->
<script>
  window.BOFFICE_SUPABASE = {
    url: "https://<PROJECT_REF>.supabase.co",
    anonKey: "<ANON_KEY>"
  };
</script>
```

- `service_role`, DB 비밀번호, SMTP 비밀번호, LLM API 키는 절대 이 파일에 넣지 않는다.
- 저장소가 공개이므로 이 파일의 모든 문자열은 공개된다. `anon` 키는 공개 전제이며, 보안은 RLS가 담당한다.

### 4.3 서버 측 (Edge Functions)

- `service_role`이 필요한 작업만 함수로 만든다: 관리자 통계, 이관 배치 처리, 피클 API.
- 키는 `supabase secrets set`으로만 주입한다. 코드에서 `Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")`.
- 함수는 `verify_jwt = true` 기본. 피클 API는 별도 토큰 검증을 함수 내부에서 한 번 더 한다.
- 함수 로그에 개인정보·토큰을 남기지 않는다(요청 본문 로깅 금지).
- CORS는 운영 도메인 + 로컬만 허용.

### 4.4 시크릿 위생

- 저장소에 `.env` 계열 파일을 커밋하지 않는다(`.gitignore`에 `.env*`, `*.local`).
- 키 교체(rotate) 주기: `service_role`·피클 토큰 연 1회 또는 유출 의심 시 즉시.
- 노출 사고 시: 키 즉시 폐기 → 새 키 발급 → 이력·로그 확인 → 영향 범위 보고.

---

## 5. 스키마 (7개 테이블)

### 5.1 공통 규칙

- PK는 `uuid` (`gen_random_uuid()`), 시각은 `timestamptz`(UTC 저장).
- 모든 도메인 테이블: `owner_id uuid not null default auth.uid() references auth.users(id) on delete cascade`.
- 수정 추적: `created_at`, `updated_at`, `version integer not null default 1`.
- 소프트 삭제: `deleted_at timestamptz null`. 물리 삭제는 대표 승인 후 별도 작업.
- 문자열 길이 제한과 `not null`을 스키마에 둔다(클라이언트 검증만 믿지 않는다).
- `updated_at`·`version`은 트리거로 서버에서 갱신한다(클라이언트 값을 신뢰하지 않는다).
- **버전 증가는 트리거 한 곳에서만** 한다. RPC는 `version`을 직접 쓰지 않고 `p_expected_version` 비교만 한다(이중 증가·증가 누락 방지).
- **상태값은 enum 하나로 정의**한다. 문자열 목록을 함수·트리거마다 다시 쓰지 않고 `enum_range`로 검사한다(5.2.1).
- **키 생략과 명시적 `NULL`을 구분**한다. JSON patch는 "키가 없음 = 변경 없음", "키가 있고 값이 `null` = `NULL`로 변경"으로 해석한다(7.1의 `private.patch_*`). 기한·상세·프로젝트 연결을 지우는 요청과 건드리지 않는 요청이 섞이지 않게 한다.
- 모든 `SECURITY DEFINER` 함수는 `set search_path = ''` + 스키마 명시 참조 + 호출자 검증을 갖는다(6.5).
- **SQL 특수 구문은 스키마 한정하지 않는다**(TASK 01). `NULLIF`·`COALESCE`·`GREATEST`·`LEAST`·`CAST`·`EXTRACT`·`CURRENT_TIMESTAMP` 등은 문법 요소라 `pg_catalog.nullif(...)` 처럼 쓰면 `function pg_catalog.nullif(...) does not exist` 로 실패한다. `pg_catalog.` 는 `pg_proc` 에 실제로 있는 함수(`count`·`now`·`char_length`·`string_agg`…)에만 붙인다.
- **존재하지 않는 집계를 쓰지 않는다.** `min(uuid)`/`max(uuid)` 는 PostgreSQL 에 없다. uuid 로 하나를 고를 때는 `ORDER BY … LIMIT 1` 을 쓴다(`private.owner_id()`).
- **생성 순서를 지킨다.** 테이블을 참조하는 함수(`private.log_event` → `public.activity_logs`)는 그 테이블·인덱스 **뒤에** 정의한다. SQL 언어 함수 본문은 생성 시점에 파싱되므로 순서가 틀리면 즉시 실패한다. 이 순서는 정적 검사기(`supabase/tools/sql_static_check.py`)가 검사한다.

```sql
create extension if not exists pgcrypto;

-- 문자열 상태값의 단일 정의. 테이블·함수·트리거·앱이 모두 이 타입을 기준으로 한다.
-- (이전 초안의 todo/doing 혼용은 폐기. 전이 불가 상태는 archived로만 보낸다.)
create type public.task_status as enum ('open','in_progress','blocked','done','archived');

create or replace function public.touch_row()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  new.updated_at := now();
  new.version := old.version + 1;
  return new;
end;
$$;
```

### 5.2 `tasks` — 업무·할 일

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | 소유자 |
| `legacy_id` | text | 기존 `localStorage` 항목 ID(예: `CHIEF-0`). 이관 멱등키 |
| `project_id` | uuid null | `projects.id` |
| `part_id` | text not null | `CHIEF`/`BUSINESS`/`BRAND`/`MEDIA`/`FINANCE`/`LIFE`/`LAB` |
| `title` | text not null | 1~500자 |
| `detail` | text | 상세 |
| `status` | `public.task_status` not null default `'open'` | `open` / `in_progress` / `blocked` / `done` / `archived` — **5.2.1 전이표**만 허용 |
| `priority` | smallint not null default 2 | 1(높음)~3(낮음) |
| `assignee` | text not null default `'pickle'` | `ceo`/`pickle`/`gpt`/`unassigned` |
| `due_date` | date null | 기한 |
| `completed_at` | timestamptz null | `done` 진입 시 서버가 기록, `done`에서 나가면 `NULL`로 되돌림 |
| `done_changed_at` | timestamptz null | 완료 상태가 마지막으로 바뀐 시각(완료·취소 모두). 기기 간 병합의 유일한 비교 근거 |
| `source` | text not null default `'web'` | `web`/`pickle`/`gpt`/`migration` |
| `idempotency_key` | text null | 중복 생성 방지 |
| `user_edited` | boolean not null default `false` | 대표가 앱에서 직접 수정·삭제·복원한 흔적. 이관 배치가 이 행을 덮어쓰지 않는 **유일한 근거**(TASK 02) |
| `user_modified_at` | timestamptz null | `user_edited` 를 마지막으로 세운 시각 |
| `metadata` | jsonb not null default `'{}'` | 확장 필드(파트별 부가 정보) |
| `version` | integer not null default 1 | 낙관적 잠금 |
| `created_at`/`updated_at`/`deleted_at` | timestamptz | |

```sql
create table public.tasks (
  id              uuid primary key default gen_random_uuid(),
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  legacy_id       text,
  project_id      uuid references public.projects(id) on delete set null,
  part_id         text not null check (part_id in ('CHIEF','BUSINESS','BRAND','MEDIA','FINANCE','LIFE','LAB')),
  title           text not null check (char_length(title) between 1 and 500),
  detail          text,
  status          public.task_status not null default 'open',
  priority        smallint not null default 2 check (priority between 1 and 3),
  assignee        text not null default 'pickle'
                  check (assignee in ('ceo','pickle','gpt','unassigned')),
  due_date        date,
  completed_at    timestamptz,
  done_changed_at timestamptz,
  source          text not null default 'web'
                  check (source in ('web','pickle','gpt','migration')),
  idempotency_key text,
  user_edited     boolean not null default false,
  user_modified_at timestamptz,
  metadata        jsonb not null default '{}'::jsonb,
  version         integer not null default 1,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  deleted_at      timestamptz
);

create unique index tasks_owner_legacy_uidx
  on public.tasks (owner_id, legacy_id) where legacy_id is not null;
create unique index tasks_owner_idem_uidx
  on public.tasks (owner_id, idempotency_key) where idempotency_key is not null;
create index tasks_owner_part_status_idx
  on public.tasks (owner_id, part_id, status) where deleted_at is null;
create index tasks_project_idx on public.tasks (project_id) where deleted_at is null;

create trigger tasks_guard before update on public.tasks
  for each row execute function public.task_guard();
-- tasks는 touch_row를 쓰지 않는다. task_guard가 version 증가·completed_at·done_changed_at +
-- 상태 전이를 한 곳에서 처리한다(5.2.1). 트리거를 두 개 걸으면 version이 두 번 오른다.
```

- `legacy_id`는 이관 시 기존 ID를 그대로 보존해 중복 삽입을 `on conflict`로 흡수한다. 부분 인덱스에서 `deleted_at is null` 조건을 **빼는 이유**: 소프트 삭제된 행과 같은 `legacy_id`를 재이관할 때 새 행이 생기지 않고 기존 행을 복원할 수 있어야 하기 때문이다(11.4의 `on conflict` 추론과 직결, 12.2 C14에서 실제 SQL 확인).
- 데이터 모델 호환: 기존 `{id, text, due, done}` → `legacy_id`, `title`, `due_date`, `status='done'|'open'` (전체 매핑은 11.1).
- **`user_edited` 가 이관 보호의 기준이다**(TASK 02). `source` 만 보면 안 된다: 이관된 항목을 앱에서 고쳐도 `source` 는 `'migration'` 그대로여서 소스 기준으로는 "배치가 만든 행"과 구분되지 않는다. `update_task`·`delete_task`·`restore_task` 가 `user_edited = true`·`user_modified_at = now()` 를 세우고, 이관 배치는 이 값이 `true` 인 행을 절대 덮어쓰지 않는다(11.4).

#### 5.2.1 상태값 단일 정의와 완료 시각 관리 (TASK 01)

**단일 정의**

- 상태값은 `public.task_status` enum 하나뿐이다. 테이블 CHECK·RPC 검증·가드 트리거·테스트·클라이언트 상수를 모두 이 타입에서 가져온다.
- `todo`·`doing`은 **존재하지 않는다**(이전 초안의 6.4절 트리거·12.2절 테스트에 남아 있던 표기를 이번에 모두 제거).
- 앱(V1.2 클라이언트)의 매핑: 미완료 = `open`, 진행 중 = `in_progress`, 보류 = `blocked`, 완료 = `done`, 숨김 = `archived`.

**허용 전이(단일 표)**

| 현재 | 갈 수 있는 상태 |
|---|---|
| `open` | `in_progress` · `blocked` · `done` · `archived` |
| `in_progress` | `open` · `blocked` · `done` · `archived` |
| `blocked` | `open` · `in_progress` · `done` · `archived` |
| `done` | `open` · `in_progress` · `blocked` · `archived` — **완료 취소는 정상 전이** |
| `archived` | `open` · `in_progress` · `blocked` · `done` — 복원 |

같은 상태로의 변경은 전이가 아니며, 이력도 남기지 않는다.

**완료 시각·이력 규칙**

1. `done`으로 들어오면 `completed_at := coalesce(completed_at, now())`, `done_changed_at := now()`.
2. `done`에서 다른 상태로 나가면 `completed_at := null`, `done_changed_at := now()`(취소 시각).
3. 완료 상태가 바뀌지 않은 수정에서는 두 값이 변하지 않는다(클라이언트가 보낸 값은 무시).
4. 이력은 행에만 의존하지 않는다. 상태가 바뀐 모든 변경은 `activity_logs`에 `task.status_change`로 `before`/`after`(상태·완료 시각 포함)를 남긴다(7.1).

**가드 트리거(모든 수정 경로 공통)**

```sql
create or replace function public.task_guard()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_allowed boolean;
begin
  if new.owner_id is distinct from old.owner_id then
    raise exception 'owner_immutable' using errcode = '42501';
  end if;
  if new.created_at is distinct from old.created_at then
    raise exception 'created_immutable' using errcode = '42501';
  end if;
  if new.legacy_id is distinct from old.legacy_id then
    raise exception 'legacy_id_immutable' using errcode = '42501';
  end if;

  -- version·updated_at 증가의 유일한 경로
  new.version    := old.version + 1;
  new.updated_at := now();

  if new.status is distinct from old.status then
    v_allowed := case old.status
      when 'open'        then new.status in ('in_progress','blocked','done','archived')
      when 'in_progress' then new.status in ('open','blocked','done','archived')
      when 'blocked'     then new.status in ('open','in_progress','done','archived')
      when 'done'        then new.status in ('open','in_progress','blocked','archived')
      when 'archived'    then new.status in ('open','in_progress','blocked','done')
    end;
    if not v_allowed then
      raise exception 'invalid_transition: % -> %', old.status, new.status using errcode = 'P0001';
    end if;

    if new.status = 'done' then
      new.completed_at := coalesce(new.completed_at, now());
    else
      new.completed_at := null;
    end if;
    new.done_changed_at := now();
  else
    -- 상태가 그대로면 완료 관련 시각은 변경할 수 없다(요청값 무시)
    new.completed_at    := old.completed_at;
    new.done_changed_at := old.done_changed_at;
  end if;

  return new;
end;
$$;
```

- 이 트리거는 RPC·직접 테이블 수정·이관 배치·서버 내부 쓰기 등 **모든 경로**에 걸린다. RPC가 실수로 `version`을 빼먹어도 DB가 거부한다.
- 트리거는 `security invoker`다. 호출자 권한으로 동작하며, 함수 소유자 권한이 필요 없다(권한 상승 통로를 만들지 않는다).

### 5.3 `projects` — 합동 프로젝트

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | |
| `code` | text not null | 짧은 식별자(예: `V11`) |
| `name` | text not null | 프로젝트명 |
| `description` | text | |
| `status` | text not null default `'planned'` | `planned`/`active`/`paused`/`done`/`archived` |
| `lead_part` | text null | 주관 파트 |
| `start_date`/`target_date` | date null | |
| `metadata` | jsonb | 참여 파트 목록 등 |
| `version`/`created_at`/`updated_at`/`deleted_at` | | |

```sql
create table public.projects (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  code        text not null check (char_length(code) between 1 and 40),
  name        text not null check (char_length(name) between 1 and 200),
  description text,
  status      text not null default 'planned'
              check (status in ('planned','active','paused','done','archived')),
  lead_part   text check (lead_part in ('CHIEF','BUSINESS','BRAND','MEDIA','FINANCE','LIFE','LAB')),
  start_date  date,
  target_date date,
  metadata    jsonb not null default '{}'::jsonb,
  version     integer not null default 1,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  deleted_at  timestamptz
);
create unique index projects_owner_code_uidx
  on public.projects (owner_id, code) where deleted_at is null;

create trigger projects_touch before update on public.projects
  for each row execute function public.touch_row();
```

### 5.4 `approvals` — 대표 결재

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | |
| `task_id` | uuid null | 관련 업무 |
| `project_id` | uuid null | 관련 프로젝트 |
| `title` | text not null | 결재 제목 |
| `summary` | text | 요약(무엇을·왜·얼마) |
| `request_body` | jsonb not null default `'{}'` | 실행 파라미터(대상, 금액, 기한 등) |
| `risk_level` | text not null default `'low'` | `low`/`medium`/`high` |
| `requested_by` | text not null | `ceo`/`pickle`/`gpt` |
| `status` | text not null default `'pending'` | `pending`/`approved`/`rejected`/`expired`/`executing`/`reconciling`/`executed`/`failed`/`canceled` |
| `decided_at`/`decided_note` | | 대표 결정 |
| `expires_at` | timestamptz null | 승인 유효 기한 |
| `execution_key` | text null | 실행 1회성 키(선점 시 발급). DB 내부 중복 선점 방지 |
| `execution_started_at` | timestamptz null | 선점 시각. 타임아웃·상태 불명 판정 기준(8.7) |
| `execution_result` | jsonb null | 실행 결과 요약 |
| `idempotency_key` | text null | 요청 중복 방지 |
| `version`/`created_at`/`updated_at` | | |

```sql
create table public.approvals (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null default auth.uid() references auth.users(id) on delete cascade,
  task_id          uuid references public.tasks(id) on delete set null,
  project_id       uuid references public.projects(id) on delete set null,
  title            text not null check (char_length(title) between 1 and 200),
  summary          text,
  request_body     jsonb not null default '{}'::jsonb,
  risk_level       text not null default 'low' check (risk_level in ('low','medium','high')),
  requested_by     text not null check (requested_by in ('ceo','pickle','gpt')),
  status           text not null default 'pending'
                   check (status in ('pending','approved','rejected','expired',
                                     'executing','reconciling','executed','failed','canceled')),
  decided_at       timestamptz,
  decided_note     text,
  expires_at       timestamptz,
  execution_key    text,
  execution_started_at timestamptz,
  execution_result jsonb,
  idempotency_key  text,
  version          integer not null default 1,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
create unique index approvals_owner_idem_uidx
  on public.approvals (owner_id, idempotency_key) where idempotency_key is not null;
create unique index approvals_execution_key_uidx
  on public.approvals (execution_key) where execution_key is not null;
create index approvals_owner_status_idx on public.approvals (owner_id, status, created_at desc);

create trigger approvals_touch before update on public.approvals
  for each row execute function public.touch_row();
```

상태 전이 규칙(아래 9.2절 트리거로 강제):

```
pending   → approved | rejected | expired | canceled
approved  → executing | canceled | expired
executing → executed | failed | reconciling      (reconciling: 타임아웃·상태 불명, 8.7)
reconciling → executed | failed | approved      (재승인은 CEO 결정)
failed    → approved (재시도 승인 시) | canceled
executed  → (종결)
rejected  → (종결)
expired   → (종결)
canceled  → (종결)
```

- `executing`은 정상 진행, `reconciling`은 **외부 결과를 아직 확인하지 못한 상태**다. 둘 다 “실행됨”이 아니므로 재실행 근거가 되지 않는다(8.7).

### 5.5 `reports` — 업무 보고

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | |
| `kind` | text not null | `daily_brief`/`weekly`/`task_report`/`execution_result`/`audit` |
| `title` | text not null | |
| `body_md` | text not null | Markdown 본문 |
| `period_start`/`period_end` | date null | 보고 기간 |
| `task_id`/`project_id` | uuid null | 연결 대상 |
| `source` | text not null | `pickle`/`gpt`/`ceo`/`system` |
| `published_at` | timestamptz not null default now() | |
| `metadata` | jsonb | 참고 링크, 원본 위치 등 |
| `version`/`created_at`/`updated_at`/`deleted_at` | | |

```sql
create table public.reports (
  id           uuid primary key default gen_random_uuid(),
  owner_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind         text not null
               check (kind in ('daily_brief','weekly','task_report','execution_result','audit')),
  title        text not null check (char_length(title) between 1 and 200),
  body_md      text not null,
  period_start date,
  period_end   date,
  task_id      uuid references public.tasks(id) on delete set null,
  project_id   uuid references public.projects(id) on delete set null,
  source       text not null check (source in ('pickle','gpt','ceo','system')),
  published_at timestamptz not null default now(),
  metadata     jsonb not null default '{}'::jsonb,
  version      integer not null default 1,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  deleted_at   timestamptz
);
create index reports_owner_kind_pub_idx on public.reports (owner_id, kind, published_at desc);

create trigger reports_touch before update on public.reports
  for each row execute function public.touch_row();
```

### 5.6 `knowledge` — 장기 기억·업무 지식

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | |
| `topic` | text not null | 주제(예: `지원사업`) |
| `title` | text not null | |
| `body_md` | text not null | |
| `tags` | text[] not null default `'{}'` | |
| `source` | text not null | `pickle`/`gpt`/`ceo` |
| `confidence` | text not null default `'confirmed'` | `confirmed`/`probable`/`unverified` |
| `pinned` | boolean not null default false | 상단 고정 |
| `last_verified_at` | timestamptz null | 마지막 확인 |
| `search` | tsvector generated | 전문 검색 |
| `version`/`created_at`/`updated_at`/`deleted_at` | | |

```sql
create table public.knowledge (
  id               uuid primary key default gen_random_uuid(),
  owner_id         uuid not null default auth.uid() references auth.users(id) on delete cascade,
  topic            text not null check (char_length(topic) between 1 and 80),
  title            text not null check (char_length(title) between 1 and 200),
  body_md          text not null,
  tags             text[] not null default '{}',
  source           text not null check (source in ('pickle','gpt','ceo')),
  confidence       text not null default 'confirmed'
                   check (confidence in ('confirmed','probable','unverified')),
  pinned           boolean not null default false,
  last_verified_at timestamptz,
  search           tsvector generated always as (
                     to_tsvector('simple', coalesce(title,'') || ' ' || coalesce(body_md,''))
                   ) stored,
  version          integer not null default 1,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  deleted_at       timestamptz
);
create index knowledge_search_idx on public.knowledge using gin (search);
create index knowledge_owner_topic_idx on public.knowledge (owner_id, topic) where deleted_at is null;

create trigger knowledge_touch before update on public.knowledge
  for each row execute function public.touch_row();
```

- 한국어 형태소 분석이 필요해지면 `pgroonga`/`mecab` 계열은 무료 티어 제약이 있으므로, 우선 `simple` 사전 + `ILIKE` 보조로 시작한다. 임베딩 검색(`pgvector`)은 유료 API가 필요하므로 V2.0 이후 선택 사항.

### 5.7 `activity_logs` — 실행·변경 이력 (추가 전용)

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | bigint identity pk | 순서 보장, 대량 append에 유리 |
| `owner_id` | uuid not null | |
| `actor` | text not null | `ceo`/`pickle`/`gpt`/`system` |
| `action` | text not null | `task.create`, `task.status_change`, `approval.approve`, `approval.claim`, `approval.execute`, `migration.import` 등 |
| `entity_type` | text not null | `task`/`project`/`approval`/`report`/`knowledge`/`settings` |
| `entity_id` | text null | 대상 ID |
| `before`/`after` | jsonb null | 변경 전후(민감값 제외) |
| `idempotency_key` | text null | 같은 작업의 중복 기록 방지 |
| `request_id` | text null | 한 실행의 여러 기록을 묶는 ID |
| `channel` | text null | `web`/`pickle`/`api` |
| `token_id` | text null | 기계(벨라) 호출의 토큰 식별자. 원문·해시는 저장하지 않는다(9.5) |
| `created_at` | timestamptz not null default now() | |

```sql
create table public.activity_logs (
  id              bigint generated always as identity primary key,
  owner_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  actor           text not null check (actor in ('ceo','pickle','gpt','system')),
  action          text not null check (char_length(action) between 1 and 60),
  entity_type     text not null
                  check (entity_type in ('task','project','approval','report','knowledge','settings')),
  entity_id       text,
  before          jsonb,
  after           jsonb,
  idempotency_key text,
  request_id      text,
  channel         text check (channel in ('web','pickle','api')),
  token_id        text,
  created_at      timestamptz not null default now()
);
create unique index activity_logs_idem_uidx
  on public.activity_logs (owner_id, idempotency_key, action) where idempotency_key is not null;
create index activity_logs_owner_created_idx on public.activity_logs (owner_id, created_at desc);
create index activity_logs_entity_idx on public.activity_logs (owner_id, entity_type, entity_id);
```

- `before`/`after`에 비밀번호·토큰·카드번호 등 시크릿을 넣지 않는다(애플리케이션 레벨에서 마스킹).
- **클라이언트는 이 테이블에 직접 쓸 수 없다.** `authenticated`에도 `insert` 권한을 주지 않는다(6.1·6.3절). `activity_logs`에 기록하려면 반드시 서버 측 RPC를 거친다.
- `actor`는 요청 본문으로 받지 않는다. RPC가 호출 주체(`auth.uid()` 대조, 피클 토큰 검증 결과)로 결정해 넣는다. 본문으로 받으면 "내가 system이었다"고 쓰는 것과 같다.
- `request_id`는 한 실행의 기록 묶음(선점 → 실행 → 완료/실패 → 재시도)을 묶는 키다. 외부 요청이 없으면 RPC가 `gen_random_uuid()`로 생성한다.
- UPDATE/DELETE 정책을 만들지 않고 권한도 회수한다. 삭제는 CEO 승인 후 운영자가 SQL로 수행하며, 그 실행 자체를 별도 보관한다.
- (선택·V1.2 결정) 무결성 보강: `prev_hash`·`row_hash`(전 행 해시 체인) 또는 일별 앵커 해시를 두면 사후 위조를 발견하기 쉽다. 무료 티어에서도 트리거로 가능하지만 쓰기 비용이 늘어나므로, 우선 append-only + 권한 회수로 시작하고 필요 시 추가한다.
- 보존: 최근 12개월 조회 기본, 이후 아카이브(별도 테이블/내보내기) 검토.

### 5.8 `settings` — 사용자 설정

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | |
| `key` | text not null | `ui.motion`, `migration.state`, `pickle.enabled`, `client.min_version` 등 |
| `value` | jsonb not null | 값 |
| `user_edited` | boolean not null default `false` | 대표가 `upsert_setting` 으로 직접 쓴 흔적. 이 값이 `true` 인 설정은 이관 배치가 덮어쓰지 않는다(TASK 02) |
| `user_modified_at` | timestamptz null | 〃 시각 |
| `version`/`created_at`/`updated_at` | | |

```sql
create table public.settings (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null default auth.uid() references auth.users(id) on delete cascade,
  key        text not null check (char_length(key) between 1 and 80),
  value      jsonb not null default '{}'::jsonb,
  user_edited      boolean not null default false,
  user_modified_at timestamptz,
  version    integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (owner_id, key)
);

create trigger settings_touch before update on public.settings
  for each row execute function public.touch_row();
```

초기 시드(예):

```sql
insert into public.settings (owner_id, key, value) values
  (private.owner_id(), 'ui.motion',        '{"enabled": true}'),
  (private.owner_id(), 'migration.state',  '{"state": "not_started"}'),
  (private.owner_id(), 'pickle.enabled',   '{"enabled": false}')
on conflict (owner_id, key) do nothing;
```

- `settings`에는 **시크릿을 저장하지 않는다.** 키·토큰은 Edge Function 시크릿에 둔다.
- `auth.users limit 1` 같은 **자동 소유자 추정은 쓰지 않는다**(TASK 04). 소유자는 `private.app_owners` 1행으로만 정해지고, 그 행은 `01_schema.sql` 10절에 사람이 UUID 를 넣어 만든다(3.3).

### 5.9 관계 요약

```
auth.users 1 ──< tasks >── projects
                    │           │
                    ├──< approvals >──┐
                    ├──< reports  >───┤
                    └──< knowledge    │
settings (owner 단위 key-value)        │
activity_logs (모든 엔터티 참조, FK 없이 entity_id로 기록)
```

`activity_logs`는 대상 행이 삭제되어도 이력이 남아야 하므로 FK를 걸지 않고 `entity_type`+`entity_id`로만 참조한다.

---

## 6. RLS 정책

### 6.1 공통 원칙

- 7개 테이블 모두 `alter table ... enable row level security`.
- `anon` 역할에는 정책을 주지 않는다(비로그인 접근 0).
- `authenticated` 역할이라도 `private.is_owner()`가 참이어야 한다.
- `insert`는 `owner_id`를 `auth.uid()`로 강제, `update`는 `using`과 `with check`를 모두 건다(소유권 이전 차단).
- `activity_logs`는 **`select`만** 허용한다. `insert`도 주지 않고, 기록은 `security definer` RPC 내부에서만 생성된다(6.3절).

```sql
alter table public.tasks         enable row level security;
alter table public.projects      enable row level security;
alter table public.approvals     enable row level security;
alter table public.reports       enable row level security;
alter table public.knowledge     enable row level security;
alter table public.activity_logs enable row level security;
alter table public.settings      enable row level security;

revoke all on public.tasks, public.projects, public.approvals, public.reports,
              public.knowledge, public.activity_logs, public.settings from anon;
grant select on public.tasks, public.projects, public.approvals, public.reports,
     public.knowledge, public.settings to authenticated;
revoke insert, update, delete, truncate on public.tasks, public.projects, public.approvals,
       public.reports, public.knowledge, public.settings from authenticated, anon;

grant select on public.activity_logs to authenticated;
revoke insert, update, delete, truncate on public.activity_logs from authenticated, anon;
-- 쓰기는 security definer RPC로만. 직접 테이블 경로는 6.4절 A안으로 구조적으로 차단.
-- 아래 RLS 정책은 그 위의 2차 방어선이다(권한이 나중에 넓아지더라도 행 범위는 유지).
```

정책 예시(모든 테이블 동일 패턴):

```sql
create policy tasks_select on public.tasks for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

create policy tasks_insert on public.tasks for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));

create policy tasks_update on public.tasks for update to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()))
  with check (private.is_owner() and owner_id = (select auth.uid()));

create policy tasks_delete on public.tasks for delete to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));
```

> 위 insert/update/delete 정책은 클라이언트 직접 쓰기 경로를 없앤 뒤에는 **방어선**이다(RPC는 definer로 동작해 RLS를 거치지 않으므로, RPC 내부에서 `owner_id`를 직접 검증해야 한다). 정책을 지워 버리지 않고 남겨, 나중에 권한이 넓어져도 행 범위가 유지되게 한다.

`activity_logs`는 **쓰기 정책을 만들지 않고 insert 권한도 주지 않는다**. 로그는 RPC가 만든다:

```sql
create policy logs_select on public.activity_logs for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

-- insert / update / delete 정책 없음 + 권한 회수 = 어느 경로로도 클라이언트 쓰기 불가
revoke insert, update, delete on public.activity_logs from authenticated, anon;
```

> 흔한 실수: "추가 전용이니까 insert만 허용하지"라고 두는 것. 그렇게 하면 앱 코드를 고쳐 자기에게 유리한 기록을 넣거나, 실행 기록을 빼먹을 수 있다. **감사 로그의 가치는 누가 쓸 수 있는가에 달려 있다.**

`approvals`는 추가로 "승인은 대표 세션에서만"을 애플리케이션과 트리거로 강제한다(9.2절). RLS만으로는 요청자와 승인자를 구분할 수 없으므로, 승인 RPC에서 `auth.uid()` 확인 + `execution_key` 발급을 분리한다.

### 6.2 정책 검증 체크리스트

| 확인 | 기대 |
|---|---|
| `anon` 키로 `select * from tasks` | 0행 또는 권한 오류 |
| 소유자 계정으로 조회 | 본인 행만 |
| 다른 계정(테스트용, 허용목록 밖)으로 조회 | 0행 |
| `owner_id`를 타인 ID로 insert | `with check` 위반으로 실패 |
| `activity_logs` update/delete/insert | 권한 오류(또는 `42501`) |
| `activity_logs` insert를 시도하는 RPC가 아닌 직접 요청 | `401`/`403` (권한 없음) |

### 6.3 감사 로그 무결성 (TASK 05)

**막으려는 것**

| 위험 | 예 | 결과 |
|---|---|---|
| 기록 위조 | 앱 코드를 고쳐 "CEO가 승인했다"는 로그를 직접 insert | 승인 이력의 신뢰 상실 |
| 기록 누락 | 실행 실패 시 로그를 빼고 넘어감 | 실패·재시도 추적 불가 |
| 기록 변조 | `after` 값을 사후 수정 | 사고 조사 왜곡 |
| 주체 위조 | 본문으로 `actor='ceo'` 전달 | 에이전트가 대표 행세 |
| 재요청 중복 | 같은 실행을 반복해 로그·부수효과 중복 | 이중 발송·이중 결제 |

**통제 설계**

1. **쓰기 경로 단일화**: `activity_logs`에 대한 `insert`/`update`/`delete` 권한을 모두 회수(6.1절). PostgREST로는 읽기만 가능하다.
2. **서버 측 생성**: 기록은 `security definer` RPC 안에서만 만든다(`claim_approval`, `complete_approval`, `update_task`, `migrate_*` 등).
   - **표준 구현은 7.1 한 곳에만 둔다.** 이 절의 이전 초안에 있던 `update_task` 중복 정의는 삭제했다(같은 함수를 두 곳에서 다르게 정의하면 소유자 검증·`version` 증가·로그 시점이 갈라진다). 모든 쓰기 RPC는 7.1의 골격을 따른다: `private.assert_human_owner()`(또는 `assert_pickle_caller()`) → 입력 검증 → `select ... for update` + `version` 비교 → 단일 `update`(버전은 트리거가 증가) → 같은 트랜잭션에서 `activity_logs`.
   - RPC는 `set search_path = ''`를 쓰고 모든 객체를 `public.`·`private.`로 명시한다(검색 경로 하이재킹 방지). 6.5절 표준을 따른다.
   - `actor`는 함수 내부에서 결정한다(본문 값 신뢰 금지). 사람 호출은 `'ceo'`, 벨라 토큰 호출은 `'pickle'`이며 요청 파라미터로 받지 않는다.
   - 로그는 **상태 변경과 같은 트랜잭션**에서 생성한다. 로그 insert가 실패하면 업무 변경도 함께 롤백된다.
3. **같은 트랜잭션**: 상태 변경과 로그는 하나의 함수·트랜잭션에서 처리한다. 로그 insert가 실패하면 상태 변경도 같이 롤백된다("기록 없이는 실행 없다").
4. **보완 트리거(선택)**: `approvals`·`tasks` 변경을 `before/after`로 자동 기록하는 트리거를 두면, 누가 어떤 경로로 바꿨든 기록이 남는다. RPC 외 경로를 완전히 막은 뒤에는 중복 기록을 피하기 위해 RPC 로그와 트리거 로그 중 **한 곳만** 남기도록 설계한다.
5. **재시도 기록**: 실패·재시도는 새 행으로 남긴다(덮어쓰기 금지). 같은 실행 묶음은 `request_id`로 연결한다.
6. **무결성 보조(선택)**: `prev_hash`/`row_hash` 해시 체인 또는 일별 앵커. 도입 여부는 V1.2에서 비용 보고 결정.

**추적 가능성 매트릭스**

| 사건 | 기록되는 것 | 키 |
|---|---|---|
| 승인 요청 | `approval.request` (요청자=ceo/pickle, 내용) | `request_id` |
| 승인·반려 | `approval.approve` / `approval.reject` (결정자=ceo, 시각) | `request_id` |
| 실행 선점 | `approval.claim` (pickle 토큰 id, 실행 키) | `idempotency_key`, `request_id` |
| 실행 성공 | `approval.execute` (`after`=결과 요약, 민감값 제외) | `idempotency_key` |
| 실행 실패 | `approval.execute_failed` (오류 코드, 재시도 가능 여부) | `idempotency_key` |
| 재시도 | `approval.retry` (이유, 이전 실패 참조) | `request_id` |
| 이관 | `migration.import` / `migration.rollback` (배치 ID, 건수, 해시) | `request_id` |

**검증 쿼리(구현 시)**

```sql
-- 1) 클라이언트 직접 쓰기 차단 확인: authenticated 역할로 insert 시도 → 42501
-- 2) 상태 변경 후 로그가 정확히 1건인지
select count(*) from public.activity_logs
 where entity_type='task' and entity_id = $1 and action='task.update' and created_at > now() - interval '1 minute';
-- 3) 로그 없는 상태 변경이 있는지(트리거 도입 시 0이어야 함)
-- 4) 실행 단계별 기록 완결성
select request_id, array_agg(action order by created_at)
  from public.activity_logs where action like 'approval.%'
 group by request_id having not ('approval.execute' = any(array_agg(action)) or 'approval.execute_failed' = any(array_agg(action)));
```

### 6.4 직접 테이블 경로(PostgREST) 통제 (TASK 06)

Supabase 클라이언트는 RPC뿐 아니라 `/rest/v1/<table>` 로 테이블을 직접 수정할 수 있다. RLS는 **행** 범위만 정하고, `version` 낙관적 잠금·상태 전이·멱등성은 막지 못한다. 따라서 권한을 다음처럼 좁힌다.

**A. 기본형(권장·가장 단순): 도메인 테이블은 읽기 전용**

```sql
revoke insert, update, delete on public.tasks, public.projects, public.approvals,
                    public.reports, public.knowledge, public.settings
  from authenticated, anon;
-- 모든 쓰기는 security definer RPC로만 (update_task, add_task, claim_approval, ...)
```

- 장점: 우회 경로가 구조적으로 없다. 클라이언트가 `version`·`status`를 직접 건드릴 수 없다.
- 단점: 쓰기 함수를 하나씩 만들어야 한다(필요한 것만: 업무 추가·수정·완료·삭제, 보고·지식 추가, 설정 변경).

**B. 부분 허용형(쓰기 함수를 다 만들기 어려울 때): 트리거 + 컬럼 권한**

```sql
-- 보호 컬럼은 직접 update 불가
revoke update (owner_id, version, created_at, updated_at, deleted_at,
               status, completed_at, done_changed_at, decided_at, execution_key)
  on public.tasks from authenticated;
```

- 가드 트리거는 **5.2.1의 `public.task_guard()` 하나**를 그대로 쓴다(여기에 다시 정의하지 않는다). 어떤 경로로 수정해도 소유자·`created_at`·`legacy_id` 불변, `version` 단일 증가, 상태 전이표 준수, `completed_at`·`done_changed_at` 관리가 강제된다.
- `todo`/`doing`을 쓰던 이전 초안 트리거는 **상태값 단일 정의(TASK 01)에 따라 삭제**했다. 직접 수정 경로에서도 갈 수 있는 상태는 5.2.1 전이표뿐이다.
- 단, 이 방식은 클라이언트가 `version`을 정확히 보내야 하므로 앱 코드가 우회 없이 동작해야 한다. **권장은 A안**이다.

**C. 공통 주의**

- `service_role`은 RLS를 우회한다. Edge Function이 `service_role`로 직접 테이블을 쓰지 말고, **같은 RPC를 호출**하게 한다(감사 로그·상태 가드가 함께 적용된다).
- `security definer` 함수는 `execute` 권한을 필요한 역할로만 준다(`public` 기본 전체 허용을 회수).
- Realtime 구독은 select만 사용하므로 A안에도 지장 없다.
- 모든 RPC는 `auth.uid()`(사람) 또는 피클 토큰(기계) 중 **하나를 검증**하고, 검증되지 않은 호출을 거부한다.

### 6.5 `SECURITY DEFINER` 표준과 호출자 검증 (TASK 03)

`SECURITY DEFINER` 함수는 함수 소유자(대개 `postgres`) 권한으로 동작해 RLS도, 테이블 권한도 우회한다. 따라서 "함수를 만들었으니 안전하다"가 성립하지 않는다. 다음 다섯 가지를 **모든** definer 함수에 빠짐없이 적용한다.

**1) 호출자 검증 — 두 갈래로 분리**

```sql
-- 단일 소유자 ID(허용목록이 정확히 1명일 때만 통과)
create or replace function private.owner_id()
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_n  integer;
  v_id uuid;
begin
  -- min(uuid) 는 PostgreSQL 에 없는 집계다. 값은 ORDER BY 로 하나를 고르고, 행 수는 따로 센다.
  select count(*) into v_n from private.app_owners o;
  if v_n <> 1 then
    raise exception 'owner_not_unique: %', v_n using errcode = 'P0001';
  end if;
  select o.user_id into v_id
    from private.app_owners o
   order by o.created_at asc, o.user_id asc
   limit 1;
  return v_id;
end;
$$;
revoke all on function private.owner_id() from public, anon, authenticated;

-- 사람(대표) 세션 전용 RPC의 첫 줄
create or replace function private.assert_human_owner()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_role text;
begin
  if (select auth.uid()) is null then
    raise exception 'not_authenticated' using errcode = '42501';
  end if;
  v_role := coalesce((select current_setting('request.jwt.claims', true))::jsonb->>'role', '');
  if v_role <> 'authenticated' then
    raise exception 'human_session_required' using errcode = '42501';
  end if;
  if not private.is_owner() then
    raise exception 'not_owner' using errcode = '42501';
  end if;
end;
$$;
revoke all on function private.assert_human_owner() from public, anon, authenticated;

-- 기계(벨라) 전용 RPC의 첫 줄
create or replace function private.assert_pickle_caller()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_role text;
begin
  v_role := coalesce((select current_setting('request.jwt.claims', true))::jsonb->>'role', '');
  if v_role <> 'service_role' then
    raise exception 'service_role_required' using errcode = '42501';
  end if;
end;
$$;
revoke all on function private.assert_pickle_caller() from public, anon, authenticated;
grant execute on function private.assert_pickle_caller() to service_role;
```

- `private.is_owner()`만으로는 부족하다. `is_owner()`는 "대표인가"만 보고, **어느 세션으로 들어왔는가**는 보지 않는다. 사람용/기계용을 나누고 두 경로를 섞지 않는다.
- `is_owner()`는 모든 사람용 RPC와 RLS 정책에서 빠짐없이 호출한다(한 곳이라도 빠지면 그 함수만 권한 상승 통로가 된다).

**2) 고정 `search_path` + 스키마 명시 참조**

- 모든 definer 함수: `set search_path = ''` (초안의 `= public, private, pg_temp`는 폐기 — 임시 스키마를 통한 객체 바꿔치기를 막기 위해 빈 값으로 고정).
- 함수 본문의 테이블·함수·`auth.uid()`·`now()`까지 모두 `public.`·`private.`·`auth.`·`pg_catalog.`로 명시한다. 예: `pg_catalog.now()`, `auth.uid()`.

**3) 기본 `EXECUTE` 회수, 역할별 부여**

```sql
-- 새로 만드는 함수에 대해 PUBLIC 기본 실행권을 주지 않는다(프로젝트 1회 설정)
alter default privileges for role postgres in schema public
  revoke execute on functions from public;
alter default privileges for role postgres in schema private
  revoke execute on functions from public;

-- 예: 사람용 RPC
revoke all on function public.update_task(uuid, integer, jsonb) from public, anon, authenticated;
grant execute on function public.update_task(uuid, integer, jsonb) to authenticated;

-- 예: 기계(벨라)용 RPC
revoke all on function public.claim_approval(uuid, text, text) from public, anon, authenticated;
grant execute on function public.claim_approval(uuid, text, text) to service_role;
```

- "허용하지 않은 RPC 호출 차단"은 두 겹이다: (a) **없는 함수·권한 없는 함수는 호출 자체가 거부**되고, (b) 새 함수를 만들 때도 기본 `EXECUTE`가 `public`에 붙지 않는다.
- `anon`에는 어떤 도메인 RPC의 `execute`도 주지 않는다(비로그인 0).

**4) 사람용과 벨라용 경로 분리**

| 구분 | 인증 근거 | DB 역할 | RPC 예 | 허용 작업 |
|---|---|---|---|---|
| 사람(대표) | Supabase Auth 세션(`auth.uid()` + `private.app_owners`) | `authenticated` | `update_task`, `create_task`, `set_setting`, `decide_approval` | 업무·메모·설정 수정, 결재 승인/반려 |
| 기계(벨라) | Edge Function이 검증한 피클 토큰(`p_token_id`로 식별자만 전달) | `service_role`(함수 내부만) | `claim_approval`, `complete_approval`, `pickle_update_task` | 승인된 결재 선점·실행 기록, 허용 필드 업무 변경 |
| 시스템 | 스케줄러 | `service_role` | `reconcile_stale_executions` | 정합성 점검·로그 기록 |

- 결재 **승인**은 사람용 RPC(`decide_approval`, `authenticated` 전용)다. 벨라는 승인할 수 없다(9.3 매트릭스).
- 벨라용 RPC는 `p_token_id`를 받지만 토큰 원문·해시는 받지 않는다. 검증은 Edge Function이 하고, DB는 ":이 토큰 id로 왔다"는 사실만 로그에 남긴다.

**5) `service_role` 노출 금지**

- `service_role` 키는 Edge Function 시크릿에만 둔다. 클라이언트(`index.html`)·저장소·로그·대화·스크린샷·이슈 어디에도 넣지 않는다.
- 저장소가 공개이므로 `index.html`에 들어간 모든 문자열은 공개된다: 클라이언트는 `SUPABASE_URL` + `anon`만 쓴다(4.2).
- 벨라에게는 `service_role`을 주지 않는다. 벨라는 자기 토큰으로 `pickle-api`를 호출하고, 함수가 그 토큰을 검증한 뒤에만 `service_role` RPC를 호출한다(9.2).
- `service_role`은 RLS를 우회하므로, 그 키로 테이블을 직접 쓰는 코드는 **코드리뷰에서 금지**한다(12.2 C15).

**모든 쓰기 RPC 공통 체크리스트** (함수 하나 만들 때마다 확인)

- [ ] 첫 줄에 `private.assert_human_owner()` 또는 `private.assert_pickle_caller()`
- [ ] `set search_path = ''` + 모든 객체 스키마 명시
- [ ] `owner_id`를 요청에서 받지 않고 `auth.uid()` 또는 `private.owner_id()`로 고정
- [ ] 입력 검증(필드 화이트리스트·길이·enum·날짜 형식)
- [ ] `select ... for update` + `version` 비교(낙관적 잠금)
- [ ] `version` 직접 쓰기 금지(트리거 단일 경로)
- [ ] 같은 트랜잭션에서 `activity_logs` insert, `actor`·`token_id`는 서버 결정
- [ ] `revoke all ... from public, anon, authenticated` 후 필요한 역할에만 `grant execute`
- [ ] 테스트: 비인가 역할로 호출 → `42501`(12.2 B·C)

---

## 7. 동시성 제어 (낙관적 잠금)

### 7.1 규칙과 표준 `update_task` (TASK 02 단일 정의)

- 모든 수정 요청은 클라이언트가 읽은 `version`을 함께 보낸다.
- 서버는 `where id = $1 and owner_id = <고정 소유자> and version = $expected` 로 갱신하고, 영향 행이 0이면 **충돌**로 간주한다(`40001`).
- `version`·`updated_at`은 **가드 트리거(5.2.1)만** 증가시킨다. RPC는 `version`을 `set`하지 않는다.
- 잠금은 `select ... for update`로 먼저 잡고 비교한다(두 요청이 동시에 통과하는 창을 없엔다).
- **키 생략 = 변경 없음, 명시적 `null` = `NULL`로 변경**. 기한·상세·프로젝트 연결을 지우는 요청이 "변경 없음"으로 무시되지 않게 한다.
- 허용 필드 외 키가 오면 **오류**다(오타로 조용히 무시되는 필드가 없게).
- 업무 변경과 `activity_logs` 기록은 **같은 트랜잭션**이다.

**patch 해석 도우미** (키 존재 여부를 구분)

```sql
create or replace function private.patch_text(p_patch jsonb, p_key text, p_current text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when p_patch ? p_key then nullif(p_patch->>p_key, '') else p_current end;
$$;

create or replace function private.patch_date(p_patch jsonb, p_key text, p_current date)
returns date
language sql
immutable
set search_path = ''
as $$
  select case when p_patch ? p_key then nullif(p_patch->>p_key, '')::date else p_current end;
$$;

revoke all on function private.patch_text(jsonb, text, text) from public, anon, authenticated;
revoke all on function private.patch_date(jsonb, text, date) from public, anon, authenticated;
-- 두 함수는 아래 definer RPC 본문에서만 쓰인다(호출자에게 실행권을 주지 않음).
```

- `{"due_date": null}` → `due_date = NULL`(기한 삭제)
- `{}` 또는 `due_date` 키 없음 → 기존 값 유지
- `{"due_date": "2026-12-05"}` → 변경
- 빈 문자열은 `NULL`로 정규화한다(앱의 `due: ""` 호환).

**표준 함수** (이 정의 하나만 존재한다. 6.3절의 중복 정의는 삭제됨)

```sql
create or replace function public.update_task(
  p_id uuid,
  p_expected_version integer,
  p_patch jsonb
) returns public.tasks
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.tasks;
  v_new public.tasks;
begin
  -- 1) 호출자 검증 (사람 세션 전용, 모든 사람용 RPC와 동일한 첫 줄)
  perform private.assert_human_owner();

  -- 2) 입력 검증
  if p_patch is null or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'invalid_patch' using errcode = '22023';
  end if;
  if exists (
    select 1 from jsonb_object_keys(p_patch) as t(k)
     where k not in ('title','detail','status','priority','assignee','due_date','metadata')
  ) then
    raise exception 'unknown_field' using errcode = '22023';
  end if;
  if p_patch ? 'status' and p_patch->>'status' is not null
     and not exists (
       select 1 from unnest(enum_range(null::public.task_status)) as st(v)
        where v::text = p_patch->>'status'
     ) then
    raise exception 'invalid_status: %', p_patch->>'status' using errcode = '22023';
  end if;
  if p_patch ? 'title' and (
       p_patch->>'title' is null
       or char_length(p_patch->>'title') not between 1 and 500
     ) then
    raise exception 'invalid_title' using errcode = '22023';
  end if;

  -- 3) 행 잠금 + 낙관적 잠금 비교
  select * into v_old from public.tasks t
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.deleted_at is null
   for update;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;
  if v_old.version <> p_expected_version then
    raise exception 'version_conflict: expected %, current %', p_expected_version, v_old.version
      using errcode = '40001';
  end if;

  -- 4) 갱신 (version은 트리거가 증가, 상태·완료 시각도 트리거가 관리)
  update public.tasks t set
    title    = private.patch_text(p_patch, 'title',    t.title),
    detail   = private.patch_text(p_patch, 'detail',   t.detail),
    status   = case when p_patch ? 'status' and p_patch->>'status' is not null
                    then (p_patch->>'status')::public.task_status
                    else t.status end,
    priority = case when p_patch ? 'priority' and p_patch->>'priority' is not null
                    then (p_patch->>'priority')::smallint
                    else t.priority end,
    assignee = private.patch_text(p_patch, 'assignee', t.assignee),
    due_date = private.patch_date(p_patch, 'due_date', t.due_date),
    metadata = case when p_patch ? 'metadata'
                    then coalesce(p_patch->'metadata', '{}'::jsonb)
                    else t.metadata end
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.version = p_expected_version
     and t.deleted_at is null
  returning * into v_new;

  if v_new.id is null then
    raise exception 'version_conflict' using errcode = '40001';
  end if;

  -- 5) 같은 트랜잭션에서 감사 로그 (actor은 서버 결정)
  insert into public.activity_logs (
    owner_id, actor, action, entity_type, entity_id, before, after, channel
  ) values (
    (select auth.uid()),
    'ceo',
    case when v_old.status is distinct from v_new.status
         then 'task.status_change' else 'task.update' end,
    'task',
    v_new.id::text,
    to_jsonb(v_old) - 'owner_id',
    to_jsonb(v_new) - 'owner_id',
    'web'
  );

  return v_new;
end;
$$;

revoke all on function public.update_task(uuid, integer, jsonb) from public, anon, authenticated;
grant execute on function public.update_task(uuid, integer, jsonb) to authenticated;
```

- `actor`를 파라미터로 받지 않는다. 받으면 호출자가 "내가 대표였다"고 쓰는 것과 같다.
- `completed_at`·`done_changed_at`은 RPC가 `set`하지 않는다. 상태를 바꾸면 트리거가 처리한다(단일 경로).
- 같은 요청을 두 번 보내면 두 번째는 `version_conflict`로 끝난다(부수효과 없음). 수정의 멱등성은 `version`이 담당하며, 별도 `idempotency_key`를 두지 않는다(중복 행을 만드는 **생성**에만 쓴다).
- 직접 테이블 수정은 6.4 A안으로 막는다. 허용하지 않은 RPC는 `execute` 권한이 없어 호출 단계에서 거부된다.
- 업무 생성은 `public.create_task(p_part_id, p_title, p_detail, p_due_date, p_idempotency_key)`로 두고, `insert ... on conflict (owner_id, idempotency_key) do nothing returning *`로 같은 키 재요청에 같은 행을 돌려준다.
- `part_id`는 수정 patch 허용 필드가 아니다(파트 이동은 `legacy_id`·집계 의미가 바뀌므로, 필요해지면 별도 RPC `move_task`로 설계하고 `activity_logs`에 이전/이후 파트를 남긴다).

### 7.2 충돌 처리(클라이언트)

1. `40001` 수신 → 최신 행을 재조회.
2. 필드가 겹치지 않으면 자동 병합(예: 메모만 수정 + 다른 기기는 체크만 변경).
3. 같은 필드가 다르면 **덮어쓰지 않고** 양쪽 값을 사용자에게 보여 주고 선택받는다.
4. 모든 병합·선택은 `activity_logs`에 `task.merge_conflict`로 남긴다.

### 7.3 예방

- 편집 화면 진입 시 `version` 고정, 저장 시 갱신.
- 장시간 열어 둔 화면은 저장 전에 `HEAD` 조회로 변경 여부 확인.
- Realtime 구독으로 다른 기기 변경을 즉시 반영(선택).
- 대량 이관은 낙관적 잠금 대신 배치 단위 upsert + 검증(11절).

### 7.4 동시성 우회 경로 점검 (TASK 06)

| 경로 | 낙관적 잠금 | 상태 전이 가드 | 멱등성 | 판단 |
|---|---|---|---|---|
| 웹 → RPC(`update_task` 등) | ✅ `version` 조건 | ✅ 함수 + 트리거 | ✅ `idempotency_key` | 표준 경로 |
| 웹 → PostgREST 테이블 직접 수정 | ❌ 무시 가능 | ❌ 무시 가능 | ❌ | **차단**: 테이블 쓰기 권한 회수(6.4 A안) |
| 피클 → Edge Function → `service_role` | 함수에 달림 | 함수에 달림 | 함수에 달림 | **직접 테이블 쓰기 금지, 같은 RPC 호출만 허용** |
| 피클 → RPC 직접 | ✅ | ✅ | ✅ | 허용(토큰 검증 하) |
| 스케줄러·정리 작업 | — | ✅ 상태 전이만 | ✅ `request_id` | `system` 행으로 기록 |

- 핵심 규칙: **상태를 바꾸는 모든 경로는 RPC를 지나고, RPC는 `version`을 받는다.** 예외는 이관 배치(배치 ID + 검증)뿐이다.
- `before update` 트리거는 "비상 브레이크"다. RPC가 실수로 `version`을 빼먹어도 DB가 거부한다(6.4 B안 트리거).
- 6.4 A안(읽기 전용)을 채택하면 7.4의 두 번째 행은 아예 불가능해진다. **V1.2는 A안으로 시작한다.**

---

## 8. 멱등성 · 중복 실행 방지

### 8.1 왜 필요한가

승인된 결재는 외부 부수효과(메일 발송, 주문, 신청, 정산)를 동반할 수 있다. 네트워크 재시도·중복 폴링·동시 실행으로 같은 일이 두 번 실행되면 되돌릴 수 없다. 따라서 "실행 의도"와 "실행"을 분리하고, 실행은 **한 번만 성공**하도록 설계한다.

### 8.2 3중 방어

| 층 | 수단 | 막는 것 |
|---|---|---|
| 1 | 요청 `idempotency_key` (unique) | 같은 요청의 중복 생성 |
| 2 | 상태 전이 가드 + 원자적 선점(claim) | 같은 결재의 동시 실행 |
| 3 | 실행 기록 unique + 외부 호출 재확인 | 재시도로 인한 2차 실행 |

### 8.3 원자적 선점(claim) — 신규 선점과 기존 상태를 구분해 반환 (TASK 06)

이전 초안의 문제: 같은 `idempotency_key` 재요청에 기존 행을 그대로 돌려주기만 해서, 호출자가 "내가 지금 선점한 것인가, 이미 실행 중인 것을 조회한 것인가"를 구분할 수 없었다. 구분하지 못하면 **조회 응답을 받고 외부 실행을 또 하는 사고**가 난다. 그래서 반환값에 `claim_result`를 명시한다.

| `claim_result` | 의미 | 호출자(벨라)가 할 일 |
|---|---|---|
| `claimed` | 이번 호출이 **새로 선점**했다 | 이때만 외부 실행을 시작한다 |
| `already_claimed` | 같은 키로 이미 선점됐고, 실행 중(`executing`/`reconciling`)이다 | **외부 실행 금지.** 상태를 조회하고 기다린다 |
| `already_completed` | 같은 키로 이미 실행이 끝났다(`executed`/`failed`) | **외부 실행 금지.** 저장된 결과를 그대로 쓴다 |
| `not_claimable` | 다른 키가 선점했거나, 승인 상태·기한 때문에 선점 불가 | 실행 금지. 대표에게 보고 |

```sql
create or replace function public.claim_approval(
  p_approval_id uuid,
  p_idempotency_key text,
  p_token_id text
) returns table (claim_result text, approval public.approvals)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_owner uuid;
  v_row   public.approvals;
begin
  -- 1) 호출자 검증: 기계(벨라) 경로만. 사람 세션으로는 호출 불가(승인과 실행의 분리)
  perform private.assert_pickle_caller();
  if p_idempotency_key is null or char_length(p_idempotency_key) < 8 then
    raise exception 'idempotency_key_required' using errcode = '22023';
  end if;

  v_owner := private.owner_id();

  select * into v_row from public.approvals a
   where a.id = p_approval_id and a.owner_id = v_owner;
  if not found then
    raise exception 'not_found' using errcode = 'P0002';
  end if;

  -- 2) 같은 키로 이미 선점된 경우: 상태만 알려 주고 절대 재실행을 유도하지 않는다
  if v_row.execution_key = p_idempotency_key then
    return query select case
      when v_row.status in ('executed','failed') then 'already_completed'
      else 'already_claimed'
    end::text, v_row;
    return;
  end if;

  -- 3) 다른 키가 이미 선점한 경우
  if v_row.execution_key is not null then
    return query select 'not_claimable'::text, v_row;
    return;
  end if;

  -- 4) 새 선점 (동시 호출 중 하나만 성공)
  update public.approvals a
     set status = 'executing',
         execution_key = p_idempotency_key,
         execution_started_at = pg_catalog.now()
   where a.id = p_approval_id
     and a.owner_id = v_owner
     and a.status = 'approved'
     and a.execution_key is null
     and (a.expires_at is null or a.expires_at > pg_catalog.now())
  returning * into v_row;

  if v_row.id is null then
    select * into v_row from public.approvals a
     where a.id = p_approval_id and a.owner_id = v_owner;
    return query select 'not_claimable'::text, v_row;
    return;
  end if;

  insert into public.activity_logs (
    owner_id, actor, action, entity_type, entity_id,
    idempotency_key, request_id, channel, token_id, after
  ) values (
    v_owner, 'pickle', 'approval.claim', 'approval', p_approval_id::text,
    p_idempotency_key, pg_catalog.gen_random_uuid()::text, 'pickle', p_token_id,
    jsonb_build_object('status','executing','claim_result','claimed')
  );

  return query select 'claimed'::text, v_row;

  exception when unique_violation then
    -- 같은 execution_key가 다른 결재에 이미 쓰인 경우(전역 unique)
    select * into v_row from public.approvals a where a.execution_key = p_idempotency_key;
    return query select 'not_claimable'::text, v_row;
end;
$$;

revoke all on function public.claim_approval(uuid, text, text) from public, anon, authenticated;
grant execute on function public.claim_approval(uuid, text, text) to service_role;
```

- `update ... where status='approved' and execution_key is null` 는 원자적이므로 동시에 두 호출이 와도 하나만 `claimed`를 받고 나머지는 `not_claimable`이 된다.
- **`claimed`가 아닌 응답에서는 외부 실행을 하지 않는다.** 이 규칙을 함수 반환값으로 강제한다(벨라 쪽 구현 규칙, 8.7).
- `p_token_id`는 로그 식별자다. 토큰 원문·해시는 받지 않는다(9.5).

### 8.4 상태 전이 가드

```sql
create or replace function public.approval_transition_guard()
returns trigger
language plpgsql
as $$
declare
  allowed boolean;
begin
  if new.status = old.status then
    return new;
  end if;

  allowed := case old.status
    when 'pending'     then new.status in ('approved','rejected','expired','canceled')
    when 'approved'    then new.status in ('executing','canceled','expired')
    when 'executing'   then new.status in ('executed','failed','reconciling')
    when 'reconciling' then new.status in ('executed','failed','approved')
    when 'failed'      then new.status in ('approved','canceled')
    else false
  end;

  if not allowed then
    raise exception 'invalid_transition: % -> %', old.status, new.status using errcode = 'P0001';
  end if;

  -- 승인/반려는 결정 시각과 결정자를 남긴다
  if new.status in ('approved','rejected') and old.status = 'pending' then
    new.decided_at := coalesce(new.decided_at, now());
  end if;

  return new;
end;
$$;

create trigger approvals_transition before update of status on public.approvals
  for each row execute function public.approval_transition_guard();
```

### 8.5 실행 완료 기록

```sql
create or replace function public.complete_approval(
  p_approval_id uuid,
  p_execution_key text,
  p_ok boolean,
  p_result jsonb,
  p_token_id text
) returns public.approvals
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row public.approvals;
begin
  perform private.assert_pickle_caller();

  update public.approvals a
     set status = case when p_ok then 'executed' else 'failed' end,
         execution_result = coalesce(p_result, '{}'::jsonb)
   where a.id = p_approval_id
     and a.owner_id = private.owner_id()
     and a.status in ('executing','reconciling')
     and a.execution_key = p_execution_key
  returning * into v_row;

  if v_row.id is null then
    -- 이미 완료됐거나 키·상태가 맞지 않음. 재실행이 아니라 “상태 조회”로 처리한다.
    raise exception 'execution_mismatch' using errcode = 'P0001';
  end if;

  insert into public.activity_logs (
    owner_id, actor, action, entity_type, entity_id,
    idempotency_key, request_id, channel, token_id, after
  ) values (
    private.owner_id(), 'pickle',
    case when p_ok then 'approval.execute' else 'approval.execute_failed' end,
    'approval', p_approval_id::text,
    p_execution_key, pg_catalog.gen_random_uuid()::text, 'pickle', p_token_id,
    coalesce(p_result, '{}'::jsonb)
  );
  return v_row;
end;
$$;

revoke all on function public.complete_approval(uuid, text, boolean, jsonb, text) from public, anon, authenticated;
grant execute on function public.complete_approval(uuid, text, boolean, jsonb, text) to service_role;
```

- 다시 말해 `complete_approval`은 **결과를 기록하는 함수**이지 "실행해 주는 함수"가 아니다. 실행은 벨라가 외부에서 하고, DB는 결과만 받는다.
- `execution_mismatch`를 받은 벨라는 재실행하지 않고 `claim_approval`을 같은 키로 다시 불러 `already_completed`/`already_claimed`를 확인한다.

### 8.6 실패·중단·모호 상태 처리 (TASK 06)

| 상황 | 판정 기준 | 처리 |
|---|---|---|
| 외부 호출이 명확히 실패(거부·오류 코드) | 벨라가 오류 수신 | `complete_approval(ok=false)`로 `failed` + 오류 코드 기록. **자동 재실행 금지** |
| 외부 호출 성공 + DB 기록 실패 | 벨라가 성공 응답을 받았는데 `complete_approval`이 실패/타임아웃 | 행은 `executing`으로 남는다. 벨라는 성공 응답(외부 영수증 ID·결과)을 로컬 보관 후 `complete_approval`을 **같은 `execution_key`로 재시도**한다. DB 기록은 재시도해도 결과가 하나만 남는다(같은 키·같은 상태 전이) |
| 타임아웃·응답 없음(상태 불명) | `execution_started_at` + 15분 경과 & 외부 결과 미확인 | `reconciling`으로 전환(외부 재조회 전). **`failed`로 단정하지 않는다** |
| 프로세스 중단(워커 사망) | `executing` 15분 초과 | 정합성 점검(`reconcile_stale_executions`)이 외부 상태를 먼저 조회한 뒤 `executed`/`failed`로 정리 |
| 외부 상태 조회 불가 | 제공자가 조회 API 없음 | `reconciling` 유지 + CEO 보고. 재실행 여부는 **CEO 결정**(자동 없음) |
| 재시도 필요 | 외부 결과 “미실행”이 확인된 경우만 | 같은 `execution_key` + 외부 멱등키로 재실행. 새 키 발급 금지(8.7) |

- 모든 재시도는 같은 `idempotency_key`(= `execution_key`)를 재사용한다. 새 키를 발급하면 같은 일을 두 번 할 수 있다.
- `failed`는 자동 재실행하지 않는다. 외부 상태를 먼저 확인하고, 필요하면 대표가 재승인(`failed → approved`)한다.

### 8.7 외부 실행 정합성 — DB 선점과 외부 멱등키의 분리 (V1.4 준비, TASK 06)

**두 가지 다른 것을 섮지 않는다**

| 층 | 수단 | 막는 것 | 막지 못하는 것 |
|---|---|---|---|
| DB 선점 | `approvals.execution_key`(전역 unique) + 상태 전이 | **우리 시스템 안의 두 워커**가 같은 결재를 동시에 실행 | 이미 나간 외부 요청의 중복 |
| 외부 멱등키 | 제공자(메일·주문·신청 API)에 전달하는 idempotency key = `execution_key` | 재시도·재접속으로 같은 부수효과가 두 번 생기는 것 | 우리 쪽 두 워커의 경쟁(제공자가 받기 전에 둘 다 보냄) |

- 둘 중 하나만으로는 부족하다. **DB에서 한 번만 집어가고(claim), 외부에도 같은 키를 전달해 한 번만 실행되게 한다.**
- 제공자가 멱등키를 지원하지 않으면: 재시도 전에 **조회(결과 대조)** 를 강제하고, 조회가 불가능하면 자동 재시도를 금지한다(8.6).
- 외부 키 유도: `external_key = 'boffice:' + execution_key` — 우리 쪽 키를 그대로 노출하지 않으면서 1:1 대응을 유지한다.

**실행 순서(벨라)**

```
1. claim_approval(id, execution_key, token_id)
   → claimed가 아니면 여기서 중단(외부 호출 없음)
2. (선택) 실행 직전 메모를 로컬 영수증 파일에 기록(approval_id, execution_key, 시도 시각)
3. 외부 API 호출 (external_key 전달)
4. 성공/실패 응답을 complete_approval(...)로 기록
   - 기록 실패 → 같은 execution_key로 재시도(성공 응답 보관분 사용)
5. 결과 요약을 activity_logs에 남기고 종료
```

**정합성 점검 함수(설계)**

```sql
-- 15분 넘게 executing에 머문 결재를 reconciling으로 옮기고, 외부 조회 대상으로 넘긴다.
-- 실제 외부 조회는 Edge Function이 하고, 결과만 complete_approval로 되돌린다.
create or replace function public.reconcile_stale_executions(p_timeout_minutes integer default 15)
returns setof public.approvals
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.assert_pickle_caller();
  return query
  with moved as (
    update public.approvals a
       set status = 'reconciling',
           execution_result = coalesce(a.execution_result, '{}'::jsonb)
                            || jsonb_build_object('reconcile','timeout',
                                                  'since', a.execution_started_at)
     where a.owner_id = private.owner_id()
       and a.status = 'executing'
       and a.execution_started_at < pg_catalog.now() - pg_catalog.make_interval(mins => p_timeout_minutes)
    returning a.*
  )
  select * from moved;
end;
$$;

revoke all on function public.reconcile_stale_executions(integer) from public, anon, authenticated;
grant execute on function public.reconcile_stale_executions(integer) to service_role;
```

- 정합성 점검은 `system` 액터로 `activity_logs`에 `approval.reconcile`을 남긴다(구현 시 같은 트랜잭션에 추가).
- 이 단계는 **V1.4 구현 범위**다. 이번 단계에서는 실제 외부 실행 기능을 만들지 않는다(설계만).

---

## 9. Bella(피클) 연동 최소 권한 설계

### 9.1 원칙

- Bella(CHIEF & COO, 실행 담당)는 `service_role` 키를 받지 않는다.
- Bella는 **허용된 RPC만** 호출한다. 테이블 직접 쓰기는 막고, RPC가 검증·기록을 담당한다.
- 승인·삭제·설정 변경은 Bella 권한에 없다.
- 토큰은 Bella 측 시크릿 저장소에만 두고, 저장소·로그·대화에 남기지 않는다.

### 9.2 연동 방식(권장안)

```
피클 ──HTTPS──▶ Edge Function `pickle-api` (verify_jwt=false, 자체 토큰 검증)
                        │  토큰 해시 비교 + 허용 action 화이트리스트 + 레이트리밋
                        ▼
                 service_role (서버 내부에서만)
                        │
                        ▼
                 제한된 RPC / 쿼리 (owner_id 고정)
```

- `pickle-api`는 요청 본문의 `action`만 허용 목록과 대조한다.
- 함수가 `service_role`로 호출하는 RPC는 **벨라용으로만 `grant execute`된 것**이다(`claim_approval`, `complete_approval`, `pickle_update_task`, `reconcile_stale_executions`). 사람용 RPC(`update_task`, `decide_approval`, `set_setting`)는 `service_role`로 호출해도 `assert_human_owner()`에서 거부된다(6.5).
- RPC에는 `p_token_id`만 넘긴다(토큰 원문·해시 아님). DB는 "어느 토큰으로 왔는가"를 `activity_logs.token_id`에 남긴다.
- 토큰은 `PICKLE_TOKEN_SHA256` 시크릿과 비교한다(원문 저장 금지).
- 요청 크기 상한, 분당 호출 상한, `request_id` 중복 차단.
- 함수 로그에는 `request_id`, `action`, 결과 코드만 남긴다(본문·개인정보 제외).

### 9.3 권한 매트릭스

| 작업 | CEO(웹) | Bella(피클) | 비고 |
|---|---|---|---|
| 업무 조회 | ✅ | ✅ (본인 owner 고정) | |
| 업무 생성·상태 변경 | ✅ | ✅ (허용 필드만) | `assignee`, `status`, `detail` |
| 업무 삭제 | ✅ | ❌ | 대표만 |
| 결재 요청 생성 | ✅ | ✅ | `requested_by='pickle'` |
| 결재 승인·반려 | ✅ | ❌ | 대표 세션만 |
| 승인된 결재 실행(claim) | — | ✅ | `execution_key` 필수 |
| 실행 결과 기록 | — | ✅ | `complete_approval` |
| 보고서 작성 | ✅ | ✅ | `source='pickle'` |
| 지식 기록 | ✅ | ✅ | `source='pickle'` |
| 설정 변경 | ✅ | ❌ | |
| `activity_logs` 조회 | ✅ | ✅ (읽기) | 수정·삭제 불가 |
| 시크릿 조회 | — | ❌ | 어느 쪽도 API로 조회 불가 |

### 9.4 대안과 비교

| 방식 | 장점 | 단점 | 판단 |
|---|---|---|---|
| Edge Function + 자체 토큰 (권장) | 키 노출 없음, 화이트리스트 통제, 감사 용이 | 함수 운영 필요 | V1.4 채택 |
| `service_role` 키를 피클에 직접 전달 | 구현 단순 | 유출 시 전체 데이터 | **금지** |
| 별도 기계용 Auth 계정 + RLS | 추가 인프라 없음 | 권한 세분화 어려움, 계정 관리 부담 | 차선 |
| DB 직접 접속(psql) | 유연 | 비밀번호 관리·네트워크 노출 | 비권장 |

### 9.5 토큰 수명·교체·폐기 (TASK 04)

**발급**

- 발급은 **수동·1회**: 무작위 32바이트(256bit)를 만들어 한 번만 표시하고, 서버에는 `sha256(token + pepper)`만 저장한다(`PICKLE_TOKEN_SHA256`). 원문은 어디에도 남기지 않는다.
- 토큰 식별을 위해 `PICKLE_TOKEN_ID`(예: `pk_2026-11-28_a`)를 함께 저장한다. 로그에는 ID만 남긴다.
- 피클 측 저장소(시크릿 매니저)에만 원문을 넣고, 저장소·이슈·대화·스크린샷에 넣지 않는다.

**수명**

| 항목 | 값 | 이유 |
|---|---|---|
| 기본 수명 | **90일** | 장기 유출 위험과 교체 부담의 균형 |
| 교체 시작 | 만료 **30일 전** | 새 토큰 병행 기간을 두어 무중단 |
| 병행(유예) | **7일** | 양쪽 토큰 허용, 이후 구 토큰 거부 |
| 유휴 폐기 | 30일 미사용 시 알림, 60일 미사용 시 폐기 | 잊힌 토큰 제거 |
| 만료 토큰 | 자동 거부(`401 token_expired`), 연장 금지 | 장기 토큰 재사용 방지 |

**교체 순서(무중단)**

1. 새 토큰 발급 → Edge Function 시크릿에 `PICKLE_TOKEN_SHA256_NEXT`·`PICKLE_TOKEN_ID_NEXT` 추가.
2. 피클 측 시크릿에 새 토큰 반영 → 테스트 호출 1회(읽기 action).
3. 양쪽 토큰 허용 상태로 7일 운영(로그에 사용된 `token_id` 기록).
4. 구 토큰 제거 → `_NEXT` 값을 현재 값으로 승격.
5. `activity_logs`에 `system.token.rotate` 기록(토큰 원문 제외).

**폐기**

- 즉시 폐기: 시크릿에서 해당 `token_id`를 제거하고 재배포(수 초~수십 초).
- 폐기 후 확인: 구 토큰으로 호출 → `401` 이어야 한다. `200`이면 배포 미반영.
- 폐기 사유: 의심·유출·담당 변경·미사용·프로젝트 종료.

### 9.6 사고 대응 절차 (유출·오용 의심 시)

**탐지 신호**

- 호출량 급증(분당 상한 도달), 실패율 급증(401/403 다수), 허용 목록 밖 `action` 시도.
- 평소와 다른 IP·리전·User-Agent, `request_id` 없는 호출, 업무 외 시간대 집중.
- `activity_logs`에 설명되지 않는 외부 효과(메일 발송·주문 등).

**대응(목표 1시간 내 차단)**

| 단계 | 조치 | 담당 |
|---|---|---|
| 1 | 해당 `token_id` 즉시 폐기(시크릿 제거·재배포) | CEO 또는 CHIEF & COO |
| 2 | `activity_logs`에서 해당 토큰의 전 기간 호출 추출(`actor`·`token_id`·`action`·시각) | CHIEF & COO |
| 3 | 외부 부수효과 확인(발송·결제·신청이 있었는지, 중복 실행 여부) | CHIEF & COO |
| 4 | 영향 범위 보고(언제부터·몇 건·무엇을) + 필요 시 CEO 결정으로 되돌리기 | CTO & CSO 검수 → CEO |
| 5 | 원인 수정(권한·검증·레이트리밋) 후 새 토큰 발급·시크릿 재설정 | CHIEF & COO |
| 6 | 재발 방지 기록(문서·테스트 추가) | CTO & CSO |

- 토큰 유출 시 최악의 범위는 **화이트리스트 안의 읽기·업무 상태 변경뿐**이다. 승인·삭제·설정 변경·시크릿 조회는 토큰으로 불가능하도록 설계되어 있어야 한다(9.3 매트릭스).
- 사고 조사 중에도 `activity_logs`를 지우지 않는다(보존이 증거다).

### 9.7 실행 범위 초과(scope creep)·비인가 실행 방지

| 위험 | 통제 |
|---|---|
| 허용 목록 밖 `action` | 서버 화이트리스트 대조, 미등록 action은 `400` |
| 다른 사용자·다른 owner 지정 | `owner_id`를 요청 본문에서 받지 않고 서버가 고정 |
| 임의 필드 덮어쓰기 | action별 허용 필드 목록(`assignee`, `status`, `detail` 등)만 반영 |
| 대량 반복 호출 | 분당 상한·요청 크기 상한·동시 실행 상한 |
| 승인 없이 실행 | `approved` 상태 + 유효 `execution_key` 없으면 실행 RPC 거절 |
| 중복 실행 | `idempotency_key` unique + 원자적 선점 |
| 설정·시크릿 열람 | API에 해당 action 자체를 두지 않음 |
| 권한 상승 요구 | 피클이 자기 권한 변경을 요청하는 경로 없음(변경은 CEO 직접) |
| 조용한 범위 확장 | 새 action·필드 추가는 CTO 검수 + CEO 승인 항목으로 문서화 |

- 피클이 해야 할 일이 설계 범위를 넘으면 **실행하지 않고 제안**한다. 제안은 `approvals` 요청으로 올리고, 승인은 CEO 세션에서만 이루어진다.
- 월 1회 `activity_logs`에서 피클 호출 내역을 검토해 허용 범위 이탈이 없는지 확인한다(검토 결과는 보고에 남긴다).

---

## 10. 개인정보와 소스코드 분리

| 데이터 | 위치 | 저장소 포함 |
|---|---|---|
| 앱 코드·스키마·정책 | Git 저장소 | ✅ |
| 업무 제목·메모·보고 내용 | DB(RLS) | ❌ |
| 가계·금액·예약번호 등 개인 데이터 | DB(RLS) 또는 피클 측 저장소 | ❌ |
| API 키·`service_role`·토큰 | Edge Function 시크릿 / 피클 시크릿 | ❌ |
| 이관 백업 JSON | 사용자 기기·개인 클라우드 | ❌ |
| 샘플·테스트 데이터 | 저장소(익명화) | ✅ (실데이터 아님) |

- 저장소에 예시가 필요하면 `PART-01`, `예시 금액`, `user@example.com` 같은 자리표시자를 쓴다.
- 화면에 표시되는 데이터는 인증 후 RLS를 통과한 행뿐이다. `noindex`는 이 보호에 기여하지 않는다.

---

## 11. 기존 `localStorage` 이관 설계 (아이폰 vs PC)

### 11.1 현재 상태 — 저장되는 전 필드와 목적지 매핑표 (TASK 04)

- `b-office-v1` 키 하나에 전체 상태가 들어 있다(V1.1 `index.html` 855행~ 확인). 아이폰 Safari와 PC Chrome은 **서로 다른 저장소**를 가지며, 어느 쪽이 최신인지 알 수 없다.
- 저장 구조는 정확히 다음과 같다(`version`, `motion`, `links{chatgpt,hixfield}`, `parts{7개}×{memo, tasks[{id,text,due,done}]}`).

```json
{
  "version": 1,
  "motion": true,
  "links": { "chatgpt": "https://chatgpt.com", "hixfield": "" },
  "parts": {
    "chief": { "memo": "...", "tasks": [ { "id": "chief-0", "text": "...", "due": "12/05", "done": false } ] },
    "...": { "memo": "", "tasks": [] }
  }
}
```

**전 필드 → 목적지** (하나라도 빠지면 데이터 손실로 본다)

| # | localStorage 경로 | 앱에서의 의미 | 목적지 | 변환 규칙 |
|---|---|---|---|---|
| 1 | `version` | 저장 스키마 버전(현재 1) | 이관 결과 `metadata.source_schema_version` + `settings 'migration.state'` | 이관 근거로만 기록(업무 데이터 아님) |
| 2 | `motion` | 모션 ON/OFF | `settings` key `ui.motion` = `{"enabled": bool}` | 그대로 |
| 3 | `links.chatgpt` | 작업실 GPT 링크 | `settings` key `links.chatgpt` = `{"url": "..."}` | 문자열 그대로(빈 문자열도 보존) |
| 4 | `links.hixfield` | 작업실 힉스필드 링크 | `settings` key `links.hixfield` = `{"url": "..."}` | 그대로 |
| 5 | `parts.<P>.memo` — **7개 파트 모두** (`chief`,`business`,`brand`,`media`,`finance`,`life`,`lab`) | 파트별 메모(메모 탭·파트 창 공유) | `settings` key `memo.<P>` = `{"text": "..."}` | 빈 문자열도 행 생성( "메모 없음"과 "아직 안 열었음" 구분) |
| 6 | `parts.<P>.tasks[].id` | 항목 고유 ID(`chief-0`, 탭에서 만든 `chief-s3` 등) | `tasks.legacy_id` | 그대로. 이관 멱등키 |
| 7 | `parts.<P>.tasks[].text` | 체크리스트 항목 텍스트 | `tasks.title` (+ `metadata.original_title`) | 500자 초과 시 앞 500자만 `title`, 원문은 `metadata.original_title`에 보존(손실 없음) |
| 8 | `parts.<P>.tasks[].due` | 기한 `MM/DD` 문자열(없으면 `""`) | `tasks.due_date` + `metadata.due_raw` | 빈 문자열 → `NULL`. `MM/DD` → 내보낸 연도 기준 날짜, 결과가 내보낸 날보다 6개월 이상 과거면 다음 해로 보정. 해석 불가는 `NULL` + `metadata.due_raw` 보존 |
| 9 | `parts.<P>.tasks[].done` | 완료 여부 | `tasks.status`(`done`/`open`) + `metadata.done_source` | `true` → `done`, `false` → `open`. 원본에 시각이 없으므로 `completed_at`은 `NULL`, `done_changed_at`도 `NULL`(병합 규칙 11.3) |
| 10 | `parts.<P>`(파트 키 자체) | 7개 파트 | `tasks.part_id` = `CHIEF`/`BUSINESS`/`BRAND`/`MEDIA`/`FINANCE`/`LIFE`/`LAB` | 대문자 매핑. 모르는 키·빈 파트도 7개 모두 확인 |
| 11 | (파생) 파트별 완료/전체 수, 전체 진행률 | 화면 표시 | 저장하지 않음 | DB에서 재계산 |
| 12 | 합동 프로젝트 탭 선택(`jointSelected`) | 회의실에서 고른 파트 | **이관 대상 없음** | V1.1은 세션 메모리에만 둔다(저장 안 됨). `projects` 테이블은 V1.3 보드용으로 비워 둔다 |

- **보존 확인 기준**: 매핑표 #2~#10의 모든 키가 이관 후 DB에서 다시 꺼내져 원본과 같아야 한다(건수만 보는 것으로 부족). 특히 **7개 메모가 7행**으로, **모든 항목의 `due`·`done`**이 존재해야 한다.
- 이 표에 없는 필드는 이관하지 않는다(추측 생성 금지). 앱 버전이 올라가 저장 키가 늘면 이 표를 먼저 갱신한 뒤 이관한다.
- 사용자가 편집할 수 있는 것은 위 전부다. 별도의 “설정 화면”은 없고 모션 토글·링크 입력·메모가 곧 설정이다.

### 11.2 이관 전 비교

1. 양 기기에서 `메모 → JSON 내보내기`로 파일을 만든다. 파일명 예: `b-office-iphone-YYYYMMDD.json`, `b-office-pc-YYYYMMDD.json`.
2. 각 파일에서 다음 **매니페스트**를 계산한다.

```json
{
  "device": "iphone",
  "exported_at": "2026-12-01T09:00:00+09:00",
  "parts": {
    "CHIEF": { "tasks": 12, "done": 5, "memo_chars": 240 },
    "...": {}
  },
  "totals": { "tasks": 68, "done": 21 },
  "content_hash": "sha256:..."
}
```

3. `content_hash`는 정규화 JSON(키 정렬, 공백 제거)의 SHA-256이다. 두 기기가 같은 해시면 병합이 필요 없다.
4. 매니페스트에 **필드 단위 건수**도 넣는다: `memos_with_text`(0~7), `links_filled`(0~2), `tasks`, `tasks_with_due`, `tasks_done`, `parts`(7 고정). 병합 후 같은 항목을 대조해 "빠진 필드"를 잡는다.
5. **백업 파일은 읽기 전용으로 다롄다.** 원본 백업을 도구가 다시 쓰거나 정규화해 저장하지 않는다(11.4 0단계).

### 11.3 병합 규칙

**먼저 정할 것: "완료 우선"은 규칙이 아니다.**

V1.0~V1.1의 저장 데이터에는 항목별 변경 시각이 없다. 따라서 어느 쪽이 더 최근인지 데이터만으로는 알 수 없고, `done=true`를 무조건 이기게 하면 **사용자가 일부러 완료를 취소한 경우(`true → false`)를 되살려 버린다.** 그래서 아래처럼 “확실한 것만 자동, 나머지는 사용자 선택”으로 나쳤다.

| 상황 | 판정 | 처리 |
|---|---|---|
| 항목 ID가 **한쪽 기기에만** 있음 | 신규 생성인지 다른 기기에서 삭제된 것인지 **구분 불가** | **자동 삭제 금지.** 충돌 검토 목록에 올리고 기본은 이관. 사용자가 “그 기기에서 지운 항목”을 명시적으로 고를 때만 제외(선택 기록) |
| 같은 ID, 내용·상태 동일 | 동일 | 1건만 |
| 같은 ID, 텍스트·기한 동일, `done`만 다름 — **양쪽에 `done_changed_at`이 있고 다름** | 상태 차이(이력 있음) | **`done_changed_at`이 늦은 쪽 채택** + `migration.done_resolved` 기록 |
| 같은 ID, 텍스트·기한 동일, `done`만 다름 — **시각 정보 없음/같음** | 상태 불명 | **자동 결정 금지**. `needs_user` 목록으로 보내 사용자가 선택(11.3.1) |
| 같은 ID, 텍스트·기한 다름 | 편집 충돌 | 자동 병합 금지. 사용자 선택(양쪽 보존 옵션 포함) |
| **제목·기한이 같고 ID가 다름** | 같은 일을 두 번 적은 것일 수도, **다른 업무일 수도 있다** | **자동 병합 금지.** 중복 후보 목록에만 올리고 **기본은 둘 다 이관**. 사용자가 “같은 항목”을 명시적으로 고를 때만 합침(그 선택도 기록) |
| 메모: 한쪽 비어 있음 | — | 있는 쪽 채택 |
| 메모: 양쪽 다름 | 내용 충돌 | 둘 다 보존하고 구분선으로 합친 뒤 `[확인 필요]` 표시, 사용자 검토 |

- **증거 없는 자동 삭제·병합 금지**. 자동으로 정하는 것은 “ID가 같고 내용이 완전히 같은 항목”과 “이력(`done_changed_at`)으로 결판나는 상태 차이” 두 가지뿐이다.
- 같은 제목·기한이라도 다른 업무일 수 있다(예: 같은 파트에서 같은 날 기한인 서로 다른 두 건). 텍스트 정규화 키만으로 합치면 항목이 사라진다.
- 제외·병합은 **사용자가 고른 항목만** 한다. 합침·제외 결과는 매핑표(`legacy_id` → 유지/제외/합침 대상)와 `activity_logs`에 남겨 나중에 되돌릴 수 있게 한다.
- 건수 보존: `양 기기 고유 ID 합집합 = DB 행수 + 제외한 항목 수`를 검증식으로 쓴다(11.4 V3).

- **완료 취소도 정상 상태다.** `done=true → false`는 오조작이 아니라 “했는데 다시 해야 함” 또는 “잘못 체크함”을 바로잡은 것일 수 있으므로, 이력이 있으면 이력을 믿고, 없으면 사용자에게 묻는다.
- 텍스트 정규화: 앞뒤 공백 제거, 연속 공백 1칸, 유니코드 NFC.
- 중복 판정 키: `sha256(part_id + '|' + normalize(title) + '|' + due)`. ID 기반 항목은 ID 우선.
- 일괄 선택도 제공하되, 화면에는 **“어느 기기의 상태를 믿는가”**를 분명히 적고 항목별 예외를 허용한다.

#### 11.3.1 상태 불명·충돌 해결 UI (사용자 선택)

이관 스크립트(또는 이관 전용 화면)는 다음 조건이면 **가져오기를 멈추고** 결정 화면을 보여 준다.

```
[충돌 12건] 상태 이력을 알 수 없어 자동으로 정하지 않았습니다.

① CHIEF · 수출 지원사업 공고 확인
   iPhone(2026-12-01 내보냄) : 완료  ✓
   PC    (2026-12-01 내보냄) : 미완료
   선택: ( ) iPhone 값  ( ) PC 값  ( ) 둘 다 항목으로 남기기  ( ) 나중에 결정

[일괄] 이 목록의 기본값: ( ) iPhone 상태  ( ) PC 상태     [선택 적용]

가져올 항목: 68건 · 보류: 12건 · 중복 제거: 3건
[보류 12건을 제외하고 가져오기]  [취소]
```

- 각 행은 파트·항목 텍스트·양쪽 상태·내보낸 시각을 보여 준다.
- “나중에 결정”은 **가져오지 않고** 보류 목록에 남긴다(임의 결정 금지).
- 어떤 선택을 했는지 `activity_logs`에 `migration.conflict_resolved`로 남긴다(항목 ID, 선택, 근거).
- 결정 화면을 거치지 않은 자동 병합은 “이력이 있어 자동 결정된 항목”뿐이며, 결과 요약에 그 건수를 표시한다.
- UI가 없을 때는 CLI가 같은 내용을 텍스트로 보여 주고 입력을 받는다(선택 없이 진행 금지).

#### 11.3.2 앞으로의 데이터에 시각 남기기

- V1.2 클라이언트가 상태를 바꿀 때 항목마다 `updated_at`, `done_changed_at`을 남긴다(로컬에도 저장).
- 그러면 이후 기기 간 병합은 대부분 자동으로 정리되고, 충돌은 진짜 동시 편집으로 줄어든다.
- 기존 데이터는 시각이 없으므로 **이번 이관에서만** 11.3.1을 거친다.

### 11.4 이관 순서 (TASK 05)

| 단계 | 내용 | 산출물·확인 |
|---|---|---|
| 0 | 사전 동결: 이관 중 양 기기에서 앱을 쓰지 않도록 안내 | 사용 중 변경이 이관 뒤에 섮이지 않게 함 |
| 0-1 | **원본 백업 불변 확인**: 백업 파일의 `sha256`을 먼저 계산해 기록하고, 이후 단계는 **읽기 전용**으로만 읽는다(도구가 원본을 재작성·정규화 저장하지 않음) | 백업 해시 로그(시작 시·종료 시 같은 값) |
| 1 | 양 기기 JSON 내보내기 | 기기별 파일 2개 + 매니페스트(11.2) |
| 2 | 병합 스크립트 실행(로컬·오프라인) | 병합 결과 JSON + 충돌·중복 후보 목록 |
| 3 | 충돌·상태 불명·중복 후보를 **사용자 선택 UI**로 확정(보류 가능) | 확정 JSON + 항목별 결정 기록 |
| 4 | **가상 데이터만**으로 만든 익명화 세트로 스테이징 드라이런 | 건수·내용·해시 대조표(실데이터 아님) |
| 5 | 스테이징에서 같은 배치를 **2회** import(재실행 멱등성 확인) | 2회차 행수·해시가 1회차와 동일 |
| 6 | 운영 import (`migration_batch` 태그) | 배치 ID |
| 7 | 검증(11.5절) | 검증 리포트 |
| 8 | 앱을 DB 원본 모드로 전환(`settings.migration.state='live'`) | — |
| 9 | 2주간 원본 `localStorage` 보존 후 정리 | — |

**재실행 멱등성 · 사용자 변경 보호 (TASK 02 재설계)**

이관은 "같은 데이터를 몇 번을 보내도 사용자의 화면이 되돌아가지 않는" 것을 목표로 한다. 초안은 `source = 'migration'` 하나로 판단했지만, 그것으로는 **이관된 항목을 대표가 앱에서 고친 경우**를 구분하지 못한다(`source` 는 `'migration'` 그대로다). 그래서 세 가지 장치를 둔다.

| 장치 | 내용 |
|---|---|
| ① 사용자 편집 흔적 | `tasks.user_edited` / `settings.user_edited` (boolean, `user_modified_at`). `update_task`·`delete_task`·`restore_task`·`upsert_setting` 만 `true` 로 세운다. 이관 배치는 `true` 인 행을 **덮어쓰지 않는다**(`protected` 집계) |
| ② 배치 장부 | `private.migration_batches(owner_id, batch_id, payload_hash, …)`. 같은 `batch_id` + 같은 `payload_hash` → **아무것도 쓰지 않고** `replayed=true` 로 1회차 결과를 돌려준다. 같은 `batch_id` + **다른 내용** → `P0001 batch_payload_mismatch` 로 **거부**(부분 반영 0) |
| ③ 무변경 생략 | 제목·상세·상태·기한·파트·payload metadata 가 지금 행과 같으면 UPDATE 하지 않는다(`unchanged`). `version`·`updated_at` 이 헛되이 오르지 않는다 |

- **삭제된 항목은 되살리지 않는다.** `deleted_at IS NOT NULL` 인 `legacy_id` 는 `skipped_deleted` 로 집계하고 손대지 않는다. 복원은 대표가 `restore_task(p_id, p_expected_version)` 로 **명시적으로** 한다(감사 로그 `task.restore`).
- **파트 변경은 조용히 무시하지 않는다.** 이관이 만든 그대로인 행이면 `part_id` 변경을 반영하고 `part_changed` 로 보고한다.
- **신규 동시 생성과 행 소실(04 · H1~H3).** 두 세션이 같은 `legacy_id`(업무)나 같은 `(owner, key)`(설정)를 **동시에** 만들면, 진 쪽의 INSERT 는 `unique_violation` 이 된다. 04 는 이것을 서버 오류(500)로 넘기지 않고 **충돌**로 돌려준다 — 이긴 행을 그대로 두고 `conflicts[]` 에 `legacy_id`/`key`·승자 `id`·양쪽 version·`reason`(`concurrent_create`/`new_row_exists`)을 남긴다. `expected_version > 0` 인데 행이 없으면(사라짐) **만들지 않고** `row_missing` 충돌로 돌려준다 — 삭제된 항목을 되살리지 않는 규칙(위)과 같은 원칙이다.
- **version 은 서버가 필수로 검증한다(04 · H3).** `tasks[].expected_version` 과, payload 가 담은 설정마다 `setting_versions[key]` 가 없으면 `22023` 으로 거부한다(02 의 무검증 덮어쓰기로 돌아가지 않는다). 이미 끝난 배치의 같은 payload 재실행(replay)은 이 검증 전에 끝나므로 예전 payload 도 그대로 동작한다.
- **설정도 같은 규칙**이다. 모션·링크·메모는 `settings.user_edited = true` 면 건드리지 않고(`settings_protected`), 값이 같으면 쓰지 않는다(`settings_unchanged`). 이관이 쓴 값은 `user_edited = false` 로 되돌려 둔다("사용자 편집"이 아니다).
- 부분 고유 인덱스 `tasks_owner_legacy_uidx(owner_id, legacy_id) where legacy_id is not null` 은 그대로 쓴다(소프트 삭제된 행과 같은 `legacy_id` 로 **새 행이 생기지 않게** 하기 위해 `deleted_at` 조건을 넣지 않는다). `ON CONFLICT` 추론은 `create_task`·`create_approval`·`activity_logs` 멱등 인덱스에서 계속 쓰이며, 조건 문자열을 인덱스 정의와 똑같이 맞춘다(42P10 방지).
- 실제 구현은 `ON CONFLICT DO UPDATE` 한 문장이 아니라 **행을 잠그고 상태를 분류하는 절차**다(아래 요지). 그래야 "삭제됨/편집됨/무변경"을 각각 세어 보고할 수 있다.

```sql
-- 02_rpc.sql 1-8 요지 (실제 파일이 정본)
-- (1) ★ 선점 — 도메인 데이터(tasks·settings)를 만지기 전에
perform pg_catalog.pg_advisory_xact_lock(hashtextextended(owner || ':' || batch_id, 0));  -- 같은 배치 직렬화
insert into private.migration_batches (owner_id, batch_id, payload_hash, schema_version)
values (v_owner, p_batch_id, v_hash, p_payload ->> 'schema_version')
on conflict (owner_id, batch_id) do nothing;   -- 1행 = 내가 선점, 0행 = 이미 끝난 배치(재실행)
get diagnostics v_rows = row_count;
select * into v_batch from private.migration_batches where owner_id = v_owner and batch_id = p_batch_id for update;
if v_batch.payload_hash <> v_hash then raise exception 'batch_payload_mismatch' …; end if;
if v_rows = 0 then                            -- 재실행: replay_count +1, tasks/settings 쓰기 0
  update private.migration_batches set replay_count = replay_count + 1 …;
  return jsonb_build_object('replayed', true, 'replay_count', …, …);
end if;

-- (2) 업무 1건 — "내용이 같은가" 판정은 업무 필드 + 추적 키를 뺀 metadata 로만
if v_ex_id is null then                        -- 새 항목: 최초 출처를 first_migration_batch 로 남긴다
  insert into public.tasks (…) values (…, v_meta || v_prov || jsonb_build_object('first_migration_batch', p_batch_id));
elsif v_ex_deleted is not null then            -- 대표가 지운 항목: 되살리지 않는다
  v_deleted := v_deleted + 1;
elsif v_ex_edited or v_ex_source <> 'migration' then   -- 대표가 만들거나 고친 항목
  v_protected := v_protected + 1;
elsif v_ex_part = v_part_id and v_ex_title = v_title and v_ex_detail is not distinct from v_detail
      and v_ex_status = v_status and v_ex_due is not distinct from v_due
      and (v_ex_meta - 'migration_batch' - 'first_migration_batch') = (v_meta || v_prov_cmp) then
  v_unchanged := v_unchanged + 1;              -- UPDATE 하지 않는다(version·updated_at 증가 금지)
else
  update public.tasks t
     set part_id = v_part_id, title = v_title, detail = v_detail,
         status = v_status, due_date = v_due,
         metadata = (t.metadata - 'migration_batch' - 'due_raw' - 'done_source'
                                  - 'original_title' - 'source_schema_version') || v_meta || v_prov
   where t.id = v_ex_id and t.user_edited = false;   -- 그 사이 고쳤으면 다시 보호
end if;
```

- **실제 SQL 확인 필요(미검증)**: 이 환경에 실행 가능한 Postgres 서버가 없어 위 구문을 실제로 돌려 보지 못했다(문법·구조만 `supabase/tools/sql_static_check.py` 로 검사). 스테이징에서 `03_verify_security_and_concurrency.sql` B10~B17·S20 으로 확인한다.
  1. 같은 배치 2회 → `replayed=true`, `replay_count=1`, 행수·해시·version·settings 동일 (B11)
  2. 같은 배치 다른 내용 → `P0001`, tasks·settings·장부 어디에도 쓰기 0 (B12)
  3. 이관 후 삭제 → 재이관 시 `skipped_deleted=1`, 되살아나지 않음 (B13)
  4. 이관 후 수정 → 재이관 시 `protected=1`, 수정 유지 (B14)
  5. 내용 동일·새 `batch_id` → `unchanged=1`, version·updated_at 무변화, `migration_batch` 는 최초 배치 그대로 (B15)
  6. 선점(advisory lock + ON CONFLICT)이 업무 INSERT **앞**에 있는지 함수 정의로 확인 (S20)
  7. 같은 배치 **동시 2세션** → 한 번만 적용·다른 쪽 `replayed=true` (`supabase/tools/verify_import_concurrency.sh`)
### 11.5 검증

**기기별 + 병합 결과 + DB 3단 대조**. 건수만 보지 않고 내용·해시까지 본다.

| # | 항목 | 방법 | 통과 기준 |
|---|---|---|---|
| V1 | 기기별 백업 무결성 | 내보낸 파일의 `sha256` 재계산 | 시작·종료 해시 동일(원본 불변) |
| V2 | 병합 결과 건수 | 고유 ID 합집합 = DB 행수 + 제외 항목 수 | 정확히 일치 |
| V3 | 병합 결과 내용 | 확정 JSON 정규화 해시 vs DB 재추출 해시 | 일치 |
| V4 | 필드 누락 | 매핑표 #2~#10별 건수 대조(`memos_with_text`, `links_filled`, `tasks_with_due`, `tasks_done`) | 전부 일치 |
| V5 | 7개 메모 | `settings`의 `memo.*` 7행 존재, 글자수·해시 비교 | 일치(빈 메모 포함) |
| V6 | 중복 | `legacy_id` 중복 0, 사용자가 합침 고른 경우만 예외 | 0건 |
| V7 | 소유권 | 모든 행 `owner_id` = 대표 | 100% |
| V8 | 완료 상태 | 파트별 `done` 수 = 확정 JSON의 결정값 | 일치 |
| V9 | 보류 항목 | `needs_user`가 DB에 임의 상태로 들어가지 않았는지 | 0건 위반 |
| V10 | 재실행 멱등 | 같은 배치 2회 import 후 행수·해시 | 1회차와 동일 |
| V11 | 누락 | 확정 JSON − DB 차집합 | 0건 |
| V12 | 시각 보존 | `due_raw`가 모든 기한 있는 항목에 존재 | 100% |

### 11.6 롤백 (이관 후 수정분 보존)

1. 트리거 조건: 건수·해시 불일치, 화면 이상, 이관 후 사용 불가.
2. **먼저 현재 DB를 내보낸다**(`b-office-db-YYYYMMDD-HHMM.json`). 이관 시점 이후에 대표가 DB에서 새로 만든·수정한 업무가 여기에 있다. 이 단계를 건너뛰면 그 변경이 사라진다.
3. 앱을 로컬 모드로 되돌린다(`settings.migration.state='rolled_back'`, 클라이언트는 `localStorage` 원본 사용).
4. 2의 내보내기에서 **이관 이후 변경분만** `localStorage` 상태로 병합한다(기준: `created_at`·`updated_at` > 배치 시각, 또는 `source <> 'migration'`). 충돌은 11.3.1 UI로 결정.
5. DB 정리: `metadata->>'migration_batch' = '<batch-id>'` 행을 소프트 삭제(`deleted_at`). 그 외 행은 건드리지 않는다.
6. 이력: `activity_logs`에 `migration.rollback`(배치 ID, 사유, 건수, 보존한 수정분 건수).
7. 재시도: 원인 수정 후 0단계부터 다시. 같은 배치 ID를 재사용하지 않는다.

- **롤백도 원본 백업을 건드리지 않는다.** 복구는 “백업을 다시 쓰는” 것이 아니라 “읽어서 새 상태를 만드는” 것이다.
- 롤백 리허설에서 확인할 것: (a) 로컬 모드 복귀 후 화면이 이관 전과 같은가, (b) 이관 후에 만든 업무 1건이 롤백 후에도 남는가, (c) 2회 롤백해도 같은 결과인가.

### 11.7 이번 단계에서 하지 않는 것

- 실제 데이터 내보내기·업로드·DB 생성. 이 문서는 절차와 규칙만 확정한다.

### 11.8 클라우드 조회·데이터 보존 규칙 (TASK E — 이관 후 코드가 지킬 것)

이관이 끝나면 `localStorage`는 **오프라인 캐시**이고 원본은 DB다. 앱이 DB를 읽고 쓰는 코드는 아래 다섯 가지를 지킨다.

| # | 규칙 | 이유·금지 사항 |
|---|---|---|
| 1 | **Data API 는 한 응답에 1,000행까지만 준다**(기본 `max-rows`). 목록·백업 내보내기는 `Range`/`limit`+`offset` 또는 keyset(`order by created_at, id` + `gt` 커서)으로 **끝까지 페이지를 돌아** 가져온다 | 1,000행이 넘는 응답을 "전부"로 취급하지 않는다. 화면에 "n개"를 쓸 때는 `count=exact` 또는 별도 집계를 쓴다 |
| 2 | **부분 응답으로 "전체 동기화 완료"를 표시하지 않는다** | 페이지 도중 실패하거나 행 수가 기대와 다르면 `migration.state='live'`·"동기화 완료" 플래그를 쓰지 않는다. 완료 판정은 "모든 페이지 수신 + 행 수·해시 일치" 뒤에만 |
| 3 | **네트워크 실패·타임아웃 시 로컬 데이터를 지우지 않는다** | "서버에 없으니 삭제"로 해석하지 않는다. 로컬 캐시는 마지막 성공 스냅샷을 유지하고, 쓰기는 큐에 쌓아 재시도한다(지연 동기화) |
| 4 | **오프라인 충돌은 `version` 으로 판정한다** | 오프라인 동안 편집한 항목은 재접속 시 `update_task(id, expected_version, patch)` 로 보내고 `40001` 이면 사용자 선택(7.2)으로 넘긴다. 자동 병합은 비겹침 필드만 |
| 5 | **새 테이블·RPC 마다 권한을 명시적으로 준다** | `alter default privileges` 가 있더라도 새 객체는 `revoke all from anon, authenticated` + 필요한 `grant select`/`grant execute` 를 **손으로** 적는다(기본값에 기대지 않는다 — S14·`03` 이 검사) |

- 위 규칙은 `TASKS.md` 의 V1.3 항목(클라우드 조회·동기화)과 짝을 이룬다. 1,000행 한도·페이지네이션은 실제 응답 헤더(`Content-Range`)로 스테이징에서 한 번 확인한다(12.2 F8).

---

## 12. 테스트 계획 (V1.2)

### 12.1 마이그레이션 리허설 (TASK 05)

- **가상 데이터만** 쓴다. 실데이터는 리허설에 넣지 않는다(이름·금액·메모를 바꾼 합성 세트 3종: 기본형, 완료 취소 포함, 한쪽 기기 삭제 의심 포함).
- 원본 백업 파일은 리허설에서도 **읽기 전용**이다. 시작·종료 `sha256`을 기록해 바뀌지 않았음을 증명한다.
- 리허설 2회 이상: 건수·내용·해시 대조표, 소요 시간, **상태 불명 항목 수와 사용자 선택 결과**를 기록한다. 2회차는 **재실행 멱등성**(행수 동일) 증명이 목적이다.

**실패 주입 테스트(−는 기대 결과)**

| # | 주입 | 기대 |
|---|---|---|
| F1 | import 중 네트워크 중단 | 부분 반영 없음(배치 트랜잭션) 또는 재실행 시 같은 결과 |
| F2 | 같은 배치 2회 import | 행수·해시 동일, `legacy_id` 중복 0 |
| F3 | 소프트 삭제된 `legacy_id` 재이관 | 기존 행 복원, 새 행 생성 0 |
| F4 | 잘못된 JSON 1건(필수 필드 누락) | 해당 배치 전체 거부 또는 해당 건만 격리, 나머지 건수 일치 |
| F5 | 버전 충돌 1건(이관 중 사용자가 같은 업무 수정) | 덮어쓰기 없음, 충돌 UI 노출 |
| F6 | 이관 후 업무 1건 생성 → 롤백 | 그 1건이 로컬 상태로 보존됨(11.6-4) |
| F7 | `on conflict` 추론 불일치(조건 없이 작성) | 42P10 오류로 즉시 중단(조용한 중복 생성 없음) |

- 리허설 결과 없이 운영 이관을 시작하지 않는다. F1~F7 중 하나라도 기대와 다르면 이관을 중단한다.

### 12.2 권한·동시성·우회 테스트 (TASK 06)

각 항목은 **기대 결과**를 만족해야 통과다. 하나라도 실패하면 V1.2 적용을 중단하고 원인을 고친다.

**A. 정상 흐름**

| # | 시나리오 | 기대 |
|---|---|---|
| A1 | CEO 로그인 → 업무 목록 조회 | 본인 행만, 오류 0 |
| A2 | 업무 추가(RPC) | 생성 + `activity_logs` 1건 |
| A3 | `version`을 포함한 업무 수정 | 성공, `version` +1, 로그 1건 |
| A4 | 완료 → 다시 미완료 | 성공(상태 전이 허용), `done_changed_at` 갱신, 로그 2건 |
| A5 | 결재 요청 → 승인 → 선점 → 실행 완료 | 각 단계 로그, 최종 `executed` |
| A6 | 같은 `idempotency_key`로 재요청 | 부수효과 1회, 응답은 동일 결과 |
| A7 | 이관 드라이런(익명화 데이터) | 건수·해시 일치, 충돌 UI 정상 표시 |

**B. 비인가 접근**

| # | 시나리오 | 기대 |
|---|---|---|
| B1 | `anon` 키로 7개 테이블 select | 0행 또는 401/403 |
| B2 | 허용목록 밖 계정(테스트 계정)으로 select | 0행 |
| B3 | `owner_id`를 타인으로 insert/update | 실패(42501 또는 with check 위반) |
| B4 | RPC를 `anon`으로 execute | 401/403 |
| B5 | 피클 토큰 없이/틀린 토큰으로 API 호출 | 401 |
| B6 | 만료·폐기 토큰으로 호출 | 401 `token_expired` / `token_revoked` |

**C. 우회 시도(핵심)**

| # | 시나리오 | 기대 |
|---|---|---|
| C1 | PostgREST로 `tasks` 직접 insert/update/delete | 403(권한 없음). A안이면 구조적으로 불가 |
| C2 | 직접 update로 `version` 생략/조작 | 거부(`version_required`) 또는 권한 없음 |
| C3 | 직접 update로 `status`를 `open → executed`(enum에 없는 값)로 바꾸기 | 거부(`invalid input value for enum`) 또는 권한 없음. `todo`/`doing`도 동일하게 거부 |
| C4 | 직접 update로 `owner_id`·`created_at` 변경 | 거부 |
| C5 | `approvals` 직접 update로 `pending → approved` | 거부(승인은 RPC·CEO 세션만) |
| C6 | 승인 없이 `claim_approval` | `not_claimable` |
| C7 | 같은 결재를 동시에 두 번 claim(병렬 2요청) | 하나만 성공, 하나는 `not_claimable` |
| C8 | 틀린 `execution_key`로 `complete_approval` | `execution_mismatch` |
| C9 | `activity_logs` 직접 insert/update/delete | 403(권한 없음) |
| C10 | RPC 파라미터로 `actor='ceo'` 전달 | 무시되거나 거부(actor는 서버 결정) |
| C11 | 화이트리스트 밖 `action`으로 피클 API 호출 | 400 |
| C12 | 요청 본문에 `owner_id` 지정 | 무시(서버 고정) |
| C13 | 레이트리밋 초과·과대 본문 | 429 / 413 |
| C14 | `version` 없이 대량 이관 upsert | 배치 경로만 허용, 배치 ID·검증 없으면 거부 |
| C15 | `service_role`로 테이블 직접 쓰기(내부 점검) | 설계상 금지 — 코드리뷰로 확인, 발견 시 RPC로 교체 |
| C16 | 사람 세션으로 벨라용 RPC(`claim_approval`) 호출 | `42501 service_role_required` |
| C17 | 서비스 롤로 사람용 RPC(`update_task`) 호출 | `42501 human_session_required` (`auth.uid()` 없음) |
| C18 | 수정 patch에 `owner_id`·`version`·`completed_at` 등 허용 밖 키 전달 | `22023 unknown_field` (조용히 무시되지 않음) |
| C19 | `{"due_date": null}`과 `{}` 를 각각 전송 | 전자는 `NULL`로 삭제, 후자는 유지(구분됨) |
| C20 | 같은 `execution_key`로 `claim_approval` 재호출 | `already_claimed`/`already_completed` 반환, 외부 호출 유도 없음 |
| C21 | V1.4 외부 실행 RPC(`claim_approval`·`complete_approval`·`reconcile_stale_executions`) 노출 | **어느 역할(anon·authenticated·service_role)도 실행 불가**. V1.2 는 정의만 두고 `REVOKE ALL`. HTTP 로 호출하면 스키마 캐시에 없다(404/403) |
| C22 | `private` 스키마 접근 | `app_owners`·`migration_batches` 0행/42501, 헬퍼는 `is_owner()` 만 실행 가능 |

**D. 동시성·일관성**

| # | 시나리오 | 기대 |
|---|---|---|
| D1 | 두 기기가 같은 업무를 동시에 수정 | 먼저 저장 성공, 나중은 `40001` → 충돌 UI |
| D2 | 충돌 후 자동 병합(비겹침 필드) | 두 변경 모두 보존 + `task.merge_conflict` 기록 |
| D3 | 겹치는 필드 수정 | 사용자 선택 전까지 덮어쓰기 없음 |
| D4 | 실행 중 프로세스 중단(`executing` 잔류) | 15분 후 `reconciling`으로 전환(8.7), 외부 조회 전 재실행 없음 |
| D5 | 상태 변경과 로그 insert 중 로그 실패 주입 | 둘 다 롤백(상태만 바뀌는 경우 0) |
| D6 | 같은 `execution_key`로 두 워커 동시 claim | 하나만 `claimed`, 다른 쪽은 `not_claimable` |
| D7 | 외부 실행 성공 후 `complete_approval` 실패 → 재시도 | 같은 키로 기록 1건만, 중복 실행 0 |

**E. UI 회귀(V1.2 적용 후)**

- V1.1에서 통과한 브라우저 검사 58개(개발 52개 + 운영 배포 검증에서 추가된 noindex·모션·기존 데이터·스키마 항목)를 같은 방식(로컬 HTTP + Playwright, 데스크톱·모바일)으로 다시 돌린다.
- 로그인 후에도 5개 탭·7개 파트·체크리스트·메모·브리프·JSON 백업이 그대로 동작해야 한다.

**F. 실제 HTTP·동시성 (SQL 만으로 확인 불가 — 스테이징 수동)**

| # | 시나리오 | 기대 |
|---|---|---|
| F1 | `anon` publishable 키로 `GET /rest/v1/tasks` (토큰 없음/anon 토큰) | 401 또는 `[]` |
| F2 | 허용목록 밖 계정 JWT 로 `GET /rest/v1/tasks` | 200 + **0행** |
| F3 | 대표(owner) JWT 로 `GET /rest/v1/tasks` | 200 + 본인 행 |
| F4 | 대표 JWT 로 `POST /rest/v1/tasks` (직접 쓰기) | 403 |
| F5 | 두 세션(psql 2개)이 같은 업무를 동시에 수정 | 한쪽 성공, 다른 쪽 `40001` — 덮어쓰기 없음 |
| F6 | 두 세션이 같은 결재를 동시에 `claim` | 하나만 `claimed` |
| F7 | 두 세션이 같은 `batch_id` 로 동시 import | 한 번만 적용(합계 `inserted`=1), 다른 쪽은 대기 후 `replayed=true`, `replay_count=1` — `supabase/tools/verify_import_concurrency.sh` |
| F8 | `Range: 0-999` 로 1,000행 초과 테이블 조회 | 첫 응답 1,000행 + `Content-Range` 로 전체 행 수 확인 → 페이지를 끝까지 돌아 합계 일치(11.8) |

- 절차·요청 예시는 `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` 13·14절에 있다.

---

## 13. 백업·복구

| 대상 | 주기 | 보관 | 확인 |
|---|---|---|---|
| DB 자동 백업 | **무료 플랜 없음**(2026-11-28 확인) | — | 수동 백업으로 대체 |
| 수동 스냅샷(`pg_dump` 또는 테이블 CSV) | 주요 변경·이관 전 + **주 1회** | 개인 보관(저장소 아님) | 분기 1회 복구 리허설 |
| 클라이언트 JSON | 이관 전·큰 변경 전 | 개인 보관 | — |
| 설정·시크릿 목록(값 제외) | 변경 시 | 개인 보관 | — |

복구 우선순위: ① 앱을 로컬 모드로 전환(즉시 사용 가능) → ② DB 스냅샷 복원 → ③ 배치 단위 롤백.

---

## 14. 구현 순서 (V1.2 착수 시)

1. Supabase 프로젝트 생성, CEO 계정 1개, 가입 차단, `private.app_owners` 시드.
2. 공통 객체: `public.task_status` enum, `public.touch_row()`, `public.task_guard()`, `private.is_owner()`·`private.owner_id()`·`private.assert_human_owner()`·`private.assert_pickle_caller()`·`private.patch_text()`·`private.patch_date()`, 기본 `EXECUTE` 회수(6.5-3).
3. 스키마 적용(`tasks`는 `projects`보다 참조 순서 주의 → `projects` → `tasks` → `approvals` → `reports` → `knowledge` → `settings` → `activity_logs`).
4. RLS 활성화 + 정책 적용 + **도메인 테이블 쓰기 권한 회수(A안)**, `anon` 접근 0건·직접 쓰기 403 확인.
5. 쓰기 RPC 작성 — **7.1의 표준 골격 하나를 복사해 확장**한다(업무 추가·수정·완료·삭제, 승인 요청/승인/선점/완료). 감사 로그는 같은 트랜잭션.
6. 클라이언트에 로그인 UI(최소) + 읽기 동기화 → 쓰기 동기화(RPC) 순으로 단계 적용.
7. 낙관적 잠금(`update_task`) 적용, 충돌 UI.
8. 이관 드라이런(가상 데이터) → `on conflict` 추론·2회 재실행 확인 → 충돌·상태 불명 사용자 선택 → 본 이관 → 검증 → 롤백 리허설.
9. 12.2 테스트(A~E) 전 항목 통과 확인.
10. `settings.migration.state` 전환, 2주 관찰.

각 단계는 `dev`에서 하고, 리뷰·승인 후 `main`에 병합한다.

---

## 15. 미해결·결정 필요 사항

| # | 항목 | 필요한 결정 | 권장안 |
|---|---|---|---|
| 1 | 매직링크 vs Google OAuth | 대표 선호 | 매직링크 기본, OAuth 선택 |
| 2 | `knowledge` 한국어 검색 | 형태소 분석 도입 여부 | 초기 `simple`+`ILIKE`, 필요 시 검토 |
| 3 | 오프라인 쓰기·이관 충돌 정책 | 자동 병합 범위 | 비겹침 필드만 자동, 겹치면 사용자 선택(11.3.1) |
| 4 | `activity_logs` 보존 기간 | 12개월 vs 무기한 | 12개월 조회 + 아카이브 |
| 5 | 프리뷰 호스팅 | Cloudflare/Vercel 무료 사용 여부 | V1.2에서 필요 시 도입(비용 0 확인 후) |
| 6 | 피클 연동 토큰 발급 주체 | Edge Function 자체 발급 vs 수동 | 수동 발급·시크릿 등록(단순·통제 용이) |
| 7 | 실패한 승인의 재승인 주체 | 피클 제안 + CEO 승인 | CEO만 재승인 |
| 8 | 쓰기 경로 모델 | A안(테이블 읽기 전용) vs B안(컬럼 권한+트리거) | **A안**으로 시작, 필요한 테이블만 B안 보조 |
| 9 | 감사 로그 해시 체인 | 도입 여부 | V1.2 구현 시 쓰기 비용 보고 결정(기본은 미도입) |
| 10 | 토큰 교체 자동화 | 수동 vs 스케줄 | 수동으로 시작, 교체일 알림만 자동 |
| 11 | `on conflict` 추론 조건 | 인덱스 정의 확정 | 인덱스에서 `deleted_at` 제거(5.2), 12.1 F7로 실제 SQL 확인 |
| 12 | 상태 불명 실행(`reconciling`) 처리 주체 | 시스템 점검 vs 벨라 | 시스템 점검 + 벨라 대조, 재실행은 CEO 결정 |
| 13 | 7개 메모 저장 위치 | `settings` key vs 별도 테이블 | `settings` key `memo.<P>`(7행)로 시작 — 테이블 추가 없이 보존 |
| 14 | 기한 연도 해석 | 내보낸 해 기준 vs 사용자 확인 | 내보낸 해 기준 + 6개월 규칙, 불가하면 `NULL`+`due_raw` 보존(11.1) |

---

## 16. 무료 플랜 조건과 CEO 1회 설정 목록 (2026-11-28 확인)

출처: `supabase.com/pricing`, `supabase.com/docs/guides/platform/free-project-pausing`, `supabase.com/docs/guides/auth/rate-limits`, `supabase.com/docs/guides/functions/limits`, `supabase.com/docs/guides/getting-started/api-keys`, `supabase.com/docs/guides/platform/billing-on-supabase`(직접 열람). 모든 항목 **무료(0원)**.

### 16.1 무료 플랜 조건과 설계 영향

| 항목 | 무료 플랜 값 | 우리 설계에 미치는 영향 | 대응 |
|---|---|---|---|
| 프로젝트 수 | 활성 **2개** (조직 합산, 일시정지 프로젝트는 미포함) | 스테이징+운영 2개면 한도 꽉 참 | V1.2는 스테이징 1개 → 검증 후 운영 전환, 또는 같은 프로젝트의 스키마 분리 |
| DB 크기 | **500 MB**/프로젝트 | 업무·메모는 수 MB 수준이라 충분 | `activity_logs` 보존 12개월(15절 #4), 필요 시 아카이브 |
| 이그레스 | 5 GB/월 | 앱 폴링·동기화 수준은 미미 | Realtime 남용 금지(필요할 때만 구독) |
| 파일 저장 | 1 GB | V1.2에는 파일 기능 없음 | 사용 안 함 |
| MAU | 50,000 | 사용자 1명 | 무관 |
| 자동 백업 | **없음** | 무료에는 7일 백업·PITR 없음 | 클라이언트 JSON 백업 + 주 1회 `pg_dump`/CSV 수동 백업(13절) |
| 유휴 일시정지 | **1주 저활동 시 일시정지**, 복원은 1년 내 대시보드에서 가능 | 며칠 안 쓰면 앱 동기화가 실패한다 | 하루 몇 회 요청으로 유지, 실패 시 대시보드에서 Resume → 앱은 로컬 모드로 동작(오프라인 캐시) |
| Edge Functions | 무료 실행 횟수 한도 내(초당 CPU 2초, 워커 150초, 함수 100개) | V1.4 벨라 API 1개로 충분 | 함수 1개(`pickle-api`) |
| Auth 이메일(내장 발송) | **시간당 2통** | 매직링크 반복 요청 시 금방 한도 | 매직링크 기본 + 필요 시 커스텀 SMTP, 또는 비밀번호 로그인 보조 |
| Realtime | 무료 한도 내(동시 연결·메시지 제한) | V1.2는 읽기/쓰기 동기화로 충분 | Realtime은 선택(7.3) |
| 지원 | 커뮤니티 | 장애 시 응답 없음 | 백업·로컬 모드로 자기 복구 가능하게 설계 |

- **비용 0원 유지 조건**: 위 한도 안에서만 사용. 초과·유료 전환은 CEO 승인 항목(AGENTS.md).

### 16.2 CEO가 **한 번만** 하면 되는 설정 (순서대로, 약 15분)

| # | 단계 | 어디서 | 무엇을 | 비고 |
|---|---|---|---|---|
| 1 | 계정·조직 | supabase.com 가입 | 무료 조직 1개 | 카드 등록 없음 |
| 2 | 프로젝트 생성 | New project | 이름 `b-office`, 리전 **Northeast Asia (Seoul)**, DB 비밀번호 생성 | DB 비밀번호는 비밀번호 관리자에 보관(저장소·대화 금지) |
| 3 | 공개 가입 차단 | Authentication → Providers → Email | **Allow new users to sign up = OFF**, Email provider = ON | API로도 `disable_signup=true` |
| 4 | 주소 등록 | Authentication → URL Configuration | **스테이징 전용** Site URL(예: `http://localhost:8000` 또는 `https://tripboram.github.io/b-office-staging/`), Redirect URLs 에 같은 주소 1개 | **운영 주소 `https://tripboram.github.io/b-office/` 를 넣지 않는다** — 인증·데이터 경로가 섞인다 |
| 5 | 소유자 계정 1개 | Authentication → Users → Add user | 이메일 + 비밀번호로 1명 생성(초대 메일 불필요) | 이 계정이 유일한 사용자 |
| 6 | 키 전달 | Project Settings → API Keys | **URL + publishable 키만** 벨라에게 전달 | secret 키는 전달하지 않는다(4.1) |
| 7 | 소유자 UUID 확인 | Authentication → Users | 방금 만든 계정의 **UUID 를 복사** | 5번 계정이 유일한 사용자다 |
| 8 | 스키마 적용 | SQL Editor | (검수 후) `01_schema.sql` **10절 `c_owner` 에 7번 UUID 입력** → `01` → `02` → `03` 순서로 실행 | 10절을 비워 두면 `owner_uuid_required` 로 **전체 롤백**된다(자동 등록 없음) |
| 9 | 적용 확인 | SQL Editor | `select private.owner_id();` → 본인 UUID 1행, `select count(*) from public.settings;` → 3 | `03` SUMMARY `0 FAIL` 도 함께 확인 |

- 9단계까지 끝나면 벨라가 이어서 할 수 있는 것: `anon` 접근 0건 확인(HTTP), 로그인 UI 연결, 읽기 동기화.
- **스테이징 인증 주소는 운영(`https://tripboram.github.io/b-office/`)과 분리한다** — 스테이징 Site URL 에 운영 주소를 넣지 않는다(상세는 `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` 12절).
- **반복 요청 금지**: 3·4·5·7번은 한 번만 하면 이후 바뀌지 않는다. 6번은 키 교체 시에만 다시 한다.
- 유료 결제·카드 등록은 어느 단계에도 없다.

### 16.3 하지 말아야 할 것(무료 플랜에서 흔한 실수)

- secret 키를 `index.html`에 넣기 → 전체 데이터 공개. (브라우저에서는 401이지만, 유출 자체가 사고)
- 무료 프로젝트를 방치해 일시정지 → 주 1회 이상 앱을 열거나 대시보드에서 Resume.
- 자동 백업이 있다고 가정 → 무료에는 없다. 이관 전·큰 변경 전 수동 백업(13절).
- 매직링크 테스트를 반복 → 시간당 2통 한도. 테스트는 대시보드의 테스트 사용자·비밀번호 로그인으로.

---

## 부록 A. 테이블 한눈에 보기

| 테이블 | 핵심 역할 | 주요 상태/키 | 특이점 |
|---|---|---|---|
| `tasks` | 업무·할 일 | `status public.task_status` 5단계, `legacy_id`, `done_changed_at` | `task_guard`가 version·완료 시각·전이를 단일 관리 |
| `projects` | 합동 프로젝트 | `status`, `owner+code` unique | `tasks.project_id` 연결(V1.3 보드) |
| `approvals` | 대표 결재 | `status` 9단계(+, `reconciling`), `execution_key`, `execution_started_at` | 상태 전이 트리거, 선점 반환값 `claim_result` |
| `reports` | 보고 | `kind`, `published_at` | Markdown 본문 |
| `knowledge` | 장기 지식 | `topic`, `confidence`, `search` | tsvector 인덱스 |
| `activity_logs` | 감사 이력 | `action`, `entity_type+id` | 추가 전용, FK 없음 |
| `settings` | 설정 | `key` unique(owner) | 시크릿 저장 금지 |

## 부록 B. 검토 체크리스트 (CTO 리뷰용)

- [x] 7개 테이블 모두 정의
- [x] 단일 소유자 인증 + 공개 가입 차단 + RLS
- [x] `service_role` 서버 격리, 클라이언트는 `URL`+`anon`만
- [x] Bella 최소 권한(화이트리스트 RPC, 승인 불가, 삭제 불가) + 토큰 수명·교체·폐기·사고 대응
- [x] 아이폰/PC 데이터 비교·병합, 중복 제거, 검증, 롤백 (완료 취소·상태 불명은 사용자 선택)
- [x] `version` 낙관적 잠금 — RPC·직접 테이블 경로 모두 검토, 직접 경로 차단
- [x] `idempotency_key` + 상태 전이 가드 + 감사 로그
- [x] 감사 로그 직접 쓰기 차단(권한 회수) + `security definer` RPC 생성
- [x] V1.2 정상/비인가·우회 테스트 계획(12.2절)
- [x] 실제 데이터 이전 없음

**V1.2 설계 보완(2026-11-28) 추가 확인**

- [x] `tasks` 상태값이 enum 하나로 통일되고 `todo`/`doing`이 남아 있지 않음(TASK 01)
- [x] `completed_at`·`done_changed_at`이 진입/해제 시 갱신되고 이력이 남는 규칙 명시(TASK 01)
- [x] 기한·선택 필드의 "키 생략 vs 명시적 NULL" 구분 규칙과 구현(TASK 01)
- [x] `update_task`가 문서에 한 번만 정의되고 모든 쓰기 RPC가 같은 골격을 씀(TASK 02)
- [x] `version` 증가가 트리거 단일 경로이고 수정·로그가 같은 트랜잭션(TASK 02)
- [x] 모든 `SECURITY DEFINER` 함수에 호출자 검증·고정 `search_path`·스키마 명시 참조·기본 EXECUTE 회수(TASK 03)
- [x] 사람용/벨라용 RPC 경로 분리, `service_role` 비노출(TASK 03)
- [x] `localStorage` 전 필드 매핑표(7개 메모·링크·모션·상태·기한)와 자동 중복제거 제한(TASK 04)
- [x] 원본 백업 불변·가상 데이터·건수/내용/해시 검증·재실행 멱등·`on conflict` 호환성·롤백 시 수정분 보존(TASK 05)
- [x] `claim_result` 구분, DB 기록 실패·타임아웃·상태 불명·외부 대조, DB 선점과 외부 멱등키 분리(TASK 06)
