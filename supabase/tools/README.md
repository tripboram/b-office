# `supabase/tools/` — 정적 검사기

DB 서버 없이 SQL 파일의 **문법·구조·의존성**을 검사한다. 실행 의미(트리거·RLS 동작)는 이 도구로 알 수 없고,
스테이징에서 `03_verify_security_and_concurrency.sql` 로 확인한다.

> 실행 의미를 로컬에서 확인해야 할 때는 아래 `local_pg_verify.py` 를 쓴다(로컬 PostgreSQL 16, 스테이징 접속 없음).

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

## `04` 증분 SQL 과 롤백 — 생성기·드리프트 검사 (G6)

`04_v12_import_concurrency_protection.sql` 은 `02_rpc.sql` 의 `import_local_backup` 정의를 그대로 가져와
version 대조만 더한 **증분 마이그레이션**이다. 손으로 고치지 않고 생성기로 만든다(롤백은 02 원문을 바이트 그대로 복원).

```bash
python3 supabase/tools/build_04_sql.py           # 04 + 롤백 재생성
python3 supabase/tools/build_04_sql.py --check   # 02 와 어긋나면 exit 1
```

## `local_pg_verify.py` — H1~H4 실제 실행 검증 (로컬 PostgreSQL, 스테이징 아님)

`04` 의 H1~H4(신규 설정·업무의 동시 생성, 행 소실, 필수 version, 적용·롤백 원자성)는 문법 검사나
모의 대역으로는 확인할 수 없다. 이 도구는 **로컬 PostgreSQL 16** 에 `01`→`02`→`04` 를 실제로 적용하고,
두 개의 실제 세션을 경쟁시켜 다음을 확인한다.

```bash
python3 supabase/tools/local_pg_verify.py            # 전체 검증(요약 + 종료코드)
python3 supabase/tools/local_pg_verify.py --json out.json
```

- 데이터 디렉터리: `.tmp/pgverify/` (gitignore). 컨테이너에 `/etc/passwd` 가 없어 `initdb` 를 쓸 수 없으므로
  `postgres --boot` 로 클러스터를 직접 만든다(부트스트랩 + `system_views`/`information_schema`).
- Supabase 가 제공하는 최소 환경(`anon`·`authenticated`·`service_role`, `auth` 스키마·`auth.uid()`)만 흉내 낸다.
  **스테이징의 RLS·Auth 동작을 대신 검증하는 것이 아니다.**
- 기본 바이너리 경로는 이 작업 환경의 `pgserver` 번들(16.2)이다. 다른 환경에서는 `PG_BIN`·`PG_SHARE` 로 지정한다.

## RPC 서명·권한 매니페스트 — 검사 패널의 근거 자료 (G4)

```bash
python3 supabase/tools/build_rpc_manifest.py           # supabase/tools/rpc_manifest.json 생성
python3 supabase/tools/build_rpc_manifest.py --check   # SQL 과 어긋나면 exit 1
python3 supabase/tools/sync_panel_manifest.py          # 패널 HTML 에 내장
python3 supabase/tools/sync_panel_manifest.py --check  # 패널 내장본 드리프트 검사
```

매니페스트는 각 함수의 **스키마·이름·인자 이름·시그니처·EXECUTE 부여 역할**을 담는다.
패널의 C5/C6 는 이 매니페스트로 `404 PGRST202` 를 "인자 이름 오류"와 "함수 미배포/캐시"로 나누고,
`401/403(42501)` 만 차단으로 인정한다(404 를 통과로 보지 않는다).

## 브라우저 검증 (로컬 테스트 대역)

```bash
python3 supabase/tools/browser_test_j1.py      # J1 37항목 (큐 유실·로컬 유실·응답 유실·재접속·설정 row_missing·포기 구분)
python3 supabase/tools/browser_test_i1_i5.py   # I1~I5 54항목 (재연결·이관 기본값/결과 장부·저장 문구)
python3 supabase/tools/browser_test_i6.py      # I6 36항목 (390·375·320 뷰포트·확대·키보드 잘림)
python3 supabase/tools/browser_test_v12.py     # 기존 회귀 219항목
python3 supabase/tools/browser_test_g1_g7.py   # G1~G7 98항목 (레이아웃·오프라인·패널·동시성)
python3 supabase/tools/migration_dryrun.py     # 이관 드라이런 23항목
```

`browser_test_j1.py` 는 이관 장부의 복구 안전성을 실패 주입으로 본다: 큐 유실·로컬 항목 유실·응답 유실·오프라인 재접속·
설정 `row_missing` 응답 유실. **로컬/큐에 없다는 이유로 `done` 으로 마감하지 않는지**, 서버 조회로 확인된 경우에만
완료되고 중복 생성이 0인지, 명시적 포기(`abandoned`)와 저장 성공(`done`)이 구분되는지를 확인한다.

`browser_test_i6.py` 는 390×844 · 375×812 · 320×568 에서 **가로 넘침 0**, 입력칸 16px, 키보드로 visualViewport 가
줄어든 상태의 시트 푸터 노출, 160% 확대에서의 레이아웃 폭·가로 이동을 측정한다.

`browser_test_g1_g7.py` 는 390×844 · 375×812 에서 **가로 스크롤 0**(문서 폭 + 모든 요소의 우측 경계)을 측정하고,
`500 + code 40001` 충돌 분류, 이관 승인 version 대조(A/B/C), 패널 결과의 run 분리·마스킹을 함께 확인한다.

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
| `http_security_check.py` | 실제 HTTP 보안 검증(익명·publishable 키). secret 키 불필요. 직접 쓰기 검사는 **존재하지 않는 합성 id 1건**만 대상으로 한다 | `B_OFFICE_PUBLISHABLE_KEY=… python3 supabase/tools/http_security_check.py --url https://adqnpldmoqmzrvzjcwxl.supabase.co --json out.json` |
| `http_security_check.html` | 대표 로그인 후 C1~C8·M1/M2·**N1~N5 동시성 5종**을 실행하는 브라우저 패널. 비밀번호 저장 없음(메모리만) | 로컬 서버로 열고 URL·키 입력 → 로그인 후 검사 → 동시성 5종 실행 |
| `mock_supabase.py` | 프런트엔드 검증용 Supabase 테스트 대역(메모리 전용). Auth·PostgREST·RPC 응답 형태를 흉내 낸다 | `python3 supabase/tools/mock_supabase.py --port 8899` |
| `browser_test_j1.py` | J1 이관 장부 복구 안전성: 큐 유실·로컬 유실·응답 유실·재접속·설정 row_missing·포기 구분(37항목) | `python3 supabase/tools/browser_test_j1.py` |
| `browser_test_i1_i5.py` | I1 재연결·I2 기본값·I3 결과 패널·I4 장부/중복·I5 문구 검증(54항목) | `python3 supabase/tools/browser_test_i1_i5.py` |
| `browser_test_i6.py` | iPhone 뷰포트·확대·키보드 잘림·가로 넘침 검증(36항목) | `python3 supabase/tools/browser_test_i6.py` |
| `browser_test_v12.py` | 실제 Chromium 으로 **TASK A~E 안정화 + F1~F4 보완 + 실패 주입** 검증(219항목, 테스트 대역 사용) | `python3 supabase/tools/browser_test_v12.py` |
| `migration_dryrun.py` | 합성 JSON 이관 드라이런(매핑·중복·보호·재이관·원자성·충돌) | `python3 supabase/tools/migration_dryrun.py` |
| `concurrency_driver.py` | DB 직결 없이 같은 동시성을 RPC 로 재현(A~E: 재실행·payload 불일치·같은 legacy_id·사용자 수정 경쟁·실패 후 재시도, `--write-test`) | `B_OFFICE_STAGING_OK=1 python3 supabase/tools/concurrency_driver.py --url … --key … --write-test` |
| `negative_tests.py` | 정적 검사기 검출력 시험(4인자 `replace`, `"char" ||`) | `python3 supabase/tools/negative_tests.py` |

- `mock_supabase.py`·`browser_test_v12.py`·`migration_dryrun.py` 는 **테스트 대역**이다. 실제 스테이징·운영 DB 에 연결하지 않는다.
- 로컬에서 연 `index.html` 은 **기본이 스테이징**이다. 테스트는 `?mock=1` 로만 `mock_supabase` 를 쓴다.
- `browser_test_v12.py` 는 `B_OFFICE_CHROMIUM` 환경 변수로 Chromium 경로를 바꿀 수 있다(기본값은 이 작업 환경의 임시 경로).

## 실패 주입 API (`mock_supabase.py`, 테스트 전용)

```bash
curl -X POST localhost:8899/__mock/fault -d '{"path":"create_task","mode":"lose_response"}'
curl -X POST localhost:8899/__mock/fault -d '{"path":"update_task","mode":"delay:1200"}'
curl -X POST localhost:8899/__mock/fault -d '{"path":"update_task","mode":"status:500"}'
curl -X POST localhost:8899/__mock/faults/clear
```

| mode | 의미 |
|---|---|
| `lose_response` | 요청은 처리(커밋)하고 응답만 끊는다 — **응답 유실** 재현 |
| `delay:<ms>` | 응답을 지연한다 — **큐 경합/실행 중 수정** 재현 |
| `status:<code>` | 처리를 건너뛰고 해당 상태(400/401/403/409/500)를 돌려준다 |
| `grow` (`/rest/v1/tasks`) | 응답 후 행 1건을 추가한다 — **페이지네이션 중 데이터 변경** 재현 |

그 밖에 검사용: `/__mock/bump`(업무 version·제목 변경), `/__mock/bump_setting`(설정 version·값 변경),
`/__mock/move_task`(part_id 변경), `/__mock/rpc`(호출 기록), `/__mock/reset`.

## `browser_test_v12.py` 검증 범위 (215항목)

| TASK | 대표 검증 |
|---|---|
| A | 최초 로그인 자동 업로드 0, 원본 불변, 미리보기 건수, 항목별 선택, 신규 8→7건 반영, 7개 메모·링크·모션 보존, 응답 유실 후 같은 `batch_id` 재시도, 보호 항목 덮어쓰기, 서버에만 있는 업무 삭제, 형식 오류 제외 |
| B | 생성 2단계(메타데이터·완료) 확인, 응답 유실에도 1건·같은 idempotency key, 후속 실패 시 큐 유지·`synced` 금지, 연속 수정 경합, 생성 직후 삭제, localStorage 실패 경고, 삭제 충돌(그래도 삭제/서버 유지), 메모 버전 충돌, 디바운스 이탈·로그아웃 flush |
| C | 저장 완료 표시 조건, 400 영구 실패 무한 재시도 금지, 오프라인 큐·캐시 재개, online 재확인, 401 재로그인, 1,005행 페이지네이션·총계 대조·드리프트 재조회 |
| D | 범위 키(UID), 소유자 검증, 비소유자 차단, secret/service_role 키 차단, 허용목록 URL, 만료 세션, 로그아웃(보관/캐시 삭제) |
| E | MM/DD 연도 전환·02/30·윤년, 없는 날짜는 제목 보존, due_raw 일관성, part_id 정규화, 초기화 범위(로컬/클라우드), 일러스트·캐릭터·7파트·5탭 |
| **F1** | 후속 저장 실패 시 이전 완료 표시 금지·장부 유지·실패 항목 기록, 재시도 후 완료, 새로고침/재시작 후 승인 후속 자동 재개, 이관 RPC 응답 유실 시 같은 배치 재전송, **삭제만 선택한 이관** |
| **F2** | 미리보기 당시 `version` 을 승인 기록에 보관, 승인 후 다른 기기 수정은 자동 덮어쓰기 없이 충돌 검토, `승인한 값 유지`/`서버 값 사용` 양쪽, 설정 version 충돌 |
| **F3** | panel·CLI 가 CHIEF 전체 행을 직접 PATCH/DELETE 하지 않음(합성 id 1건), M1 이 실행별 고유 batch·legacy id, 합성 데이터 정리(M2/N9) |
| **F4** | panel 동시성 5종(N1~N5)이 N0~N9 로 PASS, 실행마다 다른 run id, 남은 합성 행 0, 다중 탭 단일 쓰기 잠금(보기 전용 탭 쓰기 차단·넘겨받기·큐 손실 없음) |

정적 검사(`sql_static_check.py`)·음성 시험(`negative_tests.py`)·이관 드라이런(`migration_dryrun.py`)은 별도로 실행한다.
