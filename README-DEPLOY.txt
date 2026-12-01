B. Office V1.2 — 운영 배포 묶음 (실제 배포본)
=====================================================================

이 묶음에 들어 있는 것
  index.html          앱 (이미지·캐릭터 base64 내장, 인라인 스크립트 1개)
  _headers            Cloudflare Pages / Netlify 용 보안 헤더 + CSP
  robots.txt          수집 차단
  GO-LIVE-GATE.txt    배포 전에 반드시 확인할 것
  README-DEPLOY.txt   이 문서

**넣지 않은 것(검수용 번들과 다름)**
  · http_security_check.html — QA 검사 패널. 운영 번들에서는 제외했다.
  · fixtures/ — 합성 테스트 백업. 운영 번들에서는 제외했다.

CSP (이번 판에서 적용)
  default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; font-src 'self' data: https://cdn.jsdelivr.net; img-src 'self' data:; connect-src 'self' https://*.supabase.co; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'
  · index.html 의 <meta http-equiv="Content-Security-Policy"> 에서는 frame-ancestors 를 뺀 같은 정책을 쓴다
    (GitHub Pages 는 응답 헤더를 설정할 수 없고, frame-ancestors 는 meta 에서 적용되지 않는다).
    GitHub Pages 에서 클릭재킹 방어는 헤더가 없어 X-Frame-Options 대신 브라우저 기본 동작에 의존한다.
  · connect-src 는 https://*.supabase.co 로 두었다. 운영 프로젝트 ref 는 앱의 허용목록(ALLOWED_URLS.production)이
    한 곳으로 좁히므로, CSP 는 "Supabase 외 연결 금지"를 담당한다(서버 주소는 허용목록 한 곳에서만 정한다).

index.html  828811 bytes · sha256 2819ebbea72ed5156cefd8ecfd899bd9303a42f76d15cb50009c2d6cb938a656
DEPLOY_ENV  production
ALLOWED_URLS.production  ["https://bjrkiogfrjmdlameaxws.supabase.co"]
