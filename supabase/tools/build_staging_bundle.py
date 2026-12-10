#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.2 — Cloudflare Pages Direct Upload 루트 ZIP 생성 (스테이징 배포용)

  python3 supabase/tools/build_staging_bundle.py
  → documents/b-office-v1.2-staging-https-bundle.zip
  → 스모크 확인용으로 압축을 풀어 .tmp/https-bundle-check/ 에 둔다(https_bundle_smoke.py 가 읽는다).

이 ZIP 은 **스테이징 검수용**이다. 운영 배포는 CEO 승인 뒤에만 한다.
ZIP 안에 상위 폴더가 없어야 index.html 이 사이트 루트가 된다.
"""
from __future__ import annotations

import hashlib
import pathlib
import sys
import shutil
import zipfile

REPO = pathlib.Path(__file__).resolve().parents[2]
WS = REPO.parents[1] if (REPO.parents[1] / "documents").exists() else pathlib.Path("/workspace")
OUT = WS / "documents" / "b-office-v1.2-staging-https-bundle.zip"
STAGE = WS / ".tmp" / "https-bundle-stage"
SMOKE = WS / ".tmp" / "https-bundle-check"

HEADERS = """# B. Office V1.2 스테이징 — 보안 응답 헤더 (Cloudflare Pages / Netlify 공통 _headers 형식)
# CSP 는 **서비스 루트(/)와 index.html 에만** 건다. 검사 패널(http_security_check.html)은 사용자가 입력한
# 주소로 요청하는 QA 도구라 CSP 예외로 둔다 — 운영 번들에는 이 패널이 아예 들어가지 않는다.
# 검증: supabase/tools/csp_check.py (헤더·meta 두 방식 모두, 위반 0)
/*
  X-Robots-Tag: noindex, nofollow
  Referrer-Policy: no-referrer
  X-Content-Type-Options: nosniff
  X-Frame-Options: DENY
  Permissions-Policy: camera=(), microphone=(), geolocation=(), payment=()
  Cross-Origin-Opener-Policy: same-origin
/
  Content-Security-Policy: %(csp)s
/index.html
  Content-Security-Policy: %(csp)s
"""

CSP = ("default-src 'self'; "
       "script-src 'self' 'unsafe-inline'; "
       "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; "
       "font-src 'self' data: https://cdn.jsdelivr.net; "
       "img-src 'self' data:; "
       "connect-src 'self' https://*.supabase.co; "
       "object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")

README = """B. Office V1.2 — HTTPS 스테이징 배포 묶음 (검수본 · 2026-11-30 K1~K5 반영)
=====================================================================

무엇인가
  대표가 iPhone Safari 만으로 스테이징 검사를 하기 위해 정적 호스팅에 올리는 파일 묶음입니다.
  이 앱은 스테이징 Supabase(https://adqnpldmoqmzrvzjcwxl.supabase.co)만 사용하도록 고정되어 있습니다.

들어 있는 것
  index.html                          스테이징 앱 (이미지·캐릭터 base64 내장)
  http_security_check.html            HTTP 보안·배치 동시성 검사 패널 (QA 도구)
  fixtures/synthetic_backup_v1.json   이전 검토용 합성 백업 (실제 업무 데이터 아님)
  _headers                            보안 헤더 6종 + CSP(서비스 루트·index.html) — 이번 판에서 켰습니다
  robots.txt                          수집 차단
  README-DEPLOY.txt                   이 문서

올리는 방법 (CEO)
  Cloudflare 대시보드 > Workers & Pages > b-office-v12-stg-7q2m > Create deployment
  → 이 ZIP 파일을 그대로 올립니다(압축 안에 상위 폴더가 없어야 index.html 이 사이트 루트가 됩니다).

올린 뒤 확인 (자동으로 할 수 있는 것)
  · 본문: `curl -s https://b-office-v12-stg-7q2m.pages.dev/ | sha256sum`
      이번 판 index.html = %(sha)s  (%(size)s bytes)
  · 헤더: `curl -sI https://b-office-v12-stg-7q2m.pages.dev/`
      x-frame-options: DENY · permissions-policy: … · cross-origin-opener-policy: same-origin
      referrer-policy: no-referrer · x-content-type-options: nosniff · x-robots-tag: noindex
      content-security-policy: (이번 판부터 있음 — 서비스 루트와 index.html)

이번 판에서 달라진 것 (K1~K5)
  · K1 — 이관 승인 뒤 서버 확인에서 401·403·503·네트워크 실패를 '행 없음'으로 오판하지 않습니다.
      확인하지 못하면 '확인 대기'로 두고, 연결이 돌아오면 다시 확인한 뒤에만 완료로 표시합니다.
  · K1 — 업무를 수정하는 도중 서버 행이 사라졌으면(404·0행·삭제) 자동 완료하지 않고
      '확인 필요'로 남깁니다. 승인한 원본 값은 그대로 보존되며, 아래에서 직접 고릅니다.
  · K1 — 서버에 행이 있다는 것과 승인한 값(제목·완료·파트·기한)이 반영됐다는 것을 따로 확인합니다.
      값이 다르면 '확인 필요'로 남기고 [승인한 값으로 다시 쓰기] / [서버 값 사용] 중에서 고릅니다.
  · K2 — 이관 결과 창에 '검토·선택 요약'을 추가했습니다.
      위 숫자(신규·변경·보호·그대로·설정 저장)는 **이번에 서버로 보낸 항목만** 셉니다.
      같아서 보내지 않은 업무·서버 값 유지를 고른 업무·빈 값 설정은 그 숫자에 없고, 요약에 따로 보입니다.
  · K2 — 서버에 행도 없고 값도 비어 있는 설정은 보내지 않습니다(불필요한 빈 설정 행 방지).
  · K4 — iPhone 에서 메모칸을 탭했을 때 키보드에 가리지 않도록 입력칸을 보이는 영역 안으로 옮깁니다.
      키보드가 올라온 동안 복사 버튼 영역은 조금 작아지지만 그대로 누를 수 있습니다.
      확대(핀치 줌)를 막지 않습니다 — user-scalable/maximum-scale 을 쓰지 않습니다.

스테이징 SQL — 지금은 실행할 것이 없습니다
  01~04 는 이미 적용되어 있고 이번 판에서 SQL 을 바꾸지 않았습니다. 다시 실행하지 않습니다.
  테스트 데이터 정리는 별도 승인 뒤 `supabase/proposals/cleanup_staging_test_data.sql` 로만 합니다
  (읽기 전용 확인: 같은 폴더의 cleanup_staging_test_data_preview.sql).

대표가 직접 볼 것 (iPhone Safari, 2분)
  1. 이관 후속 배너: 반영 n/N · 포기 · 확인 필요 · 확인 대기 가 나뉘어 보이는지.
     '확인 필요'가 남아 있으면 이관 완료로 표시되지 않는지.
  2. 업무 창에서 메모칸을 탭 → 키보드가 올라와도 입력칸이 보이는지, 복사 버튼이 보이고 눌리는지.
  3. 이관 결과 창을 열어 '검토·선택 요약'이 보이는지(숫자가 무엇을 세는지 함께 표시).
"""


def main(argv=None) -> int:
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(OUT), help="ZIP 출력 경로(기본: documents/b-office-v1.2-staging-https-bundle.zip)")
    _args = ap.parse_args(argv)
    out_path = pathlib.Path(_args.out)
    # V1.3 A안 — 산출물은 tools/build_v13.py 가 src/ + config/staging.json 으로 만든다.
    # (dev 루트 index.html 을 그대로 쓰지 않는다: 오래된 산출물이 ZIP 에 들어가는 것을 막는다)
    sys.path.insert(0, str(REPO / "tools"))
    import build_v13
    if STAGE.exists():
        shutil.rmtree(STAGE)
    (STAGE / "fixtures").mkdir(parents=True)
    (STAGE / "index.html").write_text(build_v13.build("staging"), encoding="utf-8")
    shutil.copy2(REPO / "supabase/tools/http_security_check.html", STAGE / "http_security_check.html")
    shutil.copy2(REPO / "supabase/tools/fixtures/synthetic_backup_v1.json", STAGE / "fixtures/synthetic_backup_v1.json")
    (STAGE / "_headers").write_text(HEADERS % {"csp": CSP}, encoding="utf-8")
    (STAGE / "robots.txt").write_text("User-agent: *\nDisallow: /\n", encoding="utf-8")

    idx = (STAGE / "index.html").read_bytes()
    sha = hashlib.sha256(idx).hexdigest()
    (STAGE / "README-DEPLOY.txt").write_text(README % {"sha": sha, "size": len(idx)}, encoding="utf-8")

    if out_path.exists():
        out_path.unlink()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED) as z:
        for p in sorted(STAGE.rglob("*")):
            if p.is_file():
                z.write(p, p.relative_to(STAGE).as_posix())

    if SMOKE.exists():
        shutil.rmtree(SMOKE)
    shutil.copytree(STAGE, SMOKE)

    print(out_path, out_path.stat().st_size, "bytes")
    print("index.html", len(idx), "bytes  sha256", sha)
    for i in zipfile.ZipFile(out_path).infolist():
        print(f"  {i.filename}  {i.file_size}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
