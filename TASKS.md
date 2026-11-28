# TASKS — 개발 작업 현황

상태 범례: ✅ 완료 · 🟡 완료(검토 대기) · 🔄 진행 중 · ⬜ 대기 · ⛔ 보류

기준 브랜치: `dev` (V1.1) · 기준 태그: `v1.0.0`(`fc4d784`) · 최종 갱신: 2026-11-28

---

## V1.1 — 개발 환경 분리 및 보안

| # | 작업 | 상태 | 담당 | 결과 |
|---|---|---|---|---|
| TASK 01 | 개발 환경 분리 | 🟡 | 피클 | `dev` 생성·push, `v1.0.0` 태그 생성·push, 테스트·설정 안내 문서화 |
| TASK 02 | 협업 문서 생성 | 🟡 | 피클 | 5종 문서 작성 완료 |
| TASK 03 | 보안 개선 | 🟡 | 피클 | `noindex`·`robots.txt` 적용, PII 0건 재검증, 이력 잔여 위험 문서화 |
| TASK 04 | Supabase 사전 설계 | 🟡 | 피클 | 7개 테이블 설계·RLS·이관·롤백 문서화(실데이터 이전 없음) |
| — | 검증 | 🟡 | 피클 | JS 파싱 통과, `main` 불변, PII 0건. 렌더링은 로컬 브라우저 런타임 부재로 대체 검증 |

모든 항목은 CTO 리뷰와 대표 승인 전이다. 승인 전 `main` 병합·배포는 하지 않는다.

### TASK 01 — 개발 환경 분리

- [x] `main`이 `fc4d784`임을 로컬·원격에서 확인
- [x] 기준 태그 `v1.0.0` 생성(주석 태그) 및 `origin`에 push — 권한 문제 없이 성공
- [x] `main`(`fc4d784`)에서 `dev` 생성, `origin/dev`로 push, 업스트림 설정
- [x] `dev`는 운영 Pages에 배포되지 않음(Pages는 `main` 루트 서빙)
- [x] 로컬 테스트 절차 문서화(`ARCHITECTURE.md` 6절)
- [x] 대표 수동 설정 항목 정리(`ARCHITECTURE.md` 3절 + 아래 "대표 설정" 절)

### TASK 02 — 협업 문서 생성

- [x] `AGENTS.md` — 역할·보존 원칙·브랜치 규칙·보안·커밋·검증·보고 양식
- [x] `ARCHITECTURE.md` — V1.0 구조, V1.1 브랜치·보안, V1.2+ Supabase 개요, 결정 기록
- [x] `CHANGELOG.md` — V1.0.0(최초 릴리스·커밋 이메일 정리), V1.1.0-dev
- [x] `ROADMAP.md` — V1.1~V2.0 확정 로드맵
- [x] `TASKS.md` — 이 문서

### TASK 03 — 보안 개선

- [x] `index.html` `<head>`에 `<meta name="robots" content="noindex, nofollow" />` 추가(1줄 삽입, 그 외 변경 없음)
- [x] `robots.txt` 추가(`User-agent: *` / `Disallow: /`)
- [x] `noindex`는 보안 통제가 아님을 `ARCHITECTURE.md` 3.2절·`AGENTS.md` 5절에 명시
- [x] 현재 파일·`main` 이력·`dev` 커밋의 개인정보·시크릿 0건 재검증
- [x] 재작성 전 dangling 커밋(`60a1c84…`) 잔여 위험·처리 선택지 문서화(`ARCHITECTURE.md` 3.2절)
- [x] 인증·접근 권한 설계, 개인정보와 소스코드 분리 원칙 문서화(`docs/SUPABASE_DESIGN.md` 3·4·10절)

### TASK 04 — Supabase 연동 사전 설계

- [x] `docs/SUPABASE_DESIGN.md` 작성 — 7개 테이블: `tasks`, `projects`, `approvals`, `reports`, `knowledge`, `activity_logs`, `settings`
- [x] 단일 소유자 Auth + RLS + 공개 가입 차단(매직링크·허용목록)
- [x] `service_role` 서버 격리, 클라이언트는 `URL`+`anon`만
- [x] 피클 최소 권한(화이트리스트 RPC, 승인·삭제 불가, 토큰 분리)
- [x] 아이폰/PC `localStorage` 비교·병합, 사전 백업, 중복 제거, 검증, 롤백 절차
- [x] 동시성 제어(`version`, `updated_at` 트리거, 충돌 처리)
- [x] 멱등성(`idempotency_key`, 상태 전이 가드, 원자적 선점) + `activity_logs` 감사 기록
- [x] 실제 사용자 데이터 이전 없음(설계만)

### 검증 결과 (V1.1)

| 항목 | 방법 | 결과 |
|---|---|---|
| JS 문법 | `<script>` 1블록(33,402자) 추출 후 esprima 파싱 | ✅ 오류 0 |
| HTML 구조 | `<head>` 이후 본문 해시 비교(`main` vs `dev`) | ✅ 동일(변경은 meta 1줄) |
| CSS | `<style>` 해시 비교 | ✅ 동일 |
| UI 렌더링 | 로컬 Playwright 시도 | ⚠️ 불가 — 실행 환경에 Chromium 런타임 라이브러리(libnspr4 등) 부재 |
| UI 렌더링 대체 | 운영 페이지 로드 확인(5개 탭·7개 파트·34개 항목·일러스트 표시) + JS/CSS/본문 해시 동일 | ✅ 동일 렌더링 보장(코드 동일) |
| 개인정보·시크릿 | 저장소 파일·전 이력 patch·커밋 메시지 패턴 검사 | ✅ 0건(오탐: 색상 hex, "시나리오"의 부분 문자열) |
| 커밋 신원 | `git log` author/committer | ✅ 전부 noreply 주소 |
| `main` 불변 | 로컬 ref + `git ls-remote` + `gh api branches` | ✅ `fc4d784` 유지 |

---

## 대표 설정 (GitHub 웹에서 직접)

아래는 AI 계정 권한으로는 바꿀 수 없어 대표가 직접 설정해야 한다. 상세 단계는 `documents/b-office-v1.1-report.md` 6절.

- [ ] `main` 브랜치 보호 규칙: 직접 push 금지, PR 필수(병합은 대표), force push·삭제 금지
- [ ] 계정 이메일 비공개: `Keep my email addresses private` + `Block command line pushes that expose my email`
- [ ] (선택) `dev` 프리뷰 호스팅 또는 Pages 미리보기 검토
- [ ] (선택) dangling 커밋 캐시 퍼지: GitHub 지원팀 요청 여부 결정

---

## V1.2 백로그 — 로그인 및 클라우드 동기화

| # | 작업 | 상태 | 선행 조건 |
|---|---|---|---|
| 1 | Supabase 프로젝트 생성·요금제 확인 | ⬜ | 대표 승인 |
| 2 | 대표 계정 1개 생성, 공개 가입 차단, 리디렉션 URL 제한 | ⬜ | 1 |
| 3 | `private.app_owners` 허용목록 + `is_owner()` | ⬜ | 2 |
| 4 | 7개 테이블 스키마 적용(`projects`→`tasks`→…→`activity_logs`) | ⬜ | 2 |
| 5 | RLS 정책 적용, `anon` 접근 0건 검증 | ⬜ | 4 |
| 6 | 로그인 UI(최소) + 읽기 동기화 | ⬜ | 5 |
| 7 | 쓰기 동기화 + `version` 낙관적 잠금 RPC | ⬜ | 6 |
| 8 | 충돌 UI(양쪽 값 비교·선택) | ⬜ | 7 |
| 9 | `localStorage` 비교·병합 도구(로컬 스크립트) | ⬜ | 6 |
| 10 | 스테이징 드라이런 2회 + 실패 주입 테스트 | ⬜ | 9 |
| 11 | 본 이관 + 검증 리포트 + 롤백 리허설 | ⬜ | 10, 대표 승인 |
| 12 | 오프라인 캐시 전환, 2주 관찰 | ⬜ | 11 |

## V1.3 / V1.4 / V2.0 백로그

- V1.3: 결재함 UI, 보고 열람·검색, 지식 검색, 감사 로그 화면
- V1.4: 피클 API(Edge Function), 승인 작업 선점·실행·기록, 정기 브리핑 적재
- V2.0: 웹 내 AI 대화(유료 API, 대표 승인 후 필요성 판단)

---

## 위험·이슈 추적

| # | 이슈 | 영향 | 상태 | 대응 |
|---|---|---|---|---|
| R1 | 인증 없음 — URL을 아는 사람은 접근 가능 | 중 | 열림 | V1.2 인증·RLS |
| R2 | `noindex`는 보안 아님 | 낮 | 문서화 | 오해 방지 문구 유지 |
| R3 | dangling 커밋(`60a1c84…`)에 옛 이메일 잔존 | 낮 | 열림 | 유지 또는 지원팀 퍼지 |
| R4 | 기기별 데이터 불일치(아이폰/PC) | 중 | 열림 | V1.2 병합 이관 |
| R5 | 단일 파일 비대(587KB, 1,647줄) | 낮 | 관찰 | 필요 시 분할 검토(승인) |
| R6 | 로컬 렌더 검증 환경 부재(브라우저 런타임) | 낮 | 열림 | 해시 동등성으로 대체, 배포 후 확인 |
