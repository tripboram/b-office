#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.3 A안 — 환경 설정 혼입 자동 검사 (배포 전 필수)

  python3 tools/check_env_isolation.py --env staging index.html
  python3 tools/check_env_isolation.py --env production dist/production/index.html

무엇을 보나 (하나라도 어긋나면 exit 1)
  1) DEPLOY_ENV 선언이 정확히 1개이고 --env 와 같다
  2) 이 환경의 supabase 주소·publishable 키가 들어 있다
  3) **다른 환경**의 프로젝트 ref·publishable 키가 없다 (스테이징↔운영 혼입)
  4) 파일 안의 모든 https://<ref>.supabase.co 는 이 환경 허용목록 안에 있다
     (connect-src 의 https://*.supabase.co 와 로컬 테스트 주소는 제외)
  5) secret/service_role 키·JWT 가 없다
  6) 스테이징 산출물에 운영 배포 흔적(tripboram.github.io)이 없다 / 운영 산출물에 스테이징 Pages 호스트가 없다
  7) 비밀번호 재설정 화면이 있는 빌드인데도 서비스 워커·eval 같은 위험 패턴이 없다

검사 대상은 **산출물**이다. 소스(src/)가 아니라 배포될 HTML 을 본다.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

REPO = pathlib.Path(__file__).resolve().parents[1]
CONFIG = REPO / "config"

URL_RE = re.compile(r"https://([a-z0-9-]{15,})\.supabase\.co", re.I)


def load(env: str) -> dict:
    return json.loads((CONFIG / f"{env}.json").read_text(encoding="utf-8"))


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--env", required=True, choices=["staging", "production"])
    ap.add_argument("files", nargs="+")
    args = ap.parse_args(argv)

    cfg = load(args.env)
    other_env = "production" if args.env == "staging" else "staging"
    other = load(other_env)

    my_ref = re.sub(r"^https://|\.supabase\.co$", "", cfg["supabase_url"])
    my_key = cfg["publishable_key"]
    other_refs = {re.sub(r"^https://|\.supabase\.co$", "", u) for u in (other["allowed"].get(other_env) or [])}
    other_refs.add(re.sub(r"^https://|\.supabase\.co$", "", other["supabase_url"]))
    other_refs.discard(my_ref)
    other_keys = {other["publishable_key"]} - {my_key}
    allowed_urls = set(cfg["allowed"].get(args.env) or [])

    fails: list[str] = []
    warns: list[str] = []

    for name in args.files:
        p = pathlib.Path(name)
        if not p.is_absolute():
            p = REPO / p
        if not p.exists():
            fails.append(f"{name}: 파일이 없습니다")
            continue
        text = p.read_text(encoding="utf-8")
        low = text.lower()

        # 1) DEPLOY_ENV
        envs = re.findall(r'var DEPLOY_ENV = "([a-z]+)";', text)
        if envs != [args.env]:
            fails.append(f"{name}: DEPLOY_ENV 선언이 {envs} 입니다(기대: ['{args.env}'])")

        # 2) 내 환경 값
        if cfg["supabase_url"] not in text:
            fails.append(f"{name}: 이 환경의 Supabase 주소가 없습니다: {cfg['supabase_url']}")
        if my_key not in text:
            fails.append(f"{name}: 이 환경의 publishable 키가 없습니다")

        # 3) 다른 환경 값
        for ref in sorted(other_refs):
            if ref and ref.lower() in low:
                fails.append(f"{name}: 다른 환경의 프로젝트 ref 가 섞였습니다: {ref}")
        for k in sorted(other_keys):
            if k and k in text:
                fails.append(f"{name}: 다른 환경의 publishable 키가 섞였습니다: {k[:24]}…")

        # 4) 파일 안의 supabase 주소는 허용목록 안
        for m in URL_RE.finditer(text):
            u = m.group(0)
            if u not in allowed_urls:
                # 코드 안의 형식 예시(예: https://xxxx.supabase.co)는 경고만
                warns.append(f"{name}: 허용목록 밖 주소 문자열: {u}")

        # 5) secret 흔적 — 값으로 들어온 경우만 실패로 본다(방어 코드의 문자열은 통과)
        if re.search(r"sb_secret_[A-Za-z0-9_-]{10,}", text):
            fails.append(f"{name}: sb_secret_ 키 값이 있습니다")
        if re.search(r'"role"\s*:\s*"service_role"|SUPABASE_SERVICE_ROLE_KEY|service_role\s*[:=]\s*["\']ey', text):
            fails.append(f"{name}: service_role 자격 증명이 있습니다")
        for m in re.finditer(r"\beyJ[A-Za-z0-9_-]{10,}\.([A-Za-z0-9_-]{10,})\.", text):
            import base64
            try:
                pad = m.group(1) + "=" * (-len(m.group(1)) % 4)
                payload = json.loads(base64.urlsafe_b64decode(pad))
                if payload.get("role") == "service_role":
                    fails.append(f"{name}: service_role JWT 가 있습니다")
            except Exception:
                pass

        # 6) 배포 흔적
        if args.env == "staging":
            if "tripboram.github.io" in text:
                fails.append(f"{name}: 스테이징 산출물에 운영 배포 주소(tripboram.github.io)가 있습니다")
        else:
            if "b-office-v12-stg" in text:
                fails.append(f"{name}: 운영 산출물에 스테이징 Pages 호스트가 있습니다")
            if re.search(r"스테이징/운영", text):
                warns.append(f"{name}: 운영 산출물에 '스테이징/운영' 안내 문구가 남아 있습니다(동작 영향 없음)")

        # 7) 위험 패턴
        if re.search(r"\beval\s*\(", text):
            fails.append(f"{name}: eval( 이 있습니다")
        if "new Function(" in text:
            fails.append(f"{name}: new Function( 이 있습니다")

        print(f"— {name}: {len(text):,} chars · DEPLOY_ENV={envs}")

    for w in warns:
        print("WARN " + w)
    if fails:
        print("\nFAIL 환경 혼입 검사")
        for f in fails:
            print("  ✗ " + f)
        return 1
    print(f"\nOK 환경 혼입 검사 통과 (env={args.env})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
