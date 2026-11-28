# Supabase 연동 사전 설계 (V1.2 대비)

- 문서 상태: **설계 문서**. 이 단계에서 DB 생성·연결·실제 사용자 데이터 이전은 하지 않는다.
- 대상: B. Office V1.2(로그인·동기화) ~ V1.4(피클 연동)
- 관련 문서: `ARCHITECTURE.md` 4절, `AGENTS.md` 5·8절
- 최종 갱신: 2026-11-28

---

## 1. 목적과 범위

| 구분 | 내용 |
|---|---|
| 이번 설계의 목적 | V1.2에서 구현할 데이터 구조, 접근 제어, 동시성·멱등성, 기존 데이터 이관·롤백 절차를 미리 확정 |
| 범위 안 | 7개 테이블 스키마, 인증·RLS, 키 분리, 피클 최소 권한, 이관 설계 |
| 범위 밖 | 프로젝트 생성, 실제 마이그레이션 실행, 데이터 업로드, 유료 기능 도입 |
| 전제 | 사용자 1인(대표) 전용. 공개 서비스 아님. 무료 티어로 운영 |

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
- `private` 스키마는 `anon`/`authenticated`에 노출하지 않는다(`grant usage` 미부여).

---

## 4. 키·시크릿 격리

### 4.1 키별 위험도

| 키 | 공개성 | 권한 | 두는 곳 | 유출 시 |
|---|---|---|---|---|
| `SUPABASE_URL` | 공개 가능 | 없음(주소) | 클라이언트 | 위험 낮음 |
| `anon` | 공개 가능 | RLS가 허용한 범위 | 클라이언트 | RLS가 막으면 데이터 접근 불가 |
| `service_role` | **절대 비공개** | RLS 우회, 전체 권한 | Edge Function 시크릿 | **전체 데이터 유출** |
| 피클 연동 토큰 | 비공개 | 화이트리스트 RPC만 | 피클 측 시크릿 저장소 | 제한된 범위 오용 가능 |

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

```sql
create extension if not exists pgcrypto;

create or replace function public.touch_row()
returns trigger
language plpgsql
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
| `status` | text not null default `'open'` | `open`/`in_progress`/`blocked`/`done`/`archived` |
| `priority` | smallint not null default 2 | 1(높음)~3(낮음) |
| `assignee` | text not null default `'pickle'` | `ceo`/`pickle`/`gpt`/`unassigned` |
| `due_date` | date null | 기한 |
| `completed_at` | timestamptz null | 완료 시각 |
| `source` | text not null default `'web'` | `web`/`pickle`/`gpt`/`migration` |
| `idempotency_key` | text null | 중복 생성 방지 |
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
  status          text not null default 'open'
                  check (status in ('open','in_progress','blocked','done','archived')),
  priority        smallint not null default 2 check (priority between 1 and 3),
  assignee        text not null default 'pickle'
                  check (assignee in ('ceo','pickle','gpt','unassigned')),
  due_date        date,
  completed_at    timestamptz,
  source          text not null default 'web'
                  check (source in ('web','pickle','gpt','migration')),
  idempotency_key text,
  metadata        jsonb not null default '{}'::jsonb,
  version         integer not null default 1,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  deleted_at      timestamptz
);

create unique index tasks_owner_legacy_uidx
  on public.tasks (owner_id, legacy_id) where legacy_id is not null and deleted_at is null;
create unique index tasks_owner_idem_uidx
  on public.tasks (owner_id, idempotency_key) where idempotency_key is not null;
create index tasks_owner_part_status_idx
  on public.tasks (owner_id, part_id, status) where deleted_at is null;
create index tasks_project_idx on public.tasks (project_id) where deleted_at is null;

create trigger tasks_touch before update on public.tasks
  for each row execute function public.touch_row();
```

- `legacy_id`는 이관 시 기존 ID를 그대로 보존해 중복 삽입을 `on conflict`로 흡수한다.
- 데이터 모델 호환: 기존 `{id, text, due, done}` → `legacy_id`, `title`, `due_date`, `status='done'`.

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
| `status` | text not null default `'pending'` | `pending`/`approved`/`rejected`/`expired`/`executing`/`executed`/`failed`/`canceled` |
| `decided_at`/`decided_note` | | 대표 결정 |
| `expires_at` | timestamptz null | 승인 유효 기한 |
| `execution_key` | text null | 실행 1회성 키(선점 시 발급) |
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
                                     'executing','executed','failed','canceled')),
  decided_at       timestamptz,
  decided_note     text,
  expires_at       timestamptz,
  execution_key    text,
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
pending  → approved | rejected | expired | canceled
approved → executing | canceled | expired
executing→ executed | failed
failed   → approved (재시도 승인 시) | canceled
executed → (종결)
rejected → (종결)
expired  → (종결)
canceled → (종결)
```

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
  created_at      timestamptz not null default now()
);
create unique index activity_logs_idem_uidx
  on public.activity_logs (owner_id, idempotency_key, action) where idempotency_key is not null;
create index activity_logs_owner_created_idx on public.activity_logs (owner_id, created_at desc);
create index activity_logs_entity_idx on public.activity_logs (owner_id, entity_type, entity_id);
```

- `before`/`after`에 비밀번호·토큰·카드번호 등 시크릿을 넣지 않는다(애플리케이션 레벨에서 마스킹).
- UPDATE/DELETE 정책을 만들지 않는다. 추가만 가능하고, 삭제는 대표 승인 후 운영자가 SQL로 수행한다.
- 보존: 최근 12개월 조회 기본, 이후 아카이브(별도 테이블/내보내기) 검토.

### 5.8 `settings` — 사용자 설정

| 컬럼 | 타입 | 설명 |
|---|---|---|
| `id` | uuid pk | |
| `owner_id` | uuid not null | |
| `key` | text not null | `ui.motion`, `migration.state`, `pickle.enabled`, `client.min_version` 등 |
| `value` | jsonb not null | 값 |
| `version`/`created_at`/`updated_at` | | |

```sql
create table public.settings (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null default auth.uid() references auth.users(id) on delete cascade,
  key        text not null check (char_length(key) between 1 and 80),
  value      jsonb not null default '{}'::jsonb,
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
  ((select id from auth.users limit 1), 'ui.motion',   '{"enabled": true}'),
  ((select id from auth.users limit 1), 'migration.state', '{"state": "not_started"}'),
  ((select id from auth.users limit 1), 'pickle.enabled',  '{"enabled": false}')
on conflict (owner_id, key) do nothing;
```

- `settings`에는 **시크릿을 저장하지 않는다.** 키·토큰은 Edge Function 시크릿에 둔다.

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
- `activity_logs`는 `select`/`insert`만 허용.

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
grant select, insert, update, delete on public.tasks, public.projects, public.approvals,
     public.reports, public.knowledge, public.settings to authenticated;
grant select, insert on public.activity_logs to authenticated;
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

`activity_logs`는 삭제·수정 정책을 만들지 않는다:

```sql
create policy logs_select on public.activity_logs for select to authenticated
  using (private.is_owner() and owner_id = (select auth.uid()));

create policy logs_insert on public.activity_logs for insert to authenticated
  with check (private.is_owner() and owner_id = (select auth.uid()));
-- update/delete 정책 없음 = 불가
```

`approvals`는 추가로 "승인은 대표 세션에서만"을 애플리케이션과 트리거로 강제한다(9.2절). RLS만으로는 요청자와 승인자를 구분할 수 없으므로, 승인 RPC에서 `auth.uid()` 확인 + `execution_key` 발급을 분리한다.

### 6.2 정책 검증 체크리스트

| 확인 | 기대 |
|---|---|
| `anon` 키로 `select * from tasks` | 0행 또는 권한 오류 |
| 소유자 계정으로 조회 | 본인 행만 |
| 다른 계정(테스트용, 허용목록 밖)으로 조회 | 0행 |
| `owner_id`를 타인 ID로 insert | `with check` 위반으로 실패 |
| `activity_logs` update/delete | 권한 오류 |

---

## 7. 동시성 제어 (낙관적 잠금)

### 7.1 규칙

- 모든 수정 요청은 클라이언트가 읽은 `version`을 함께 보낸다.
- 서버는 `where id = $1 and owner_id = auth.uid() and version = $expected` 로 갱신한다.
- 영향 행이 0이면 **충돌**로 간주하고, 최신 행을 돌려줘 클라이언트가 병합·재시도를 결정한다.
- `updated_at`은 트리거가 서버 시각으로 갱신한다.

```sql
create or replace function public.update_task(
  p_id uuid,
  p_expected_version integer,
  p_patch jsonb
) returns public.tasks
language plpgsql
security invoker
as $$
declare
  v_row public.tasks;
begin
  update public.tasks t
     set title       = coalesce(p_patch->>'title', t.title),
         detail      = coalesce(p_patch->>'detail', t.detail),
         status      = coalesce(p_patch->>'status', t.status),
         due_date    = coalesce((p_patch->>'due_date')::date, t.due_date),
         completed_at= case when coalesce(p_patch->>'status','') = 'done'
                            then coalesce(t.completed_at, now()) else t.completed_at end,
         metadata    = coalesce(p_patch->'metadata', t.metadata)
   where t.id = p_id
     and t.owner_id = (select auth.uid())
     and t.version = p_expected_version
     and t.deleted_at is null
  returning * into v_row;

  if v_row.id is null then
    raise exception 'version_conflict' using errcode = '40001';
  end if;
  return v_row;
end;
$$;
```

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

### 8.3 원자적 선점(claim)

```sql
create or replace function public.claim_approval(
  p_approval_id uuid,
  p_idempotency_key text
) returns public.approvals
language plpgsql
security invoker
as $$
declare
  v_row public.approvals;
begin
  if not private.is_owner() then
    raise exception 'not_owner' using errcode = '42501';
  end if;

  -- 이미 같은 키로 선점된 경우: 그 결과를 그대로 반환(멱등)
  select * into v_row from public.approvals
   where owner_id = (select auth.uid())
     and id = p_approval_id
     and execution_key = p_idempotency_key;
  if found then
    return v_row;
  end if;

  update public.approvals a
     set status = 'executing',
         execution_key = p_idempotency_key
   where a.id = p_approval_id
     and a.owner_id = (select auth.uid())
     and a.status = 'approved'
     and (a.expires_at is null or a.expires_at > now())
  returning * into v_row;

  if v_row.id is null then
    raise exception 'not_claimable' using errcode = 'P0001';
  end if;

  insert into public.activity_logs (owner_id, actor, action, entity_type, entity_id,
                                    idempotency_key, channel, after)
  values ((select auth.uid()), 'pickle', 'approval.claim', 'approval', p_approval_id::text,
          p_idempotency_key, 'pickle', jsonb_build_object('status','executing'));
  return v_row;
end;
$$;
```

- `update ... where status='approved'` 는 원자적이므로 동시에 두 호출이 와도 하나만 성공하고 나머지는 0행 → `not_claimable`.
- 재시도가 같은 키로 오면 첫 분기에서 기존 행을 반환하므로 두 번 실행되지 않는다.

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
    when 'pending'   then new.status in ('approved','rejected','expired','canceled')
    when 'approved'  then new.status in ('executing','canceled','expired')
    when 'executing' then new.status in ('executed','failed')
    when 'failed'    then new.status in ('approved','canceled')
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
  p_result jsonb
) returns public.approvals
language plpgsql
security invoker
as $$
declare
  v_row public.approvals;
begin
  update public.approvals a
     set status = case when p_ok then 'executed' else 'failed' end,
         execution_result = p_result
   where a.id = p_approval_id
     and a.owner_id = (select auth.uid())
     and a.status = 'executing'
     and a.execution_key = p_execution_key
  returning * into v_row;

  if v_row.id is null then
    raise exception 'execution_mismatch' using errcode = 'P0001';
  end if;

  insert into public.activity_logs (owner_id, actor, action, entity_type, entity_id,
                                    idempotency_key, channel, after)
  values ((select auth.uid()), 'pickle',
          case when p_ok then 'approval.execute' else 'approval.execute_failed' end,
          'approval', p_approval_id::text, p_execution_key, 'pickle', p_result);
  return v_row;
end;
$$;
```

### 8.6 실패 재시도 규칙

- `failed`는 자동 재실행하지 않는다. 외부 상태를 먼저 확인하고, 필요하면 대표가 재승인(`failed → approved`)한다.
- `executing`이 비정상 종료로 남으면(예: 30분 초과) 정합성 점검 작업이 외부 상태를 조회한 뒤 `executed`/`failed`로 정리한다. **확인 없이 재실행 금지.**
- 모든 재시도는 같은 `idempotency_key`를 재사용한다(새 키 발급 금지).

---

## 9. 피클 연동 최소 권한 설계

### 9.1 원칙

- 피클은 `service_role` 키를 받지 않는다.
- 피클은 **허용된 RPC만** 호출한다. 테이블 직접 쓰기는 막고, RPC가 검증·기록을 담당한다.
- 승인·삭제·설정 변경은 피클 권한에 없다.
- 토큰은 피클 측 시크릿 저장소에만 두고, 저장소·로그·대화에 남기지 않는다.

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
- 토큰은 `PICKLE_TOKEN_SHA256` 시크릿과 비교한다(원문 저장 금지).
- 요청 크기 상한, 분당 호출 상한, `request_id` 중복 차단.
- 함수 로그에는 `request_id`, `action`, 결과 코드만 남긴다(본문·개인정보 제외).

### 9.3 권한 매트릭스

| 작업 | 대표(웹) | 피클 | 비고 |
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

### 11.1 현재 상태

- `b-office-v1` 키 하나에 전체 상태가 들어 있다.
- 아이폰 Safari와 PC Chrome은 **서로 다른 저장소**를 가지며, 어느 쪽이 최신인지 알 수 없다.
- 사용자는 기기에 따라 다른 체크 상태·메모를 가지고 있을 수 있다.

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

### 11.3 병합 규칙

| 상황 | 판정 | 처리 |
|---|---|---|
| 항목 ID가 한쪽에만 있음 | 고유 항목 | 그대로 이관 |
| 같은 ID, 내용 동일 | 동일 | 1건만 |
| 같은 ID, 텍스트·기한 동일, `done`만 다름 | 상태 차이 | **완료(true) 우선**. 단 `activity_logs`에 `migration.done_conflict` 기록 |
| 같은 ID, 텍스트·기한 다름 | 편집 충돌 | **자동 병합 금지**. 충돌 목록에 넣고 대표가 선택 |
| 텍스트 동일·ID 다름(중복 생성) | 중복 | 1건으로 합침(`legacy_id`는 먼저 것 유지, 나머지는 매핑표에 기록) |
| 메모: 한쪽 비어 있음 | — | 있는 쪽 채택 |
| 메모: 양쪽 다름 | 내용 충돌 | 둘 다 보존하고 구분선으로 합친 뒤 `[확인 필요]` 표시, 대표 검토 |

- 텍스트 정규화: 앞뒤 공백 제거, 연속 공백 1칸, 유니코드 NFC.
- 중복 판정 키: `sha256(part_id + '|' + normalize(title) + '|' + due)`. ID 기반 항목은 ID 우선.

### 11.4 이관 순서

| 단계 | 내용 | 산출물 |
|---|---|---|
| 0 | 사전 공지·동결: 이관 중 양 기기에서 앱을 쓰지 않도록 안내 | — |
| 1 | 양 기기 JSON 내보내기 | 백업 파일 2개 + 매니페스트 |
| 2 | 병합 스크립트 실행(로컬, 오프라인) | 병합 결과 JSON + 충돌 목록 |
| 3 | 대표가 충돌 목록 검토·확정 | 확정 JSON |
| 4 | 스테이징 Supabase에서 드라이런 import | 건수·해시 대조표 |
| 5 | 운영 import (`migration_batch` 태그 부여) | 배치 ID |
| 6 | 검증(11.5절) | 검증 리포트 |
| 7 | 앱을 DB 원본 모드로 전환(`settings.migration.state='live'`) | — |
| 8 | 2주간 원본 `localStorage` 보존 후 정리 | — |

- import는 `on conflict (owner_id, legacy_id) do update`로 재실행 가능하게 만든다(멱등).
- 모든 import 행은 `source='migration'`, `metadata.migration_batch='<batch-id>'`를 갖는다.

### 11.5 검증

| 항목 | 방법 | 통과 기준 |
|---|---|---|
| 건수 | 파트별·전체 업무 수, 완료 수 비교 | 확정 JSON과 일치 |
| 내용 | 표본 20건 이상 육안 대조 + 전체 정규화 해시 비교 | 해시 일치 |
| 중복 | `legacy_id` 중복 0, 중복 판정 키 중복 0(의도한 병합 제외) | 0건 |
| 소유권 | 모든 행 `owner_id` = 대표 | 100% |
| 누락 | 확정 JSON − DB 차집합 | 0건 |
| 메모 | 글자 수·해시 비교 | 일치 또는 `[확인 필요]` 표시된 항목만 차이 |

### 11.6 롤백

1. 트리거 조건: 건수·해시 불일치, 화면 이상, 이관 후 사용 불가.
2. 즉시 조치: 앱을 로컬 모드로 되돌린다(`settings.migration.state='rolled_back'`, 클라이언트는 `localStorage` 원본 사용). 원본은 손대지 않았으므로 즉시 복구된다.
3. DB 정리: `metadata->>'migration_batch' = '<batch-id>'` 행을 소프트 삭제(`deleted_at`)로 표시. 물리 삭제는 검증 후 별도.
4. 이력: `activity_logs`에 `migration.rollback` 기록(배치 ID, 사유, 건수).
5. 재시도: 원인 수정 후 0단계부터 다시. 같은 배치 ID를 재사용하지 않는다.

### 11.7 이번 단계에서 하지 않는 것

- 실제 데이터 내보내기·업로드·DB 생성. 이 문서는 절차와 규칙만 확정한다.

---

## 12. 마이그레이션 리허설(권장)

- 스테이징 프로젝트에 **익명화된 사본**(텍스트 치환)으로 2회 이상 리허설한다.
- 리허설마다 건수·해시 대조표와 소요 시간을 기록한다.
- 실패 주입 테스트: 네트워크 중단, 중복 import, 버전 충돌 1건, 잘못된 JSON 1건.
- 리허설 결과 없이 운영 이관을 시작하지 않는다.

---

## 13. 백업·복구

| 대상 | 주기 | 보관 | 확인 |
|---|---|---|---|
| DB 자동 백업 | Supabase 정책에 따름(무료 티어 범위 확인 필요) | 정책에 따름 | 월 1회 복구 리허설 |
| 수동 스냅샷(`pg_dump` 또는 테이블 CSV) | 주요 변경·이관 전 | 개인 보관(저장소 아님) | 분기 1회 |
| 클라이언트 JSON | 이관 전·큰 변경 전 | 개인 보관 | — |
| 설정·시크릿 목록(값 제외) | 변경 시 | 개인 보관 | — |

복구 우선순위: ① 앱을 로컬 모드로 전환(즉시 사용 가능) → ② DB 스냅샷 복원 → ③ 배치 단위 롤백.

---

## 14. 구현 순서 (V1.2 착수 시)

1. Supabase 프로젝트 생성, 대표 계정 1개, 가입 차단, `private.app_owners` 시드.
2. 스키마 적용(`projects` → `tasks` → `approvals` → `reports` → `knowledge` → `settings` → `activity_logs`).
3. RLS 활성화 + 정책 적용, `anon` 접근 0건 확인.
4. 클라이언트에 로그인 UI(최소) + 읽기 전용 동기화 → 쓰기 동기화 순으로 단계 적용.
5. 낙관적 잠금(`update_*` RPC) 적용, 충돌 UI.
6. 이관 드라이런 → 본 이관 → 검증 → 롤백 리허설.
7. `settings.migration.state` 전환, 2주 관찰.

각 단계는 `dev`에서 하고, 리뷰·승인 후 `main`에 병합한다.

---

## 15. 미해결·결정 필요 사항

| # | 항목 | 필요한 결정 | 권장안 |
|---|---|---|---|
| 1 | 매직링크 vs Google OAuth | 대표 선호 | 매직링크 기본, OAuth 선택 |
| 2 | `knowledge` 한국어 검색 | 형태소 분석 도입 여부 | 초기 `simple`+`ILIKE`, 필요 시 검토 |
| 3 | 오프라인 쓰기 충돌 정책 | 자동 병합 범위 | 비겹침 필드만 자동, 겹치면 사용자 선택 |
| 4 | `activity_logs` 보존 기간 | 12개월 vs 무기한 | 12개월 조회 + 아카이브 |
| 5 | 프리뷰 호스팅 | Cloudflare/Vercel 무료 사용 여부 | V1.2에서 필요 시 도입(비용 0 확인 후) |
| 6 | 피클 연동 토큰 발급 주체 | Edge Function 자체 발급 vs 수동 | 수동 발급·시크릿 등록(단순·통제 용이) |
| 7 | 실패한 승인의 재승인 주체 | 피클 제안 + 대표 승인 | 대표만 재승인 |

---

## 부록 A. 테이블 한눈에 보기

| 테이블 | 핵심 역할 | 주요 상태/키 | 특이점 |
|---|---|---|---|
| `tasks` | 업무·할 일 | `status`, `legacy_id`, `idempotency_key` | 파트 ID check 제약 |
| `projects` | 합동 프로젝트 | `status`, `owner+code` unique | `tasks.project_id` 연결 |
| `approvals` | 대표 결재 | `status` 8단계, `execution_key` | 상태 전이 트리거 |
| `reports` | 보고 | `kind`, `published_at` | Markdown 본문 |
| `knowledge` | 장기 지식 | `topic`, `confidence`, `search` | tsvector 인덱스 |
| `activity_logs` | 감사 이력 | `action`, `entity_type+id` | 추가 전용, FK 없음 |
| `settings` | 설정 | `key` unique(owner) | 시크릿 저장 금지 |

## 부록 B. 검토 체크리스트 (CTO 리뷰용)

- [x] 7개 테이블 모두 정의
- [x] 단일 소유자 인증 + 공개 가입 차단 + RLS
- [x] `service_role` 서버 격리, 클라이언트는 `URL`+`anon`만
- [x] 피클 최소 권한(화이트리스트 RPC, 승인 불가, 삭제 불가)
- [x] 아이폰/PC 데이터 비교·병합, 중복 제거, 검증, 롤백
- [x] `version` 낙관적 잠금
- [x] `idempotency_key` + 상태 전이 가드 + 감사 로그
- [x] 실제 데이터 이전 없음
