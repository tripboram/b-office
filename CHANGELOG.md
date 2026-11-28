# CHANGELOG

이 저장소의 주요 변경 이력을 기록한다. 형식은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/)를 따르고,
버전은 `MAJOR.MINOR.PATCH`를 쓴다. 개발 중 버전은 `-dev` 접미사를 붙인다.

## [Unreleased]

(없음 — 다음 작업은 V1.2 설계·구현 시 추가)

## [1.1.0-dev] — 2026-11-28

V1.1 범위: 개발 환경 분리 · 협업 문서 · 보안 개선 · Supabase 사전 설계.
`dev` 브랜치에서만 작업했고 `main` 병합·운영 배포는 하지 않았다.

### Added
- **개발 환경 분리**: `dev` 브랜치를 `main`(`fc4d784`)에서 생성, 원격에 push. `v1.0.0` 기준 태그 생성·push.
- **협업 문서 5종**: `AGENTS.md`(AI 협업 규칙), `ARCHITECTURE.md`(구조·보안·V1.2 개요), `CHANGELOG.md`(이 문서), `ROADMAP.md`(확정 로드맵), `TASKS.md`(작업 현황·백로그).
- **보안**: `index.html` `<head>`에 `<meta name="robots" content="noindex, nofollow" />` 추가, `robots.txt`(`User-agent: *` / `Disallow: /`) 추가.
- **Supabase 사전 설계**: `docs/SUPABASE_DESIGN.md` — 7개 테이블 스키마·RLS·키 분리·동시성·멱등성·기존 localStorage 이관·롤백 절차.
- **문서화**: 재작성 전 dangling 커밋(`60a1c84…`) 잔여 위험과 처리 선택지를 `ARCHITECTURE.md` 3.2절에 기록.

### Changed
- 저장소 루트가 코드 2개 + 문서 6개 구조로 확장됨(앱 동작·디자인·기존 기능 변경 없음).

### Security
- 현재 파일·`main` 이력·`dev` 커밋에 개인정보·시크릿 0건 재확인(문서·스크립트로 검사).
- `noindex`·`robots.txt`는 보안 통제가 아님을 `AGENTS.md`·`ARCHITECTURE.md`에 명시.

### Not changed (의도적)
- 오피스 일러스트·캐릭터·색상·레이아웃, 5개 탭, 7개 파트, 체크리스트·메모·브리프·JSON 백업 기능: 변경 없음.
- `localStorage` 데이터 구조(`b-office-v1`, `version: 1`): 변경 없음. 기존 저장 데이터와 호환.

### Known issues
- `noindex`는 검색 노출만 줄인다. 인증이 없으므로 URL을 아는 사람은 여전히 접근 가능(V1.2에서 해결).
- 재작성 전 커밋 SHA를 직접 조회하면 GitHub 캐시에 옛 커밋 이메일이 남아 있다(도달 불가 dangling 객체).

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
