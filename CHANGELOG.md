# CHANGELOG

이 저장소의 주요 변경 이력을 기록한다. 형식은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/)를 따르고,
버전은 `MAJOR.MINOR.PATCH`를 쓴다. 개발 중 버전은 `-dev` 접미사를 붙인다.

구성: **CEO**(대표) · **CHIEF & COO** Bella(벨라) · **CTO & CSO** Celeste(셀레스테, Cel)

## [Unreleased]

### Added (2026-12-29, V1.3d — 체크리스트 승인·완료·보류·패스 4단 결정 버튼 — `feat/v13d-four-decisions`, 운영 무변경)

**UI (`src/index.html` · `src/v13-core.js` → `tools/build_v13.py --env staging`)**
- 체크리스트(오피스 인라인 `#partCheck` · 현황 목록 · 파트 상세 모달)의 3단 결정 버튼 → **`승인` · `완료` · `보류` · `패스` 4단 결정 버튼**(높이 32px·4열 세그먼트 `repeat(4,minmax(0,1fr))`, 390px 안에서 1줄 정렬·줄바꿈·글자 잘림·가로 넘침 없음).
  - 매핑(기존 `public.task_status` enum 5값 그대로 — **DB SQL 마이그레이션 없음**): 미결정=`open` · **승인=`in_progress`(파랑 — 대표 승인 완료, 진행/실행 단계)** · **완료=`done`(초록 — 이미 끝난 일)** · 보류=`blocked`(주황·앰버) · 패스=`archived`(회색·취소선).
  - 이미 선택된 버튼을 다시 누르면 `open`(미결정)으로 되돌린다. 서버 쓰기는 기존 `update_task` RPC 에 기존 `status` enum 값만 보낸다.
- 상태 배지: `승인됨`(파랑 `approve`·`in_progress`) · `완료`(초록 `complete`·`done`) · `보류`(주황 `hold`·`blocked`) · `패스`(회색 `pass`·`archived`). 상태별 카드 배경(파랑/초록/주황/회색)·패스 취소선.
- 상단 요약 카드(`내가 체크할 일` · `오늘 마감`)는 **오직 `open`(미결정)만 집계**한다 — `in_progress`(승인)·`done`(완료)·`blocked`(보류)·`archived`(패스)는 모두 대표의 결정이 끝난 항목으로 제외.
- 파트 카드: `결정 N/전체` + `승인 N · 완료 M · 보류 K · 패스 L` 보조 표기(좁은 화면에서는 두 줄로 자연스럽게 접힘). 파트 헤더·모달 카운트도 같은 형식.
- 현황 필터: `미결정` · `내가 체크` · `오늘 마감` · `승인` · `완료` · `보류` · `패스` · `전체` · `마감 있는 일`. `미결정` 필터는 `open` 만 보여 준다.
- `toggleTask()` 호환 래퍼는 기존처럼 `done`↔`open` 유지. `tools/v13_core_test.py` 102 → 108건(4단 매핑·토글·배지·`decisionCounts`·`actionCounts` 테스트 업데이트).
- Playwright 모바일 390×844 실측 25/25 PASS — 4버튼 1줄 정렬(`topDiff 0`)·높이 32px·글자 잘림 0(`scrollWidth≤clientWidth`)·가로 넘침 0·`승인→완료→보류→패스→미결정` 5회 전이 및 `update_task` RPC 8회 호출 확인(콘솔·페이지·모의 RPC 오류 0).

### Added (2026-12-29, V1.3c — 체크리스트 승인·보류·패스 3단 결정 버튼 — `feat/v13c-decision-buttons`, 운영 무변경)

**UI (`src/index.html` · `src/v13-core.js` · `src/v13-ui.js` → `tools/build_v13.py --env staging`)**
- 체크리스트(오피스 인라인 `#partCheck` · 현황 목록 · 파트 상세 모달)의 단일 체크박스 → **`승인` · `보류` · `패스` 3단 결정 버튼**(높이 32px·3열 세그먼트, 390px 안에서 줄바꿈·가로 넘침 없음).
  - 매핑: 미결정=`open` · 승인=`done`(초록) · 보류=`blocked`(앰버) · 패스=`archived`(회색·취소선). 기존 `in_progress` 항목은 `진행` 배지로 유지.
  - 이미 선택된 버튼을 다시 누르면 `open`(미결정)으로 되돌린다. 서버 쓰기는 기존 `update_task` RPC 에 기존 `status` enum 값만 보낸다 — **DB SQL 마이그레이션 없음**(로컬 PostgreSQL 16.2 실측 12/12 PASS: done·blocked·archived·open 전이, 허용 컬럼 검증, 감사 로그, 버전 충돌).
- 항목 메타 줄에 현재 상태 배지(`승인됨` · `보류` · `패스` · `진행`) 표시. 상태별 카드 배경·취소선으로 한눈에 구분.
- 상단 요약 카드(`내가 체크할 일` · `오늘 마감`)는 결정된 항목(`done`·`blocked`·`archived`)을 빼고 미결정(`open`·`in_progress`)만 집계한다.
- 파트 카드·현황 진행률은 `결정 N/전체` + `승인 N · 보류 M · 패스 K` 보조 표기로 정리.
- 현황 필터: `미결정` · `내가 체크` · `오늘 마감` · `승인됨` · `보류` · `패스` · `전체` · `마감 있는 일`.
- `tools/v13_core_test.py` 80 → 102건. Playwright 모바일 390×844 실측 23/23 PASS(콘솔 오류 0 · 가로 넘침 0).

### Added (2026-12-28, V1.3b — 에이전트 체크리스트 적재 SQL(06·07) + 오늘 액션 요약·클릭형 체크리스트 UI — `feat/v13b-actionable-desk`, 운영 무변경)

**SQL 07 (`supabase/07_agent_tasks_rpc.sql`, + rollback·verify)**
- `public.ingest_agent_task(p_token, p_idempotency_key, p_part_id, p_title, p_detail, p_priority, p_assignee, p_due_date, p_metadata)` — 06 의 `private.resolve_agent_ingest_key` 로 토큰 검증, `source = key.actor`.
- `idempotency_key`(예: `drive:<file_id>:task:1`) 기준 멱등: `created` / `updated` / `unchanged` / `blocked_user_edited` / `blocked_deleted`.
  대표가 앱에서 고치거나 체크한 행(`user_edited=true`)·삭제한 행(`deleted_at`)은 절대 덮어쓰거나 되살리지 않는다. `status` 는 만들 때 항상 `open`, UPDATE 는 status 를 건드리지 않는다.
- 쓰기 이력은 `activity_logs`(`action='task.ingest'`, `actor=key.actor`, `channel='api'`). 실행 권한은 anon+authenticated 만(service_role 불가).
- 로컬 PostgreSQL 16.2 실측 58/58 PASS(적용·재적용·멱등·보호·권한·롤백·재적용·verify).

**SQL 06 (`supabase/06_drive_sync_rpc.sql`, + rollback·verify)** — Drive → B. Office 자동 적재(이전 라운드 산출물을 이 브랜치에 포함).
- `private.agent_ingest_keys`(SHA-256 해시만), `set_agent_ingest_key` / `revoke_agent_ingest_key`(대표 세션 전용), `ingest_agent_report` / `ingest_agent_approval`(pending 생성·갱신만, 결정된 요청은 `blocked_decided`). 로컬 PostgreSQL 74/74 PASS.

**UI — 한눈에 체크·결정하는 대시보드 (`src/index.html` · `src/v13-core.js` · `src/v13-ui.js`)**
- `오피스`·`현황` 상단 공통 「오늘 액션 요약 바」: `승인 대기 N건`(→ 데스크 승인함) · `내가 체크할 일 N건`(→ 현황, assignee='ceo' 미완료) · `오늘 마감 N건`(→ 현황, due_date <= today 미완료).
- 오피스 파트 카드 클릭 → 인라인 체크리스트(즉시 체크 토글, 기존 `update_task` / 로컬 상태 흐름 재사용). 현황 목록에서도 바로 체크.
- 항목마다 **출처 배지**(🦉 벨라 · 🧠 셀 · 🔎 닷 · ⚡ 뮤즈 — `metadata.agent` 또는 `source`)와 **마감일 배지**(지남/오늘/예정).
- 회의실 상단 4인 에이전트 협업 안내(접힘 카드): 벨라(COO·DB 창구) · 셀(Celeste·전략/감수) · 닷(Dot·리서치) · **⚡ 뮤즈(Muse = 콘텐츠 크리에이트 메인 · MEDIA 파트 메인)**. MEDIA 파트에도 「⚡ 뮤즈 메인」 표시.
- 현황 필터에 `내가 체크` · `오늘 마감` 추가. 로컬 task 모델에 `dueDate`·`assignee`·`source` 반영(서버 행과 동기화).
- `tools/v13_core_test.py` 57 → 80건(에이전트·마감 배지·액션 카운트). Playwright 모바일 390×844 실측 17/17 PASS(콘솔 오류 0 · 가로 넘침 0).

### Added (2026-12-11, V1.3a Executive Desk 착수 — `dev` 전용, 운영 무변경)

**소스·산출물·환경 분리 (A안)**
- `src/index.html`(템플릿) + `src/v13-core.js` + `src/v13-ui.js` → `tools/build_v13.py --env staging|production` → 단일 HTML 산출물.
  앱 구조(단일 HTML·프레임워크 없음)는 그대로고, **환경 차이는 ENV 블록 하나**로 줄였다.
- `config/staging.json`·`config/production.json` 이 환경 값의 유일한 출처. publishable 키만 둔다.
- `tools/check_env_isolation.py` — 다른 환경 ref·키·허용목록 밖 주소·secret 흔적을 배포 전에 자동 검사.
- `tools/build_v13.py --check` — 루트 `index.html` 드리프트 검사(CI 포함).
- 기존 `build_staging_bundle.py`·`build_production_bundle.py` 는 build_v13 산출물을 쓰도록 바뀌었다(환경 값을 다시 쓰지 않음).

**Executive Desk (V1.3a 1차 구현)**
- 새 탭 `데스크`: 수신함 · 승인함 · 보고서.
- 통합 붙여넣기 수신함: 블록 파서, 부서·유형 자동 분류, 저장 전 미리보기, 신규/중복/변경 구분,
  중복 저장 방지(같은 해시 0쓰기), 덮어쓰기 차단(blocked_overwrite), 입력값 검증, 부분 실패 처리 및 재시도.
- CEO 승인함: 대기/결정/전체 필터, 위험도·마감 표시, 승인·반려(`decide_approval` 재사용).
- 업무 보고서: 목록·마크다운 읽기·직접 작성(`create_report`). 마크다운은 먼저 escape 후 최소 문법만 적용(XSS 방지).
- 비밀번호 재설정: 로그인 화면 → 재설정 메일(`/auth/v1/recover`) → 링크의 복구 토큰 감지·즉시 주소창 제거 →
  새 비밀번호(`PUT /auth/v1/user`) → 복구 세션 폐기(`logout`)와 **재사용 거부 실측**.

**SQL 05 (`supabase/05_v13_rpc.sql`)**
- `desk_inbox` 장부(중복·변경 판정 정본) + RLS(select 만), `create_report`·`update_report`·`delete_report`·
  `cancel_approval`·`import_desk_item`. 모두 security definer + `search_path=''` + 사람 세션 전용.
- 테이블 변경 없음: `reports`·`approvals` 는 계속 읽기 전용, 쓰기는 RPC 만.
- 롤백·확인 SQL 동봉. 로컬 PostgreSQL 42/42 PASS.

**CI/CD (GitHub Actions 초안 — `deploy/github-actions/`)**
- `ci.yml`(PR·dev push 정적 검사), `deploy-staging.yml`(dev → Cloudflare Pages), `deploy-production.yml`(태그·수동 → environment `production` 승인 후 Pages).
- push 권한 제한(GitHub App Workflows 권한 없음)으로 `.github/workflows/` 가 아닌 `deploy/github-actions/` 에 두었다 — 옮기는 방법은 그 폴더 README.
- 운영 승인 게이트는 environment Required reviewers 로 유지된다.

### Fixed (2026-11-30, V1.2 운영 전환 전 최종 마감 — J1-④·4xx·CSP·정리 SQL, `dev` 전용)

**J1-④ 재접속 간헐 실패 — 원인 규명·수정 (`index.html`)**
- 원인: 재접속 직후 새로고침(reload)에서 **이전 문서와 새 문서가 같은 이관 마감을 동시에 실행**한다.
  이전 문서는 이미 쓰기 탭 잠금을 새 문서에 넘긴 상태라 `save()` 가 거부되는데, `finishMigration()` 이
  그 뒤에 `clearPendingMigration()` 으로 **장부를 무조건 지웠다** → 완료 표시(`meta.migrationDone`)는 저장되지 않고
  장부만 사라져 새 문서가 이관을 마감할 근거가 없어짐(30초 안에 완료되지 않음).
- 수정: `finishMigration()` 은 ① 쓰기 탭이 아니면 완료를 기록하지 않고, ② 완료 상태를 `save()` 로 **저장한 뒤에만**
  장부를 지운다(저장 실패·거부 시 장부 보존). ③ 쓰기 탭을 넘겨받으면 `resumeMigrationIfPending()` 으로 남은 장부를 다시 마감한다.
- 검증: 재현 하네스 `supabase/tools/repro_j1d.py` — 수정 전 **6회 중 3회 FAIL**(같은 서명), 수정 후 **36회 연속 PASS**.
  J1 전체 37/37, K1~K4 95/95.

**K1 후속 — `migTaskOnServer()` 4xx·비정상 응답 (`index.html`)**
- 404 P0002 와 명시적 0행(200 `[]`)만 `absent`. 그 밖의 4xx(400·408·422·429 등)·비정상 응답(배열 아님·빈 본문·행에 id 없음)·
  네트워크 실패는 `unknown` 으로 돌려 **행 없음으로 확정하지 않는다**. 다른 확인 키에서 행을 찾으면 `found` 가 우선한다.
- 같은 결함 정리: `probeTaskRow()` 신규(3상태) — `conflictTask()`·삭제 충돌 경로가 `fetchTask()` 의 null(401·403·5xx·네트워크)을
  "삭제됨"으로 처리해 이 기기 업무를 지우던 경로를 **확인 불가 = 재시도**로 바꿨다.
- 검증: `supabase/tools/browser_test_unknown.py` **31/31 PASS**(응답 행렬 + 실제 장부 verifying 경로).

**CSP 실제 적용 + 운영 번들 분리**
- 최종 정책: `default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net;
  font-src 'self' data: https://cdn.jsdelivr.net; img-src 'self' data:; connect-src 'self' https://*.supabase.co;
  object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'`.
  `connect-src` 는 `https://*.supabase.co` — 스테이징·운영 프로젝트가 달라도 정책을 고치지 않는다(앱 허용목록이 한 곳으로 좁힌다).
- 스테이징/검수 번들: `_headers` 의 `/`·`/index.html` 에 CSP 적용(검사 패널은 QA 도구라 예외).
- 운영 번들: `build_production_bundle.py` 신규 — `DEPLOY_ENV="production"`, CSP 를 `_headers`(`/*`)와
  `<meta http-equiv>`(GitHub Pages 는 헤더 불가, frame-ancestors 제외) 두 방식으로 넣고 **검사 패널·fixture 를 제외**한다.
- 검증: `csp_check.py` **39/39 PASS**(헤더 방식·meta 방식, 데스크톱·iPhone·다중 탭, 위반 0 + 음성 대조).

**정리 SQL — Supabase SQL Editor 호환**
- `cleanup_staging_test_data.sql`: psql 전용 `\set`·`:변수` 제거. 임시 설정 표 `_cleanup_cfg`(접두사·예상 건수·감사 로그 삭제 여부)
  한 곳만 고치고, 미리보기에서 **정확한 대상 ID·건수**를 확정한 뒤 `do $$ … $$` 블록으로 실행한다.
- 가드: 접두사 8자 미만·`mig-…`·건수 불일치·200건 초과·`user_edited`·이미 삭제된 행·다른 출처 → **전체 중단**.
- **감사 로그는 기본 보존**(정리 사실만 `activity_logs` 에 1건 추가), 설정은 삭제하지 않는다.
- 검증: `verify_cleanup_sql.py` **34/34 PASS** (로컬 PostgreSQL 16.2: 정상 1회 + 가드 7종 + 감사 옵션 + 01~04 무변경).

### Docs
- `docs/V1.2_GO_LIVE_CHECKLIST.md` 전면 갱신: 운영 DB(프로젝트 분리·01→02→04·소유자 등록·03 검증) · V1.1 `localStorage` 백업 ·
  V1.2 이관·승인 모달 · 앱/DB 되돌리기 · 후속 백로그(K4 모바일 키보드 UX, CSP `unsafe-inline` 제거 등).
- `docs/V1.2_CLEANUP_PROCEDURE.md`: SQL Editor 실행 절차·가드·감사 로그 보존 기준으로 갱신.

### Fixed (2026-11-30, V1.2 K1~K5 — Cel CTO 「운영 배포 전 최종 마감」 반영, `dev` 전용)

**K1 — 이관 장부 마감 안전성 (`index.html`)**
- `migProbeTaskRow()` 신규: 서버 조회 결과를 **`found` / `absent` / `unknown`** 으로 나눈다.
  401·403(인증·권한), 5xx, 네트워크 오류, 그 밖의 4xx 는 `unknown` 이며 **`absent`(행 없음)로 쓰지 않는다**.
  `fetchTask()` 의 null 하나로 '행 없음'을 판단하던 분기를 없앴다.
- `migApplyOne()` 업무 수정 분기: 조회가 `unknown` 이면 `retry`(재시도·확인 대기)로 보존하고,
  행이 실제로 사라졌으면(0행·삭제·`update_task` 404) **자동 `done` 대신 `needs_review`(`rowMissing`)** 로 남긴다.
- `migConfirmTask()`: 수정 대상 행 소실은 `needs_review(rowMissing)`(생성형 항목은 기존처럼 `failed`+`needsCreate`).
- `migTaskOnServer()`: 행을 찾은 뒤 승인 값(제목·완료·파트·기한)을 대조(`migRowDiff`)해 다르면 **`drift`** 로 돌려준다.
  첫 대조는 `verifying`(한 번 더), 두 번째도 다르면 `needs_review(drift)`. 행 존재만으로 `done` 을 쓰지 않는다.
- `registerImportConflicts()`: 충돌 행·설정 조회가 실패하면 `verifying` 으로 두고 `row_missing` 으로 표시하지 않는다.
- 새 상태 `needs_review` 를 결과 패널·배너·확인 창에 표시하고 선택 동작을 제공한다:
  `[이 기기 값으로 새로 만들기]`·`[이 기기 값 버리기(포기)]`(행 소실), `[승인한 값으로 다시 쓰기]`·`[서버 값 사용]`(값 불일치).
  `finishMigration` 은 `needs_review` 가 남아 있으면 이관 완료를 기록하지 않는다.
- 사라진 행을 다시 만들 때는 **별도 멱등 키**(`v1:<id>:r<nonce>`)를 쓴다 — 소프트 삭제된 행이 같은 키를 쥐고 있어
  서버가 삭제된 행을 돌려주고 수정이 404 로 반복되던 경로를 막는다.
- 테스트: `supabase/tools/browser_test_residual.py` **95/95 PASS** (K1 401·403·503 / K2 행 삭제·소프트 삭제 /
  K3 값 대조·서버 값 사용·충돌 조회 실패 / K2 집계 / K4 모바일 입력).

**K2 — 이관 결과 집계의 범위 명시**
- 승인 시점의 검토·선택을 `rec.plan`(장부)·`lastMigrationResult.plan` 에 남기고, 결과 패널에 **『검토·선택 요약』**을 추가했다:
  검토한 업무 n · 내 값으로 보냄 n · 서버 값 유지(보내지 않음) n · 이미 같음(보내지 않음) n · 서버에만 n ·
  설정(내 값 전송/서버 값 유지/같음/빈 값이라 보내지 않음) 과 **보낸 설정 키 이름**.
- 결과 패널의 숫자 위에 “위 숫자는 이번에 서버로 보낸 항목만 셉니다”를 명시했다.
  `그대로`·`보호` 는 서버가 payload 를 처리한 결과이지 ‘검토한 전체’가 아니다.
- **불필요한 빈 설정 행 방지**: 서버에 행도 없고 값도 빈 `links.*`·`memo.*` 는 payload 에 넣지 않는다(`settingIsEmpty`).
  이미 같은 설정도 보내지 않는다. 보낼 항목이 하나도 없으면 장부를 만들지 않고 “보낼 항목이 없습니다”로 끝난다.
- 원인 재현(수정 전 `880c658`): 서버에 행이 없던 `links.hixfield`(빈 값)가 자동으로 ‘내 값 사용’으로 전송되어
  `설정 저장 1` + `links.hixfield={“url”:””}` 행이 생성됨 — 수정 후 같은 상황에서 `설정 저장 0`, 행 0.

**K3 — 호스팅 보안 실측·CSP 판단 자료**
- 실제 스테이징(`https://b-office-v12-stg-7q2m.pages.dev/`) 실측: 본문 sha256 `ab52b725…` = `dev@880c658` 빌드,
  `X-Frame-Options: DENY`·`Permissions-Policy`·`Cross-Origin-Opener-Policy: same-origin` 적용 확인, CSP 없음.
- CSP 후보 정책(인라인 스크립트·스타일 허용, Pretendard CDN, Supabase origin)을 `_headers` 주석에 두고,
  `supabase/tools/csp_check.py` 로 **위반 0·음성 대조 위반 1** 을 확인했다(12/12 PASS). 적용 여부는 CTO 판단.

**K4 — 모바일 입력 UX (비차단)**
- 포커스된 입력칸을 보이는 영역(`visualViewport`) 안으로 옮기는 보정(`revealFocusedInput`)과,
  키보드가 올라온 동안 복사 버튼 영역을 줄이는 `body.kb-open` CSS 를 추가했다(숨기지 않음).
  layout·DOM 구조·확대 기능(`user-scalable` 미사용)은 그대로다.

**K5 — 정리 준비**
- `supabase/proposals/cleanup_staging_test_data.sql` 에 상한(200건)·`user_edited`·이미 삭제된 행·빈 접두사 가드를 추가했다(실행은 별도 승인).
- 절차 문서 `docs/V1.2_CLEANUP_PROCEDURE.md` 추가(읽기 전용 확인 → 승인 → 트랜잭션 실행 → 사후 대조).

### Fixed (2026-11-29, V1.2 J1~J3 — Cel CTO 「I1~I6 최종 검수 및 잔여 보완」 반영, `dev` 전용)
**J1 — 이관 장부 복구 안전성 (`index.html`)**
- `reconcileMigrationQueue()`·`migQueueResult()`·`resolveMissingMig()` 에서 **로컬 업무·큐 항목이 없다는 이유만으로 `done`** 처리하던 분기를 제거했다.
  이제 `done` 은 서버 저장이 확인된 경우(응답의 `dbId`/version, 또는 실제 서버 조회)에만 쓴다.
- 서버 확인 수단: `create_task` 의 멱등 키(`v1:<local id>`)·`legacy_id`·`dbId` 로 `tasks` 를 조회하고, 설정은 값까지 대조한다.
  확인이 안 되면 `failed`(원본 값 보존·재시도 가능) 또는 `verifying`(확인 대기)로 남긴다.
- 승인 장부에 승인한 **원본 값**(제목·기한·완료·파트)을 `original` 로 보존 — 기기 업무와 큐가 모두 사라져도 그 값으로 다시 만들 수 있다.
- 대표의 명시적 포기 `abandoned` 와 저장 성공 `done` 을 구분한다(`finishMigration` 은 두 상태만 완료로 센다).
- `maybeFinishMigrationFromQueue()` 는 `reconcileMigrationQueue()` 이후 **최신 장부를 다시 읽어** 완료 여부를 판정한다.
- 결과 패널·배너·확인 창에 `포기`·`확인 대기`를 표시하고, 확인 대기 항목에는 `지금 확인`을 제공한다.
- `bootApp()` 동시 실행 방지 — 중복 열림이 오래된 상태 복사본으로 방금 저장한 이관 완료를 덮지 않게 했다.
- 테스트: `supabase/tools/browser_test_j1.py` **37/37 PASS** (큐 유실·로컬 유실·응답 유실·재접속·설정 `row_missing` 응답 유실·포기 구분).
- 테스트 대역에 `idempotency_key` 필터를 추가했다(서버 저장 확인 조회용).

**J2 — 실제 스테이징 상태 문서 정정**
- “04 개정판이 실제 스테이징에 적용되지 않았다”는 잘못된 문구를 제거하고, CEO·CTO 가 **04 H1~H4 증분 SQL 적용 완료**(전후 4개 테이블 지문 일치,
  HTTP `C5·C6·K1·N4·N10~N12` PASS, `D1` 비소유자 차단 PASS, 비소유자 앱 차단·임시 계정 삭제)를 정확히 반영했다. SQL 변경이 없으므로 04 재실행은 불필요하다.

**J3 — 호스팅 보안 및 정리**
- 신규 보안 헤더(`X-Frame-Options`·`Permissions-Policy`·`Cross-Origin-Opener-Policy`)는 **다음 스테이징 배포 뒤에** 확인한다. CSP 는 미설정으로 기록했다(운영 배포 전 적용 또는 위험 수용 결정 필요).
- 정리 SQL 은 실행하지 않았다. `supabase/proposals/cleanup_staging_test_data_preview.sql` (**읽기 전용**)로 합성 업무·BRAND 예시 업무·수동 테스트 업무·테스트 메모·`http.check`·배치/감사 기록의 정리 대상 목록을 확인할 수 있게 했다(대표 계정·실제 업무 보호 표시 포함).

### Fixed (2026-11-29, V1.2 I1~I6 — Cel CTO 「실환경 최종 보완 지시서」 반영, `dev` 전용)

**I1 — 인터넷 재연결 상태 (`index.html`)**
- `OFFLINE` 에서 돌아오면 곧바로 `연결 오류`(빨강)로 번쩍이지 않도록 **`재연결 중…`(남색)** 확인 구간을 둔다(기본 8초).
- 5xx·응답 없음은 일시 오류로 보고 **자동 재시도**(1.5초부터 백오프)하고 대기 큐를 보존한다.
  2xx·4xx 응답은 서버가 살아 있다는 뜻이므로 즉시 확인 구간을 끝낸다.
- 인증 오류(401/403)·서버가 거부한 변경(4xx)은 확인 구간과 무관하게 **숨기지 않고** 표시한다.
- 유예가 지나도 계속 실패하면 `연결 오류`로 표시한다(숨기지 않음). 오프라인 중 변경은 기기에 남는다.

**I2 — 이관 승인 기본값 (`index.html`)**
- 미리보기에서 **기존 서버 값이 있는** 메모·링크·모션 설정의 기본 선택을 `서버 값 유지`로 고정했다.
  `내 값 사용`은 서버 행이 없는 **신규 설정**에만 기본이다. 서버 업무 삭제는 기본 미선택 유지.

**I3 — 이관 승인 결과 안내 (`index.html`)**
- 승인 접수(RPC 응답)와 **실제 서버 저장 완료**를 구분하는 **결과 패널**을 추가했다.
  신규·변경·보호·그대로·설정 저장·충돌·실패와, 후속 작업(업무·설정)의 `반영 확인 n/N`·대기 건수를 보여 준다.
- 검토 창을 닫고 짧은 토스트로 끝내지 않는다. 모든 후속 작업이 실제 서버에 저장돼야 `이관 완료`로 표시한다.
- 결과는 `state.meta.lastMigrationResult` 에 남기고, 후속 확인용 배너에서 다시 열 수 있다.

**I4 — 이관 장부 조기 완료 방지 (필수, `index.html`)**
- `row_missing` 항목의 `이 기기 값으로 만들기` 가 **생성 요청을 큐에 넣는 것만으로** 장부를 완료 처리하던 문제를 고쳤다.
  이제 장부 상태 `queued`(서버 전송 대기)로 두고, **큐 실행이 실제 성공**해 지역 업무에 `dbId` 가 붙은 뒤에만 `done` 이 된다.
- 실패(4xx)는 `failed` 로 보존하고 화면에 남긴다. 오프라인·응답 유실은 `queued` 로 남아 재접속 시 자동 재시도한다.
- 같은 업무의 생성 요청이 이미 큐에 있으면 새로 넣지 않고, 서버 `create_task` 의 멱등 키(`v1:<local id>`)로 **중복 생성을 막는다**.
- 앱을 다시 열 때 `reconcileMigrationQueue()` 가 큐에 없는 `queued` 항목을 실제 상태(지역 `dbId`·큐·실패)와 맞춘다.
- 동기화로 지역 목록에서 빠진 항목도 승인 장부의 값으로 새 업무를 다시 세울 수 있다(값이 없을 때만 '보내지 않음').
- 장부의 모든 후속 작업(업무 + 설정)이 `done`/`server` 일 때만 `finishMigration` 이 이관 완료를 기록한다.

**I5 — 저장 안내 문구 (`index.html`)**
- `이 브라우저에 저장됩니다/됨` 을 실제 구조에 맞게 바꿨다: `이 기기에 저장됨`(로그인 전) ·
  `서버 전송 대기 n건`(오프라인 포함) · `기기·클라우드 동기화 완료`(마지막 성공 시각) · `서버 확인 필요`.
- 작업실 링크 안내와 하단 푸터가 같은 단계 구분을 쓴다(`renderSavedNote`).

**I6 — iPhone Safari 간헐적 화면 잘림 (`index.html`)**
- 원인 후보를 실측으로 확인했다: (a) 16px 미만 입력칸에 포커스하면 iOS 가 화면을 확대한 채 남고,
  (b) `.sheet-body` 의 `min-height:auto` 때문에 본문이 길면 푸터(주 동작 버튼)가 시트 밖으로 밀려 잘리며,
  (c) 주소창·키보드로 `visualViewport` 가 줄어도 `vh` 기준 시트는 그대로여서 하단이 가려진다.
- 조치: 모바일 입력칸 `font-size:16px`(접근성 확대 차단 금지 유지) · `.sheet-body{min-height:0}` ·
  `visualViewport` 크기/위치를 CSS 변수(`--app-vvheight`·`--app-vvtop`)로 반영해 배경·시트를 보이는 영역에 맞춤 ·
  `dvh` 대신 `min(88vh, var(--app-vvheight))` · 안전 영역(`env(safe-area-inset-*)`) 패딩.
- `user-scalable=no`·`maximum-scale` 은 쓰지 않는다. 160% 확대에서도 레이아웃 폭이 유지되고 가로 이동이 된다(검사 36항목).

### Fixed (2026-11-29, V1.2 H1~H4 — Cel CTO 「G1~G7 검수 및 04 SQL 최종 보완」 반영, `dev` 전용)

**H1 — 신규 설정 동시 생성 (`04` SQL · `index.html`)**
- `private.import_setting_guarded` 가 `expected_version = 0`(신규)을 명시적으로 받는다. 행이 없으면 만들고,
  두 세션이 같은 `(owner, key)` 를 동시에 만들면 진 쪽의 `unique_violation` 을 **서버 오류로 넘기지 않고**
  (서브트랜잭션에서 잡아) 이긴 설정을 보존한 채 `conflict` 로 돌려준다.
- `expected_version > 0` 인데 행이 없으면 **만들지 않고** `conflict`(row_missing)로 돌려준다(자동 생성 금지).
- 앱은 미리보기에 없던 신규 설정도 `setting_versions[key] = 0` 으로 보낸다(`buildMigPayload`).

**H2 — 신규 업무 동시 생성 (`04` SQL · `index.html`)**
- `import_local_backup` 6-a 의 `unique_violation` 처리에서 `conflict` 증가만 하던 것을 `version_conflict` 와
  `conflicts[]` 상세(`legacy_id`·승자 `id`·양쪽 version·`reason: concurrent_create`)로 함께 돌려준다.
- `expected_version > 0` 인데 행이 없으면 **만들지 않고** `row_missing` 충돌로 돌려준다(삭제된 업무 자동 복원 금지 유지).
- 앱은 충돌 건수를 `conflicts[]` 길이로 세고(두 카운터가 겹칠 수 있다), 행이 사라진 항목은 **자동으로 만들지 않고**
  장부에 남겨 대표가 [이 기기 값으로 만들기]/[이 기기 값 버리기]를 고르기 전에는 이전 완료로 마감하지 않는다.

**H3 — 보호 규칙의 서버 수준 강제 (`04` SQL · 테스트 일괄 갱신)**
- version 없는 payload 의 하위 호환 경로를 제거했다: `tasks[].expected_version`(정수 0 이상)과,
  payload 가 담은 설정마다 `setting_versions[key]` 가 없으면 `22023` 으로 **거부**하고 아무것도 쓰지 않는다.
- 이미 끝난 배치의 같은 payload 재실행(replay)은 검증 **전에** 끝나므로 예전 payload 의 replay 멱등성은 그대로다.
- `http_security_check.html`(N10~N12 추가) · `migration_dryrun.py`(V12~V14 추가) · `concurrency_driver.py`(C4·C5 추가) ·
  `browser_test_v12.py` · `browser_test_g1_g7.py` · `mock_supabase.py` 를 강제 규칙에 맞게 갱신했다.

**H4 — SQL 적용·롤백 안전성 (`04` SQL · 롤백 SQL · 가이드)**
- `04_v12_import_concurrency_protection.sql` 과 롤백 SQL 을 **명시적 `BEGIN; … COMMIT;`** 로 감싸
  [함수 변경 + 권한 변경 + 자기점검]을 단일 트랜잭션으로 묶었다. 자기점검(정의·권한·가드 문구) 실패 시 부분 설치가 남지 않는다.
- `04_v12_import_concurrency_protection_verify.sql`(읽기 전용) 신설 — STATE(APPLIED/PARTIAL/ROLLED_BACK/UNKNOWN),
  정의 md5·가드·권한, 데이터 행 수·지문(NOTICE)을 적용 전/후에 비교한다. 실패 시 **무조건 롤백이 아니라 상태부터 확인**하도록
  `docs/CEO_STAGING_SQL_GUIDE.md` 3-3 절을 다시 썼다.
- `supabase/tools/local_pg_verify.py` 신설 — 로컬 PostgreSQL 16(부트스트랩 모드, 스테이징 접속 없음)에서
  01→02→04 를 실제로 적용해 H1~H4 를 **실제 동시 세션**으로 검증한다(35/35 PASS).

### Fixed (2026-11-29, V1.2 G1~G7 — Cel CTO 「실제 환경 검수 결과 및 최종 수정 지시서」 반영, `dev` 전용)

**G1 — 초기 체크리스트가 사라지던 문제 (`index.html`)**
- 원인: 최초 로그인 직후 `pullAll()` 전에 기본 예시 업무(파트당 5개)가 실제 저장된 업무처럼 그려졌고,
  서버에 1건만 있으면 병합에서 예시가 지워졌다.
- 수정: 새 브라우저에서는 업무를 **비워서** 시작하고, 첫 `pullAll()` 이 끝날 때까지 목록 대신 **로딩 상태**를 보여 준다.
  서버에 업무가 0건이면 `저장된 업무가 없습니다` + **[기본 체크리스트 예시 추가]** 버튼만 두고 **자동 업로드하지 않는다**.
  예시는 그 버튼을 눌렀을 때만 만들어지고 그때 서버로 보낸다. 기존 브라우저의 저장된 업무는 그대로 유지한다(읽기 호환).

**G2 — iPhone Safari 레이아웃 (`index.html`)**
- 모바일에서 가로 스크롤·잘림을 만들 수 있던 구조를 고쳤다: flex/grid 자식 `min-width:0`, 긴 한글·URL 줄바꿈,
  `grid-template-columns` 의 `minmax(min(…,100%),1fr)` 화, 좁은 화면의 헤더 간격·고정폭(`time` 숨김), `html{overflow-x:clip}` 안전망.
- `390×844`·`375×812` 에서 문서 폭과 **모든 요소의 우측 경계**를 측정해 넘침 0건을 확인한다(`browser_test_g1_g7.py`).
  캐릭터·일러스트·7파트·5탭은 그대로다.

**G3 — 오프라인 표시 (`index.html`)**
- `LIVE` 배지는 이제 **네트워크·서버 연결**만 뜻한다. 오프라인이면 `OFFLINE`(주황)으로 바뀌고, 온라인인데 서버가 응답하지 못하면 `연결 오류`(빨강)다.
- 저장 표시는 다섯 상태를 구분한다: `오프라인 · 기기에 저장` / `기기에 저장됨` / `서버 전송 중(전송 대기 n건)` / `동기화 완료` / `확인 필요(충돌)·오류`.
  전송이 모두 끝나면 `동기화 완료`로 마감하고, 온라인 상태의 서버 실패를 `오프라인`으로 잘못 표시하지 않는다.

**G4 — C5/C6 HTTP 검사 (`http_security_check.html`·`.py`)**
- 실제 404 `PGRST202` 의 원인은 **인자 이름 불일치**였다. 패널·CLI 가 `p_lease_seconds`/`p_actor`, `p_limit` 로 호출했지만
  `02_rpc.sql` 의 정의는 `claim_approval(p_approval_id, p_idempotency_key, p_token_id)`, `reconcile_stale_executions(p_timeout_minutes)` 다.
- 정확한 시그니처로 호출하고, **401/403(42501 permission denied)만 차단으로 인정**한다. `404` 는 통과가 아니며
  본문의 검색 인자로 "도구 인자 오류"와 "함수 미배포/스키마 캐시"를 구분해 FAIL 로 남긴다.
- `supabase/tools/rpc_manifest.json`(SQL 원문에서 생성)을 패널에 내장해 서명·EXECUTE 권한을 근거 행(`C5E`·`C6E`)으로 보여 준다.

**G5 — K1 HTTP 500 (`index.html`·`http_security_check.html`)**
- PostgREST 는 SQLSTATE `40*`(40001 version 충돌 포함)를 **HTTP 500** 으로 매핑한다. 앱의 `classify()` 가 `status >= 500` 을 먼저
  재시도로 처리해 **진짜 충돌이 영원히 재시도**되고 사용자의 수정이 조용히 사라질 수 있었다.
- 응답 본문의 `code === '40001'`(또는 version_conflict 메시지)을 먼저 확인해 `conflict` 로 분류하고, 그 밖의 5xx 만 일시 장애로 재시도한다.
- 패널 K1 은 두 응답의 **전체 본문·SQLSTATE** 를 자르지 않고 남기고, `409` 또는 `500 + code 40001` 만 정상 충돌로 판정한다
  (`K1-1` 매핑 해석, `K1-2` version 1회 증가 확인).

**G6 — 이관 vs 사용자 수정 동시성 (`supabase/04_v12_import_concurrency_protection.sql` + 롤백 + 앱/테스트)**
- `01~03` 재설치 없이 함수만 교체하는 증분 마이그레이션을 추가했다. `private.import_setting_guarded` 를 새로 두고
  `public.import_local_backup` 이 payload 의 `tasks[].expected_version`(신규는 0)·`setting_versions` 를 **행 잠금 뒤 원자적으로 대조**한다.
  불일치는 덮지 않고 `version_conflict`/`conflicts[]` 로 돌려준다(배치 멱등성·`legacy_id` 중복 방지 유지, 하위 호환).
- 앱은 미리보기 당시 version 을 payload 에 싣고, `conflicts` 로 돌아온 항목을 **충돌 검토**로 띄운다(장부가 먼저 마감되지 않게 고정).
- `04_v12_import_concurrency_protection_rollback.sql` 은 02 의 함수 정의를 바이트 그대로 복원한다(`build_04_sql.py --check` 로 드리프트 검사).
- 패널/드라이버 N4 를 **A 수정 먼저 · B 이관 먼저 · C 동시** 세 경우로 나눠 데이터 보호를 별도 통과 조건으로 판정한다.

**G7 — 검사 도구 (`http_security_check.html`·`.py`)**
- 실행(영역)마다 새 `run_id` 를 붙이고 **같은 영역의 이전 결과를 지운다**(누적·중복 제거). 모든 행에 `run_id` 를 기록한다.
- 응답 본문을 **절단하지 않고** 보존하며, 토큰·비밀번호·이메일·소유자 id 는 마스킹한다.
- `PASS/FAIL/SKIP/INFO/ERROR` 를 엄격히 구분하고(424 를 PASS 로 세지 않음), JSON 에 `run_id`·`executed_at`·매니페스트 출처를 담는다.

**도구·검증**
- `browser_test_g1_g7.py` 신규(**98항목**): G1 로딩·빈 상태·명시적 예시, G2 두 뷰포트 측정, G3 오프라인·5상태, G4 시그니처·판정,
  G5 500/40001, G6 A/B/C·승인 후 변경, G7 실행 분리·마스킹.
- 기존 회귀 `browser_test_v12.py` **216/216**, 이관 드라이런 **23/23**, 동시성 드라이버 **20/20**, 정적 검사 ERROR 0, 음성 시험 3/3.
- `mock_supabase.py` 가 PostgREST 매핑(40001→500)과 04 규칙(expected_version·conflicts)을 그대로 흉내 내도록 맞췄다.

### Fixed (2026-11-29, V1.2 F1~F4 필수 보완 — Cel CTO 최종 안정화 검수 반영, `dev` 전용)

**F1 — 이전 완료 처리·후속 저장 보호 (`index.html`)**
- 이전 장부를 v2 로 확장: `import`(이관 RPC 완료·요약)와 `approved`(승인 범위 + 미리보기 당시 version), `followup`(항목별 상태)을 분리 저장.
- 보호 업무·설정·삭제 후속을 **항목마다** `update_task`/`upsert_setting`/`delete_task` 로 실행하고 결과(`done`/`server`/`conflict`/`failed`/`pending`)를 장부에 남긴다. 모든 승인 항목이 확인되기 전에는 `migrationDone` 을 쓰지 않고 `clearPendingMigration()` 도 호출하지 않는다.
- 실패·네트워크 오류는 항목 기록을 유지한 채 15초 뒤 재시도하며, 새로고침·재시작 후에는 저장된 승인 기록으로 **후속 작업을 자동 재개**한다. 이관 RPC 자체가 끝나지 않은 장부는 배너에서 **같은 batch_id·같은 payload 로 재전송**한다.
- 서버에만 있는 업무를 삭제로 고른 경우만 있는 이관(업무 0건)도 승인 가능하도록 게이트를 고쳤다.

**F2 — 미리보기 이후 서버 변경 보호 (`index.html`)**
- 승인 기록에 미리보기 당시 `version` 을 넣고, 후속 저장은 **그 version 으로만** 쓴다. 최신 version 을 다시 읽어 무조건 덮어쓰던 `applyForcedTask`/`applyForcedSettings` 를 제거했다.
- 승인 후 다른 기기가 바꾼 항목은 40001 충돌로 끝나고, `migration-task`/`migration-setting`/`migration-delete` 충돌 검토로 돌아간다. `승인한 값 유지` 는 지금 서버 version 으로 다시 쓰고, `서버 값 사용` 은 화면을 서버 값으로 맞춘 뒤 후속을 마감한다.
- 충돌 중인 이전 항목은 병합에서 제외해 `pullAll` 이 승인 값을 덮어쓰지 않는다.

**F3 — 실제 HTTP 테스트 안전성**
- 패널·CLI 의 C3/C4 가 `part_id=eq.CHIEF` 전체 PATCH/DELETE 를 하지 않는다. 존재하지 않는 고유 UUID 1건만 대상으로 한다. C2 는 합성 행이 만들어지면 즉시 `delete_task` 로 정리하고 id 를 표시한다.
- M1 은 실행마다 고유한 batch·legacy id 를 쓰고, 같은 실행의 재실행은 같은 batch·payload 를 유지한다. M2 가 합성 업무를 소프트 삭제하고 확인한다.

**F4 — 독립 세션 동시성·로컬 큐 보호**
- 패널에 **동시성 5종(N1~N5)·정리(N9)** 를 추가했다. 같은 대표 계정으로 두 번째 세션을 만들어 ① 같은 배치·같은 payload ② 같은 배치·다른 payload ③ 다른 배치·같은 `legacy_id` ④ 사용자 수정과 이관 동시 실행 ⑤ 실패 후 같은 batch 재시도 를 확인한다.
- `concurrency_driver.py` 에 ④(사용자 수정 vs 이관)와 정리 확인(F1 체크)을 추가했다.
- `index.html` 에 **단일 활성 쓰기 탭 잠금**을 적용했다(`BroadcastChannel` + `localStorage` lease 10초·3초 갱신). 두 번째 탭은 보기 전용으로 열리고 쓰기·큐 적재를 막으며, 잠금이 비면 넘겨받아 최신 상태를 다시 읽고 이어 쓴다.
- `mock_supabase.py` 의 이관 설정 쓰기를 실제 `private.import_setting` 과 같게 맞췄다(대표가 쓴 설정 보호·같은 값은 version 불변).

**도구·문서**
- `browser_test_v12.py` 140 → **215항목**(F1·F2·F4·패널 F3/F4 포함). `docs/CEO_STAGING_TEST_GUIDE.md` 를 Mac/iPhone 접속 경로·비소유자 계정 절차·다중 탭·후속 보호 검사까지 다시 썼다(선택 항목 없음). `documents/b-office-v1.2-staging-test-package.zip` 추가.

### Changed (2026-11-29, V1.2 최종 안정화 TASK A~E — Cel CTO 검수 지시 반영, `dev` 전용)

### Changed (2026-11-29, V1.2 최종 안정화 TASK A~E — Cel CTO 검수 지시 반영, `dev` 전용)

**TASK A — 데이터 이전 승인 절차 (`index.html`)**
- 최초 로그인만으로 로컬 업무를 자동 업로드하던 경로(`pullAll` 의 `hadLocalData` 분기)를 제거했다. 로컬-클라우드 자동 병합도 없다.
- `importJSON` 은 파일을 **검토 화면**으로만 연다. `state` 를 즉시 교체하거나 `import_local_backup` 을 자동 호출하지 않는다.
- 이전 전용 모달(`#migrateModal`): 서버 현재 내용과 항목별 비교(신규·변경·동일·서버 수정됨·서버에서 삭제·서버에만 있음·형식 오류), 항목별 선택, **명시적 승인 버튼**, `batch_id` 보존·재시도(같은 배치 재실행은 서버가 replay), 보호 항목 덮어쓰기(승인 후 `update_task`), 원본(`b-office-v1`)·백업 파일 불변.
- 7개 파트 메모·업무·링크·모션을 모두 payload 에 담고, 승인한 항목만 보낸다.

**TASK B — 쓰기 큐·데이터 손실 방지**
- `create_task` → 메타데이터 `update_task` → (완료면) 상태 `update_task` 를 **각각 확인**한다. 후속 실패 시 큐 유지·같은 idempotency key(`v1:<localId>`) 재사용, 모든 필수 변경 전 `synced` 금지. 생성 직후 삭제는 같은 op 안에서 마무리 삭제.
- `flushQueue` 의 `shift()` 제거. 불변 `opId` + 실행 스냅샷으로 실행 중/대기 큐를 분리하고 **완료된 opId 만** 제거한다. 실행 중 수정은 새 op 로 보존되고, 수정 op 는 실행 시점의 최신 로컬 값으로 patch 를 만든다.
- `delete_task` 의 409/40001 을 done 으로 처리하지 않는다. 서버 변경 내용을 보여 주고 **그래도 삭제 / 서버 값 유지**를 고르게 한다. 404 는 "이미 삭제"로 구분.
- `mergeSettings` 의 수정 시각 기반 자동 덮어쓰기 제거. `version` 비교로만 병합하고, 메모·링크·모션 차이는 사용자 선택 모달로 넘긴다. 메모 디바운스는 `visibilitychange`·`pagehide`·로그아웃에서 즉시 큐에 보존.
- `localStorage` 저장 실패 시 `#storageWarn` 경고 + 동기화 실패 표시.

**TASK C — 동기화 상태 정확성**
- 일부 실패·잔여 큐·미해결 충돌·영구 실패가 있으면 `setLastSynced()` 를 호출하지 않는다. 마지막 동기화 시각은 실제 반영이 끝난 경우에만 갱신.
- 네트워크 / 401·403 / 400·422(영구) / 409 를 구분. 영구 실패는 큐에서 빼고 "보낼 수 없는 변경"으로 모아 재시도·포기 선택. 네트워크 실패는 백오프 재시도.
- 60초 주기 외 `visibilitychange`·`focus`·`online` 에서 최신 읽기 동기화(+in-flight guard, 3초 throttle). 오프라인 캐시 세션은 online 복귀 시 **소유자 재확인** 후 동기화.
- 페이지네이션: 페이지별 `Content-Range` 총계 대조, 중복 ID 검출, 조회 중 총계 변화 감지 시 최대 3회 재조회 후 실패 처리.

**TASK D — 인증·로컬 데이터 보안**
- `state`·`session`·`queue`·`conflict`·`failed`·`migration` 키를 `b-office-v1:<종류>:<project_ref>:<user_uid>` 로 분리. 다른 계정·프로젝트로 기존 업무를 보내지 않는다.
- 인증 성공만으로 소유자로 보지 않는다. `whoami`(있으면) 또는 `update_task(p_id=null)` 프로브로 서버 소유자 확인을 통과한 뒤에만 업무 화면을 연다. 비소유자는 안내 후 차단. 오프라인은 **이전에 확인된 범위**에 한해 캐시로 열고 그 사실을 표시.
- 만료·무효 세션은 재로그인 화면으로 돌리고 로컬 데이터·큐는 보존. 로그아웃 시 화면·메모리 제거, `변경 보관` / `이 기기 캐시 삭제` 선택.
- 연결 설정: 스테이징/운영 URL **허용목록 고정**, 입력 잠금, 환경 배지(`STAGING`). secret/service_role 키·비 publishable 키 차단. `DEPLOY_ENV` 가 `production` 이면 스테이징 기본값을 쓰지 않는 분기.

**TASK E — 날짜·기존 기능**
- `MM/DD` 파싱에 연도 전환(반년 넘게 과거면 다음 해), 없는 날짜(02/30)·윤년(02/29) 검증 추가. 없는 날짜는 기한 없이 제목에 보존하고 안내.
- 기한 변경 시 `metadata.due_raw` 도 함께 갱신해 이전 값이 되살아나지 않게 했다. `due_raw` 와 `due_date` 가 어긋나면 `due_date` 를 신뢰.
- 서버에서 `part_id` 가 바뀐 업무는 이전 파트에서 빼고 새 파트로 옮긴다.
- 초기화는 **로컬 화면만 / 클라우드 업무까지** 두 범위로 나눠 안내한다(기본=로컬).
- 오피스 일러스트·캐릭터·7개 파트·5개 탭 유지(회귀 검사 포함).

**도구·문서**
- `supabase/tools/browser_test_v12.py` — TASK A~E 회귀 + 실패 주입 **140/140 PASS**.
- `supabase/tools/mock_supabase.py` — 실패 주입(`/__mock/fault`: 응답 유실·지연·401/400/409/500·페이지 증가), 비소유자 403, `whoami` 미배포 흉내, RPC 호출 기록.
- `supabase/tools/http_security_check.html` — 검증 항목 11 대응(C8 소유자 프로브, W1 읽기·쓰기, K1 동시성, D1 비소유자, M1 합성 이관).
- `supabase/proposals/04_owner_probe_rpc.sql` — 소유자 확인 전용 RPC **분리 제안**(01~03 재실행 아님, 미적용).
- `docs/CEO_STAGING_TEST_GUIDE.md` — 통합 테스트 안내서(11항목, 터미널 1회, 격리 프로필).
- 로컬에서 연 앱은 기본이 스테이징이고, 자동 테스트만 `?mock=1` 로 테스트 대역을 쓴다.

### Added (2026-11-29, V1.2 후속 개발 TASK 02~05 — 실제 HTTP 검증·프런트엔드·이관 드라이런, `dev` 전용)

**스테이징 주소 정정**
- 실제 ref 는 **`adqnpldmoqmzrvzjcwxl`** (`…rvjcwxl` 은 `z` 누락 오타). 저장소 문서·SQL 헤더·스크립트의 옛 표기를 모두 고쳤다.

**TASK 02 — 실제 HTTP 보안 검증 (14 PASS / 0 FAIL / 3 SKIP)**
- `supabase/tools/http_security_check.py` — 익명(키 없음)·publishable 키 기반 검사를 실제 HTTP 로 수행하고 JSON 을 남긴다. secret 키·DB 비밀번호는 쓰지 않는다.
- `supabase/tools/http_security_check.html` — 대표 로그인 후 항목(소유자 조회·직접 쓰기 거부·V1.4 RPC 차단·허용 RPC)을 비밀번호를 저장하지 않는 브라우저 패널로 제공.
- 실제 결과: 키 없이 401(5건), `disable_signup=true`, 익명 로그인 OFF, key-only 조회 401(42501), OpenAPI 비노출(secret 키 전용), `private` 테이블 404(PGRST205), `Accept-Profile: private` 406(PGRST106, **exposed schemas = public 단독**), 가입 422(`signup_disabled`).

**TASK 03 — 동시성 도구**
- `verify_import_concurrency.sh` 보완: 비밀번호를 명령줄·URI 에서 받지 않고 `PGPASSWORD` 프롬프트, owner UUID 존재 확인, 같은 batch 동일/상이 payload 두 시나리오, 재시도, 장부·감사 로그 검사, `--cleanup`.
- `concurrency_driver.py` 신설: DB 직결 없이 같은 경쟁을 RPC 로 재현(대표 JWT, `--write-test`). 테스트 대역에서 13/13 PASS. **실 스테이징은 미실행.**

**TASK 04 — V1.2 프런트엔드 (`index.html`)**
- 대표 전용 이메일 로그인(`signInWithPassword`), 세션 유지·refresh·로그아웃, 인증 실패 문구. 로그인 전에는 업무 데이터를 `state` 에 읽지 않고 DOM 도 그리지 않는다.
- 7개 파트 업무 읽기·쓰기(`create_task`·`update_task`·`delete_task`), 메모·모션·링크 설정(`upsert_setting`), **1,000행 페이지네이션 + `Content-Range` 총계 대조**(불일치 시 병합 중단).
- 저장 상태 칩: 저장 중 / 저장됨 / 오프라인 / 동기화 실패 / 충돌 / 마지막 동기화 시각.
- 오프라인 큐(`b-office-sync-queue-v1`)·재접속 재시도(online 이벤트·60초), `version` 충돌 시 양쪽 값 선택 모달, 확인 전 항목 병합 제외.
- 기존 디자인·일러스트·7파트·5탭 유지. 스테이징 URL·publishable 키를 기본 연결 설정으로 내장(둘 다 공개 가능).
- `supabase/tools/browser_test_v12.py` — 실제 Chromium 데스크톱·모바일 **50/50 PASS**, 스크린샷 `documents/b-office-v1.2-shots/`.
- `supabase/tools/mock_supabase.py` — 프런트엔드 검증용 로컬 테스트 대역(메모리 전용, 운영 아님).

**TASK 05 — 이관 드라이런 (23/23 PASS)**
- `supabase/tools/fixtures/synthetic_backup_v1.json` — 실제 데이터 0건인 합성 V1.1 백업.
- `supabase/tools/migration_dryrun.py` — 매핑·중복 검출·재이관 unchanged·batch replay·편집 보호·삭제 복원 방지·400 원자성·40001 충돌·로컬 매핑 검증.
- `index.html` — `backupDuplicates`(같은 id/같은 파트·제목) 추가, JSON 불러오기 시 중복 후보 안내 및 `import_local_backup` 연동.

### Fixed (2026-11-29, V1.2 후속 개발 TASK 01 — Cel CTO 스테이징 핫픽스 `dev` 소스 동기화)

**배경**: Cel CTO 가 `b-office-staging` 에서 직접 수정해 통과시킨 핫픽스가 `dev` 소스(`99df8ae`)에 없었다. 스테이징에는 `01`·`02` 가 이미 정상 적용된 상태이므로, **소스만 스테이징과 일치시켰다**(CEO 재실행 요청 없음, `02_rpc.sql` 변경 없음).

- `supabase/01_schema.sql` 12절 정책 자기점검 — `qual_n`·`chk_n` 의 공백 정규화 **2곳**을 `pg_catalog.replace(…, '[[:space:]]+', '', 'g')`(존재하지 않는 4인자) → `pg_catalog.regexp_replace(…)` 로 수정.
- `supabase/03_verify_security_and_concurrency.sql` — S18 정책 정규화 **2곳**을 같은 방식으로 수정. S14 의 `d.defaclobjtype || ':'` → **`d.defaclobjtype::text || ':'`** (`"char"` 타입은 text 와 바로 `||` 할 수 없다).
- `supabase/tools/sql_static_check.py` — 두 오류를 정적 단계에서 잡는 규칙 추가:
  - `replace_arity`: `replace()` 인자 수가 3개가 아니면 ERROR. 4번째 `'g'` 인자는 `regexp_replace` 의 사용법이다.
  - `char_concat`: `defaclobjtype`·`polcmd`·`relkind` 등 `"char"` 카탈로그 컬럼을 `::text` 없이 `||` 로 이으면 ERROR(AST + 정규식 보조).
- `supabase/tools/negative_tests.py` 신설 — 기준 파일 0 ERROR + 위반 2종 주입 검출을 실제로 확인(`PASS 3 / FAIL 0`).
- `static-check.json` 재생성: **ERROR 0 / WARN 1**(의도된 `'todo'` 거부 테스트).
- `docs/CEO_STAGING_SQL_GUIDE.md` 에 "이미 적용된 스테이징 재실행 금지"와 이번 핫픽스의 의미를 명시.

### Fixed (2026-11-29, V1.2 SQL hotfix — 스테이징 `01_schema.sql` 첫 실행 실패 대응, `dev` 전용, 스테이징 재실행은 CEO)

**증상**: CEO 가 `b-office-staging` 에서 `01_schema.sql` 을 실행했으나 `P0001 self_check: 정책 정의 불일치` (정책 25개 전체)로 중단. `02`·`03` 은 보류.

**원인**: 자기점검이 `pg_policy.polqual::text` / `polwithcheck::text` 에서 `'is_owner'` 문자열을 찾았다. 이 두 컬럼은 **PostgreSQL 내부 노드 트리 문자열**(`{FUNCEXPR :funcid …}`)이라 SQL 글자가 남지 않는다 — 함수는 `funcid` 숫자로만, 식은 노드 구조로만 저장된다. 게다가 `INSERT` 정책(`polcmd='a'`)은 `polqual` 이 NULL 이고 `WITH CHECK` 만 갖는데, 이전 코드는 모든 정책에 `polqual` 조건을 요구했다.

- `01_schema.sql` 12절·`03` S18 을 **`pg_catalog.pg_get_expr(polqual, polrelid)` / `pg_get_expr(polwithcheck, polrelid)`** 로 식을 되돌린 뒤 비교하도록 고쳤다. 문자열 부분 일치(`like`)를 쓰지 않는다.
- **명령별 절 요구를 분리**했다: `select`('r')·`delete`('d') = USING 만, `insert`('a') = WITH CHECK 만, `update`('w') = 둘 다. 없는 절을 요구하지 않고, 있으면 안 되는 절이 있으면 실패한다.
- `pg_get_expr` 출력의 **표기 차이만** 지우는 정규화를 넣고(소문자화 → 따옴표 → 스키마 한정 `private.`·`auth.` → 공백 → 서브쿼리 `select` → 컬럼 별칭 `asuid` → 괄호) 기대식과 **완전 일치**를 요구한다. 기대 정규형 `is_ownerandowner_id=uid` = `private.is_owner() and owner_id = (select auth.uid())`. 조건이 늘거나 `OR`·`NOT` 이 끼면 실패한다(완화 아님, 강화).
- `polroles`(authenticated 단일)·`polpermissive`·`polcmd`·정책 25개 목록/개수를 함께 검증한다. 검사 항목은 삭제하지 않았다.
- 실패 메시지에 **실제 정의**를 넣었다: `self_check: 정책 정의 불일치 <이름들> — 실제 정의: cmd=… USING=… CHECK=…`. 다음 실행에서 원인을 바로 읽을 수 있다.
- `supabase/00_diagnose_rollback.sql` 신설 — **읽기 전용**(SELECT 만) 롤백 진단. `private` 스키마·`public` 7테이블·`task_status`·함수 11개·RLS 7·정책 25·트리거 7·시드 3행·행 수(`auth.users` 포함)를 표 한 장으로 보여 주고 첫 줄에 `ROLLED_BACK`/`APPLIED`/`PARTIAL` 판정을 낸다. 표가 없는 상태에서도 오류 없이 끝나도록 `query_to_xml(format(...))` 로 **존재하는 표만** 읽는다.
- `docs/CEO_STAGING_SQL_GUIDE.md` 에 0절(진단) 과 실패 복구 절차를 추가.

### Changed (2026-11-29, V1.2 Pre-SQL 3차 — Cel CTO 2차 리뷰 TASK A~E 반영, `dev` 전용, 스테이징 미실행)

**TASK A — 동시 이관 시 배치 선점**
- `import_local_backup` 이 **도메인 데이터를 만지기 전에** 배치를 원자적으로 선점한다: `pg_advisory_xact_lock(hashtextextended(owner||':'||batch_id,0))` + `insert into private.migration_batches … on conflict (owner_id, batch_id) do nothing`. 삽입 1행 = 이 호출이 적용 책임을 진다, 0행 = 이미 커밋된 배치(경쟁 세션은 첫 세션 커밋까지 대기 후 판정).
- `payload_hash` 비교를 `tasks`·`settings` 쓰기 **전**으로 이동 — 같은 `batch_id` + 다른 내용은 `P0001 batch_payload_mismatch` 로 거부되고 부분 쓰기가 0 이다.
- 재실행은 `replay_count` 만 +1 하고 `tasks`·`settings` 에 아무것도 쓰지 않은 채 `replayed=true` 로 1회차 건수를 돌려준다. `replay_count`·`payload_hash`·`skipped` 컬럼 정의를 주석으로 명시(`01_schema.sql`).
- 별도 세션 동시성 시험 `supabase/tools/verify_import_concurrency.sh` 추가(같은 배치 2세션 · 커밋 전 대기 · 중복 행 0 검증, 스테이징 전용 가드).

**TASK B — 무변경 이관·metadata 분리**
- "내용이 같은가" 판정에서 `migration_batch`·`first_migration_batch` 를 **제외**한다. 새 `batch_id` 로 같은 내용을 다시 이관해도 UPDATE·`version`·`updated_at` 증가가 없다(이전 판은 이 경우 `version` 이 올랐다 — `03` B15 가 잡는다).
- 최초 출처는 `tasks.metadata.first_migration_batch` + `source='migration'` 로, 이력의 정본은 `private.migration_batches`·`public.activity_logs` 로 유지한다. 실제 내용이 바뀔 때만 metadata 추적 키를 지우고 다시 붙인다(다른 앱 metadata 는 보존).

**TASK C — 검증 스크립트 실행 안전성**
- `03_verify_security_and_concurrency.sql` 을 재구성: 검증 본문 전체가 **하나의 plpgsql 블록(단일 트랜잭션)** 이고 끝에서 **항상 롤백**된다(sentinel 예외). FAIL 이든 예상 밖 예외든 합성 업무·설정·결재·로그·배치가 남지 않는다 — cleanup 단계를 없앴다.
- 롤백 **뒤에** 실행 전 스냅샷과 비교하는 Z01 추가: tasks·settings·approvals·activity_logs **네 테이블**의 행 수 + 내용·`version` 해시가 동일해야 PASS. (기존 Z02 병합)
- Supabase SQL Editor 가 마지막 결과 집합만 표시한다는 제약 때문에 최상위 `ROLLBACK;` 대신 예외 롤백 + 세션 임시 표 출력 방식을 쓰고, 그 이유와 동작을 파일 머리말에 문서화했다.
- `S20` 추가 — 선점이 업무 INSERT 보다 앞인지, `replay_count`·`first_migration_batch`·batch 키를 뺀 비교가 함수 정의에 있는지 실행 시점에 검사.

**TASK D — 소유자 UUID·실행 SQL 관리**
- `01_schema.sql` 10절 자리표시자를 `@@CEO_OWNER_UUID@@` → **`<CEO_TEST_USER_UUID>`** 로 통일(dev 에 실제 UUID 커밋 금지). 미교체·형식오류·`auth.users` 부재 시 전체 롤백은 그대로.
- `email_confirmed_at` 이 NULL 이면 **경고 NOTICE** — "Confirm email" 이 ON 일 때 로그인 실패 원인을 바로 알 수 있게 했다.
- `docs/CEO_STAGING_SQL_GUIDE.md` 신설: 실행 순서(01→02→03), 자리표시자를 SQL Editor 안에서만 바꾸는 방법, 성공 기준(notice·`0 FAIL / 0 SKIP / 53 PASS`·`Z01 PASS`), 실패 복구(부분 적용 없음·재실행 안전), 동시성 시험, 하지 말 것.

**TASK E — 향후 클라우드 조회·데이터 보존**
- `docs/SUPABASE_DESIGN.md` 11.8 신설: Data API 1,000행 한도 → 페이지네이션/keyset, 부분 응답으로 "전체 동기화 완료" 금지, 네트워크 실패 시 로컬 데이터 보존, 오프라인 충돌 `version` 판정, 새 테이블/RPC 권한 명시 부여. 12.2 F8(1,000행 한도 확인) 추가.

- 테스트 수: `03` 검사 53개 유지(S20 추가 · Z02→Z01 병합). B11·B12·B15 를 TASK A·B 기준으로 강화(replay_count·settings 해시·장부 불변·metadata 출처 보존).
- 정적 검사: `python3 supabase/tools/sql_static_check.py … --json static-check.json` → **ERROR 0 / WARN 1**(의도된 `todo` 거부 테스트).

### Fixed (2026-11-29, V1.2 Pre-SQL 2차 — CTO 재검수 TASK 01~05 반영, `dev` 전용, 스테이징 미실행)

**TASK 01 — PostgreSQL 실제 실행 호환성**
- `pg_catalog.nullif(...)` 5곳을 표준 `NULLIF(...)` 로 교체(문법 요소라 스키마 한정 불가). 파일 전체의 `pg_catalog.` 참조를 감사해 특수 구문 한정 0건으로 정리.
- `private.owner_id()` 의 `min(o.user_id)`(uuid 집계 없음) 제거 → `count(*)` 로 1행 검증 후 `ORDER BY created_at, user_id LIMIT 1` 로 결정적 선택.
- `private.log_event()` 를 `public.activity_logs` 테이블·부분 인덱스 **뒤(6-9절)** 로 이동. SQL 언어 함수 본문은 생성 시점에 파싱되므로 순서가 틀리면 즉시 실패한다. 생성 순서 전체를 정적 검사기로 확인.
- `pg_policy.polcmd` 비교를 `::text` 로 캐스팅(`"char"` vs text 연산자 모호성 제거).

**TASK 02 — 이관 시 사용자 변경사항 보호**
- `tasks.user_edited`·`tasks.user_modified_at`, `settings.user_edited`·`settings.user_modified_at` 추가. `update_task`·`delete_task`·`restore_task`·`upsert_setting` 이 `true` 로 세운다(`source` 만으로 판단하지 않는다).
- `public.restore_task(uuid, integer)` 신설 — 삭제된 업무 복원은 **대표의 명시적 호출**로만. 이관 배치는 삭제된 행을 되살리지 않고 `skipped_deleted` 로 집계.
- `import_local_backup` 재설계: 상태 분류(inserted/updated/unchanged/protected/skipped_deleted/part_changed/conflict) + 무변경 UPDATE 생략 + `part_id` 변경 반영·보고 + 설정 보호(`private.import_setting`).
- `private.migration_batches(owner_id, batch_id, payload_hash, …)` 신설 — 같은 배치 ID + 같은 내용은 `replayed=true` 로 쓰기 0, 같은 배치 ID + **다른 내용**은 `P0001 batch_payload_mismatch` 로 거부.

**TASK 03 — 검증 스크립트 안전성**
- 실행마다 고유 `run_id`(uuid) 발급, 모든 합성 값(제목·`legacy_id`·설정 키·배치 ID·멱등키)에 접두사 부여.
- **광범위 DELETE 제거**: `action = 'migration.import'` 전체 삭제, `legacy_id like 'verify-%'` 삭제를 없애고 이 실행의 ID·접두사만 지운다.
- 정리 후 사전/사후 스냅샷(행 수·내용 해시·기존 설정 `version`) 비교 Z01·Z02 추가, SQL Editor 트랜잭션 동작 문서화.

**TASK 04 — 인증·소유자 등록 안전성**
- `auth.users` 1행 자동 등록 **제거** → `01_schema.sql` 10절 `c_owner` 에 대표 UUID 명시 입력. 자리표시자·형식 오류·미존재·기존 소유자 불일치 시 **전체 롤백**.
- `private` 접근 범위 정리: 테이블 2개는 클라이언트 권한 0 + RLS, `authenticated` 가 실행 가능한 헬퍼는 `is_owner()` 하나뿐. S16·S17·C06 검사 추가.

**TASK 05 — 자기점검·테스트 정확성**
- 자기점검을 **B. Office 객체 이름 기준**으로 한정하고, 정책 25개를 이름·명령·역할·정책식까지 확인. `SKIP` 을 PASS 로 쓰지 않도록 요약 문구 수정.
- **V1.4 외부 실행 RPC 3개(`claim_approval`·`complete_approval`·`reconcile_stale_executions`) `REVOKE ALL`**(service_role 포함). 정의만 남기고 V1.2 에서는 실행 권한 0 — S10 이 검사하고, 로직은 소유자 권한으로 B21~B25 에서 검증.
- 검사 확대: 41 → **53개**(S19 · B26 · C06 · Z02). 이관 후 수정(B14)·삭제(B13)·설정 보호(B17)·무변경(B15)·파트 변경(B16)·배치 재사용 거부(B12)·복원(B19) 추가.
- `supabase/tools/sql_static_check.py` — 재현 가능한 정적 검사기(구문·plpgsql 본문·SQL 특수 구문·uuid 집계·생성 순서·`ON CONFLICT` 추론·컬럼 존재·함수 시그니처). 음성 시험 3종으로 검출력 확인.

### Added (2026-11-29, V1.2 Pre-SQL 준비 — `dev` 전용, 스테이징 미실행)
- `supabase/01_schema.sql` — 실행 가능한 스키마 1차 적용본. 7개 테이블, `public.task_status` enum(5값, `todo`/`doing` 없음), 부분 고유 인덱스 5개 + `projects` 부분 인덱스, `task_guard` 단일 트리거(version·완료 시각·전이표)·`*_touch`·결재 전이 가드, RLS 25정책(`anon` 정책 없음), 도메인 테이블 **읽기 전용(A안)**, `activity_logs` 쓰기 전면 차단, `private` 헬퍼(`is_owner`·`owner_id`·`assert_human_owner`·`assert_pickle_caller`·`caller_role`·`patch_text`·`patch_date`·`log_event`), `ALTER DEFAULT PRIVILEGES ... REVOKE EXECUTE`, 소유자·설정 시드, 적용 자기점검.
- `supabase/02_rpc.sql` — RPC 10개. 사람용 7(`create_task`·`update_task`·`delete_task`·`upsert_setting`·`create_approval`·`decide_approval`·`import_local_backup`), 벨라용 3(`claim_approval`·`complete_approval`·`reconcile_stale_executions`). 전부 `security definer` + `set search_path = ''` + 첫 줄 호출자 검증 + 같은 트랜잭션 감사 로그 + 역할별 `grant execute`.
- `supabase/03_verify_security_and_concurrency.sql` — 스테이징 전용 검증 스크립트 41개 검사(S 구조·권한 15 / B 동작·멱등 21 / C RLS 실제 5). 합성 데이터만, 단일 트랜잭션, 자동 정리, FAIL/SKIP/PASS 요약 출력.
- `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` — 12행 `localStorage` 매핑표, 이관 JSON 계약, 합성 세트 3종, 드라이런(V1~V12), 롤백, 실패 주입(F1~F7), 12.2 대응표.

### Verified (2026-11-29, 2차 기준)
- libpg_query(PG18.6 문법, pglast 8.9)로 3개 파일 **288문장 + plpgsql 본문 79개 + 본문 내 SQL 371개 + SQL 함수 본문 5개** 검사 → 구문 오류 0.
- INSERT/UPDATE 컬럼 이름을 테이블 정의와 대조 → 불일치 0(음성 시험: 없는 컬럼 주입 시 검출).
- 생성 순서(의존성) 검사 → 위반 0(음성 시험: `log_event` 를 `activity_logs` 앞으로 옮긴 사본에서 검출).
- `ON CONFLICT` 추론 대상 **6곳**(부분 인덱스·PK·UNIQUE 제약)을 정의(컬럼·조건)와 대조 → 42P10 위험 0.
- `pg_catalog.nullif` 등 SQL 특수 구문 한정 0건, `min(uuid)`/`max(uuid)` 0건, `todo`/`doing` 미사용, definer 11개 `search_path` 고정, V1.4 RPC 3개 실행 권한 0.

### Not verified (정직하게)
- **실행·의미 검증은 하지 않았다**: RLS 실제 차단, 트리거 동작, `SET ROLE`, `auth.uid()` 연동, Supabase 기본 권한 구성, `CREATE FUNCTION` 시점의 타입·연산자 해석. 작업 환경에는 **실행 가능한 PostgreSQL 서버가 없다** — 번들 16.2 바이너리는 있으나 컨테이너에 `/etc/passwd` 가 없어 `getpwuid(1000)` 이 실패하고 비특권 user namespace 도 막혀 `initdb`/`postgres` 를 띄울 수 없다. `b-office-staging` 실행은 Cel CTO 검수 전 금지다. `03` 스크립트로 스테이징에서 확인한다.
- 실제 `anon` 키 HTTP 응답, 브라우저 로그인·동기화, 실데이터 이관은 범위 밖(미실시).

### Changed (2026-11-29)
- `private` 스키마 **USAGE를 `authenticated`에 부여**(설계 3.3의 "미부여"에서 변경). RLS 정책이 `private.is_owner()`를 호출하는데 PostgreSQL은 스키마 USAGE 없이 그 스키마 함수를 호출할 수 없다. 테이블·함수 권한은 회수 상태 유지.
- `complete_approval`을 **재시도 멱등**으로 구현(같은 `execution_key` 재호출 시 기록 1건 유지, `execution_mismatch`는 키가 다를 때만).
- `claim_approval`은 `execution_key` 전역 unique 충돌을 잡아 `not_claimable`로 반환(다른 결재가 키를 선점한 경우).
- `private.caller_role()` 추가 — JWT claim 우선, 없으면 세션 `role` GUC(새 `sb_secret_` 키 체계에서도 판별 가능).

### 설계 보완 (2026-11-28, CTO & CSO 지시서 5절 TASK 01~06)
- 상태값 단일 정의(`public.task_status`)·`done_changed_at`·완료 시각 단일 트리거·patch의 생략/NULL 구분
- 쓰기 RPC 표준 골격(7.1 단일 `update_task`)·`SECURITY DEFINER` 호출자 검증 표준(6.5)
- `localStorage` 전 필드 매핑표, 자동 중복 제거 제한, 재실행 멱등·`on conflict` 호환성·롤백 시 수정분 보존
- V1.4 실행 정합성(`claim_result` 구분·타임아웃/상태 불명/외부 대조·DB 선점과 외부 멱등키 분리)
- Supabase 무료 플랜 조건(2026-11-28 확인)과 CEO 1회 설정 목록(16절)

## [1.1.0] — 2026-11-28

**운영 배포 완료.** `dev @ 85d96a5`를 `main`에 병합해 V1.1.0을 배포했다. CTO & CSO 최종 승인(`dev @ 85d96a5`)과 CEO 명시적 승인(2026-11-28 23:41 KST)에 따른 배포다.

### Added
- `index.html` `<head>`에 `<meta name="robots" content="noindex, nofollow" />`(1줄, 그 외 코드 변경 없음)
- 협업 문서 6종(`AGENTS.md`, `ARCHITECTURE.md`, `CHANGELOG.md`, `ROADMAP.md`, `TASKS.md`, `docs/SUPABASE_DESIGN.md`)
- 릴리스 태그 `v1.1.0`(병합 커밋 `743f5bc`)

### Changed
- 운영 브랜치 `main`: `fc4d784` → `743f5bc`(PR #1, merge commit 방식). `dev`는 `85d96a5` 그대로 보존.
- GitHub Pages 최신 빌드 = `743f5bc`, status `built`.

### Verified (운영 URL 실측)
- `https://tripboram.github.io/b-office/` HTTP **200**, 587,551 bytes, 응답 본문 SHA-256 = `main:index.html` SHA-256(`f855f36f…`) 일치.
- 라이브 HTML에 `noindex, nofollow` 메타 존재.
- Playwright Chromium(데스크톱 1440×900 / 모바일 390×844 iPhone UA) **58/58 검사 통과**: 5개 탭·7개 파트, 일러스트 렌더(1600×1000), 모션 ON/OFF 실제 동작(`float 5.6s` ↔ `none`), 체크리스트 추가·기한 파싱·완료·삭제, 메모 저장·새로고침 유지, GPT/벨라/합동 브리프, JSON 내보내기·불러오기·초기화, 기존 `b-office-v1` 스키마 유지·옛 데이터 로드, 콘솔·JS 오류 0, 모바일 가로 스크롤 0.
- 스크린샷 PNG 13장(데스크톱 10·모바일 3) + 내보내기 JSON 1: `work/b-office-v1.1-prod-shots/`(저장소 외부).

### Not changed (의도적)
- 오피스 일러스트·캐릭터·색상·레이아웃·애니메이션, 5개 탭, 7개 파트, 체크리스트·메모·브리프·JSON 백업 기능, `localStorage`(`b-office-v1`, `version: 1`) 구조 — 코드·데이터 구조 변경 없음.
- 실제 iPhone Safari 실기 확인은 CEO 별도 항목으로 남긴다.

### Known issues
- `noindex`는 검색 노출만 줄인다(V1.2 인증 전까지 URL을 아는 사람은 접근 가능).
- 재작성 전 커밋 SHA의 GitHub 캐시에 옛 이메일이 남아 있다(도달 불가 dangling 객체, 지원팀 퍼지 요청 문구 준비됨).

## [1.1.0-dev] — 2026-11-28

V1.1 범위: 개발 환경 분리 · 협업 문서 · 보안 개선 · Supabase 사전 설계, 그리고 CTO & CSO 조건부 승인(2026-11-28)에 따른 **보완 개발**.
`dev` 브랜치에서만 작업했고 `main` 병합·운영 배포는 하지 않았다.

### Added
- **개발 환경 분리**: `dev` 브랜치를 `main`(`fc4d784`)에서 생성, 원격에 push. `v1.0.0` 기준 태그 생성·push.
- **협업 문서 5종**: `AGENTS.md`(AI 협업 규칙), `ARCHITECTURE.md`(구조·보안·V1.2 개요), `CHANGELOG.md`(이 문서), `ROADMAP.md`(확정 로드맵), `TASKS.md`(작업 현황·백로그).
- **보안**: `index.html` `<head>`에 `<meta name="robots" content="noindex, nofollow" />` 추가(1줄 삽입, 그 외 변경 없음).
- **Supabase 사전 설계**: `docs/SUPABASE_DESIGN.md` — 7개 테이블 스키마·RLS·키 분리·동시성·멱등성·기존 localStorage 이관·롤백 절차.
- **보완(감사 로그)**: `activity_logs` 클라이언트 직접 쓰기 차단 + `security definer` RPC 내부 생성 방식 설계.
- **보완(인증)**: Bella 연동 토큰 만료·교체·폐기·사고 대응, 권한 범위 초과 방지 설계.
- **보완(병합)**: 완료 취소(`true→false`)와 충돌 시각을 고려한 병합 규칙, 사용자 선택형 충돌 해결 UI 설계.
- **보완(테스트)**: V1.2 정상/비인가·우회 테스트 계획.
- **보완(이력)**: GitHub 지원팀 캐시·오브젝트 퍼지 요청 절차와 전송용 영문 문구.

### Changed
- 저장소 루트가 코드 1~2개 + 문서 6개 구조로 확장됨(앱 동작·디자인·기존 기능 변경 없음).
- **직책 명칭 확정**: CEO(대표) · CHIEF & COO Bella(벨라) · CTO & CSO Celeste(셀레스테, Cel) — 6개 문서 전체에 반영.
- **브랜치 보호 설명 정정**: `Require approvals=OFF`에서는 PR 생성만 기술적으로 강제되고, CTO 검수·CEO 승인은 거버넌스 절차임을 명시(`AGENTS.md` 3.1, `ARCHITECTURE.md` 3.1).
- **검증 주장 정정**: "로컬 브라우저 런타임 부재로 렌더링 검증 불가"를 철회하고, 실제 Chromium 렌더 테스트 52/52 통과로 대체(`ARCHITECTURE.md` 6절).
- **CEO 완료 설정 기록**: `main` 보호·이메일 비공개·CLI push 차단·JSON 백업을 확인 상태와 함께 문서화(`ARCHITECTURE.md` 3.4).

### Removed
- **`robots.txt` 삭제**: GitHub Pages 프로젝트 사이트에서 `b-office/robots.txt`는 크롤러가 읽지 않고, 효력이 있다면 `Disallow: /`가 `noindex` 수집을 막아 서로를 무효화한다. 검색 노출 방지는 `noindex` 메타 한 경로로 통일.

### Security
- 현재 파일·`main` 이력·`dev` 커밋에 개인정보·시크릿 0건 재확인(문서·스크립트로 검사).
- `noindex`는 보안 통제가 아님을 `AGENTS.md`·`ARCHITECTURE.md`에 명시(접근 통제는 인증+RLS로만).
- 직접 PostgREST 테이블 수정으로 `version` 낙관적 잠금·상태 전이·멱등성을 우회하는 경로를 설계 단계에서 차단.

### Verified
- 로컬 HTTP 서버 + Playwright Chromium으로 `dev` `index.html` 실제 렌더(데스크톱 1440×900, 모바일 390×844) → **52/52 검사 통과**, 콘솔·JS 오류 0, 스크린샷 13장.
- `main` 불변(`fc4d784`), 커밋 신원 전부 noreply.
- 브랜치 보호: `protected: true`·상태 체크 off 확인 / 세부 7개 값은 API 403로 미확인(문서화).

### Not changed (의도적)
- 오피스 일러스트·캐릭터·색상·레이아웃, 5개 탭, 7개 파트, 체크리스트·메모·브리프·JSON 백업 기능: 변경 없음(코드 해시 비교).
- `localStorage` 데이터 구조(`b-office-v1`, `version: 1`): 변경 없음. 기존 저장 데이터와 호환.

### Known issues
- `noindex`는 검색 노출만 줄인다. 인증이 없으므로 URL을 아는 사람은 여전히 접근 가능(V1.2에서 해결).
- 재작성 전 커밋 SHA를 직접 조회하면 GitHub 캐시에 옛 커밋 이메일이 남아 있다(도달 불가 dangling 객체, 지원팀 퍼지 요청 문구 준비됨).
- 브랜치 보호 세부값은 CEO 화면 확인이 필요하다.

## [1.0.0] — 2026-11-28

최초 공개 릴리스. 기준 커밋 `fc4d784`, 태그 `v1.0.0`.

### Added
- 7개 파트 업무 데스크 단일 HTML 앱(`index.html`): 오피스·회의실·작업실·현황·메모 5개 탭.
- 파트별 체크리스트(추가/완료/삭제), 파트 메모 자동 저장, 전체 진행률.
- `[GPT용 브리프 복사]`, `[피클 실행용 복사]`, 회의실 합동 브리프.
- 외부 작업 링크 저장, 프롬프트 템플릿, JSON 내보내기·불러오기·초기 데이터 복원.
- GitHub Pages 공개 배포(`https://tripboram.github.io/b-office/`).

### Security
- 공개 배포 전 개인정보 제거: 개인 메일, 실제 금액, 예약번호, 항공편, 가족·거래처 실명 등을 일반 업무 문구로 치환.
- **커밋 이메일 정리**: `main` 이력 재작성으로 모든 커밋의 author/committer를
  `tripboram <362308838+tripboram@users.noreply.github.com>`로 통일. 파일 내용(트리 해시)은 변경 전과 동일.
  - 재작성 전 `60a1c84…`, `1f753c6…` → 재작성 후 `434447b…`, `fc4d784…`
  - 저장소 로컬 `git config user.email`도 noreply로 설정해 이후 커밋 재유출 방지.
- 검증: 커밋 목록·검색 API·`.patch` 헤더에서 개인 메일 0건, Pages 응답 200·로컬 파일과 바이트 동일.
