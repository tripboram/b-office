# `supabase/tools/` — 정적 검사기

DB 서버 없이 SQL 파일의 **문법·구조·의존성**을 검사한다. 실행 의미(트리거·RLS 동작)는 이 도구로 알 수 없고,
스테이징에서 `03_verify_security_and_concurrency.sql` 로 확인한다.

## `verify_import_concurrency.sh` — 동시 이관 시험 (TASK A)

`03` 은 한 세션에서 돌기 때문에 "같은 batch_id 동시 실행"을 만들 수 없다. 이 스크립트는 psql 두 세션을 띄워
**한쪽이 커밋 전에 머무는 동안 다른 쪽이 기다렸다가 `replayed=true` 로 돌아오는지**, `inserted` 합계가 1인지 확인한다.

```bash
B_OFFICE_STAGING_OK=1 supabase/tools/verify_import_concurrency.sh \
  "postgresql://postgres:<비밀번호>@<staging-host>:5432/postgres" <CEO_OWNER_UUID> [--cleanup]
```

- 스테이징 전용: `B_OFFICE_STAGING_OK=1` 과 연결 문자열의 `b-office-staging` 표기가 없으면 **거부**한다.
- 이 스크립트만 **실제 행을 커밋**한다(합성 업무 1 + 장부 1). `--cleanup` 으로 그 실행이 만든 행만 지운다.
- 종료 코드 0 = PASS, 1 = FAIL, 2 = 사용법·환경 오류.

## 음성 시험 — 검사기가 실제로 잡는지 확인

```bash
python3 supabase/tools/negative_tests.py
```

기준 파일이 0 ERROR 인지, 그리고 알려진 위반 2종(4인자 `replace`, `"char"` 무캐스팅 연결)을
실제로 검출하는지 확인한다. `PASS 3 / FAIL 0` 이면 정상이다.

## 실행

```bash
pip install pglast          # 8.x = PostgreSQL 18 문법
python3 supabase/tools/sql_static_check.py \
  supabase/01_schema.sql \
  supabase/02_rpc.sql \
  supabase/03_verify_security_and_concurrency.sql \
  --json static-check.json
```

- 파일은 **실행 순서대로** 넘긴다. 뒤 파일이 앞 파일이 만든 테이블·함수를 쓰기 때문에, 순서를 지켜야 의존성 검사가 맞는다.
- 종료 코드: ERROR 0건이면 0, 있으면 1.

## 검사 항목

| 규칙 | 내용 |
|---|---|
| 구문 | 문장 단위 `libpg_query` 파싱(PG18 문법) |
| plpgsql | `CREATE FUNCTION`·`DO` 본문 파싱 + 본문 안의 SQL 문장 재파싱 |
| SQL 함수 | `language sql` 함수 본문을 SQL 로 파싱(생성 시점에 실제로 해석됨) |
| `sql_special_qualified` | `pg_catalog.nullif`·`coalesce`·`cast`·`extract`·`current_timestamp` 등 **문법 요소를 스키마 한정**한 경우 |
| `replace_arity` | `replace()` 에 인자가 3개가 아닌 경우(4인자 `'g'` 플래그는 `regexp_replace` 의 사용법) |
| `char_concat` | `pg_default_acl.defaclobjtype`·`pg_policy.polcmd` 같은 `"char"` 컬럼을 `::text` 없이 `\|\|` 로 연결한 경우 |
| `uuid_aggregate` | `min(uuid)`·`max(uuid)` — PostgreSQL 에 없는 집계 |
| `dependency_order` | 참조 객체가 나중에 만들어지는 경우. SQL 함수 본문·인덱스·트리거·정책은 생성 시점 검사(ERROR), plpgsql 본문은 실행 시점이라 WARN |
| `on_conflict_inference` | `ON CONFLICT` 대상 컬럼·조건이 부분 고유 인덱스 정의와 일치하는지(42P10 위험) |
| `column_unknown` | INSERT 컬럼 목록·UPDATE SET 대상이 `CREATE TABLE` 정의에 있는지 |
| `signature_unknown` | `GRANT`/`REVOKE`/`COMMENT` 의 함수 시그니처가 실제 정의와 맞는지 |
| `enum_todo` | `'todo'`/`'doing'` 문자열(거부 테스트용이면 정상 — WARN) |

## 한계 (정직하게)

- libpg_query 의 PL/pgSQL 파서는 표현식 안의 **비-public 스키마 한정**과 **사용자 정의 enum 타입 변수**를 해석하지 못한다.
  이때 검사기는 `private.` → `public.`, `public.task_status` → `text` 로 **치환한 사본**을 파싱한다(원문 SQL 은 바꾸지 않는다).
  치환한 본문 수는 결과에 `plpgsql_namespace_shim` 으로 표시된다.
- 타입 추론·함수 오버로드 해석·권한 평가는 하지 않는다(서버가 필요하다).
- 정규식 보조 검사는 주석·문자열 리터럴을 공백으로 가린 사본에 적용한다(설명문 속 예시를 위반으로 오인하지 않게).

## 음성 시험(검사기가 실제로 잡는지)
| 주입 | 결과 |
|---|---|
| `private.log_event` 를 `activity_logs` 앞으로 이동 | `dependency_order: public.activity_logs(…)` ERROR |
| `insert into public.settings (…, no_such_col)` | `column_unknown: INSERT settings: 없는 컬럼 'no_such_col'` ERROR |
| `nullif` → `pg_catalog.nullif` | `sql_special_qualified` ERROR |
| 공백 정규화의 `regexp_replace` → 4인자 `replace` | `replace_arity` ERROR |
| `defaclobjtype::text \|\| ':'` → `defaclobjtype \|\| ':'` | `char_concat` ERROR |
| `on conflict (a,b) where a is not null` 의 조건을 다른 것으로 바꿈 | `on_conflict_inference: 조건이 인덱스 정의와 다르다` ERROR |

## V1.2 후속 개발 도구 (2026-11-29)

| 도구 | 역할 | 실행 |
|---|---|---|
| `http_security_check.py` | 실제 HTTP 보안 검증(익명·publishable 키). secret 키 불필요 | `B_OFFICE_PUBLISHABLE_KEY=… python3 supabase/tools/http_security_check.py --url https://adqnpldmoqmzrvzjcwxl.supabase.co --json out.json` |
| `http_security_check.html` | 대표 로그인 후 C1~C7(조회·직접 쓰기 거부·V1.4 RPC 차단·허용 RPC)을 실행하는 브라우저 패널. 비밀번호 저장 없음 | 로컬 서버로 열고 URL·키 입력 → 로그인 후 검사 |
| `mock_supabase.py` | 프런트엔드 검증용 Supabase 테스트 대역(메모리 전용). Auth·PostgREST·RPC 응답 형태를 흉내 낸다 | `python3 supabase/tools/mock_supabase.py --port 8899` |
| `browser_test_v12.py` | 실제 Chromium 으로 로그인·동기화·오프라인·충돌·회귀·모바일 검증(테스트 대역 사용) | `python3 supabase/tools/browser_test_v12.py` |
| `migration_dryrun.py` | 합성 JSON 이관 드라이런(매핑·중복·보호·재이관·원자성·충돌) | `python3 supabase/tools/migration_dryrun.py` |
| `concurrency_driver.py` | DB 직결 없이 같은 동시성을 RPC 로 재현(대표 JWT, `--write-test`) | `B_OFFICE_STAGING_OK=1 python3 supabase/tools/concurrency_driver.py --url … --key … --write-test` |
| `negative_tests.py` | 정적 검사기 검출력 시험(4인자 `replace`, `"char" ||`) | `python3 supabase/tools/negative_tests.py` |

- `mock_supabase.py`·`browser_test_v12.py`·`migration_dryrun.py` 는 **테스트 대역**이다. 실제 스테이징·운영 DB 에 연결하지 않는다.
- `browser_test_v12.py` 는 `B_OFFICE_CHROMIUM` 환경 변수로 Chromium 경로를 바꿀 수 있다(기본값은 이 작업 환경의 임시 경로).
