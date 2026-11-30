#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — **운영 배포용** 루트 번들 생성 (검수 도구·합성 fixture 제외)

  python3 supabase/tools/build_production_bundle.py                       # 구조 검증본(운영 접속 정보 미포함)
  python3 supabase/tools/build_production_bundle.py \
      --supabase-url https://<ref>.supabase.co --publishable-key sb_publishable_...   # 실제 배포본

검수용(스테이징) 번들과 다른 점
  · http_security_check.html(QA 도구)과 fixtures/(합성 테스트 백업)를 **넣지 않는다.**
  · DEPLOY_ENV 를 "production" 으로 바꾸고, 허용 서버 목록(ALLOWED_URLS.production)을 운영 프로젝트로만 채운다.
  · 운영 접속 정보를 넣어 만들 때는 스테이징 Supabase URL·publishable 키·허용목록의 staging 항목과
    환경 배지 기본값(STAGING)을 지운다 — 만들고 나서 스테이징 흔적 0건을 스스로 검사하며,
    하나라도 남으면 exit 1 로 실패한다.
  · index.html 에 <meta http-equiv="Content-Security-Policy"> 를 넣는다 — GitHub Pages 는 응답 헤더를
    설정할 수 없으므로, CSP 는 이 meta 로 적용된다(frame-ancestors 는 meta 에서 적용되지 않아 제외).
  · _headers 는 Cloudflare Pages 용이며 이 경우 `/*` 전체에 CSP 를 건다(검사 패널이 없으므로 예외가 필요 없다).

운영 접속 정보를 주지 않으면 "구조 검증본"이 만들어지고, 앱은 서버 주소가 비어 있어 **어떤 서버에도 접속하지 않는다**
(스테이징 주소로 잘못 붙는 일이 없다). 실제 배포 전에는 GO-LIVE-GATE.txt 의 명령으로 다시 만든다.
"""
from __future__ import annotations

import argparse
import hashlib
import pathlib
import re
import shutil
import sys
import zipfile

REPO = pathlib.Path(__file__).resolve().parents[2]
WS = REPO.parents[1] if (REPO.parents[1] / "documents").exists() else pathlib.Path("/workspace")
OUT_DEFAULT = WS / "documents" / "b-office-v1.2-production-bundle.zip"
STAGE = WS / ".tmp" / "production-bundle-stage"

CSP = ("default-src 'self'; "
       "script-src 'self' 'unsafe-inline'; "
       "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; "
       "font-src 'self' data: https://cdn.jsdelivr.net; "
       "img-src 'self' data:; "
       "connect-src 'self' https://*.supabase.co; "
       "object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
# meta 로 넣을 때는 frame-ancestors 를 뺀다(meta 에서는 무시되며 콘솔 경고만 난다). 나머지는 헤더와 같다.
CSP_META = CSP.replace("frame-ancestors 'none'", "").strip().rstrip(";")

HEADERS = """# B. Office V1.2 운영 배포 — 보안 응답 헤더 (Cloudflare Pages / Netlify _headers 형식)
# GitHub Pages 에는 헤더를 설정할 수 없어, CSP 는 index.html 의 <meta> 로도 함께 적용된다.
/*
  Content-Security-Policy: %(csp)s
  X-Robots-Tag: noindex, nofollow
  Referrer-Policy: no-referrer
  X-Content-Type-Options: nosniff
  X-Frame-Options: DENY
  Permissions-Policy: camera=(), microphone=(), geolocation=(), payment=()
  Cross-Origin-Opener-Policy: same-origin
"""

README = """B. Office V1.2 — 운영 배포 묶음 (%(mode)s)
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
  %(csp)s
  · index.html 의 <meta http-equiv="Content-Security-Policy"> 에서는 frame-ancestors 를 뺀 같은 정책을 쓴다
    (GitHub Pages 는 응답 헤더를 설정할 수 없고, frame-ancestors 는 meta 에서 적용되지 않는다).
    GitHub Pages 에서 클릭재킹 방어는 헤더가 없어 X-Frame-Options 대신 브라우저 기본 동작에 의존한다.
  · connect-src 는 https://*.supabase.co 로 두었다. 운영 프로젝트 ref 는 앱의 허용목록(ALLOWED_URLS.production)이
    한 곳으로 좁히므로, CSP 는 "Supabase 외 연결 금지"를 담당한다(서버 주소는 허용목록 한 곳에서만 정한다).

index.html  %(size)s bytes · sha256 %(sha)s
DEPLOY_ENV  %(env)s
ALLOWED_URLS.production  %(allowed)s
"""

GATE = """배포 전 확인 (이 파일은 지우지 말고 확인한 뒤 지운다)
=====================================================================

%(status)s

1) 운영 Supabase 프로젝트가 따로 있는지, 01 → 02 → 04 순서로 적용했는지 확인한다
   (docs/V1.2_GO_LIVE_CHECKLIST.md 5절).
2) 이 index.html 의 DEPLOY_ENV 가 "production" 인지, ALLOWED_URLS.production 이 운영 프로젝트 하나뿐인지 확인한다.
   · 지금 값: ALLOWED_URLS.production = %(allowed)s
3) 실제 배포본 만들기(운영 접속 정보를 넣어 다시 생성):
   python3 supabase/tools/build_production_bundle.py \\
     --supabase-url https://<운영 ref>.supabase.co \\
     --publishable-key sb_publishable_...
4) 올린 뒤: 본문 sha256 이 위 README 값과 같은지, 응답 헤더에 content-security-policy 가 있는지 확인한다
   (GitHub Pages 는 헤더가 없으므로 meta 태그가 있는지로 확인한다).
5) 대표 확인: 로그인 → 업무 1건 추가 → 새로고침 유지 → 되돌리기 절차(docs/V1.2_GO_LIVE_CHECKLIST.md 8절).
   · 이번 전환은 V1.1 데이터 이관을 하지 않는다(대표가 V1.1에 실제 업무를 쓰지 않았다).
"""


def build_index(src: str, url: str, key: str) -> tuple[str, str]:
    html = src
    if 'name="b-office-csp"' in html or "http-equiv=\"Content-Security-Policy\"" in html:
        raise SystemExit("index.html 에 CSP meta 가 이미 있습니다 — 중복 삽입을 멈춥니다.")
    html = html.replace(
        '<meta charset="utf-8" />',
        '<meta charset="utf-8" />\n<!-- name="b-office-csp" -->\n'
        '<meta http-equiv="Content-Security-Policy" content="' + CSP_META + '" />', 1)
    # DEPLOY_ENV / 허용 서버
    html, n1 = re.subn(r'var DEPLOY_ENV = "(staging|production)";',
                       'var DEPLOY_ENV = "production";', html, count=1)
    if n1 != 1:
        raise SystemExit("DEPLOY_ENV 선언을 찾지 못했습니다.")
    allowed = "[]" if not url else '["' + url + '"]'
    if url:
        # ① 허용목록에서 스테이징 항목을 통째로 지운다(운영 배열 하나만 남긴다).
        html, n2a = re.subn(r"var ALLOWED_URLS = \{[\s\S]*?\n  \};",
                            "var ALLOWED_URLS = {\n    production: " + allowed + "\n  };",
                            html, count=1)
        if n2a != 1:
            raise SystemExit("ALLOWED_URLS 블록을 찾지 못했습니다.")
        # ② 허용목록 검사 문장이 사라진 스테이징 배열을 참조하지 않게 한다.
        html, n2b = re.subn(
            r"var every = \(ALLOWED_URLS\.staging \|\| \[\]\)\.concat\(ALLOWED_URLS\.production \|\| \[\]\);",
            "var every = (ALLOWED_URLS.production || []);", html, count=1)
        if n2b != 1:
            raise SystemExit("ALLOWED_URLS 검사 문장을 찾지 못했습니다.")
        # ③ 환경 배지·연결 정보 라벨의 기본값을 운영으로 바꾼다(2곳).
        html, n2c = re.subn(r">STAGING<", ">PRODUCTION<", html)
        if n2c != 2:
            raise SystemExit("환경 배지 기본값을 찾지 못했습니다(2곳이어야 합니다): " + str(n2c))
        # ④ 운영 번들에 남는 안내 문구·주석에서 스테이징 언급을 지운다.
        html = html.replace("스테이징/운영 주소만 사용할 수 있습니다.", "운영 서버 주소만 사용할 수 있습니다.")
        html = html.replace(
            '     DEPLOY_ENV 를 "production" 으로 바꾼 배포에서는 스테이징 기본값을 쓰지 않는다.',
            '     이 배포는 운영(production)이며 기본 연결은 운영 프로젝트 하나뿐이다.')
        html = html.replace(
            "  // 로컬 페이지에서도 기본은 스테이징이다. 자동 테스트만 ?mock=1 로 테스트 대역을 쓴다.",
            "  // 기본 연결은 운영 서버다. 로컬 자동 테스트만 ?mock=1 로 테스트 대역을 쓴다.")
        # 기본 연결값을 운영 프로젝트로 바꾼다(스테이징 URL·publishable 키가 운영 번들에 남지 않게 한다).
        html, n3 = re.subn(
            r'var CLOUD_DEFAULT = USE_MOCK[\s\S]*?\n\n',
            'var CLOUD_DEFAULT = USE_MOCK\n'
            '    ? LOCAL_DEFAULT\n'
            '    : (DEPLOY_ENV === "production")\n'
            '      ? { url: (ALLOWED_URLS.production[0] || ""), key: ' + repr(key).replace("'", '"') + ' }\n'
            '      : { url: "", key: "" };\n\n',
            html, count=1)
        if n3 != 1:
            raise SystemExit("CLOUD_DEFAULT 를 찾지 못했습니다.")
    else:
        html, n2 = re.subn(r"production: \[[^\]]*\]", "production: " + allowed, html, count=1)
        if n2 != 1:
            raise SystemExit("ALLOWED_URLS.production 을 찾지 못했습니다.")
    return html, allowed


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--supabase-url", default="")
    ap.add_argument("--publishable-key", default="")
    ap.add_argument("--out", default=str(OUT_DEFAULT))
    args = ap.parse_args()
    url = args.supabase_url.strip().rstrip("/")
    key = args.publishable_key.strip()
    if bool(url) != bool(key):
        print("--supabase-url 과 --publishable-key 는 함께 주어야 합니다.", file=sys.stderr)
        return 2
    if url and not re.match(r"^https://[a-z0-9-]+\.supabase\.co$", url):
        print("운영 Supabase 주소 형식이 아닙니다: " + url, file=sys.stderr)
        return 2
    if key and not key.startswith("sb_publishable_"):
        print("publishable 키만 넣을 수 있습니다(secret/service_role 금지).", file=sys.stderr)
        return 2

    stage = STAGE
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)

    src = (REPO / "index.html").read_text(encoding="utf-8")
    html, allowed = build_index(src, url, key)
    idx = html.encode("utf-8")
    sha = hashlib.sha256(idx).hexdigest()
    (stage / "index.html").write_bytes(idx)
    (stage / "_headers").write_text(HEADERS % {"csp": CSP}, encoding="utf-8")
    (stage / "robots.txt").write_text("User-agent: *\nDisallow: /\n", encoding="utf-8")
    mode = "실제 배포본" if url else "구조 검증본(운영 접속 정보 없음 — 배포 불가)"
    (stage / "README-DEPLOY.txt").write_text(README % {
        "mode": mode, "csp": CSP, "size": len(idx), "sha": sha,
        "env": "production", "allowed": allowed}, encoding="utf-8")
    (stage / "GO-LIVE-GATE.txt").write_text(GATE % {
        "status": ("운영 접속 정보가 들어 있습니다." if url else
                   "⚠ 이 묶음은 **구조 검증본**입니다. 운영 Supabase 접속 정보가 없어 앱이 어떤 서버에도 접속하지 않습니다.\n"
                   "   이 상태로 배포하면 로그인 화면에서 '서버 주소가 설정되지 않았습니다' 만 보입니다."),
        "allowed": allowed}, encoding="utf-8")

    # 운영 번들에서 빠져야 하는 것들 — 실수로 들어가면 실패한다
    forbidden = [p for p in stage.rglob("*") if p.name == "http_security_check.html"
                 or p.parent.name == "fixtures" or p.name.startswith("synthetic_backup")]
    if forbidden:
        print("운영 번들에 검수 도구·fixture 가 포함되었습니다: " + str(forbidden), file=sys.stderr)
        return 1

    out = pathlib.Path(args.out)
    if out.exists():
        out.unlink()
    out.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for p in sorted(stage.rglob("*")):
            if p.is_file():
                z.write(p, p.relative_to(stage).as_posix())

    names = [i.filename for i in zipfile.ZipFile(out).infolist()]
    print(out, out.stat().st_size, "bytes")
    print("index.html", len(idx), "bytes  sha256", sha)
    print("files:", ", ".join(names))
    bad = [n for n in names if n == "http_security_check.html" or n.startswith("fixtures/")
           or n.startswith("synthetic_backup")]
    print("검수 도구·fixture 제외:", "OK" if not bad else "FAIL " + str(bad))

    # 운영 접속 정보를 넣은 실제 배포본이면, 스테이징 흔적이 하나도 남지 않았는지 스스로 검사한다.
    leftover = []
    if url:
        text = idx.decode("utf-8")
        markers = [("스테이징 Supabase ref", "adqnpldmoqmzrvzjcwxl"),
                   ("스테이징 publishable 키", "sb_publishable_Ecl2i4qqKmb9C1nOR325wg_IG6g0S4L"),
                   ("스테이징 호스트", "b-office-v12-stg-7q2m"),
                   ("STAGING 배지", "STAGING"),
                   ("staging 문자열(대소문자 무시)", "staging"),
                   ("스테이징(한글) 문자열", "스테이징")]
        for label, marker in markers:
            n = text.lower().count(marker.lower())
            print("스테이징 제거 — %s: %s" % (label, "OK" if n == 0 else "FAIL " + str(n)))
            if n:
                leftover.append(label)
        print("운영 접속 정보 — URL:", "OK" if url in text else "FAIL")
        print("운영 접속 정보 — key:", "OK" if key in text else "FAIL")
        if url not in text or key not in text:
            leftover.append("운영 접속 정보 누락")
        print("CSP meta:", "OK" if ('http-equiv="Content-Security-Policy" content="' + CSP_META + '" />') in text
              else "FAIL")
        print("CSP connect-src:", "OK" if "connect-src 'self' https://*.supabase.co" in text else "FAIL")
    if bad or leftover:
        print("운영 번들 검사 실패:", ", ".join(bad + leftover), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
