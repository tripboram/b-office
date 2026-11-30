#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""V1.2 K1~K5 검증 전체 실행 — 로그·JSON 을 documents/b-office-v1.2-residual-results/ 에 남긴다."""
import json
import os
import pathlib
import subprocess
import sys

REPO = pathlib.Path("/workspace/work/b-office-deploy")
OUT = pathlib.Path("/workspace/documents/b-office-v1.2-residual-results")
OUT.mkdir(parents=True, exist_ok=True)

STEPS = [
    ("browser_residual", [sys.executable, "supabase/tools/browser_test_residual.py"]),
    ("browser_j1", [sys.executable, "supabase/tools/browser_test_j1.py"]),
    ("browser_i1_i5", [sys.executable, "supabase/tools/browser_test_i1_i5.py"]),
    ("browser_i6", [sys.executable, "supabase/tools/browser_test_i6.py"]),
    ("browser_g1_g7", [sys.executable, "supabase/tools/browser_test_g1_g7.py"]),
    ("browser_regression", [sys.executable, "supabase/tools/browser_test_v12.py"]),
    ("migration_dryrun", [sys.executable, "supabase/tools/migration_dryrun.py"]),
    ("negative_tests", [sys.executable, "supabase/tools/negative_tests.py"]),
    ("static_check", [sys.executable, "supabase/tools/sql_static_check.py",
                      "supabase/01_schema.sql", "supabase/02_rpc.sql",
                      "supabase/03_verify_security_and_concurrency.sql",
                      "supabase/04_v12_import_concurrency_protection.sql",
                      "supabase/04_v12_import_concurrency_protection_verify.sql"]),
    ("static_check_rollback", [sys.executable, "supabase/tools/sql_static_check.py",
                               "supabase/01_schema.sql", "supabase/02_rpc.sql",
                               "supabase/04_v12_import_concurrency_protection_rollback.sql"]),
    ("build_04_check", [sys.executable, "supabase/tools/build_04_sql.py", "--check"]),
    ("manifest_check", [sys.executable, "supabase/tools/build_rpc_manifest.py", "--check"]),
    ("panel_manifest_check", [sys.executable, "supabase/tools/sync_panel_manifest.py", "--check"]),
    ("local_pg_verify", [sys.executable, "supabase/tools/local_pg_verify.py"]),
    ("build_staging_bundle", [sys.executable, "supabase/tools/build_staging_bundle.py"]),
    ("package_smoke", [sys.executable, "supabase/tools/https_bundle_smoke.py"]),
    ("csp_check", [sys.executable, "supabase/tools/csp_check.py"]),
]

summary = {}
for name, cmd in STEPS:
    print(f"\n===== {name} =====", flush=True)
    p = subprocess.run(cmd, cwd=str(REPO), capture_output=True, text=True,
                       env={**os.environ, "B_OFFICE_PASSWORD": "test-password-123"})
    log = p.stdout + p.stderr
    (OUT / f"{name}.log").write_text(log, encoding="utf-8")
    tail = [l for l in log.splitlines() if l.startswith("=== ") or l.startswith("총계") or "PASS" in l[:6] or "FAIL " in l[:6]]
    print("\n".join(tail[-6:]) or log[-500:], flush=True)
    summary[name] = {"exit": p.returncode, "tail": tail[-3:]}

(OUT / "run-summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
fails = [k for k, v in summary.items() if v["exit"] != 0]
print("\n===== 요약 =====")
for k, v in summary.items():
    print(f"{'OK  ' if v['exit'] == 0 else 'FAIL'} {k}")
print("실패:", fails if fails else "없음")
sys.exit(0 if not fails else 1)
