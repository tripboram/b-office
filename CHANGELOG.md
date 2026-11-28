# CHANGELOG

이 저장소의 주요 변경 이력을 기록한다. 형식은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/)를 따르고,
버전은 `MAJOR.MINOR.PATCH`를 쓴다. 개발 중 버전은 `-dev` 접미사를 붙인다.

구성: **CEO**(대표) · **CHIEF & COO** Bella(벨라) · **CTO & CSO** Celeste(셀레스테, Cel)

## [Unreleased]

### Added (2026-11-29, V1.2 Pre-SQL 준비 — `dev` 전용, 스테이징 미실행)
- `supabase/01_schema.sql` — 실행 가능한 스키마 1차 적용본. 7개 테이블, `public.task_status` enum(5값, `todo`/`doing` 없음), 부분 고유 인덱스 5개 + `projects` 부분 인덱스, `task_guard` 단일 트리거(version·완료 시각·전이표)·`*_touch`·결재 전이 가드, RLS 25정책(`anon` 정책 없음), 도메인 테이블 **읽기 전용(A안)**, `activity_logs` 쓰기 전면 차단, `private` 헬퍼(`is_owner`·`owner_id`·`assert_human_owner`·`assert_pickle_caller`·`caller_role`·`patch_text`·`patch_date`·`log_event`), `ALTER DEFAULT PRIVILEGES ... REVOKE EXECUTE`, 소유자·설정 시드, 적용 자기점검.
- `supabase/02_rpc.sql` — RPC 10개. 사람용 7(`create_task`·`update_task`·`delete_task`·`upsert_setting`·`create_approval`·`decide_approval`·`import_local_backup`), 벨라용 3(`claim_approval`·`complete_approval`·`reconcile_stale_executions`). 전부 `security definer` + `set search_path = ''` + 첫 줄 호출자 검증 + 같은 트랜잭션 감사 로그 + 역할별 `grant execute`.
- `supabase/03_verify_security_and_concurrency.sql` — 스테이징 전용 검증 스크립트 41개 검사(S 구조·권한 15 / B 동작·멱등 21 / C RLS 실제 5). 합성 데이터만, 단일 트랜잭션, 자동 정리, FAIL/SKIP/PASS 요약 출력.
- `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` — 12행 `localStorage` 매핑표, 이관 JSON 계약, 합성 세트 3종, 드라이런(V1~V12), 롤백, 실패 주입(F1~F7), 12.2 대응표.

### Verified (2026-11-29)
- libpg_query(PG18 문법) 파서로 3개 파일 **254문장 + plpgsql 본문 66개** 검사 → 구문 오류 0.
- INSERT 72·UPDATE 10·DELETE 4문장의 컬럼 이름·개수를 테이블 정의와 대조 → 불일치 0.
- `ON CONFLICT` 추론 8곳을 부분 고유 인덱스·제약 정의(조건 포함)와 대조 → 42P10 위험 0.
- `todo`/`doing` 미사용, definer 함수 10개 `search_path` 고정, GRANT/REVOKE 대상 함수 존재 확인.

### Not verified (정직하게)
- **실행·의미 검증은 하지 않았다**: RLS 실제 차단, 트리거 동작, `SET ROLE`, `auth.uid()` 연동, Supabase 기본 권한 구성. 작업 환경에 PostgreSQL **서버**가 없고(클라이언트만) `b-office-staging` 실행은 Cel CTO 검수 전 금지다. `03` 스크립트로 스테이징에서 확인한다.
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
