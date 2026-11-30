# ARCHITECTURE.md — B. Office 시스템 구조

- 문서 기준: **V1.1 + V1.2 준비(Pre-SQL)** (`dev` 브랜치)
- 최종 갱신: 2026-11-29
- 관련 문서: `AGENTS.md`, `ROADMAP.md`, `TASKS.md`, `docs/SUPABASE_DESIGN.md`, `docs/V1.2_MIGRATION_AND_TEST_PLAN.md`, `supabase/*.sql`
- 구성: **CEO**(대표) · **CHIEF & COO** Bella(벨라) · **CTO & CSO** Celeste(셀레스테, 약칭 Cel·셀)

---

## 1. 개요

B. Office는 7개 파트(총괄 비서실·사업·브랜드·콘텐츠·재무·생활·자동화)의 업무 현황을 한 화면에서 보고,
체크리스트·메모를 관리하며, ChatGPT용 브리프와 실행 담당(피클)용 브리프를 복사해 쓰는 **정적 단일 페이지 도구**다.

| 항목 | 값 |
|---|---|
| 형태 | 단일 HTML 파일 (HTML + CSS + Vanilla JS), 프레임워크·빌드 없음 |
| 호스팅 | GitHub Pages (`main` 브랜치 루트 `/`) |
| 운영 URL | `https://tripboram.github.io/b-office/` |
| 데이터 저장 | 브라우저 `localStorage` (`b-office-v1`) — 서버 없음 |
| 인증 | 없음 (URL을 아는 사람은 접근 가능) |
| 저장소 | 공개(Public) |

**설계상 중요한 성질**: 지금은 "정적 파일 + 브라우저 로컬 저장" 구조이므로, 서버 측 비밀 보관·사용자 인증·기기 간 동기화가 불가능하다. 이 세 가지는 V1.2 이후 Supabase 도입으로 해결한다(4절).

---

## 2. V1.0 — 현재 구조

### 2.1 파일 구성

| 파일 | 역할 |
|---|---|
| `index.html` | 전체 앱. `<style>`(CSS), 마크업, `<script>`(JS) 포함. 오피스 일러스트는 base64 데이터 URI로 내장. `<head>`에 `noindex, nofollow` 메타 포함 |
| `README.md` | 프로젝트 요약과 운영 URL |
| `AGENTS.md` 외 문서 | 협업·구조·이력 문서 (V1.1 추가, 앱 동작에 영향 없음) |

> V1.1 초기에는 `robots.txt`(`Disallow: /`)도 두었지만, GitHub Pages 프로젝트 경로에서 효력이 없고 `noindex` 확인을 오히려 막을 수 있어 **제거했다**(3.2절).

앱 로직은 `index.html` 한 파일 안에 있고, 대략 다음 순서로 구성된다.

```
<head>   메타, 파비콘(SVG data URI), Pretendard CDN 스타일시트
<style>  디자인 토큰(:root 변수) → 레이아웃 → 컴포넌트 → 반응형
<body>   상단바 → 탭 → 각 패널(오피스/회의실/작업실/현황/메모) → 파트 모달
<script> 상수(PARTS, TEMPLATES, STYLE_LINES) → 상태 저장 → 렌더 → 이벤트 → 초기화
```

### 2.2 화면 구조

| 탭 | 내용 |
|---|---|
| 오피스 | 7개 파트 카드(진행률·미완료 수), 일러스트 모션 토글, 전체 진행률 |
| 회의실 | 복수 파트 선택 → 합동 브리프 생성·복사 |
| 작업실 | 외부 작업 링크(ChatGPT 등) 저장·열기, 프롬프트 템플릿 |
| 현황 | 전체 할 일 목록, 필터(미완료/완료/파트), 파트별 행 |
| 메모 | 파트별 메모 편집, JSON 내보내기·불러오기·초기 데이터 복원 |

파트 상세 모달: 체크리스트 추가/완료/삭제, 파트 메모, `[GPT용 브리프 복사]`, `[피클 실행용 복사]`.

### 2.3 데이터 모델 (`localStorage["b-office-v1"]`)

```json
{
  "version": 1,
  "motion": true,
  "links": { "chatgpt": "https://chatgpt.com", "hixfield": "" },
  "parts": {
    "CHIEF": {
      "memo": "",
      "tasks": [
        { "id": "CHIEF-0", "text": "…", "due": "", "done": false }
      ]
    }
  }
}
```

- `parts` 키는 7개 파트 ID(`CHIEF`, `BUSINESS`, `BRAND`, `MEDIA`, `FINANCE`, `LIFE`, `LAB`).
- `tasks[].id`는 `파트ID-순번` 형식. 사용자가 추가한 항목은 `파트ID-s순번`.
- 저장 시점: 체크·추가·삭제·메모 입력 등 상태 변경 직후 전체 JSON을 덮어쓴다.
- 읽기 시점: `load()`가 저장값을 `defaults()` 위에 `merge()`한다. 저장값에 없는 파트·필드는 기본값이 채워진다(부분 손상에 대한 방어).
- 데이터는 **브라우저·기기마다 독립**이다. 아이폰 Safari와 PC Chrome은 서로의 데이터를 보지 못한다.
- 이관은 `메모` 탭의 JSON 내보내기/불러오기로만 가능하다(수동).

### 2.4 브리프 생성

- GPT용: 파트별 미완료/완료 항목 + 메모 + 답변 스타일 3줄을 프롬프트로 조립해 클립보드에 복사.
- 피클 실행용: 실행 지시 형태로 조립.
- 합동 브리프: 선택한 파트들을 하나로 묶어 GPT용으로 조립.

브리프는 **클립보드로만** 나간다. 앱이 외부 API를 호출하지 않는다.

### 2.5 V1.0의 한계

| 한계 | 영향 | 해결 시점 |
|---|---|---|
| 기기 간 동기화 없음 | 아이폰/PC 데이터가 따로 놀고 수동 이관 필요 | V1.2 |
| 서버 없음 | 비밀 보관, 예약 실행, 외부 API 호출 불가 | V1.2~V1.4 |
| 인증 없음 | URL을 아는 사람은 누구나 화면 접근 | V1.2 |
| 데이터가 브라우저에만 있음 | 캐시 삭제·기기 분실 시 유실 | V1.2 |
| 단일 파일 비대 | 수정 시 충돌·검증 부담 | 필요 시점에 분할 검토(대표 승인) |

---

## 3. V1.1 — 브랜치·보안 구조

### 3.1 브랜치·태그

```
fc4d784  (v1.0.0 태그)  ── main  ← 운영 배포 (GitHub Pages)
        └─────────────── dev   ← 개발·검증 (V1.1 작업)
                          └── feature/*  ← 단위 작업(선택)
```

| ref | 역할 | 규칙 |
|---|---|---|
| `main` | 운영 | 직접 커밋 금지. 승인된 PR 병합만. push = 즉시 배포 |
| `dev` | 개발·검증 | 모든 개발 작업의 기본 브랜치 |
| `feature/*` | 단위 작업 | `dev`에서 분기, `dev`로 병합 |
| `v1.0.0` | 기준 태그 | V1.0.0 운영 커밋(`fc4d784`). 복구 기준점 |

- GitHub Pages는 `main` 루트를 서빙한다. `dev`는 자동 배포되지 않는다(운영에 영향 없음).
- `dev` 미리보기는 로컬 HTTP 서버 + Playwright/브라우저로 확인한다(6절, 비용 0). 별도 프리뷰 호스팅은 CEO 승인 후 검토한다.

#### 보호 규칙이 실제로 강제하는 것 (V1.1 확정)

CEO가 `main` 보호 규칙을 등록했고, 이 저장소의 보호 상태는 `main` 브랜치 API에서 `protected: true`로 확인된다. 다만 **세부 설정값은 AI 토큰 권한으로 조회할 수 없다**(3.4절). 확정된 설정값과 그 의미는 아래와 같다.

| 설정 | 값 | 기술적 강제 여부 |
|---|---|---|
| Require a pull request before merging | ON | 강제됨 — `main` 직접 push 불가 |
| Require approvals | OFF (0) | **강제 안 됨** — 본인 PR을 본인이 병합할 수 있음 |
| Require status checks | OFF | 강제 안 됨 |
| Lock branch | OFF | — |
| Do not allow bypassing | ON | 강제됨(관리자 포함 PR 필수) |
| Allow force pushes / Allow deletions | OFF | 강제됨(거부) |

즉 GitHub가 보장하는 것은 **"PR을 거치지 않은 `main` 변경이 불가능하다"** 까지다. **CTO 검수와 CEO 승인은 GitHub가 강제하지 않는 거버넌스 절차**이며, PR 본문에 검수·승인 기록을 남기는 것으로 절차를 증명한다. 기술적으로도 강제하려면 검수용 계정을 하나 더 만들어 승인 1명 이상을 요구하거나 CI 상태 체크를 필수화해야 하는데, 계정·운영 부담이 생기므로 V1.1에서는 절차로 유지하고 필요해지면 CEO 승인 후 도입한다.

### 3.2 보안 계층

| 계층 | V1.1 현재 | 목표(V1.2+) |
|---|---|---|
| 접근 통제 | 없음 (공개 URL) | Supabase Auth 단일 소유자 + RLS |
| 데이터 위치 | 사용자 브라우저 | Supabase Postgres (RLS) |
| 비밀 보관 | 해당 없음 | Edge Function 시크릿, 클라이언트는 `URL`+`anon`만 |
| 검색 노출 | `noindex, nofollow` 메타 (robots.txt 없음) | 동일 + 인증 |
| 저장소 노출 | 개인정보 0건 정책, noreply 커밋 신원 | 동일 |

#### `noindex`의 지위와 `robots.txt`를 두지 않는 이유 (중요)

`<meta name="robots" content="noindex, nofollow">` 는 **보안 통제가 아니다.**

- 검색엔진 색인을 막는 **노출 감소** 장치일 뿐이다.
- 색인을 막는 것과 접근을 막는 것은 다르다. URL을 아는 사람, 링크를 받은 사람, 브라우저 주소창에 입력한 사람은 그대로 본다. 실제 보호는 **인증 + 행 단위 보안(RLS)** 으로만 달성한다.
- 따라서 이 페이지는 V1.1에서도 "공개 페이지"로 간주하고, 여기에 개인 업무 데이터를 넣지 않는다.

V1.1 초기에는 `robots.txt`(`User-agent: *` / `Disallow: /`)를 함께 두었으나, 다음 이유로 **제거했다.**

1. **적용 범위가 맞지 않는다.** robots.txt는 호스트 루트에서만 읽힌다. 이 사이트는 `https://tripboram.github.io/b-office/` 라는 프로젝트 경로이고, 크롤러가 읽는 것은 `https://tripboram.github.io/robots.txt` 다. 저장소의 `b-office/robots.txt`는 무시된다(확인: 2026-11-28 두 주소 모두 404 — 사용자 사이트 루트에 robots.txt가 없고, 저장소 robots.txt는 `/b-office/robots.txt`로만 접근됨).
2. **차단과 색인 제외가 서로를 무효화한다.** 만약 적용된다면 `Disallow: /` 는 크롤러가 `index.html`을 가져오는 것을 막고, 그러면 페이지 안의 `noindex` 지시를 읽을 수 없다(색인은 다른 경로로 남을 수 있다). 노출을 줄이려면 **막지 않고 `noindex`를 읽게 두는 것**이 맞다.
3. **오해를 부른다.** "robots.txt로 막았으니 안전하다"는 착각이 접근 통제를 빠뜨리는 가장 흔한 원인이다.

결론: 검색 노출 방지는 `index.html`의 `noindex, nofollow` 메타 **한 가지 경로**만 사용한다. `X-Robots-Tag` 응답 헤더는 GitHub Pages에서 설정할 수 없으므로 보조 수단도 두지 않는다. 나중에 사용자 사이트(`tripboram.github.io`)를 만들게 되면, 루트 robots.txt를 두지 않는 현재 상태(404)를 유지해야 이 페이지의 `noindex`가 정상적으로 읽힌다.

#### 개인정보·시크릿 취급

- 저장소는 공개이므로 커밋되는 모든 것은 공개된다고 가정한다.
- 코드·문서·커밋 메시지에는 개인 메일, 실제 금액, 예약번호, 계좌·카드, API 키, 토큰을 넣지 않는다.
- 커밋 신원은 `tripboram <362308838+tripboram@users.noreply.github.com>`로 고정한다.
- 실제 사용자 데이터(체크리스트·메모)는 저장소가 아니라 브라우저, 이후에는 DB에만 둔다.

#### 남은 이력 위험 (dangling commit)

V1.0.0 공개 전에 커밋 이메일 정리를 위해 `main` 이력을 재작성했다. 그 결과:

- 현재 `main`의 커밋 2건은 모두 noreply 주소다. 커밋 목록·검색 API·`.patch`에서 개인 메일이 보이지 않는다.
- 그러나 재작성 전 커밋 SHA를 **직접 아는 경우** GitHub 캐시가 아직 그 객체를 200으로 응답하며, 그 안에 옛 이메일이 남아 있다. 어떤 ref에서도 도달 불가능한 dangling 객체다.
  - 대상 SHA: `60a1c841fa0963cb930f6aed884d1b2adbe25427`(Initial commit), `1f753c600da9938663d5844e3879a4a6d67461d7`(7개 파트 데스크)
  - 2026-11-28 재확인: 두 SHA 모두 `api.github.com/.../commits/<sha>` 200, `github.com/.../commit/<sha>.patch` 200 (옛 주소 포함)
- 처리 선택지:
  1. **그대로 두기** — 목록·검색·웹 UI에는 노출되지 않는다. 시간이 지나면 GitHub GC로 사라질 수 있으나 시점은 보장되지 않는다.
  2. **GitHub 지원팀에 캐시 퍼지 요청** — CEO 명의로 요청. 저장소·커밋은 유지된다(아래 절차).
  3. **저장소 삭제 후 재생성** — 포크·이슈·스타가 0이라 손실은 없지만, Pages 재활성화와 URL 재확인이 필요하다. **강제 push·추가 이력 재작성은 하지 않는다.**
- 권장: V1.1 단계에서는 1번(현상 유지) + 필요 시 2번. 3번은 다른 조치가 모두 실패했을 때 CEO 승인 후.

##### GitHub 지원팀 캐시·오브젝트 퍼지 요청 절차 (CEO 직접)

1. `https://support.github.com/request` 접속 → 로그인(본인 계정).
2. 항목 선택: **Repository** → 주제는 계정/저장소 관련 문의(예: "Repository settings / Other")로 진행. 자유 기술란에 아래 영문 문구를 붙여넣는다.
3. 답변에 저장소 소유 확인이 필요할 수 있다(로그인 상태에서 요청하면 보통 자동 확인).
4. 처리 결과(퍼지 완료/불가)를 받으면 `docs/`가 아니라 개인 보관하고, 필요 시 CHIEF & COO에게 공유한다.
5. 대기 중에도 추가 이력 재작성·저장소 삭제·강제 push는 하지 않는다.

**전송용 영문 문구(그대로 붙여넣기 가능)**

```text
Subject: Request to purge cached unreachable commits containing a personal email address

Hello GitHub Support,

I own the public repository https://github.com/tripboram/b-office.
On 2026-11-28 I rewrote the history of the main branch so that commit authorship uses my
GitHub noreply address. The repository's current commits and all search results now show
only the noreply address.

However, the pre-rewrite commits are still retrievable directly by SHA and still contain an
old personal email address in their author/committer fields:

- 60a1c841fa0963cb930f6aed884d1b2adbe25427
  https://api.github.com/repos/tripboram/b-office/commits/60a1c841fa0963cb930f6aed884d1b2adbe25427
  https://github.com/tripboram/b-office/commit/60a1c841fa0963cb930f6aed884d1b2adbe25427.patch
- 1f753c600da9938663d5844e3879a4a6d67461d7
  https://api.github.com/repos/tripboram/b-office/commits/1f753c600da9938663d5844e3879a4a6d67461d7
  https://github.com/tripboram/b-office/commit/1f753c600da9938663d5844e3879a4a6d67461d7.patch

Both commits are unreachable from any branch or tag. They are still served from the API and
the .patch endpoint with the old address.

Could you please purge these unreachable commit objects and any cached copies so that the
old address is no longer retrievable? I would like to keep the repository and its current
history as they are; I am not asking to delete or recreate the repository.

If this is not something Support can do, could you tell me what the recommended process is
(or confirm that the objects will be removed by your normal garbage collection)?

Thank you,
Boram Kang (@tripboram)
```

> 주의: 문의 본문에는 옛 이메일 주소를 적지 않는다(그 자체가 다시 기록된다). 위 문구는 SHA와 링크만 담는다.

### 3.3 배포 흐름

```
dev  ──(CTO 리뷰 + 대표 승인)──▶ main ──▶ GitHub Pages 자동 빌드 ──▶ 운영 URL
```

- 빌드 반영까지 수십 초~수 분이 걸릴 수 있다. 배포 후 `HTTP 200`, 콘솔 오류 0, 주요 탭 동작을 확인한다.
- 배포 실패·회귀 시: `v1.0.0` 태그를 기준으로 복구 커밋을 만들거나, 직전 정상 커밋으로 되돌린다(대표 승인 필요).

---

### 3.4 CEO 완료 설정 및 확인 결과

AI 계정 권한으로는 바꿀 수 없는 항목이다. **CEO가 2026-11-28에 직접 완료했고**, 아래는 그 확인 상태다.

| # | 항목 | CEO 완료 | AI 확인 결과 |
|---|---|---|---|
| 1 | `main` 브랜치 보호 규칙 등록 (PR 필수, 승인 0명, bypass 금지, force push·삭제 금지) | ✅ | **부분 확인** — `GET /repos/tripboram/b-office/branches/main` → `protected: true`, `protection.enabled: true`, `required_status_checks.enforcement_level: "off"`. 세부값(PR 필수·승인 수·bypass·force push·삭제)은 **미확인**(아래 A) |
| 2 | GitHub 이메일 비공개 (Keep my email addresses private) | ✅ | **미확인** — 계정 설정 API 권한 없음. 간접 증거: 이후 커밋의 author·committer가 모두 noreply 주소 |
| 3 | 개인 이메일 노출 command line push 차단 | ✅ | **미확인** — 동일 이유. 로컬 `git config user.email`은 noreply로 고정되어 있음 |
| 4 | B. Office 기존 데이터 JSON 백업 | ✅ | **CEO 보고 기준** — 실제 이관 전에 기기별 백업 여부를 다시 확인해야 함(11절) |

**A. 브랜치 보호 세부값을 AI가 확인하지 못하는 이유**

```
$ gh api repos/tripboram/b-office/branches/main/protection
HTTP 403  {"message":"Resource not accessible by integration"}
$ gh api graphql -f query='... branchProtectionRules ...'
FORBIDDEN  Resource not accessible by integration
```

- 연결된 GitHub App 토큰에는 저장소 설정·브랜치 보호 **상세조회** 권한이 없다. 저장소 파일·커밋·브랜치 목록·태그 push는 정상 동작한다.
- 대신 브랜치 조회 API의 `protected` 불리언과 `required_status_checks.enforcement_level`은 읽을 수 있어, **"보호가 켜져 있고 상태 체크는 강제가 아니다"** 까지는 확인했다.
- 남은 세부값은 CEO가 GitHub 웹(**Settings → Branches → `main` 규칙**) 화면에서 7개 항목을 눈으로 대조하거나, 스크린샷을 CHIEF & COO에게 전달하면 확인된다. 앱 권한을 넓히는 방법도 있지만, 설정은 1회성이라 그 편이 간단하다.

**B. 아직 필요한 CEO 작업**

- (선택) `dev` 프리뷰 호스팅이 필요하면 Cloudflare Pages · Vercel 무료 티어 연결 여부를 결정. 기본은 로컬 테스트로 충분하다(6절).
- (선택) dangling 커밋 캐시 퍼지 요청 여부 결정 — 요청한다면 3.2절 영문 문구를 `https://support.github.com/request`에 붙여넣기.
- (선택) 복수 기기(iPhone·PC) 백업 파일 보관 확인 — V1.2 이관 전에 필요하다.

> 설정 항목을 추가로 바꿀 필요가 생기면 이 표에 행을 더해 관리한다.

---

## 4. V1.2 이후 — Supabase 구조 개요

상세 스키마·RLS·이관 절차는 `docs/SUPABASE_DESIGN.md`에 있다. 여기서는 전체 그림만 정리한다.

### 4.1 구성 요소

```
[브라우저 (index.html, GitHub Pages)]
   │  supabase-js (CDN) · URL + anon 키만 보유
   ▼
[Supabase]
   ├─ Auth        : 대표 1인 계정(매직링크/OAuth), 공개 가입 차단
   ├─ Postgres    : 7개 테이블 + RLS (행 단위 소유자 격리)
   ├─ Edge Functions : 관리자 키가 필요한 작업만 (시크릿 보관, 피클 API)
   └─ Realtime(선택): 기기 간 변경 알림
   ▲
   │  제한된 토큰 · 허용된 작업만
[피클 (실행 담당)]
```

### 4.2 키 분리 원칙

| 키 | 위치 | 용도 |
|---|---|---|
| `SUPABASE_URL` | 클라이언트(공개 가능) | 프로젝트 주소 |
| `anon` 키 | 클라이언트(공개 가능) | 로그인 사용자 권한으로 RLS 통과 |
| `service_role` 키 | **Edge Function 시크릿에만** | RLS 우회가 필요한 서버 작업. 절대 클라이언트·저장소·로그에 노출 금지 |
| 피클 연동 토큰 | 피클 측 시크릿 저장소 | 화이트리스트 RPC 호출 인증 |

- `anon` 키는 공개되어도 되는 키지만, **RLS가 없으면 전체 데이터가 열린다.** 키 공개 여부가 아니라 RLS가 보안 경계다.
- `service_role`은 RLS를 우회하므로 유출 시 전체 데이터가 노출된다. 서버 측에만 두고, 클라이언트에서 직접 호출하는 경로를 만들지 않는다.

### 4.3 데이터 모델 개요 (7개 테이블)

| 테이블 | 역할 |
|---|---|
| `tasks` | 업무·할 일, 담당 파트, 상태 |
| `projects` | 합동 프로젝트(여러 파트·업무를 묶음) |
| `approvals` | 대표 결재(요청·승인·실행 상태) |
| `reports` | 업무 보고(브리핑·주간·실행 결과) |
| `knowledge` | 장기 기억·업무 지식 |
| `activity_logs` | 실행·변경 이력(감사 로그, 추가 전용) |
| `settings` | 사용자 설정·이관 상태 |

공통 원칙: 모든 행에 `owner_id`(대표), `created_at`, `updated_at`, `version`(낙관적 잠금). 소프트 삭제(`deleted_at`)로 복구 여지를 남긴다.

### 4.4 동기화와 이관

- V1.2에서 브라우저 `localStorage`는 **오프라인 캐시**로 격하되고, 원본은 DB가 된다.
- 아이폰과 PC에 각각 존재하는 기존 데이터는 **비교 → 충돌 목록화 → 병합 → 검증 → 롤백 가능 상태 유지** 순서로 이관한다. 상세 절차는 `docs/SUPABASE_DESIGN.md` 11~13절.
- 이관 전 반드시 양 기기에서 JSON을 내보내 보관한다. 백업 파일은 저장소에 커밋하지 않는다.

### 4.5 피클 연동 (최소 권한)

- 피클은 `service_role`을 갖지 않는다. 화이트리스트된 Edge Function/RPC만 호출한다.
- 할 수 있는 일: 승인된 결재 조회·선점(claim)·결과 기록, 보고서 작성, 업무 상태 변경.
- 할 수 없는 일: 결재 승인, 데이터 삭제, 설정·시크릿 조회, 다른 사용자 데이터 접근.
- 승인은 언제나 대표 세션에서만 이루어진다(에이전트의 자기 승인 금지).

### 4.6 SQL 적용 단위와 검증 (2026-11-29 Pre-SQL 준비)

설계 문서를 실제 실행 파일로 옮겼다. 2026-11-29 CEO·Cel CTO 가 `b-office-staging` 에 `01`·`02`·`03` 을 실행해 **53 PASS / 0 FAIL / 0 SKIP / Z01 PASS** 를 확인했고, 이후 발견된 3건(정책식 4인자 `replace`, `"char" ||`, `pg_get_expr` 전환)을 수정해 `dev` 소스와 스테이징을 일치시켰다. **운영 프로젝트에는 아직 실행하지 않았다.**

| 파일 | 역할 | 실행 단위 |
|---|---|---|
| `supabase/01_schema.sql` | 스키마·enum·인덱스·트리거·RLS·권한·`private` 헬퍼·시드 + 적용 자기점검 | 1회(재실행 안전) |
| `supabase/02_rpc.sql` | RPC 11개(사람용 8 · V1.4용 3은 **정의만, 실행 권한 0**) + 권한 + 자기점검 | 1회(재실행 안전) |
| `supabase/04_v12_import_concurrency_protection.sql` | **증분(2026-11-29, G6 + H1~H4)** — 01~03 재실행 없이 함수만 교체하고 **단일 트랜잭션(BEGIN…COMMIT)** 으로 [함수 + 권한 + 자기점검]을 묶는다. ① payload 의 `expected_version`/`setting_versions` 를 행 잠금 뒤 대조해 승인 뒤 서버 변경을 **덮지 않고** `conflicts[]` 로 돌려준다 ② 신규 설정·업무의 **동시 INSERT(unique_violation)를 서버 오류가 아니라 충돌**로 돌려준다(이긴 행 보존) ③ `expected_version > 0` 인데 행이 없으면 **만들지 않는다**(자동 복원 금지) ④ version 없는 payload 는 `22023` 으로 **거부**한다(02 규칙으로 돌아가지 않음). 같은 batch·같은 payload 의 replay 는 검증 **전에** 끝나 예전 payload 도 그대로 동작 | 1회(재실행 안전) |
| `supabase/04_v12_import_concurrency_protection_verify.sql` | 04 적용 **전/후 확인(읽기 전용)** — STATE(APPLIED/PARTIAL/ROLLED_BACK/UNKNOWN) · 정의 md5 · 가드 유무 · 권한 · 데이터 행 수·지문(NOTICE). 전/후 지문이 같아야 한다 | 적용 전·후 |
| `supabase/04_v12_import_concurrency_protection_rollback.sql` | 04 되돌리기 — 02 의 `import_local_backup` 정의를 **바이트 그대로** 복원하고 `private.import_setting_guarded` 를 제거. **단일 트랜잭션 + 자기점검**(실패하면 되돌림 자체가 취소된다) | 필요 시 |
| `supabase/03_verify_security_and_concurrency.sql` | 스테이징 전용 검증 **53개 검사**(S20·B26·C06·Z01). 검증 본문 전체가 **단일 트랜잭션이고 항상 롤백**된다(sentinel 예외) — 실행 흔적 0, 롤백 뒤 Z01 이 네 테이블의 행 수·내용·version 해시 불변을 증명한다 | 검증할 때마다 |
| `supabase/tools/sql_static_check.py` | 재현 가능한 정적 검사(구문·plpgsql·생성 순서·`ON CONFLICT`·컬럼) | SQL 변경 시마다 |
| `supabase/tools/verify_import_concurrency.sh` | 별도 psql 세션 2개의 동시 이관 시험(같은 batch 동일/상이 payload, 재시도, 장부·감사 로그) | 스테이징에서 1회(DB 직결) |
| `supabase/tools/concurrency_driver.py` | DB 비밀번호 없이 같은 경쟁을 RPC 로 재현하는 대안(대표 JWT 사용). H2(동시 신규 생성) 신호까지 판정 | 스테이징에서 1회 |
| `supabase/tools/local_pg_verify.py` | **로컬 PostgreSQL 16 실검증** — 부트스트랩 모드로 클러스터를 만들어 01→02→04 를 적용하고 H1~H4(동시 INSERT 경쟁·행 소실·필수 version·적용/롤백 원자성)를 실제 세션 2개로 확인. 스테이징 접속 없음 | 도구 변경 시마다 |
| `supabase/tools/http_security_check.py` · `.html` | 실제 HTTP 익명/키/소유자 세션 검증(CLI·브라우저 패널) | 스테이징에서 수시 |
| `supabase/tools/browser_test_v12.py` | 로그인·동기화·오프라인·충돌·회귀·모바일 실제 Chromium 검증(테스트 대역 사용) | 프런트엔드 변경 시 |
| `supabase/tools/migration_dryrun.py` | 합성 JSON 이관 드라이런(매핑·중복·보호·재이관·원자성) | 이관 로직 변경 시 |

- **스테이징 프로젝트**: `b-office-staging` — Supabase 조직 `B.Office`(Free), 리전 Northeast Asia (Seoul), `https://adqnpldmoqmzrvzjcwxl.supabase.co`. 운영 프로젝트는 아직 없다.
- **권한 모델**: 도메인 7개 테이블은 `authenticated`에게 **select만** 준다(6.4 A안). 쓰기는 전부 `security definer` RPC. `activity_logs`는 select 외 전면 차단.
- **`private` 스키마**: 테이블·함수 권한은 회수하되 **USAGE만 `authenticated`에 부여**한다. RLS 정책이 `private.is_owner()`를 호출할 때 스키마 USAGE가 없으면 조회 자체가 권한 오류가 되기 때문이다(설계 3.3의 "미부여"에서 변경).
- **검증 한계**: 이 단계에서는 파서(libpg_query PG18.6)·plpgsql 본문·생성 순서·컬럼 대조·`ON CONFLICT` 추론 대조까지만 했다. RLS 실제 차단·트리거·`SET ROLE`·`auth.uid()`는 스테이징에서 `03` 스크립트로 확인한다. 이 작업 환경에는 **실행 가능한 PostgreSQL 서버가 없다** — 번들 16.2 바이너리는 있으나 컨테이너에 `/etc/passwd` 가 없어 `getpwuid(1000)` 이 실패하고 비특권 user namespace 도 막혀 `initdb`/`postgres` 를 띄울 수 없다. 상세는 `docs/V1.2_MIGRATION_AND_TEST_PLAN.md` 11·15절.
- **이관 version 대조(G6)**: `expected_version` 은 "승인(미리보기) 당시의 행 version"이고 `0` 은 "미리보기에 없던 신규"다. 이관은 `SELECT … FOR UPDATE` 로 행을 잠근 뒤 현재 version 과 다르면 **쓰지 않고** `version_conflict`/`conflicts[{type, legacy_id|key, id, expected_version, server_version}]` 로 돌려준다. 앱은 그 항목을 충돌 검토로 띄우고 대표가 [승인한 값 유지] 또는 [서버 값 사용]을 고른다. 값이 없으면 02 와 똑같이 동작한다(하위 호환). 04 생성물은 손으로 고치지 않고 `build_04_sql.py`(롤백 포함)로 만든다.
- **이관 보호의 기준은 `user_edited`** 다(`source` 아님). 이관 배치는 사용자가 고친 행·삭제한 행을 덮어쓰거나 되살리지 않고, 같은 `batch_id` 에 다른 내용이 오면 `private.migration_batches` 의 `payload_hash` 로 거부한다(설계 11.4).
- **배치 선점은 도메인 쓰기보다 앞**이다. `import_local_backup` 은 advisory lock + `insert … on conflict do nothing` 으로 장부 행을 먼저 만들고(1행=선점), 그 다음 hash 를 확인한다. 재실행은 `replay_count` 만 올리고 `tasks`·`settings` 에 쓰지 않는다. 내용 비교에서 `migration_batch` 는 제외하므로 새 `batch_id` + 같은 내용은 `version` 을 올리지 않는다(TASK A·B).
- **검증 스크립트는 데이터를 바꾸지 않는다.** `03` 은 본문 전체를 한 트랜잭션으로 돌리고 항상 롤백하며, 롤백 **뒤에** 기존 데이터 불변(Z01)을 계산해 보여 준다. Supabase SQL Editor 는 마지막 결과 집합만 표시하므로 최상위 `ROLLBACK;` 대신 sentinel 예외를 쓴다(TASK C).
- **실행 안내**: `docs/CEO_STAGING_SQL_GUIDE.md` — 순서(01→02→03), `<CEO_TEST_USER_UUID>` 교체 방법, 성공 기준, 실패 복구(TASK D).

### 4.7 V1.2 프런트엔드 구현 (2026-11-29, `dev` 전용)

`index.html` 단일 파일 구조를 유지한 채 로그인·클라우드 동기화를 넣었다. 기존 오피스 일러스트·7파트·5탭·CSS는 그대로 두고, 로그인 화면·저장 상태 칩·충돌 모달만 추가했다.

| 영역 | 구현 |
|---|---|
| 로그인 | Supabase Auth `POST /auth/v1/token?grant_type=password`. 세션(access·refresh·만료시각)은 `localStorage[b-office-session-v1]` 에 둔다. 새로고침 시 refresh token 으로 갱신한다 |
| 접근 보호 | 세션이 없으면 `#appShell` 을 숨기고 `state` 를 **null** 로 둔다. 로그인 전에는 업무 데이터를 읽지도 그리지도 않는다. 로그아웃은 세션 삭제 → DOM 비우기 → 새로고침 |
| 연결 설정 | `CLOUD_DEFAULT` 에 스테이징 URL·**publishable 키**를 기본값으로 둔다(둘 다 공개 가능). 로그인 화면의 “연결 설정”에서 바꿀 수 있고 `localStorage[b-office-cloud-config-v1]` 에 저장된다. secret 키는 넣지 않는다 |
| 업무 동기화 | 읽기는 PostgREST `GET /rest/v1/tasks` 를 `limit=1000&offset` 으로 페이지네이션하고 `Prefer: count=exact` 의 `Content-Range` 총계와 대조한다. 총계가 다르면 **부분 조회로 간주해 병합·삭제 반영을 중단**한다. 쓰기는 `create_task`·`update_task`·`delete_task` RPC 만 쓴다(직접 테이블 쓰기 없음) |
| 설정 동기화 | `ui.motion`·`links.chatgpt`·`links.hixfield`·`memo.<PART>` 7개를 `upsert_setting` 으로 쓴다. 값이 같으면 서버가 version 을 올리지 않는다 |
| 저장 상태 | 상단 칩 5상태: `기기에 저장됨` · `서버 전송 중(전송 대기 n건)` · `동기화 완료` · `오프라인 · 기기에 저장` · `확인 필요(충돌)/오류`. 옆의 `LIVE` 배지는 **네트워크·서버 연결**만 뜻하고 오프라인이면 `OFFLINE`, 온라인인데 서버 실패면 `연결 오류`다(G3) |
| 첫 화면(G1) | 새 브라우저는 업무 0건으로 시작한다. 첫 `pullAll()` 전에는 목록 대신 로딩을 그리고, 서버 0건이면 `저장된 업무가 없습니다` + **[기본 체크리스트 예시 추가]** 만 둔다(자동 업로드 없음). 예시는 버튼을 눌렀을 때만 생성·전송한다 |
| 오프라인 | 변경은 로컬에 먼저 반영하고 `localStorage[b-office-sync-queue-v1]` 큐에 쌓는다. 네트워크 실패·5xx 는 큐를 유지하고, `online` 이벤트·60초 주기·수동 클릭에서 재시도한다 |
| 충돌 | `version` 낙관적 잠금(40001). 충돌 시 서버 행을 다시 읽어 **내 값 / 서버 값**을 모달에 나란히 보여 주고, 선택에 따라 재시도하거나 서버 값을 채택한다. 확인 전에는 그 항목을 병합에서 제외해 덮어쓰지 않는다 |
| 이관 | “JSON 불러오기”는 기존 백업 포맷을 그대로 읽고, 로그인 상태면 같은 내용을 `import_local_backup` payload 로 변환해 서버에도 반영한다. 중복 후보(같은 id 또는 같은 파트·제목)를 먼저 알려 준다 |

- **클라이언트에 두는 키는 publishable 키뿐**이다. RLS·권한이 실제 경계이고, 키는 공개를 전제로 한다(4.2).
- **1,000행 제한**: 한 번에 1,000행까지만 오므로 마지막 페이지가 1,000행이면 다음 페이지를 이어 읽는다. 총계와 받은 행 수가 다르면 “전체 동기화 완료”로 표시하지 않는다.
- **로그아웃 후 토큰**: Supabase access token 은 만료(기본 1시간) 전까지 서버에서 유효하고, 로그아웃은 refresh token 을 폐기한다. 화면은 세션을 즉시 지우지만, 서버 측 즉시 무효화가 필요하면 토큰 수명 단축·서버 세션 폐기를 별도로 설계해야 한다(현재 범위 아님).

---

## 5. 데이터 흐름

### 5.1 현재 (V1.0~V1.1)

```
사용자 입력 → 메모리 상태 갱신 → localStorage 저장 → 화면 렌더
브리프 복사 → 클립보드 → 사용자가 ChatGPT/피클 대화에 붙여넣기
```

외부로 나가는 데이터는 사용자가 직접 붙여넣는 것뿐이다.

### 5.2 목표 (V1.2+)

```
웹 UI ──쓰기(version 포함)──▶ DB ──RLS──▶ 행 단위 저장
   ▲                            │
   └──── Realtime/재조회 ◀──────┘
피클 ──허용된 RPC──▶ DB (보고·상태 갱신·승인된 작업 실행)
```

- 동시 수정은 `version` 불일치로 감지해 덮어쓰기를 막는다.
- 승인 작업 실행은 `idempotency_key`와 상태 전이 가드로 중복 실행을 막고 `activity_logs`에 남긴다.

---

## 6. 환경과 테스트

| 환경 | 위치 | 데이터 | 용도 |
|---|---|---|---|
| 운영 | `main` → GitHub Pages | 사용자 브라우저 | 실제 사용 |
| 개발 | `dev` (로컬 클론) | 로컬 브라우저 | 구현·검증 |
| 스테이징(선택) | 프리뷰 호스팅 | 별도 Supabase 프로젝트 | 이관 리허설 |

로컬 확인:

```bash
cd b-office-deploy
python3 -m http.server 8000     # http://localhost:8000
```

로컬에서는 `file://`이 아니라 `http://`로 열어야 `localStorage` 동작이 운영과 같아진다.
브라우저 개발자도구 콘솔 오류 0, 5개 탭 전환, 파트 카드 7개, 체크·추가·삭제, JSON 내보내기/불러오기를 확인한다.

**2026-11-28 실행 확인 (V1.1 보완)**

- 로컬 HTTP 서버(`127.0.0.1`)에 `dev`의 `index.html`을 올리고 **Playwright Chromium(headless shell 159.0.8154.6)** 으로 실제 렌더링을 돌렸다. 데스크톱 1440×900 · 모바일 390×844(iPhone UA, DPR 3, touch) 두 환경에서 **52개 검사 전부 통과**.
- 확인 항목: 5개 탭 전환, 파트 카드·일러스트 핀 7개, 임베드 일러스트 렌더(1600×1000), 체크리스트 추가·완료·삭제·기한 파싱(`12/05`), 메모 저장·새로고침 유지, GPT/피클/합동 브리프 클립보드 복사(내용 검증), JSON 내보내기·불러오기 복원·초기 데이터 복원, 콘솔·JS 오류 0, 모바일 가로 스크롤 0px.
- 스크린샷: `work/b-office-v1.1-shots/` (리포지터리 외부 작업 폴더).
- 환경 메모: 이 컨테이너의 Chromium은 기본 상태에서 공유 라이브러리가 빠져 실행되지 않는다(`libnspr4`·`libnss3`·`libatk`·`libasound` 등 15종). Debian 패키지를 임시 디렉토리에 풀고 `LD_LIBRARY_PATH`로 연결하면 동작한다(시스템 변경·비용 없음). 같은 제약이 다시 생기면 이 방법을 쓰고, 실패하면 렌더링을 "통과"로 적지 않는다.

---

## 7. 결정 기록 (요약)

| 결정 | 이유 | 대안 |
|---|---|---|
| 단일 HTML 유지 | 배포 단순, 현 사용 규모에 충분, 재개발 비용 회피 | 프레임워크 도입(비용·유지보수 증가) |
| `main`/`dev` 분리 | 운영 안정성, 승인 전 배포 차단 | `main` 직접 작업(위험) |
| Supabase | 무료 티어로 Auth·RLS·Postgres·Realtime 제공, 정적 호스팅과 궁합 | Firebase, 자체 서버(운영 부담) |
| DB 원본 + localStorage 캐시 | 기기 간 동기화와 오프라인 내성 동시 확보 | DB 단독(오프라인 취약) |
| 피클은 화이트리스트 RPC | 관리자 키 노출 없이 자동화 | `service_role` 공유(유출 시 전체 노출) |
| `noindex`는 보조 수단 | 검색 노출 감소 목적, 보안 아님 | — |


---

## 8. V1.2 I1~I6 — 재연결·이관 장부·모바일 뷰포트 (2026-11-29)

### 8.1 연결 상태와 저장 상태는 다른 사실이다
- `LIVE`/`OFFLINE`/`연결 오류` 는 **네트워크·서버 도달**을, 저장 표시는 **변경이 어디까지 갔는지**를 뜻한다.
- 오프라인에서 돌아오면 `재연결 중…` 구간(기본 8초)을 둔다. 이 구간의 5xx·무응답은 `연결 오류`로 번쩍이지 않고
  1.5초부터 백오프로 자동 재시도하며, 대기 큐는 그대로 둔다. 2xx·4xx 는 서버가 살아 있다는 뜻이므로 구간을 끝낸다.
- 인증 오류와 서버가 거부한 변경(4xx)은 구간과 무관하게 표시한다. 유예 후에도 실패하면 `연결 오류`로 남긴다.

### 8.2 이관 장부 상태 기계
승인 후속 항목은 `pending → queued → verifying → done | failed | needs_review`,  또는 `pending → done | server | conflict | failed`,
사용자가 명시적으로 포기한 항목은 `abandoned` 다.
- **`needs_review`** (K1·K2) 는 서버 확인 결과 **사람이 골라야 하는** 상태다.
  · `rowMissing`: 수정 대상 서버 행이 사라졌다(404·0행·삭제) — 자동 `done` 금지, 승인 원본 값은 보존.
  · `drift`: 서버 행은 있지만 승인한 값(제목·완료·파트·기한)이 반영되지 않았다.
  두 경우 모두 완료로 세지 않는다. 확인 창에서 [이 기기 값으로 새로 만들기]/[포기] 또는
  [승인한 값으로 다시 쓰기]/[서버 값 사용]을 고른다.
- **K1 — 조회 실패는 '행 없음'이 아니다.** `migProbeTaskRow()` 는 `found`/`absent`/`unknown` 를 나눈다:
  401·403(인증·권한), 5xx, 네트워크 오류, 400 대는 `unknown` → 재시도(`pending`) 또는 `verifying` 으로 두고 `absent` 로 쓰지 않는다.
- **K1 — 행 존재 ≠ 승인 데이터 반영.** `migTaskOnServer()` 는 행을 찾은 뒤 승인 값과 대조해(`migRowDiff`) 다르면 `drift` 로 돌려준다.
  첫 대조는 `verifying`(한 번 더 확인), 두 번째도 다르면 `needs_review` 다.
- **`queued`** 는 "이 기기에서 생성/수정 요청을 큐에 넣었다"는 뜻이며 **완료가 아니다**. 오프라인·응답 유실은 `queued` 로 남아
  재접속 시 자동 재시도한다.
- **J1 — `done` 은 서버 저장이 확인된 경우에만 쓴다.** 응답이 준 서버 id(`dbId`)·version 이 있거나, 실제 서버 조회
  (멱등 키 `v1:<local id>` · `legacy_id` · `dbId`)로 행이 확인된 경우만 해당한다. 설정은 서버 값이 승인 값과 **같을 때만** 확인으로 본다.
- **`verifying`** 은 "서버에 저장됐는지 확인 중"(확인 대기)이다. 오프라인·서버 오류로 확인할 수 없을 때 이 상태로 두고,
  완료로 마감하지 않는다.
- **이 기기에 없다는 것은 저장 성공의 증거가 아니다.** 큐·로컬 항목이 모두 없어졌거나 로컬 `dbId` 가 없으면
  서버 조회로 대조한다. 서버에 없으면 `failed`(승인한 원본 값 보존·재시도 가능)로 남기고, 확인 불가면 `verifying` 을 유지한다.
- **`abandoned`** 는 대표가 "이 기기 값을 버리기로" 명시적으로 고른 상태다. `done`(저장 확인)과 섞지 않는다.
- 앱 시작·동기화 뒤에 `reconcileMigrationQueue()` 가 `queued`·`verifying` 을 실제 서버와 대조한다.
- `finishMigration` 은 승인된 **모든** 후속 항목(업무·설정·삭제)이 `done`/`server` 이거나 `abandoned` 일 때만 이관 완료를 기록한다.
  `needs_review`·`conflict`·`failed`·`pending`·`verifying` 이 하나라도 있으면 기록하지 않는다.
- `maybeFinishMigrationFromQueue()` 는 `reconcileMigrationQueue()` 가 끝난 뒤 **최신 장부를 다시 읽어** 완료 여부를 판정한다.
- 생성 요청은 서버 `create_task` 의 멱등 키(`v1:<local id>`)를 쓰고, 같은 업무의 요청이 이미 큐에 있으면 새로 넣지 않는다.
- 승인 장부(`approved`)는 승인한 원본 값(제목·기한·완료·파트)을 **`original` 로 보존**한다. 기기 업무와 큐가 모두 사라져도 그 값으로 다시 만들 수 있다.
- 결과는 `state.meta.lastMigrationResult` 에 남아 결과 패널이 장부를 비운 뒤에도 실제 수치를 보여 준다.
- `bootApp()` 은 동시에 두 번 실행되지 않는다(중복 열림이 오래된 상태 복사본으로 방금 저장한 이관 완료를 덮지 않게).

### 8.3 모바일 뷰포트 (iPhone Safari)
- `viewport` 는 `width=device-width, initial-scale=1, viewport-fit=cover` 만 쓴다. `user-scalable=no`·`maximum-scale` 금지.
- 모바일 입력칸은 16px 로 두어 iOS 포커스 자동 확대를 막는다(확대 자체를 막는 것이 아니다).
- `visualViewport` 의 크기·`offsetTop` 을 CSS 변수(`--app-vvheight`·`--app-vvtop`)로 반영해, 주소창·키보드로 보이는
  영역이 줄어도 시트가 그 안에 들어오게 한다. `.sheet-body{min-height:0}` 로 푸터가 밀려 잘리지 않게 한다.
- 안전 영역은 `env(safe-area-inset-*)` 로만 보정한다(inset 이 0 인 기기에는 영향 없음).

### 8.4 소프트 키보드 보정 (K4)
- 소프트 키보드는 `visualViewport` 높이만 줄이고 layout 은 그대로다. 그래서 layout 을 건드리지 않고 두 가지만 한다:
  - 포커스된 입력칸(`INPUT`·`TEXTAREA`)을 `scrollIntoView({block:'center'})` 로 옮기고, 그래도 보이는 영역
    (`visualViewport.height`·`offsetTop`) 밖이면 **그 차이만큼만** 가장 가까운 스크롤 컨테이너(없으면 창)를 더 스크롤한다.
  - 키보드가 올라온 동안(`body.kb-open`) 복사 버튼 영역을 줄여 메모칸 공간을 준다. 버튼은 숨기지 않는다.
- 키보드 판정은 `window.innerHeight - visualViewport.height > 120` 이다. 키보드가 없는 데스크톱에서는 아무 것도 바뀌지 않는다.
- 확대(핀치 줌)는 막지 않는다 — `user-scalable`·`maximum-scale` 을 쓰지 않는다.
