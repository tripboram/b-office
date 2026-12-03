# TASKS — 개발 작업 현황

상태 범례: ✅ 완료 · 🟡 완료(검토 대기) · 🔄 진행 중 · ⬜ 대기 · ⛔ 보류 · ⚠️ 미검증

기준 브랜치: `dev` (V1.2 G1~G7 · H1~H4 · I1~I6 · J1~J3 반영) · 운영 태그: `v1.1.0`(`743f5bc`) · 최종 갱신: 2026-11-29
구성: **CEO**(대표) · **CHIEF & COO** Bella(벨라) · **CTO & CSO** Celeste(셀레스테, Cel)

---



## V1.2 — 운영 전환 전 최종 마감 (2026-11-30 2차, Cel CTO 「최종 마감 1~5」 반영)

기준: `dev @ ae30992` → 이번 커밋. **`main` 병합·운영 배포 없음**, `01~04` 무변경, 실제 업무 데이터 이전 없음,
정리 SQL 실행 없음, 추가 비용 0원.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| 1 | J1-④ 간헐 실패 원인 규명·로그·해결 | ✅ | `finishMigration` 원자성(저장 후 장부 삭제)·쓰기 탭 가드·탭 인계 시 재확인 · 재현 `repro_j1d.py` 수정 전 3/6 FAIL → 수정 후 36/36 PASS · J1 37/37 |
| 2 | `migTaskOnServer()` 4xx·비정상 응답 → `unknown` | ✅ | `migTaskOnServer`·`migSettingOnServer` 3상태 강화 · `probeTaskRow`(충돌 경로) · `browser_test_unknown.py` 31/31 |
| 3 | 루트 CSP 적용·호환성 + 운영 번들 분리 | ✅ | `_headers`(`/`·`/index.html`) · `build_production_bundle.py`(meta+header, 패널·fixture 제외) · `csp_check.py` 39/39 |
| 4 | 정리 SQL psql 문법 제거·대상 확정·감사 로그 보존 | ✅ | `cleanup_staging_test_data.sql` 재작성(`_cleanup_cfg`·`do $$`) · `verify_cleanup_sql.py` 34/34(로컬 PG 16.2) |
| 5 | 운영 DB·V1.1 백업·이관·롤백 절차 확정 | ✅ | `docs/V1.2_GO_LIVE_CHECKLIST.md` 5~8절 |
| K4 | iPhone 실기 키보드 UX | ⬜ 후속 백로그 | 11/30 실기에서 자동 노출 미해결(입력은 가능) — 운영 차단 사유 아님, 11절 B-1 |

- 미실행(환경·승인): 스테이징 재배포, 운영 배포, 실제 정리 SQL 실행, 운영 Supabase 프로젝트 생성.

## V1.2 — K1~K5 운영 배포 전 최종 마감 (2026-11-30, Cel CTO 「V1.2 — 운영 배포 전 최종 마감」 반영)

기준: `dev @ 880c658` → 이번 커밋. **`main` 병합·운영 배포 없음**, `01~04` 재설치·수정 없음(SQL 변경 없음),
실제 업무 데이터 이전 없음, 정리 SQL 실행 없음, 추가 비용 0원.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| K1 | 401·403·503·행 삭제를 '행 없음'으로 오판하지 않기 / 행 소실 시 원본 보존·사용자 확인 / 행 존재 ≠ 승인 데이터 반영 | ✅ | `migProbeTaskRow`·`migRowDiff`·`migConfirmTask`·`migApplyOne`·`migResyncApproved`·`migAcceptServer`·상태 `needs_review` |
| K1 | 401·403·503·실제 행 삭제 실패 주입 검사 | ✅ **95/95 PASS**(전체) · 해당 항목 전부 PASS | `supabase/tools/browser_test_residual.py` |
| K2 | `설정 저장 1` 원인 규명·동일/서버 유지 항목 제외 이유·집계 범위 표시·빈 설정 행 방지 | ✅ | 보고서 2절 · `buildMigPayload` `plan` · 결과 패널 『검토·선택 요약』 · `settingIsEmpty` |
| K3 | 스테이징 URL 실측(sha256·보안 헤더)·CSP 판단 자료 | ✅ | 보고서 3절 · `supabase/tools/csp_check.py` 12/12 · `_headers` 주석 |
| K4 | 모바일 입력(키보드) 비차단 개선·접근성 유지 | ✅ | `revealFocusedInput`·`body.kb-open` CSS · 테스트 PASS |
| K5 | 정리 대상 읽기 전용 확인 절차·실행 파일·가드 | ✅ 준비 완료(실행 금지) | `supabase/proposals/cleanup_staging_test_data_preview.sql`(SELECT 만) · `cleanup_staging_test_data.sql`(가드 추가) · `docs/V1.2_CLEANUP_PROCEDURE.md` |
| — | 기존 회귀(J1 · I1~I5 · I6 · G1~G7 · TASK A~E·F) | ✅ **37/37 · 54/54 · 36/36 · 98/98 · 219/219 PASS** | 각 `browser_test_*.py` |
| — | 이관 드라이런 · 음성 시험 · 로컬 PG · 정적 검사 | ✅ 28/28 · 3/3 · 35/35 · ERROR 0 | `migration_dryrun.py`·`negative_tests.py`·`local_pg_verify.py`·`sql_static_check.py` |
| — | 배포 ZIP 재생성 · 스모크 | ✅ **18/18 PASS** | `documents/b-office-v1.2-staging-https-bundle.zip` |

- 미검증(그대로 남긴 것): 새 ZIP 의 실제 스테이징 배포(CEO 승인 전 금지), CSP 실제 적용, iPhone 실기 Safari(K4 실기 확인 1항목).


기준: `dev @ d6e846d` → 이번 커밋. **`main` 병합·운영 배포 없음**, `01~04` 재설치·수정 없음(SQL 변경 없음), 실제 업무 데이터 이전 없음, 정리 SQL 실행 없음, 추가 비용 0원.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| J1 | 이관 장부 복구 안전성 — 로컬/큐 부재만으로 `done` 금지, 서버 확인 필수, 원본 값 보존, 포기/성공 구분 | ✅ | `index.html` `migTaskOnServer`·`migSettingOnServer`·`migConfirmTask`·`migConfirmSetting`·`migQueueResult`·`reconcileMigrationQueue`·`maybeFinishMigrationFromQueue`·`resolveMissingMig` |
| J2 | 실제 스테이징 상태 문서 정정(04 H1~H4 적용 완료) | ✅ | 보고서·CHANGELOG·TASKS 정정 |
| J3 | 보안 헤더 다음 배포 후 확인, CSP 미설정 기록, 읽기 전용 정리 대상 목록 | ✅ | `supabase/proposals/cleanup_staging_test_data_preview.sql`(SELECT 만) |
| — | J1 실패 주입 검증 | ✅ **37/37 PASS** | `supabase/tools/browser_test_j1.py` (큐 유실·로컬 유실·응답 유실·재접속·설정 `row_missing`·포기) |
| — | 기존 회귀(I1~I5 · I6 · G1~G7 · TASK A~E·F) | ✅ **54/54 · 36/36 · 98/98 · 219/219 PASS** | `browser_test_i1_i5.py`, `browser_test_i6.py`, `browser_test_g1_g7.py`, `browser_test_v12.py` |
| — | 이관 드라이런 · 음성 시험 | ✅ 28/28 · 3/3 | `migration_dryrun.py`, `negative_tests.py` |
| — | 배포 루트 ZIP · 스모크 | ✅ (재생성 후 스모크) | `documents/b-office-v1.2-staging-https-bundle.zip` |

- 미검증(그대로 남긴 것): 새 ZIP 의 실제 스테이징 배포(승인 전 금지), 신규 보안 헤더의 실제 적용, CSP 적용 여부, iPhone 실기 Safari.
- SQL 은 이번 작업에서 **바뀌지 않았다**(로컬 PostgreSQL 재검증 불필요). 정리 SQL 은 실행하지 않았다.

---


## V1.2 — I1~I6 실환경 최종 보완 및 배포 패키지 (2026-11-29, Cel CTO 「실환경 최종 보완 지시서」 반영)

기준: `dev @ 2c790c1` → 이번 커밋. **`main` 병합·운영 배포 없음**, `01~04` 재설치 없음(SQL 변경 없음), 실제 업무 데이터 이전 없음, 추가 비용 0원.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| I1 | OFFLINE 복귀 시 `재연결 중…`, 일시 오류 자동 재시도·큐 보존, 실제 서버 오류 표시 | ✅ | `index.html` `startReconnect`·`markReachable`·`renderLive`·`setSync`, 검사 12항목 |
| I2 | 이관 미리보기: 기존 서버 값(메모·링크·모션) 기본 = `서버 값 유지` | ✅ | `index.html` `buildPreview` `defaultChoice`, 검사 9항목 |
| I3 | 승인 접수와 실제 저장 완료를 구분한 결과 패널 | ✅ | `index.html` `openMigResult`·`renderMigResult`·`migResultPanel`, 검사 8항목 |
| I4 | 이관 장부 조기 완료 방지 — `queued` 상태·실제 저장 확인·실패 보존·중복 생성 방지 | ✅ | `index.html` `resolveMissingMig`·`migQueueResult`·`reconcileMigrationQueue`·`maybeFinishMigrationFromQueue`, 검사 13항목 |
| I5 | 저장 안내 문구(기기 저장/서버 전송 대기/클라우드 동기화) 일관성 | ✅ | `index.html` `renderSavedNote`, 검사 6항목 |
| I6 | iPhone Safari 화면 잘림 — viewport·확대·visualViewport·가로 overflow | ✅ | `index.html` CSS(`min-height:0`·`--app-vvheight`·16px 입력칸·safe-area) + `bindVisualViewport`, 검사 36항목 |
| — | I1~I5 브라우저 검증 | ✅ **54/54 PASS** | `supabase/tools/browser_test_i1_i5.py` |
| — | I6 모바일 뷰포트 검증(390·375·320) | ✅ **36/36 PASS** | `supabase/tools/browser_test_i6.py` |
| — | 기존 회귀 · G1~G7 | ✅ **219/219 · 98/98 PASS** | `browser_test_v12.py`, `browser_test_g1_g7.py` |
| — | 이관 드라이런 · 동시성(모의 대역) | ✅ 28/28 · 22/22 | `migration_dryrun.py`, `concurrency_driver.py --allow-mock --write-test` |
| — | 실DB(H1~H4) · 정적·음성·드리프트 | ✅ 35/35 · ERROR 0 · 3/3 | `local_pg_verify.py`, `sql_static_check.py`, `negative_tests.py`, `build_04_sql.py --check` |
| — | 호스팅 보안 헤더 실측 | ✅ `referrer-policy`·`x-content-type-options`·`x-robots-tag` 확인 | `curl -sI https://b-office-v12-stg-7q2m.pages.dev/` |
| — | 배포 루트 ZIP · 스모크 | ✅ 18/18 PASS | `documents/b-office-v1.2-staging-https-bundle.zip` |
| — | 정리 방안(실행 안 함) | ✅ SQL·절차 초안 | `supabase/proposals/cleanup_staging_test_data.sql` |

- 미검증(그대로 남긴 것): iPhone **실기** Safari(Chromium iPhone 뷰포트 에뮬레이션만), 실제 스테이징에 새 ZIP 배포, 실제 대표 계정으로 결과 패널·재연결 상태 실행.
- Cloudflare `_headers` 는 배포 시에만 적용되어 URL 로 내용을 읽을 수 없다. 응답 헤더로 적용을 확인했다(위 실측).

---

## V1.2 — H1~H4 04 SQL 최종 보완 · 재검증 (2026-11-29, Cel CTO 「G1~G7 검수 및 04 SQL 최종 보완」 반영)

기준: `dev @ 45ddaf9` → 이번 커밋. **`main` 병합·운영 배포 없음**, `01~03` 재설치 없음(04 증분만), 실제 업무 데이터 이전 없음.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| H1 | 신규 설정 동시 생성 — expected_version=0, unique_violation을 충돌로, expected>0+행 없음은 생성 금지 | ✅ | `supabase/04_…sql` `private.import_setting_guarded`, `index.html` `buildMigPayload` |
| H2 | 신규 업무 동시 생성 — version_conflict + conflicts[] 상세(승자 id·version), 행 소실 충돌, 복원 금지 유지 | ✅ | `04_…sql` 6-a, `index.html` `registerImportConflicts`·`resolveMissingMig` |
| H3 | 서버 수준 필수 version 강제 + 테스트 일괄 갱신 | ✅ | `04_…sql` (2-b), `http_security_check.html`(N10~N12), `migration_dryrun.py`(V12~V14), `concurrency_driver.py`(C4·C5), `mock_supabase.py`, `browser_test_v12.py`, `browser_test_g1_g7.py` |
| H4 | 적용·롤백 단일 트랜잭션 + 전/후 확인 쿼리·절차 | ✅ | `04_…sql`/`04_…_rollback.sql` BEGIN…COMMIT + 자기점검, `04_…_verify.sql` 신설, `docs/CEO_STAGING_SQL_GUIDE.md` 3-3 |
| — | 실DB 검증(로컬 PostgreSQL 16.2, 스테이징 아님) | ✅ **35/35 PASS** | `supabase/tools/local_pg_verify.py` |
| — | 회귀·G1~G7 테스트 | ✅ **219/219 · 98/98 PASS** | `browser_test_v12.py`, `browser_test_g1_g7.py` |
| — | 이관 드라이런 | ✅ 28/28 | `migration_dryrun.py` |
| — | 정적 검사 · 음성 시험 · 드리프트 | ✅ ERROR 0 · 3/3 · 04 일치 | `sql_static_check.py`, `negative_tests.py`, `build_04_sql.py --check` |

- 해소(2026-11-29 J2): **04 H1~H4 증분 SQL 은 CEO·CTO 가 실제 스테이징에 적용 완료**(적용 전후 4개 테이블 지문 일치, 실제 HTTP `C5·C6·K1·N4·N10~N12` PASS, `D1` 비소유자 접근 차단 PASS, 비소유자 앱 차단·임시 계정 삭제). 이번 변경으로 SQL 을 바꾸지 않았으므로 **04 재실행 불필요**.
- 미검증(그대로 남긴 것): iPhone 실기 Safari.
- 제약: `03_verify_security_and_concurrency.sql` 은 04 이전 payload 계약으로 작성되어 있어 **04 적용 뒤 재실행하면 B 계열이 22023 으로 실패**한다(의도된 강제). 실행 순서는 `03 → 04`.

---

## V1.2 — G1~G7 결함 수정 · 증분 SQL (2026-11-29, Cel CTO 「실제 환경 검수 결과 및 최종 수정 지시서」 반영)

기준: `dev @ 2125b46` → 이번 커밋. **`main` 병합·운영 배포 없음**, `01~03` 재설치 없음(04 증분만), 실제 데이터 이전·운영 DB 생성 없음.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| G1 | 초기 체크리스트 사라짐 — 로딩 상태, 서버 0건 자동 업로드 금지, 명시적 예시 버튼 | ✅ | `index.html` `defaults()`·`boot`/`loadingTasks`·`seedSamples`, 검사 8항목 |
| G2 | iPhone 레이아웃 — 390×844·375×812 가로 스크롤 0 | ✅ | `index.html` CSS(min-width:0·minmax·overflow-x:clip·좁은 헤더), 측정 검사 22항목 |
| G3 | 오프라인 표시 — LIVE↔OFFLINE, 저장 5상태 | ✅ | `index.html` `renderLive`·`setSync`·`syncLabel`, 검사 11항목 |
| G4 | C5/C6 404 원인 규명·정확한 시그니처·엄격 판정 | ✅ | `http_security_check.html`/`.py`, `rpc_manifest.json`, 검사 8항목 |
| G5 | K1 500+40001 충돌 분류·전문 보존 | ✅ | `classify()`/`isVersionConflict`, 패널 `K1`/`K1-1`/`K1-2`, 검사 8항목 |
| G6 | N4 이관 동시성 보호 — 증분 SQL + 롤백 + 프런트/테스트 | ✅ | `supabase/04_v12_import_concurrency_protection.sql`(+rollback), `build_04_sql.py`, 검사 12항목 |
| G7 | 검사 도구 — 실행별 분리·run_id·전문·마스킹·엄격 상태 | ✅ | `http_security_check.html`/`.py`, 검사 6항목 |
| — | 회귀·실패 주입 테스트 | ✅ **216/216 PASS** | `supabase/tools/browser_test_v12.py` |
| — | G1~G7 전용 테스트 | ✅ **98/98 PASS** | `supabase/tools/browser_test_g1_g7.py` |
| — | 이관 드라이런 · 동시성 드라이버 | ✅ 23/23 · 20/20 | `migration_dryrun.py`, `concurrency_driver.py` |
| — | 정적 검사(01·02·04) · 음성 시험 | ✅ ERROR 0 · 3/3 | `sql_static_check.py`, `negative_tests.py` |
| — | 제출물 | ✅ | `documents/b-office-v1.2-g1-g7-report.md`, `…-review-bundle.zip`, `…-staging-https-bundle.zip` |

- 미검증(그대로 남긴 것): 실제 스테이징에 **04 SQL 실행**, 실제 대표 계정 로그인 후 C5/C6·K1·N4 실행, iPhone 실기 Safari.
- 결정 필요(CTO): 04 증분 SQL 을 스테이징에 적용할지(적용 전에는 N4 보호가 동작하지 않는다).

## V1.2 — F1~F4 필수 보완 (2026-11-29, Cel CTO 최종 안정화 검수 반영)

기준: `dev @ 89ba57f` → 이번 커밋. **`main` 병합·운영 배포 없음**, SQL `01`~`03` 변경·재실행 요청 없음, `whoami` RPC 제외.

| # | 지시 | 결과 | 근거 |
|---|---|---|---|
| F1 | 이전 완료 처리·후속 저장 보호(항목별 결과·실패 기록·재시작/응답 유실 재개·삭제만 이관) | ✅ | `index.html` `runMigrationFollowup`/`finishMigration`, 검사 8군 |
| F2 | 미리보기 이후 서버 변경 보호(승인 version 고정·40001 재검토·자동 덮어쓰기 금지) | ✅ | `migApprovedFromPreview`/`migApplyOne`, 검사 9군 |
| F3 | HTTP 테스트 안전성(C3/C4 합성 id 1건·C2 정리·M1 실행별 고유 id·정리 절차) | ✅ | `http_security_check.html`/`.py`, 검사 11군 |
| F4 | 독립 세션 동시성 5종 + 다중 탭 단일 쓰기 잠금 | ✅ | panel `N1~N9`, `concurrency_driver.py` A~E, `index.html` tab lock |
| — | 회귀·실패 주입 테스트 | ✅ **215/215 PASS** | `supabase/tools/browser_test_v12.py` |
| — | 이관 드라이런(합성) | ✅ 23/23 PASS | `migration_dryrun.py` |
| — | 정적 검사·음성 시험 | ✅ ERROR 0 / 3-3 PASS | `sql_static_check.py`, `negative_tests.py` |
| — | 실행용 스테이징 패키지·CEO 안내서 | ✅ | `documents/b-office-v1.2-staging-test-package.zip`, `docs/CEO_STAGING_TEST_GUIDE.md` |

- 미검증(그대로 남긴 것): 실제 스테이징 대표 로그인 후 동기화·패널 N1~N9 실행, 실제 plpgsql `import_local_backup` 실행, iPhone 실기 Safari.
- 알려진 한계: 이관 RPC 는 `version` 을 보지 않으므로 사용자 수정과 이관이 겹치면 이관이 덮을 수 있다(N4-1 INFO 로 기록, V1.3 과제).

## V1.2 — 최종 안정화 (2026-11-29, Cel CTO 검수 지시 TASK A~E)

기준: `dev @ 9a01d43` → 이번 커밋. **`main` 병합·운영 배포 없음**, SQL `01`~`03` 재실행 요청 없음(변경 없음).

| TASK | 내용 | 결과 | 근거 |
|---|---|---|---|
| A | 데이터 이전 승인 절차(자동 업로드 제거, 미리보기·항목 선택·승인·배치 재시도) | ✅ | `index.html`, 브라우저 검사 A군 |
| B | 쓰기 큐(B1 생성 2단계·B2 opId 큐·B3 삭제 충돌·B4 설정 버전 충돌) | ✅ | 브라우저 검사 B군 |
| C | 동기화 상태 정확성·오류 분류·활성화 동기화·페이지네이션 검증 | ✅ | 브라우저 검사 C군 |
| D | 범위 격리 키·서버 소유자 검증·세션 만료·로그아웃/캐시 삭제·연결 허용목록 | ✅ | 브라우저 검사 D군 |
| E | MM/DD 연도·윤년, due_raw 일관성, part_id 정규화, 초기화 범위, 기존 기능 보존 | ✅ | 브라우저 검사 E군 |
| — | 회귀·실패 주입 테스트 | ✅ **140/140 PASS** | `supabase/tools/browser_test_v12.py` |
| — | 이관 드라이런(합성) | ✅ 23/23 PASS | `supabase/tools/migration_dryrun.py` |
| — | 정적 검사·음성 시험 | ✅ ERROR 0 / 3-3 PASS | `sql_static_check.py`, `negative_tests.py` |
| — | 스테이징 검증 도구·안내서 | ✅ | `http_security_check.html`, `docs/CEO_STAGING_TEST_GUIDE.md` |

- 미검증(그대로 남긴 것): **실제 스테이징 대표 로그인 후 동기화**(안내서 1~11), 실제 plpgsql `import_local_backup` 실행, iPhone 실기 Safari.
- 분리 제안: `supabase/proposals/04_owner_probe_rpc.sql`(소유자 확인 전용 RPC, 미적용).

## V1.1 — 운영 배포 (✅ 완료, 2026-11-28)

| # | 단계 | 결과 | 근거 |
|---|---|---|---|
| 1 | `dev` 기준 일치 확인 | ✅ `85d96a5` = CTO 승인 기준, 승인 범위 외 수정 0건 | `git status` clean, `main..dev` 변경 = noindex 1줄 + 문서 6종 |
| 2 | PR 생성 | ✅ [PR #1](https://github.com/tripboram/b-office/pull/1) | 본문에 CTO 최종 승인·CEO 승인(23:41 KST) 기록 |
| 3 | PR 병합 | ✅ `743f5bc`(merge commit), `dev` 보존, force-push 없음 | `gh pr view 1` |
| 4 | Pages 빌드 | ✅ status `built` at `743f5bc` | `gh api repos/tripboram/b-office/pages/builds/latest` |
| 5 | 운영 검증 | ✅ 58/58 통과(HTTP 200·noindex·5탭·7파트·모션·체크리스트·메모·브리프·JSON·스키마·오류 0) | Playwright Chromium + curl, `documents/b-office-v1.1-deploy-and-v1.2-prep.md` |
| 6 | 릴리스 태그 | ✅ `v1.1.0` → `743f5bc`(annotated, `v1.0.0`과 동일 형식) | `git ls-remote --tags` |
| 7 | 문서 갱신 | ✅ `CHANGELOG.md`·`ROADMAP.md`·`TASKS.md` | 이 커밋 |

- 미검증으로 남긴 것: 실제 iPhone Safari 실기 확인(CEO 별도), `main` 보호 세부 7개 값(API 403).

---

## V1.1 — 1차 작업 (개발 환경 분리 및 보안)

| # | 작업 | 상태 | 담당 | 결과 |
|---|---|---|---|---|
| TASK 01 | 개발 환경 분리 | ✅ | CHIEF & COO | `dev` 생성·push, `v1.0.0` 태그 생성·push, 테스트·설정 안내 문서화 |
| TASK 02 | 협업 문서 생성 | ✅ | CHIEF & COO | 5종 문서 작성 |
| TASK 03 | 보안 개선 | ✅ | CHIEF & COO | `noindex` 적용·운영 반영 확인, PII 0건 재검증, 이력 잔여 위험 문서화 |
| TASK 04 | Supabase 사전 설계 | ✅ | CHIEF & COO | 7개 테이블 설계·RLS·이관·롤백 문서화(실데이터 이전 없음) |

## V1.1 — 보완 개발 (CTO & CSO 조건부 승인 반영)

CTO & CSO 검수 결과(2026-11-28, 조건부 승인)에 따라 8개 보완 항목과 직책 명칭을 반영했다.

| # | 보완 항목 | 상태 | 담당 | 반영 위치 |
|---|---|---|---|---|
| TASK 01 | 검색 노출 방지 및 보안 (`robots.txt` 적용 범위·`noindex` 충돌) | ✅ | CHIEF & COO | `robots.txt` 삭제, `AGENTS.md` 5절, `ARCHITECTURE.md` 3.2절, `CHANGELOG.md` |
| TASK 02 | 브랜치 보호·승인 절차 정정 (기술적 강제 vs 절차) | ✅ | CHIEF & COO | `AGENTS.md` 3.1·11절, `ARCHITECTURE.md` 3.1·3.4절, 이 문서 |
| TASK 03 | 기존 데이터 병합 규칙 개선(완료 취소 반영) | ✅ | CHIEF & COO | `docs/SUPABASE_DESIGN.md` 11.3·11.4·11.5절 |
| TASK 04 | Bella API 인증·권한 관리(토큰 수명·교체·폐기·사고 대응) | ✅ | CHIEF & COO | `docs/SUPABASE_DESIGN.md` 9.2~9.6절 |
| TASK 05 | 감사 로그 무결성 강화(클라이언트 직접 쓰기 차단) | ✅ | CHIEF & COO | `docs/SUPABASE_DESIGN.md` 5.7·6.1·6.3절 |
| TASK 06 | DB 권한·동시성 검증(RPC/직접 테이블 경로 우회 방지) | ✅ | CHIEF & COO | `docs/SUPABASE_DESIGN.md` 6.4·7.4절, 12.2절(V1.2 테스트 계획) |
| TASK 07 | 개발 버전 브라우저 테스트 | ✅ | CHIEF & COO | 실제 Chromium 렌더 테스트 52/52 통과, `ARCHITECTURE.md` 6절 |
| TASK 08 | 과거 커밋 이메일 노출(GitHub 지원팀 퍼지 절차·문구) | ✅ | CHIEF & COO | `ARCHITECTURE.md` 3.2절 |
| — | 조직·직책 명칭 반영 | ✅ | CHIEF & COO | 6개 문서 전체 |

> 2026-11-28 CTO & CSO 최종 승인 + CEO 승인 후 V1.1.0으로 운영 배포되었다(위 절). 이하 항목은 배포본에 포함된 상태를 기록한 것이다.

### TASK 01 — 검색 노출 방지 및 보안

- [x] `robots.txt`를 **삭제**했다. 이유: (a) GitHub Pages 프로젝트 사이트에서 크롤러는 호스트 루트 `/robots.txt`만 읽으므로 `b-office/robots.txt`는 효력이 없다. (b) 효력이 있다면 `Disallow: /`가 `index.html` 수집을 막아 `noindex` 지시를 읽지 못하게 된다. (c) robots.txt를 접근 통제로 오해하게 만든다.
- [x] `index.html`의 `<meta name="robots" content="noindex, nofollow">`는 유지(검색 노출 감소의 유일한 경로).
- [x] `noindex`는 보안 통제가 아님을 `AGENTS.md` 5절, `ARCHITECTURE.md` 3.2절에 명시. 실제 보호는 인증+RLS.
- [x] 근거 확인: `https://tripboram.github.io/robots.txt` 404, `https://tripboram.github.io/b-office/robots.txt` 404(2026-11-28). 사용자 사이트 루트에 robots.txt가 없어 `noindex`를 읽는 데 방해가 없다.
- [x] `X-Robots-Tag` 헤더는 GitHub Pages에서 설정 불가라 보조 수단도 두지 않음(문서화).

### TASK 02 — 브랜치 보호 및 승인 절차

- [x] `Require approvals = OFF(0명)`이면 PR 생성은 강제되지만 **CTO 검수·CEO 승인은 GitHub가 강제하지 않는 거버넌스 규칙**임을 문서에 정정(`AGENTS.md` 3.1, `ARCHITECTURE.md` 3.1).
- [x] \"CEO 승인 전 `main` 병합·운영 배포 금지\" 원칙은 그대로 유지하고, PR 본문에 검수·승인 기록을 남기는 방식으로 절차를 증명하도록 명시.
- [x] CEO 완료 설정 4건을 문서에 반영(`ARCHITECTURE.md` 3.4절 표, 이 문서 아래 절).
- [x] 세부 설정값은 AI 토큰으로 조회 불가(403) → 확인된 부분(`protected: true`, 상태 체크 off)과 미확인 부분을 구분해 기록.

### TASK 03 — 기존 데이터 병합 규칙 개선

- [x] \"완료(true) 우선\" 일괄 규칙 폐기. `done` 차이는 **항목별 상태 변경 시각(`done_changed_at`)** 이 있는 쪽을 최신으로 보고, 없거나 같으면 사용자 선택으로 넘긴다.
- [x] 완료 → 미완료로 되돌린 경우를 정상 상태 변경으로 취급(이력이 있으면 그 이력을 신뢰).
- [x] 상태 이력이 불명확·충돌이면 **충돌 해결 UI**(양쪽 값·시각·기기 표시, 항목별 선택, 일괄 선택)로 사용자가 결정.
- [x] 중복 제거(정규화 키), 이관 전 JSON 백업, 검증, 롤백 절차 유지.
- [x] 병합 판정 근거가 없는 항목은 자동 결정하지 않고 `needs_user`로 남긴다(누락 방지).

### TASK 04 — Bella API 인증 및 권한 관리

- [x] 토큰 만료(90일)·교체(30일 전 새 토큰 병행 → 구 토큰 폐기)·폐기(즉시)·유출 사고 대응(1시간 내 폐기→로그 대조→재발급) 절차 문서화.
- [x] 최소 권한 유지: `service_role` 미부여, 화이트리스트 action, owner 고정, 승인·삭제·설정 변경 불가.
- [x] 관리자 키·인증 시크릿은 Edge Function 시크릿에만, 공개 저장소·로그·대화 기록 금지.
- [x] 승인되지 않은 업무 실행·권한 범위 초과 방지: action별 허용 필드, 대상 ID 검증, 레이트리밋, `request_id` 중복 차단, scope 변경은 CEO 승인 항목으로 명시.

### TASK 05 — 감사 로그 무결성 강화

- [x] `activity_logs`에 대한 클라이언트 `insert`/`update`/`delete` 권한을 **모두 회수**(`revoke insert`), RLS에도 쓰기 정책을 만들지 않음 → PostgREST 직접 쓰기 불가.
- [x] 주요 감사 로그는 `security definer` RPC(승인·선점·실행·이관) 내부에서만 생성. RPC는 `auth.uid()`/토큰 주체를 검증한 뒤 기록.
- [x] 실행·승인·실패·재시도 추적: `request_id`로 한 실행의 기록 묶음, `idempotency_key`로 중복 기록 방지, 상태 전이 전후 값을 `before`/`after`로 기록.
- [x] 로그 무결성 보조: `activity_logs`는 append-only, 삭제는 CEO 승인 후 운영자 SQL로만. (선택) 해시 체인 컬럼 설계는 V1.2 구현 시 적용 여부 결정.

### TASK 06 — 데이터베이스 권한 및 동시성 검증

- [x] 두 경로를 모두 검토: (1) RPC 경로, (2) PostgREST 테이블 직접 `insert/update/delete` 경로.
- [x] 직접 수정 경로 차단: 보호 테이블의 `update` 권한 회수 또는 보호 컬럼 컬럼 단위 권한 제한 + `before update` 트리거로 `version` 증가·상태 전이 가드 강제.
- [x] `version` 낙관적 잠금 우회 방지: 직접 `update`에서도 `version = old.version + 1`을 트리거가 강제하고, 클라이언트가 보낸 `version`이 다르면 예외.
- [x] 멱등성·상태 전이를 직접 경로에서도 유지(트리거 + 제약 + RLS).
- [x] V1.2 테스트 계획에 정상 흐름 + 비인가·우회 시도 항목 추가(`docs/SUPABASE_DESIGN.md` 12.2절).

### TASK 07 — 개발 버전 브라우저 테스트

- [x] 브라우저 런타임 확보: Playwright Chromium headless shell(159.0.8154.6) + 필요한 공유 라이브러리를 임시 디렉토리에 준비(시스템 변경·비용 없음).
- [x] 로컬 HTTP 서버로 `dev`의 `index.html` 서빙 후 실제 렌더: 데스크톱 1440×900, 모바일 390×844(iPhone UA·DPR 3·touch).
- [x] 5개 탭, 파트 카드·일러스트 핀 7개, 일러스트 렌더(1600×1000), 체크리스트 추가·완료·삭제·기한 파싱, 메모 저장·새로고침 유지, GPT/피클/합동 브리프 클립보드 복사, JSON 내보내기·불러오기·초기화, 콘솔·JS 오류 0, 모바일 가로 스크롤 0 — **52/52 통과**.
- [x] 스크린샷 13장 보관: `work/b-office-v1.1-shots/`(리포지터리 외부).
- [x] 운영 버전 확인·소스 해시 비교만으로 렌더링 테스트를 대체하지 않는다는 원칙을 `ARCHITECTURE.md` 6절에 반영.

### TASK 08 — 과거 커밋 이메일 노출

- [x] GitHub 지원팀 캐시·오브젝트 퍼지 요청 절차(`https://support.github.com/request`)와 **전송용 영문 문구**를 `ARCHITECTURE.md` 3.2절에 작성.
- [x] 대상 SHA 재확인: `60a1c841…`, `1f753c60…` 모두 API·`.patch` 200(옛 주소 포함) → dangling 객체로 잔존.
- [x] 저장소 삭제·재생성·강제 push·추가 이력 재작성은 하지 않음(CEO 승인 항목으로만 남김).
- ⚠️ 실제 퍼지 요청 전송은 **CEO 명의 작업**이라 대신 하지 않았다.

---

## V1.2 — 설계 보완 (✅ 반영, CTO 검수 대기)

CTO & CSO 지시서 5절(TASK 01~06)을 `docs/SUPABASE_DESIGN.md`에 반영했다. `dev`에만 있고 운영에는 반영되지 않는다.

| # | 보완 항목 | 상태 | 반영 위치 | 핵심 변경 |
|---|---|---|---|---|
| TASK 01 | 데이터 모델 일관성 | 🟡 | 5.1·5.2·5.2.1·6.4·12.2 | `task_status` enum 단일화(`todo`/`doing` 제거), `done_changed_at`, 완료 시각·전이 단일 트리거, 키 생략/명시적 NULL 구분 |
| TASK 02 | RPC·감사 로그 일원화 | 🟡 | 6.3·7.1 | 중복 `update_task`(6.3·7.1) 삭제 → 7.1 한 곳. 소유자 검증·입력 검증·낙관적 잠금·`version` 트리거 단일 증가·같은 트랜잭션 로그 |
| TASK 03 | 인증·권한 검증 | 🟡 | 3.3·6.5·8.3·9.2 | 모든 definer 함수에 `assert_human_owner()`/`assert_pickle_caller()`, `search_path=''`·스키마 명시, 기본 EXECUTE 회수, 사람/벨라 경로 분리, `service_role` 비노출 |
| TASK 04 | 기존 데이터 완전 보존 | 🟡 | 11.1·11.2·11.3 | `localStorage` 전 필드 매핑표(7개 메모·링크·모션·상태·기한), 자동 중복 제거 제한, 한쪽 기기만 있는 항목은 충돌 검토 |
| TASK 05 | 마이그레이션·롤백 | 🟡 | 11.4·11.5·11.6·12.1 | 원본 백업 불변(해시), 가상 데이터, 건수/내용/해시 검증, 재실행 멱등, `on conflict` 추론 호환성, 롤백 시 이관 후 수정분 보존, 실패 주입 F1~F7 |
| TASK 06 | Bella 실행 설계(V1.4) | 🟡 | 8.3·8.5~8.7 | `claim_result`로 신규 선점/기존 상태 구분, DB 기록 실패·타임아웃·상태 불명·외부 대조, DB 선점과 외부 멱등키 분리 |
| — | 무료 플랜 확인·CEO 설정 | 🟡 | 16절 | 무료 조건 9항목 확인(2026-11-28), CEO 1회 설정 8단계(카드 등록 없음, 0원) |

**이번에 실제로 검증한 것 / 못 한 것**

- ✅ 문서의 SQL 코드 블록 90개 문장·plpgsql 본문을 PostgreSQL 파서(pglast, PG18 문법)로 **문법 검사** — 오류 0.
- ❌ **실행·의미 검증은 못 했다**: Supabase 프로젝트가 없어 RLS·`on conflict` 추론·트리거 동작을 실제 DB에서 확인하지 않았다(12.1 F7, 16.2 6단계 이후).
- ❌ 실제 데이터 이전·프로젝트 생성·유료 서비스 없음.

---

## V1.2 — Pre-SQL 준비 (🟡 완료, Cel CTO 검수 대기, 2026-11-29)

CEO가 `b-office-staging`(`https://adqnpldmoqmzrvzjcwxl.supabase.co`, Northeast Asia/Seoul)을 만들고 Cel CTO가 "SQL 실행 전 검수"를 지시한 데 따른 **실행 준비 단계**다. `dev`에만 있고, **스테이징에 SQL을 실행하지 않았다**.

| # | 산출물 | 상태 | 내용 |
|---|---|---|---|
| 1 | `supabase/01_schema.sql` | 🟡 | 7개 테이블·`task_status` enum·부분 고유 인덱스·`task_guard` 단일 트리거·RLS 25정책·권한 회수(A안)·기본 EXECUTE 회수·소유자/설정 시드·적용 자기점검 |
| 2 | `supabase/02_rpc.sql` | 🟡 | 사람용 8(`restore_task` 포함) + V1.4용 3(**EXECUTE 권한 0, 비활성**). 전부 `security definer` + `search_path=''` + 호출자 검증 + 같은 트랜잭션 감사 로그 |
| 3 | `supabase/03_verify_security_and_concurrency.sql` | 🟡 | S(구조·권한 20) + B(동작·이관·멱등 26) + C(RLS 실제 6) + Z(롤백 후 불변 증명 1) = **53개 검사**. 검증 본문 전체가 **단일 트랜잭션이고 항상 롤백**된다(TASK C) — 정리 단계 없음 |
| 4 | `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` | 🟡 | 12행 매핑표, 이관 계약, 합성 세트 3종, 드라이런·검증(V1~V15)·롤백·실패 주입(F1~F9), 12.2 대응표, **파일별 실행·복구(11절)**, **스테이징 인증 분리(12절)**, **HTTP(13절)·동시성(14절) 계획** |
| 5 | 검수 번들 | 🟡 | `documents/b-office-v1.2-pre-sql-review-bundle.zip` + 보고서 `documents/b-office-v1.2-pre-sql-report.md` |

**개정 2차 (2026-11-29, CTO 재검수 지적 TASK 01~05 반영)**

| # | 지적 | 수정 |
|---|---|---|
| TASK 01 | PostgreSQL 실제 실행 호환성 | `pg_catalog.nullif(...)` → `NULLIF(...)`(5곳), `min(uuid)` 제거 → `ORDER BY created_at, user_id LIMIT 1`, **`private.log_event` 를 `public.activity_logs`·인덱스 뒤(6-9절)로 이동**(생성 순서), `polcmd` 비교 `::text` 캐스팅 |
| TASK 02 | 이관 시 사용자 변경 보호 | `tasks.user_edited`·`settings.user_edited`(+`user_modified_at`) 도입. `update_task`·`delete_task`·`restore_task`·`upsert_setting` 이 세운다. 삭제된 항목 **되살리지 않음**(`skipped_deleted`, 복원은 `restore_task` 로만), 무변경 UPDATE 생략(`unchanged`), `part_id` 변경 반영·보고, `private.migration_batches(batch_id, payload_hash)` 로 **같은 배치 다른 내용 거부** |
| TASK 03 | 검증 스크립트 안전성 | 실행별 `run_id`(uuid) 도입, **광범위 DELETE 제거**(`action='migration.import'`·`like 'verify-%'`), 정리 후 **사전/사후 해시 비교(Z01·Z02)**, SQL Editor 트랜잭션 동작 문서화 |
| TASK 04 | 인증·소유자 등록 | `auth.users` 1행 자동 등록 **제거** → 10절 `c_owner` UUID **명시 입력**(형식·존재·불일치 시 전체 롤백), private 접근을 `is_owner()` 하나로 제한하고 S16·S17·C06 으로 검사 |
| TASK 05 | 자기점검·테스트 정확성 | 자기점검을 **B. Office 객체 이름 기준**으로 한정(정책 25개를 이름·명령·역할·정책식까지), `SKIP` 을 PASS 로 쓰지 않음(요약 문구), **V1.4 RPC 3개 `REVOKE ALL`**(service_role 포함) + S10 검사, HTTP·동시성·이관 후 수정/삭제/재실행 테스트 계획 추가 |

**개정 3차 (2026-11-29, Cel CTO 2차 리뷰 `dev @ 5814368` — TASK A~E + Section 9)**

| # | 지적 | 수정 |
|---|---|---|
| TASK A | 동시 이관 시 배치 선점 | `import_local_backup` 이 **도메인 쓰기 전에** ① `pg_advisory_xact_lock(owner:batch)` ② `insert into private.migration_batches … on conflict do nothing` 으로 장부를 선점한다(1행=선점, 0행=이미 끝난 배치). hash 비교를 쓰기 전에 끝내고(`P0001 batch_payload_mismatch`, 부분 쓰기 0), 재실행은 `replay_count`+1·tasks/settings 쓰기 0·`replayed=true`. 동시성은 `supabase/tools/verify_import_concurrency.sh`(psql 2세션)로 확인 |
| TASK B | 무변경 이관·metadata 처리 | 내용 비교에서 `migration_batch`·`first_migration_batch` **제외**(업무 필드 + payload metadata + `due_raw`·`original_title`·`done_source`·`schema_version` 만). 새 `batch_id` + 같은 내용 = UPDATE 0·`version` 증가 0. 최초 출처는 `first_migration_batch`·`source` 로 보존, 이력 정본은 `migration_batches`+`activity_logs` |
| TASK C | 검증 스크립트 실행 안전성 | `03` 본문 전체를 하나의 plpgsql 블록(단일 트랜잭션)으로 묶고 **sentinel 예외로 항상 롤백**. 정리(cleanup) 단계 제거. 롤백 **뒤에** tasks·settings·approvals·activity_logs 의 행 수·내용·version 해시를 실행 전 스냅샷과 비교하는 Z01 추가. SQL Editor 가 마지막 결과 집합만 보여 주는 제약 때문에 최상위 `ROLLBACK;` 대신 예외 롤백을 쓰고 그 이유를 파일 머리말에 적었다 |
| TASK D | 소유자 UUID·실행 SQL 관리 | `01_schema.sql` 10절 자리표시자를 `<CEO_TEST_USER_UUID>` 로 통일(dev 에 실제 UUID 커밋 금지) + 미교체·형식오류·`auth.users` 부재 시 안전 중단, 이메일 미확인 경고 NOTICE. 실행 순서·자리표시자 교체·성공 기준·실패 복구를 `docs/CEO_STAGING_SQL_GUIDE.md` 로 분리 |
| TASK E | 향후 클라우드 조회·보존 | `docs/SUPABASE_DESIGN.md` 11.8 — Data API 1,000행 한도 → 페이지네이션/keyset, 부분 응답으로 "전체 동기화 완료" 금지, 네트워크 실패 시 로컬 보존, 오프라인 충돌은 `version` 판정, 새 테이블/RPC 권한 명시 부여(+12.2 F8 확인) |

**검증 결과(이번 단계에서 실제로 한 것)**

| 항목 | 방법 | 결과 |
|---|---|---|
| 구문 | libpg_query(PG18.6 문법, pglast 8.9)로 3개 파일 **최상위 241문장 + plpgsql 본문 26개(본문 내 SQL 363개) + SQL 함수 본문 5개** 검사 | ✅ 오류 0 |
| 컬럼 | INSERT/UPDATE 문장의 컬럼명을 테이블 정의와 대조(음성 시험 포함) | ✅ 불일치 0 |
| 생성 순서 | 참조 객체가 먼저 정의됐는지 검사(`log_event` 를 앞으로 옮긴 사본으로 검출 확인) | ✅ 위반 0 |
| `ON CONFLICT` 추론 | **6곳**(부분 인덱스·PK·UNIQUE)을 정의(컬럼·조건)와 대조 | ✅ 42P10 위험 0 |
| SQL 표기 | `pg_catalog.nullif` 등 특수 구문 한정 0건, `min(uuid)`/`max(uuid)` 0건 | ✅ |
| 상태값 | `todo`/`doing` 미사용, enum 5값 | ✅ |
| definer 규율 | 11개 RPC 모두 `security definer` + `search_path` 고정, V1.4 3개는 실행 권한 0 | ✅ |
| **실행·의미 검증** | RLS 실제 차단·트리거·`SET ROLE`·`auth.uid()` | ❌ **미실시**(실행 가능한 로컬 PG 서버 없음 + 스테이징 실행 금지) → 스테이징에서 `03`으로 확인 |

- `private` 스키마 USAGE를 `authenticated`에 부여했다(설계 3.3의 "미부여"에서 변경). 이유: RLS 정책이 `private.is_owner()`를 호출하는데, PostgreSQL은 스키마 USAGE 없이 그 스키마 함수를 호출할 수 없다. 테이블·함수 권한은 그대로 회수 상태다.

## V1.2 — 후속 개발 (TASK 01~05, 2026-11-29, `dev` 전용)

Cel CTO 후속 개발 지시서(2026-11-29)에 따라 스테이징 DB 구축 완료 이후 단계를 진행한다. `main` 병합·운영 배포·실제 데이터 이전은 없다.

| # | 작업 | 상태 | 결과 |
|---|---|---|---|
| TASK 01 | GitHub `dev` 소스 동기화 | 🟡 | ✅ Cel CTO 핫픽스 반영(`d5835e7`): `01` 정규화 2곳 `regexp_replace`, `03` S18 2곳 + S14 `defaclobjtype::text`, `02` 변경 없음. 정적 검사기 `replace_arity`·`char_concat` + 음성 시험 **3/3 PASS**, `static-check.json` ERROR 0 / WARN 1. 스테이징 재실행 요청 없음 |
| TASK 02 | 실제 HTTP 보안 검증 | 🟡 | ✅ 익명·키 기반 **14 PASS / 0 FAIL / 3 SKIP** (실제 `https://adqnpldmoqmzrvzjcwxl.supabase.co`): 키 없이 401 5건, 가입 차단 422, 익명 로그인 OFF, key-only 조회 401, OpenAPI 비노출, `private` 404/406, **exposed schemas = public 단독**. ⚠️ 소유자 로그인 항목(C)은 비밀번호 미요청 → `http_security_check.html` 로 남김 |
| TASK 03 | 독립 세션 동시성 검증 | 🟡 | psql 2세션 스크립트 보완(비밀번호 프롬프트·동일/상이 payload·재시도·감사 로그) + RPC 드라이버 신설. 테스트 대역 **13/13 PASS**. ❌ **실 스테이징 미실행**(DB 비번·JWT 필요) — 통과로 주장하지 않음 |
| TASK 04 | V1.2 프런트엔드 구현 | 🟡 | ✅ 로그인·세션·로그아웃, 미로그인 데이터 비노출, 7파트 RPC 동기화, 메모·설정, 1,000행 페이지네이션, 저장 상태 6종, 오프라인 큐, version 충돌 모달. Playwright **50/50 PASS**(데스크톱·모바일, 기존 기능 회귀 포함). ❌ 실 스테이징 로그인 후 동기화는 미검증 |
| TASK 05 | 데이터 이관 드라이런 | 🟡 | ✅ 합성 JSON(실데이터 0건) **23/23 PASS**: 필드 매핑·중복 검출·재이관 unchanged·batch replay·편집 보호·삭제 복원 방지·400 원자성·40001 충돌. 백엔드는 테스트 대역(실 plpgsql 실행 아님) |
| TASK 09 | 검수 자료·번들 | 🟡 | `documents/b-office-v1.2-implementation-report.md` + `b-office-v1.2-review-bundle.zip` + `MANIFEST.sha256` |

**미검증으로 남긴 것 (통과로 쓰지 않는다)**

- 소유자 로그인 후 실제 스테이징 C1~C7(조회·직접 쓰기 거부·V1.4 RPC 차단·허용 RPC) — 비밀번호 미요청
- 실제 스테이징 독립 세션 동시성(psql 2세션 또는 RPC 드라이버)
- 실제 plpgsql `import_local_backup` 으로의 합성 이관 — `03` B계열/스테이징에서 확인
- iPhone Safari 실기, 실사용자 데이터 이관(금지 범위)

## CEO 완료 설정 및 확인 결과

| # | 항목 | CEO 완료 | AI 확인 |
|---|---|---|---|
| 1 | `main` 브랜치 보호 규칙 등록 | ✅ | **부분 확인**: `protected: true`, `protection.enabled: true`, `required_status_checks.enforcement_level: "off"`. 세부 7개 값은 API 403으로 미확인 |
| 2 | GitHub 이메일 비공개 | ✅ | **미확인**(계정 설정 API 권한 없음). 간접 증거: 이후 커밋 전부 noreply |
| 3 | 개인 이메일 노출 command line push 차단 | ✅ | **미확인**(동일). 로컬 `git config user.email`은 noreply 고정 |
| 4 | 기존 데이터 JSON 백업 | ✅ | CEO 보고 기준. V1.2 이관 전 기기별 백업 재확인 필요 |

- 세부값 확인 방법: GitHub 웹 → Settings → Branches → `main` 규칙에서 7개 항목 대조(또는 스크린샷 전달).
- 요청 설정값: PR 필수 ON · 승인 OFF · 상태 체크 OFF · Lock branch OFF · bypass 금지 ON · force push OFF · deletions OFF

---

## 검증 결과 (V1.1 보완)

| 항목 | 방법 | 결과 |
|---|---|---|
| JS 문법 | `<script>` 블록 추출 → esprima 파싱 | ✅ 오류 0 |
| 렌더링(데스크톱) | 로컬 HTTP + Playwright Chromium 1440×900 | ✅ 52개 중 데스크톱 전 항목 통과 |
| 렌더링(모바일) | 동일, 390×844 iPhone UA·DPR 3·touch | ✅ 탭·카드·모달·가로 스크롤 0 |
| 기능 | 체크리스트·메모·브리프·JSON 백업 실제 조작 | ✅ 추가/완료/삭제/기한 파싱/저장·복원 |
| 콘솔·JS 오류 | `console.error`·`pageerror` 수집 | ✅ 0건 |
| 코드 보존 | `index.html` 변경은 meta 1줄(1차) + `robots.txt` 삭제(보완) | ✅ CSS·JS·일러스트·7파트 데이터 불변 |
| 개인정보·시크릿 | 추적 파일·전 이력 patch·커밋 메시지 검사 | ✅ 실제 노출 0건 |
| 커밋 신원 | `git log` author/committer | ✅ 전부 noreply |
| `main` 불변 | 로컬 ref + `git ls-remote` + `gh api branches` | ✅ `fc4d784` |
| 브랜치 보호 | `gh api .../protection`, branches API | ⚠️ 부분 확인(403) |

---

## V1.2 백로그 — 로그인 및 클라우드 동기화

설계 보완은 완료(위 절). 아래는 실제 구현 순서다.

| # | 작업 | 상태 | 선행 조건 |
|---|---|---|---|
| 0 | V1.1.0 운영 배포·검증 | ✅ | — |
| 1 | Supabase 프로젝트 생성·무료 플랜 확인 | ✅ | CEO 완료 — `b-office-staging`(Seoul, Free, Healthy) |
| 2 | 대표 계정 1개 생성, 공개 가입 차단, 리디렉션 URL 제한 | 🟡 | 프로젝트 생성됨 / **Auth Email ON·가입 OFF·URL·소유자 추가는 CEO 남은 설정** |
| 3 | `private.app_owners` 허용목록 + `is_owner()` | 🟡 | `01_schema.sql` 10절에 작성 — **자동 등록 없이 대표 UUID 를 사람이 입력**(TASK 04). 실행은 검수 후 |
| 4 | 7개 테이블 스키마 적용(`projects`→`tasks`→…→`activity_logs`) | 🟡 | `01_schema.sql` 작성 완료. **스테이징 실행 대기**(Cel CTO 검수) |
| 5 | RLS·권한 적용, `anon` 접근 0건·직접 쓰기 차단 검증 | 🟡 | `01`(RLS·권한) + `03`(S01~S19·C01~C06) 작성. 실행 대기 |
| 6 | 로그인 UI(최소) + 읽기 동기화 | ⬜ | 5 실행 후 |
| 7 | 쓰기 동기화 + `version` 낙관적 잠금 RPC + 직접 경로 가드 | 🟡 | `02_rpc.sql` 작성 완료(사람용 8개 + V1.4용 3개 **비활성**). 실행 대기 |
| 8 | 충돌 UI(양쪽 값·시각·선택) — 이관 충돌에도 재사용 | ⬜ | 7 |
| 9 | `localStorage` 비교·병합 도구(로컬 스크립트) | ⬜ | 6 |
| 10 | 스테이징 드라이런 2회 + 실패 주입 + **우회 시도 테스트**(`docs/SUPABASE_DESIGN.md` 12.2절) | 🟡 | 절차·합성 세트·검사 스크립트·HTTP/동시성 계획 작성(`docs/V1.2_MIGRATION_AND_TEST_PLAN.md` 4~14절). 실행 대기 |
| 11 | 본 이관 + 검증 리포트 + 롤백 리허설 | ⬜ | 10, CEO 승인 |
| 12 | 오프라인 캐시 전환, 2주 관찰 | ⬜ | 11 |

## V1.3 / V1.4 / V2.0 백로그

- V1.3: 결재함 UI, 보고 열람·검색, 지식 검색, 감사 로그 화면
  - 클라우드 조회·데이터 보존 규칙(TASK E, 설계 11.8): Data API 1,000행 한도 → 페이지네이션/keyset, 부분 응답으로 "전체 동기화 완료" 금지, 네트워크 실패 시 로컬 보존, 오프라인 충돌 `version` 판정, 새 객체 권한 명시 — 동기화 코드를 쓸 때 이 5개를 먼저 만족시킨다
- V1.4: Bella 연동 API(Edge Function), 승인 작업 선점·실행·기록, 정기 브리핑 적재
- V2.0: 웹 내 AI 대화(유료 API, CEO 승인 후 필요성 판단)

---

## 위험·이슈 추적

| # | 이슈 | 영향 | 상태 | 대응 |
|---|---|---|---|---|
| R1 | 인증 없음 — URL을 아는 사람은 접근 가능 | 중 | 열림 | V1.2 인증·RLS |
| R2 | `noindex`는 보안 아님 | 낮 | 문서화 | 오해 방지 문구 유지 |
| R3 | dangling 커밋(`60a1c84…`, `1f753c6…`)에 옛 이메일 잔존 | 낮 | 열림 | 유지 또는 CEO 명의 지원팀 퍼지 |
| R4 | 기기별 데이터 불일치(아이폰/PC) | 중 | 열림 | V1.2 병합 이관(충돌 UI 포함) |
| R5 | 단일 파일 비대(587KB, 1,647줄) | 낮 | 관찰 | 필요 시 분할 검토(승인) |
| R6 | 브랜치 보호 세부값 AI 미확인 | 낮 | 열림 | CEO 화면 확인/스크린샷, 또는 앱 권한 확대 |
| R7 | 승인 절차가 기술적으로 강제되지 않음(승인 0명) | 중 | 문서화 | PR 본문 검수·승인 기록 + 절차 준수. 필요 시 검수 계정 도입 |
| R8 | 이 컨테이너의 Chromium 기본 실행 불가(공유 라이브러리) | 낮 | 해결·기록 | 임시 라이브러리 준비 절차 문서화(`ARCHITECTURE.md` 6절) |
