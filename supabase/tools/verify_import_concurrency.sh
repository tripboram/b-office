#!/usr/bin/env bash
# =============================================================================
# B. Office V1.2 — 독립 세션 동시성 시험 (스테이징 전용)
#
#   실제 PostgreSQL 세션 2개를 띄워 다음을 확인한다.
#     A. 같은 batch_id + 같은 payload 동시 호출
#        → 한 세션만 적용(inserted 합계 1), 다른 세션은 커밋을 기다렸다가 replayed=true (쓰기 0)
#     B. 같은 batch_id + 다른 payload 동시 호출
#        → 한 세션만 적용, 다른 세션은 batch_payload_mismatch 로 거부, 부분 쓰기 0
#     C. 감사 로그·장부 일관성
#        → activity_logs 의 migration.import 1건 + migration.replay 1건, replay_count=1,
#          migration_batches 행 수가 실행 전보다 정확히 2개 증가
#
#   왜 별도 스크립트인가
#     03_verify_security_and_concurrency.sql 은 단일 세션에서 돌기 때문에 "동시 실행"을 만들 수 없다.
#     진짜 경쟁은 커밋 전 대기(다른 세션)로만 재현된다. 이 스크립트만 실제 행을 커밋한다
#     (스테이징 한정 · 합성 값 · 끝에 정리 SQL 을 안내한다).
#
#   사용법
#     B_OFFICE_STAGING_OK=1 supabase/tools/verify_import_concurrency.sh \
#       "postgresql://postgres@<staging-host>:5432/postgres" <CEO_OWNER_UUID> [--cleanup]
#
#     · 연결 문자열에 **비밀번호를 넣지 않는다.** 실행하면 PGPASSWORD 를 조용히 물어본다
#       (또는 미리 export PGPASSWORD=...). 명령줄·셸 기록에 비밀번호가 남지 않게 하기 위함이다.
#     · <CEO_OWNER_UUID>: private.app_owners 에 등록된 대표 계정 UUID
#     · psql(14+) 이 설치되어 있어야 한다. 실행 전 대상 호스트를 화면에 먼저 찍는다.
#     · --cleanup 을 주면 이 실행이 만든 행(합성 업무·장부·로그)을 지운다.
#
#   종료 코드: 0 = 전부 PASS, 1 = FAIL, 2 = 사용법·환경·안전 오류
# =============================================================================
set -euo pipefail

CONN="${1:-}"
OWNER="${2:-}"
MODE="${3:-}"
ALLOW_CLEANUP=0
[[ "$MODE" == "--cleanup" ]] && ALLOW_CLEANUP=1

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

if [[ -z "$CONN" || -z "$OWNER" ]]; then usage; exit 2; fi

if [[ "${B_OFFICE_STAGING_OK:-}" != "1" ]]; then
  echo "거부: 스테이징 전용 시험입니다. B_OFFICE_STAGING_OK=1 을 환경 변수로 주세요." >&2
  exit 2
fi

command -v psql >/dev/null 2>&1 || { echo "psql 이 필요합니다." >&2; exit 2; }

case "$CONN" in
  *b-office-staging*|*adqnpldmoqmzrvzjcwxl.supabase.co*) ;;
  *)
    echo "거부: 연결 문자열이 b-office-staging 으로 보이지 않습니다." >&2
    echo "      (호스트를 먼저 확인하세요. 운영 DB 에서는 이 시험을 실행하지 않습니다.)" >&2
    exit 2
    ;;
esac

# 비밀번호가 URI 에 박혀 있으면 프로세스 목록·셸 기록에 노출된다.
if [[ "$CONN" =~ :[^/@:]+@ ]]; then
  echo "거부: 연결 문자열에 비밀번호가 들어 있습니다." >&2
  echo "      'postgresql://postgres@host:5432/postgres' 형식으로 주고, 실행 시 입력해 주세요." >&2
  echo "      (불가피하면 B_OFFICE_ALLOW_INLINE_PASSWORD=1 — 권장하지 않음)" >&2
  [[ "${B_OFFICE_ALLOW_INLINE_PASSWORD:-}" == "1" ]] || exit 2
fi

if [[ -z "${PGPASSWORD:-}" ]]; then
  read -rsp "DB 비밀번호(화면에 표시되지 않음): " PGPASSWORD
  echo
  export PGPASSWORD
fi

PSQL=(psql "$CONN" -X -q -t -A -F '|' -v ON_ERROR_STOP=1)

OWNER_CHECK="$("${PSQL[@]}" -c "select count(*) from private.app_owners where user_id = '${OWNER}'::uuid" 2>/dev/null || echo 'ERR')"
if [[ "$OWNER_CHECK" != "1" ]]; then
  echo "거부: owner UUID 가 private.app_owners 에 1행으로 존재하지 않습니다(결과=$OWNER_CHECK)." >&2
  exit 2
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$$"
BATCH_A="conc-a-${STAMP}"
BATCH_B="conc-b-${STAMP}"
LEG_A="conc-a-${STAMP}-t1"
LEG_B="conc-b-${STAMP}-t1"
PAY_A="{\"schema_version\":1,\"tasks\":[{\"legacy_id\":\"${LEG_A}\",\"part_id\":\"CHIEF\",\"title\":\"동시 이관 시험 A ${STAMP}\",\"detail\":null,\"status\":\"open\",\"due_raw\":\"\",\"done_source\":\"concurrency-test\"}]}"
PAY_B1="{\"schema_version\":1,\"tasks\":[{\"legacy_id\":\"${LEG_B}\",\"part_id\":\"CHIEF\",\"title\":\"동시 이관 시험 B-첫번째 ${STAMP}\",\"detail\":null,\"status\":\"open\",\"due_raw\":\"\",\"done_source\":\"concurrency-test\"}]}"
PAY_B2="{\"schema_version\":1,\"tasks\":[{\"legacy_id\":\"${LEG_B}\",\"part_id\":\"CHIEF\",\"title\":\"동시 이관 시험 B-두번째 ${STAMP}\",\"detail\":null,\"status\":\"open\",\"due_raw\":\"\",\"done_source\":\"concurrency-test\"}]}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

session_sql() { # session_sql <file> <batch> <payload> <sleep>
  cat > "$1" <<SQL
begin;
select set_config('request.jwt.claims', '{"sub":"${OWNER}","role":"authenticated"}', true);
set local role authenticated;
select 'R|' || (public.import_local_backup('${2}', '${3}'::jsonb))::text;
select pg_sleep(${4});
commit;
SQL
}

session_sql "$WORK/a.sql" "$BATCH_A" "$PAY_A" 3
session_sql "$WORK/b.sql" "$BATCH_A" "$PAY_A" 0
session_sql "$WORK/c.sql" "$BATCH_B" "$PAY_B1" 3
session_sql "$WORK/d.sql" "$BATCH_B" "$PAY_B2" 0

HOSTINFO="$("${PSQL[@]}" -c "select current_database() || ' @ ' || coalesce(inet_server_addr()::text, 'local')" 2>/dev/null || echo '(연결 확인 생략)')"
BATCHES_BEFORE="$("${PSQL[@]}" -c "select count(*) from private.migration_batches")"
echo "== 대상: ${HOSTINFO}"
echo "== batch A: ${BATCH_A} / batch B: ${BATCH_B}"
echo "== migration_batches 실행 전: ${BATCHES_BEFORE}행"
echo

FAIL=0
chk() { if [[ "$2" == "$3" ]]; then echo "   PASS  $1 ($2)"; else echo "   FAIL  $1 (실제=$2, 기대=$3)"; FAIL=1; fi; }

jsonfield() { grep -o 'R|{.*}' "$1" 2>/dev/null | sed -n "s/.*\"$2\": *\\([^,}]*\\).*/\\1/p" | head -1 | tr -d '"'; }

# ---------------------------------------------------------------- A
echo "A) 같은 batch_id + 같은 payload 동시 호출"
"${PSQL[@]}" -f "$WORK/a.sql" > "$WORK/a.out" 2>&1 &
APID=$!
sleep 0.7
START=$(date +%s)
"${PSQL[@]}" -f "$WORK/b.sql" > "$WORK/b.out" 2>&1 && B_OK=1 || B_OK=0
END=$(date +%s)
B_WAIT=$((END - START))
wait "$APID" || { echo "세션 A 실패:"; cat "$WORK/a.out"; exit 1; }
echo "   A: $(grep -o 'R|{.*}' "$WORK/a.out" || tail -2 "$WORK/a.out")"
echo "   B: $(grep -o 'R|{.*}' "$WORK/b.out" || tail -2 "$WORK/b.out")"

A_REPLAYED="$(jsonfield "$WORK/a.out" replayed)"
B_REPLAYED="$(jsonfield "$WORK/b.out" replayed)"
chk "A 는 최초 적용" "$A_REPLAYED" "false"
chk "B 는 재실행 판정" "$B_REPLAYED" "true"
chk "B 가 A 커밋을 기다림(2초 이상)" "$([[ $B_WAIT -ge 2 ]] && echo yes || echo no)" "yes"
A_ROW="$("${PSQL[@]}" -c "
select
  (select count(*) from public.tasks where legacy_id = '${LEG_A}') || '|' ||
  (select inserted from private.migration_batches where batch_id = '${BATCH_A}') || '|' ||
  (select replay_count from private.migration_batches where batch_id = '${BATCH_A}') || '|' ||
  (select count(*) from public.activity_logs where entity_id = '${BATCH_A}' and action = 'migration.import') || '|' ||
  (select count(*) from public.activity_logs where entity_id = '${BATCH_A}' and action = 'migration.replay')
")"
IFS='|' read -r A_ROWS A_INSERTED A_REPLAY_N A_LOG_IMPORT A_LOG_REPLAY <<< "$A_ROW"
chk "legacy_id 행 1개" "$A_ROWS" "1"
chk "장부 inserted=1" "$A_INSERTED" "1"
chk "장부 replay_count=1" "$A_REPLAY_N" "1"
chk "감사 로그 import 1건" "$A_LOG_IMPORT" "1"
chk "감사 로그 replay 1건" "$A_LOG_REPLAY" "1"
echo

# ---------------------------------------------------------------- B
echo "B) 같은 batch_id + 다른 payload 동시 호출"
"${PSQL[@]}" -f "$WORK/c.sql" > "$WORK/c.out" 2>&1 &
CPID=$!
sleep 0.7
if "${PSQL[@]}" -f "$WORK/d.sql" > "$WORK/d.out" 2>&1; then D_OK=1; else D_OK=0; fi
wait "$CPID" || { echo "세션 C 실패:"; cat "$WORK/c.out"; exit 1; }
echo "   C: $(grep -o 'R|{.*}' "$WORK/c.out" || tail -2 "$WORK/c.out")"
echo "   D: $(grep -o 'R|{.*}' "$WORK/d.out" || tail -2 "$WORK/d.out")"
chk "다른 payload 는 거부" "$D_OK" "0"
chk "거부 사유 batch_payload_mismatch" "$(grep -c 'batch_payload_mismatch' "$WORK/d.out" || true)" "1"
B_ROW="$("${PSQL[@]}" -c "
select
  (select count(*) from public.tasks where legacy_id = '${LEG_B}') || '|' ||
  (select inserted from private.migration_batches where batch_id = '${BATCH_B}') || '|' ||
  (select title from public.tasks where legacy_id = '${LEG_B}')
")"
IFS='|' read -r B_ROWS B_INSERTED B_TITLE <<< "$B_ROW"
chk "legacy_id 행 1개(부분 쓰기 0)" "$B_ROWS" "1"
chk "장부 inserted=1" "$B_INSERTED" "1"
chk "첫 번째 payload 만 반영" "$B_TITLE" "동시 이관 시험 B-첫번째 ${STAMP}"
echo

# ---------------------------------------------------------------- C
echo "C) 장부·감사 로그 불변/증가 확인"
BATCHES_AFTER="$("${PSQL[@]}" -c "select count(*) from private.migration_batches")"
chk "migration_batches +2" "$((BATCHES_AFTER - BATCHES_BEFORE))" "2"
echo

if [[ "$ALLOW_CLEANUP" == "1" ]]; then
  echo "D) 정리(이 실행이 만든 행만)"
  "${PSQL[@]}" -c "
  delete from public.activity_logs
   where entity_id in ('${BATCH_A}', '${BATCH_B}');
  delete from public.tasks where legacy_id in ('${LEG_A}', '${LEG_B}');
  delete from private.migration_batches where batch_id in ('${BATCH_A}', '${BATCH_B}');
  "
  echo "   완료"
else
  cat <<TXT
D) 정리(직접 실행 — 스테이징에서만)
   delete from public.activity_logs where entity_id in ('${BATCH_A}', '${BATCH_B}');
   delete from public.tasks where legacy_id in ('${LEG_A}', '${LEG_B}');
   delete from private.migration_batches where batch_id in ('${BATCH_A}', '${BATCH_B}');
TXT
fi

echo
if [[ "$FAIL" == "0" ]]; then echo "== RESULT: PASS"; exit 0; else echo "== RESULT: FAIL"; exit 1; fi
