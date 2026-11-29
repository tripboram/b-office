# CEO 스테이징 SQL 실행 안내 (V1.2 · TASK D)

이 문서는 대표가 **b-office-staging** 에 `01_schema.sql → 02_rpc.sql → 03_verify_security_and_concurrency.sql` 을 직접 실행하는 순서와, 실패했을 때 되돌리는 방법을 다룬다.
**운영(production) DB 에서는 실행하지 않는다.** 이 단계는 스테이징에서 스키마·권한·동시성만 확인하는 준비 단계다.

- 관련 파일
  - `supabase/00_diagnose_rollback.sql` — **읽기 전용 진단**(지금 DB 상태 확인, 표 한 장, 아무것도 바꾸지 않음)
  - `supabase/01_schema.sql` — 스키마·RLS·트리거·헬퍼 함수·소유자 등록 (약 1분)
  - `supabase/02_rpc.sql` — 쓰기 RPC 8개(사람용) + V1.4용 3개(비활성) (약 1분)
  - `supabase/03_verify_security_and_concurrency.sql` — 자동 검증 53항목 (약 10초)
  - `supabase/04_v12_import_concurrency_protection.sql` — 증분: 이관 동시성 보호(H1~H4, 단일 트랜잭션)
  - `supabase/04_v12_import_concurrency_protection_verify.sql` — **읽기 전용** 04 적용 전/후 확인
  - `supabase/04_v12_import_concurrency_protection_rollback.sql` — 04 되돌리기(단일 트랜잭션)
  - `supabase/tools/sql_static_check.py` — 실행 전 문법·구조 검사(선택, DB 불필요)
  - `supabase/tools/local_pg_verify.py` — 로컬 PostgreSQL 로 H1~H4 를 실제 실행 검증(스테이징 접속 없음)

---

## 0. 지금 상태부터 확인 — 읽기 전용 진단 (실행 전·실패 후 모두)

`01_schema.sql` 이 한 번 실패한 뒤라면, **다음에 무엇을 할지 정하기 전에** 이 파일을 먼저 실행한다.
`supabase/00_diagnose_rollback.sql` 전체를 SQL Editor 에 붙여 넣고 실행하면 표 한 장이 나온다.

- **아무것도 바꾸지 않는다.** SELECT 만 있고 DDL·DML·ROLLBACK 문이 없다. 몇 번을 실행해도 안전하다.
- 첫 줄(`0. 종합`)이 판정이다.

| 판정 | 뜻 | 다음 행동 |
|---|---|---|
| `ROLLED_BACK` | `01` 이 만든 객체가 하나도 없다(정리할 것이 없다) | 고친 `01` 부터 그대로 다시 실행 |
| `APPLIED` | `01` 이 정상 적용된 상태 | `02` → `03` 으로 진행 |
| `PARTIAL` | 일부만 존재한다 | 아래 항목(테이블·정책·트리거 개수)에서 빠진 것을 확인. `01` 은 재실행 안전하지만 원인을 먼저 본다 |

표의 나머지 줄은 판정 근거다: `private` 스키마·`public` 7개 테이블·`task_status` enum·헬퍼 함수 11개·RLS 켜진 테이블 7개·정책 25개·트리거 7개·기본 설정 시드 3행, 그리고 존재하는 표의 행 수(`auth.users` 포함).

---

## 1. 실행 전 확인 (5분)

| # | 할 일 | 확인 방법 | 통과 기준 |
|---|---|---|---|
| 1-1 | 스테이징 프로젝트가 맞는지 확인 | Supabase 대시보드 상단 프로젝트 이름이 **b-office-staging** 인지 | 운영 프로젝트가 아님 |
| 1-2 | 무료 플랜 유지 | Organization > Billing | 유료 기능·결제 0원 |
| 1-3 | 공개 가입 차단 | Authentication > Providers > Email | **Allow new users to sign up = OFF** |
| 1-4 | 대표 계정 1개 | Authentication > Users | 계정 1개, 다른 계정 없음 |

> 무료 플랜은 1주 저활동이면 프로젝트가 일시정지된다. 그때는 대시보드에서 **Resume** 후 이어서 실행한다(데이터는 남아 있다).

### 1-5) 2026-11-29 현재 상태 — 01·02 는 **이미 적용됨** (재실행 금지)

- 스테이징에는 `01_schema.sql`·`02_rpc.sql` 이 **정상 적용되어 있다.** 아래 2~3절은 **새 프로젝트를 처음 세팅할 때**의 절차이며, 지금 다시 실행하지 않는다.
- 이날 Cel CTO 가 스테이징에서 직접 고쳐 통과시킨 두 가지를 `dev` 소스에 그대로 반영했다(소스-스테이징 일치):
  1. 정책 식 정규화의 공백 단계는 `pg_catalog.regexp_replace(…)`. `replace(…, '[[:space:]]+', '', 'g')` 는 **4인자라 존재하지 않는 함수**다.
  2. S14 의 `defaclobjtype` 은 `::text` 로 캐스팅한 뒤 `||`. (`"char"` 타입)
- 따라서 지금 필요한 것은 **재실행이 아니라 확인**이다. 원하면 `03_verify_security_and_concurrency.sql` 만 다시 돌려 53개 검사와 `Z01` 을 확인한다(이 파일은 항상 롤백되어 데이터를 남기지 않는다).
- `02_rpc.sql` 은 변경이 없다.

---

## 2. 실행 직전 준비 (대표 계정 UUID 넣기)

`01_schema.sql` 10절에는 자리표시자가 들어 있다. **dev 브랜치(GitHub)에는 이 자리표시자만 둔다.** 실제 UUID 는 실행하는 순간에만 채운다.

```sql
c_owner text := '<CEO_TEST_USER_UUID>';   -- ← 실행할 때만 대표 계정 UUID 로 바꾼다
```

### 2-1) 대표 계정 UUID 확인
1. Supabase > **Authentication > Users** 에서 대표 계정을 연다.
2. **User UID** 를 복사한다(예: `8f3c1a52-....-....`). 이메일 주소가 아니다.

### 2-2) 이메일 확인 상태 확인 (로그인 실패의 가장 흔한 원인)
1. Authentication > **Providers > Email** 의 **Confirm email** 값을 본다.
2. **ON** 이면 대표 계정의 `Email Confirmed` 가 `true` 여야 로그인할 수 있다.
   - `false` 면 Users 에서 그 계정 → **Confirm email** (또는 메일의 확인 링크)로 먼저 확인 처리한다.
3. `01_schema.sql` 은 확인되지 않은 계정이면 **경고 NOTICE** 를 남긴다(스키마 적용은 그대로 진행된다).

### 2-3) 자리표시자 바꾸는 방법 (커밋하지 않는다)
- **권장**: `01_schema.sql` 전체를 SQL Editor 에 붙여 넣은 뒤, 편집기 안에서 `<CEO_TEST_USER_UUID>` 한 곳만 UUID 로 바꾸고 실행한다. 파일은 저장하지 않는다.
- 로컬 편집기에서 바꿨다면 `git status` 로 확인하고 **커밋하지 않는다**(`git checkout -- supabase/01_schema.sql` 로 되돌린다).
- 자리표시자가 남아 있으면 01 은 아래 메시지로 **멈추고 전체를 롤백**한다. 절반만 적용된 상태가 남지 않는다.
  ```
  owner_uuid_required: 이 파일 10절의 c_owner 에 대표 계정 UUID 를 넣으세요. 자동 등록하지 않습니다.
  ```
- UUID 형식이 틀리면 `owner_uuid_invalid`, `auth.users` 에 없으면 `owner_uuid_not_found` 로 멈춘다.

---

## 3. 실행 순서 (01 → 02 → 03, 그리고 증분 04)

각 파일은 **SQL Editor 에 전체를 붙여 넣고 한 번에 실행**한다. 중간에 문장을 나눠 실행하지 않는다(파일이 서로를 전제로 하고, 03 은 전체가 한 트랜잭션이다).

### 3-1) `01_schema.sql`
- 기대 결과: 마지막에 아래 NOTICE 3줄 이상
  ```
  app_owners: ok — owner=<UUID>, auth.users 전체 1행
  settings seed: ok (3 rows)
  self_check: ok — tables=7, columns(user_edited·user_modified_at)=ok, policies=25(...), triggers=7, definer=6(search_path 고정), grants=read-only
  ```
- 실패 시: 화면의 메시지 첫 줄(`missing_role:`, `owner_uuid_required:`, `self_check: ...`)을 그대로 보관한다. 파일 전체가 롤백되므로 고친 뒤 **다시 01 부터** 실행하면 된다.
- `self_check: 정책 정의 불일치 …` 가 나오면 메시지 뒤쪽 `실제 정의:` 에 그 정책의 실제 `USING`/`WITH CHECK` 식이 그대로 찍힌다(V1.2 hotfix 판부터). 메시지와 함께 `00_diagnose_rollback.sql` 로 롤백 여부를 확인한다.

### 3-2) `02_rpc.sql`
- 기대 결과: 마지막에
  ```
  self_check: ok — RPC 11개(definer·search_path 고정). 사람용 8 = authenticated 전용, 벨라용 3 = V1.2 비활성(실행 권한 0), private 헬퍼 = is_owner 만 노출
  ```
- 실패 시: `missing_object: ...` 면 01 이 먼저 적용됐는지 확인한다.

### 3-3) `04_v12_import_concurrency_protection.sql`  ← **V1.2 G6 + H1~H4 (증분, 배포 전 필수 확인)**

**순서: 04 는 `03` 다음에 실행한다.** (`03` 의 이관 검사 payload 는 04 이전 계약으로 작성되어 있다 — 3-4절 참고)

1. **(전) 확인** — `04_v12_import_concurrency_protection_verify.sql` 전체를 실행하고 첫 줄과 지문을 적어 둔다.
   ```
   STATE                      | ROLLED_BACK — 02 정의(04 미적용)
   DEFINITION_MD5             | <값>
   DATA_FINGERPRINT(tasks)    | <값>
   DATA_FINGERPRINT(settings) | <값>
   ```
2. **적용** — `04_v12_import_concurrency_protection.sql` 전체를 붙여 넣고 한 번에 실행한다.
   이 파일은 **하나의 트랜잭션**이다: 함수 변경 → 권한 변경 → 자기점검. 중간에 실패하면 아무것도 적용되지 않는다.
   - 기대 결과 notice: `h_self_check: ok — 04(H1~H4) 적용됨 (설정/업무 version 대조, 신규 동시 생성·행 소실은 충돌 보존, 필수 version)`
3. **(후) 확인** — verify 파일을 다시 실행한다.
   - `STATE = APPLIED`
   - `DATA_FINGERPRINT(tasks/settings)` 가 1)과 **같아야 한다**(04 는 테이블을 바꾸지 않는다).
4. **실패했을 때** — **곧바로 롤백하지 않는다.** 먼저 verify 로 상태를 본다.

| verify STATE | 뜻 | 다음 행동 |
|---|---|---|
| `APPLIED` | 정상 적용 | 그대로 진행 |
| `ROLLED_BACK` | 02 상태(04 미적용) | 오류 메시지를 보관하고 2)를 다시 실행 |
| `PARTIAL` | 일부만 들어감 | `04_v12_import_concurrency_protection_rollback.sql` 실행(02 정의로 복원) → 다시 2) |
| `UNKNOWN` | 01/02 미적용 | `01`·`02` 상태를 먼저 확인(0절) |

- 하는 일: `public.import_local_backup` 이 payload 의 `expected_version`/`setting_versions` 를 **행 잠금 뒤 원자적으로 대조**한다.
  승인(미리보기) 뒤 서버가 바뀐 항목은 **덮지 않고** `version_conflict`/`conflicts` 로 돌려준다.
  신규 설정·업무를 두 세션이 **동시에** 만들면 진 쪽은 서버 오류(500)가 아니라 **충돌**을 받는다.
  `expected_version > 0` 인데 행이 없으면 **만들지 않는다**(자동 복원 금지).
  version 없는 payload 는 `22023` 으로 **거부**한다(02 규칙으로 돌아가지 않는다).
- 되돌리기: `04_v12_import_concurrency_protection_rollback.sql` — 02 의 원래 함수 정의를 그대로 복원하고
  `private.import_setting_guarded` 를 제거한다. **롤백도 단일 트랜잭션 + 자기점검**이라, 실패하면 되돌림 자체가 취소된다.
- 생성기·드리프트 검사: `python3 supabase/tools/build_04_sql.py --check` (02 와 어긋나면 exit 1).

### 3-4) `03_verify_security_and_concurrency.sql`
> **04 를 적용한 뒤에는 `03` 을 다시 실행하지 않는다.** `03` 의 이관 검사(B 계열)는 04 이전 계약(version 없는 payload)으로
> 작성되어 있어, 04 적용 뒤에는 `22023 invalid_payload` 로 실패한다(의도된 강제). 04 이후 확인은
> `04_…_verify.sql`·`http_security_check.html`(N1~N12)·`local_pg_verify.py` 가 담당한다.
- 기대 결과: **마지막 SELECT 결과 표**
  - 첫 줄: `0 FAIL / 0 SKIP / 53 PASS` (권장) — SKIP 이 있으면 그 줄이 "SKIP 은 통과가 아니다"라고 표시한다.
  - 마지막 줄: `Z01 PASS — ROLLBACK 후 기존 데이터 불변(...)`
- **이 파일은 데이터를 남기지 않는다.** 검증 본문이 단일 트랜잭션으로 돌고 끝에서 항상 롤백된다. 그래서 FAIL 이 나도, 중간에 오류가 나도(`ABORTED`), DB 에는 아무것도 남지 않는다. 원인을 고친 뒤 그대로 다시 실행하면 된다.
- SKIP 이 나오는 경우: SQL Editor 에서 `SET ROLE` 이 막혀 C 시리즈(RLS 실제 세션 검사)가 건너뛰어진 경우다. 통과로 세지 않는다 — `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` 12.2 의 HTTP 테스트로 보완한다.

---

## 4. 결과 읽는 법 (`03`)

| 표시 | 뜻 | 다음 행동 |
|---|---|---|
| `N FAIL / M SKIP / K PASS` | 자동 검사 결과 | FAIL 이 있으면 해당 항목(12.2)을 고치고 다시 실행 |
| `ABORTED — 검증 중단` | 검사 도중 예외(전제 조건·권한 등) | 첫 줄의 `원인:` 메시지를 고치고 다시 실행. 변경은 이미 롤백됨 |
| `Z01 PASS` | 롤백 후에도 tasks·settings·approvals·activity_logs 의 행 수·내용·version 해시가 실행 전과 같다 | 정상 |
| `Z01 FAIL` | 기존 데이터가 달라졌다 | **즉시 중단하고 조사**(정상 실행에서는 나오지 않는다) |

---

## 5. 동시 이관 시험 (선택 · 별도 세션 2개)

`03` 은 한 세션에서 돌기 때문에 "동시에 두 번 이관"을 만들 수 없다. 그 항목만 psql 로 확인한다.

```bash
# psql 설치 필요. 비밀번호는 URI 에 넣지 않는다 — 실행하면 조용히 물어본다.
B_OFFICE_STAGING_OK=1 supabase/tools/verify_import_concurrency.sh \
  "postgresql://postgres@<staging-host>:5432/postgres" <CEO_OWNER_UUID> --cleanup
```

- 확인하는 것: 같은 `batch_id` 동시 2세션 → 한 번만 적용(합계 `inserted`=1), 다른 쪽은 첫 세션 커밋을 기다렸다가 `replayed=true`, `replay_count=1`. 다른 payload 를 동시에 보내면 `batch_payload_mismatch` 로 거부되고 부분 쓰기가 0이다.
- 이 스크립트만 **실제 행을 커밋**한다(합성 값 + 장부·감사 로그). `--cleanup` 을 주면 그 실행이 만든 행만 지운다.
- 연결 문자열이 `b-office-staging` 으로 보이지 않으면, 비밀번호가 URI 에 들어 있으면 스크립트가 스스로 거부한다.
- **DB 비밀번호 없이** 하려면 RPC 드라이버를 쓴다(대표 세션 토큰 필요):
  ```bash
  B_OFFICE_STAGING_OK=1 python3 supabase/tools/concurrency_driver.py \
    --url https://adqnpldmoqmzrvzjcwxl.supabase.co --key sb_publishable_… --write-test
  ```
  합성 업무는 끝에 소프트 삭제되고, 장부·감사 로그 정리 SQL 을 출력한다.

---

## 6. 실패 복구

| 상황 | 상태 | 복구 |
|---|---|---|
| 01/02 실행 중 오류 | SQL Editor 는 스크립트 전체를 한 트랜잭션으로 보내므로 **부분 적용이 남지 않는다** | `00_diagnose_rollback.sql` 로 `ROLLED_BACK` 확인 → 메시지 확인 → 고침 → 01 부터 다시 |
| 01 재실행 | `if not exists` / `create or replace` 로 안전하게 다시 지나간다 | 그대로 재실행 |
| `owner_mismatch` | 이미 다른 UUID 가 소유자로 등록됨 | 자동으로 바꾸지 않는다. 누가 등록했는지 확인 후 필요하면 `delete from private.app_owners;` 를 **스테이징에서만** 실행하고 01 재실행 |
| 03 `ABORTED` | 변경 없음(롤백 완료) | 원인만 고쳐 다시 실행 |
| 03 `FAIL` | 변경 없음 | 해당 항목 조치 후 다시 실행 |
| 검증을 중간에 멈추고 싶다 | SQL Editor 에서 Stop | 이미 롤백 또는 트랜잭션 종료 — 남는 행 없음 |

**하지 말 것**
- 운영(production) DB 에 실행, 실제 사용자 데이터 이관, 유료 기능·애드온 켜기, V1.4 외부 실행 RPC 권한 열기(`grant execute ... to service_role`).
- 대표 UUID·비밀번호·DB 비밀번호·키를 GitHub 에 커밋. `.env`·SQL Editor 안에서만 쓴다.

---

## 7. 이 단계가 끝났다는 뜻

1. `01`·`02` 가 NOTICE `self_check: ok` 로 끝났다.
2. `03` 이 `0 FAIL / 0 SKIP / 53 PASS` + `Z01 PASS` 를 보여 준다(SKIP 이면 12.2 로 보완).
3. (선택) 동시 이관 시험이 `RESULT: PASS`.
4. `private.app_owners` 에 대표 1행, 앱 로그인 후 본인 업무만 보인다.

여기까지가 V1.2 **스테이징 준비**다. 실제 데이터 이관(`migration.state='live'`)은 별도 단계(설계 11.4)이며, 그 전에 이 문서의 실행을 마쳐야 한다.

---

## 8. V1.2 프런트엔드 로그인 (스테이징)

`dev` 의 `index.html` 은 로그인 후에만 업무 화면을 그린다. 연결 정보는 로그인 화면의 **연결 설정**에 미리 들어 있다.

| 항목 | 값 |
|---|---|
| Supabase URL | `https://adqnpldmoqmzrvzjcwxl.supabase.co` |
| Publishable 키 | `sb_publishable_Ecl2i4qqKmb9C1nOR325wg_IG6g0S4L` (공개 가능, secret 아님) |
| 계정 | 대표 계정 이메일·비밀번호 (입력값은 저장되지 않음) |

- 로그인하면 상단 칩에 **저장 중 → 저장됨** 과 마지막 동기화 시각이 보인다. 오프라인이면 **오프라인**으로 바뀌고 변경은 로컬에 쌓였다가 재접속 때 반영된다.
- 다른 기기에서 같은 항목을 먼저 고쳤으면 **충돌** 칩과 모달이 뜨고, 내 값/서버 값 중 하나를 고른다.
- 로그아웃은 상단(모바일은 하단) **로그아웃** 버튼이다. 세션과 화면의 업무 데이터를 지운다.
- 소유자 세션 HTTP 검증은 `supabase/tools/http_security_check.html` 을 열어 같은 URL·키로 로그인하면 C1~C7 을 실행한다(비밀번호는 페이지 메모리에만 있고 저장하지 않는다).

**아직 검증하지 않은 것**: 실제 대표 계정으로 로그인한 뒤의 실 스테이징 동기화, 실 스테이징 독립 세션 동시성. 이 두 가지는 대표 확인이 필요하다.
