#!/usr/bin/env bash
# =============================================================================
# B. Office V1.2 — 동시 이관 시험 (TASK A: 같은 batch_id, 별도 세션 2개)
#
#   확인하는 것
#     ① 같은 batch_id 로 **동시에** 들어온 두 호출 중 한쪽만 적용한다(합계 inserted = 1).
#     ② 다른 쪽은 첫 세션이 커밋될 때까지 **기다렸다가** replayed=true 로 돌아온다(쓰기 0).
#     ③ tasks 의 legacy_id 는 1행, 장부의 replay_count = 1.
#
#   왜 별도 스크립트인가
#     03_verify_security_and_concurrency.sql 은 단일 세션에서 돌기 때문에 "동시 실행"을 만들 수 없다.
#     진짜 경쟁은 커밋 전 대기(다른 세션)로만 재현된다. 이 스크립트만 실제 행을 커밋한다
#     (스테이징 한정 · 합성 값 · 끝에 정리 SQL 을 안내한다).
#
#   사용법
#     B_OFFICE_STAGING_OK=1 supabase/tools/verify_import_concurrency.sh \
#       "postgresql://postgres:<비밀번호>@<staging host>:5432/postgres" <CEO_OWNER_UUID> [--cleanup]
#
#     · 연결 문자열: Supabase > Project Settings > Database > Connection string(URI)
#     · <CEO_OWNER_UUID>: private.app_owners 에 등록된 대표 계정 UUID
#     · psql(14+) 이 설치되어 있어야 한다. 실행 전 대상 호스트를 화면에 먼저 찍는다.
#     · --cleanup 을 주면 이 실행이 만든 행(합성 업무 1 + 장부 1)을 지운다.
#
#   종료 코드: 0 = 전부 PASS, 1 = FAIL, 2 = 사용법·환경 오류
# =============================================================================
set -euo pipefail

CONN="${1:-}"
OWNER="${2:-}"
MODE="${3:-}"
ALLOW_CLEANUP=0
[[ "$MODE" == "--cleanup" ]] && ALLOW_CLEANUP=1

if [[ -z "$CONN" || -z "$OWNER" ]]; then
  sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

if [[ "${B_OFFICE_STAGING_OK:-}" != "1" ]]; then
  echo "거부: 스테이징 전용 시험입니다. B_OFFICE_STAGING_OK=1 을 환경 변수로 주세요." >&2
  exit 2
fi

command -v psql >/dev/null 2>&1 || { echo "psql 이 필요합니다." >&2; exit 2; }

case "$CONN" in
  *b-office-staging*|*adqnpldmoqmzrvjcwxl*) ;;
  *)
    echo "거부: 연결 문자열이 b-office-staging 으로 보이지 않습니다." >&2
    echo "      (호스트를 먼저 확인하세요. 운영 DB 에서는 이 시험을 실행하지 않습니다.)" >&2
    exit 2
    ;;
esac

PSQL=(psql "$CONN" -X -q -t -A -F '|' -v ON_ERROR_STOP=1)

STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$$"
BATCH="conc-${STAMP}"
LEGACY="conc-${STAMP}-t1"
PAYLOAD="{\"schema_version\":1,\"tasks\":[{\"legacy_id\":\"${LEGACY}\",\"part_id\":\"CHIEF\",\"title\":\"동시 이관 시험 ${STAMP}\",\"detail\":null,\"status\":\"open\",\"due_raw\":\"\",\"done_source\":\"concurrency-test\"}]}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/a.sql" <<SQL
begin;
select set_config('request.jwt.claims', '{"sub":"${OWNER}","role":"authenticated"}', true);
set local role authenticated;
select 'A|' || (public.import_local_backup('${BATCH}', '${PAYLOAD}'::jsonb))::text;
select pg_sleep(3);
commit;
SQL

cat > "$WORK/b.sql" <<SQL
begin;
select set_config('request.jwt.claims', '{"sub":"${OWNER}","role":"authenticated"}', true);
set local role authenticated;
select 'B|' || (public.import_local_backup('${BATCH}', '${PAYLOAD}'::jsonb))::text;
commit;
SQL

HOSTINFO="$("${PSQL[@]}" -c "select current_database() || ' @ ' || coalesce(inet_server_addr()::text, 'local')" 2>/dev/null || echo '(연결 확인 생략)')"
echo "== 대상: ${HOSTINFO}"
echo "== batch_id: ${BATCH}"
echo "== legacy_id: ${LEGACY}"
echo

echo "① 세션 A 시작(적용 + 3초 대기 후 커밋)"
"${PSQL[@]}" -f "$WORK/a.sql" > "$WORK/a.out" 2>&1 &
APID=$!

sleep 0.7

echo "② 세션 B 시작(같은 batch_id · A 커밋 전)"
START=$(date +%s)
if "${PSQL[@]}" -f "$WORK/b.sql" > "$WORK/b.out" 2>&1; then B_OK=1; else B_OK=0; fi
END=$(date +%s)
B_WAIT=$((END - START))

wait "$APID" || { echo "세션 A 실패:"; cat "$WORK/a.out"; exit 1; }

echo "   A: $(grep -o 'A|{.*}' "$WORK/a.out" || cat "$WORK/a.out")"
echo "   B: $(grep -o 'B|{.*}' "$WORK/b.out" || cat "$WORK/b.out")"
echo "   B 대기 시간: ${B_WAIT}s (A 커밋 전 대기했다면 2s 이상)"
echo

echo "③ 결과 검증"
ROW="$("${PSQL[@]}" -c "
select
  (select pg_catalog.count(*) from public.tasks t
    where t.legacy_id = '${LEGACY}') as tasks_rows,
  (select pg_catalog.count(*) from public.tasks t
    where t.legacy_id = '${LEGACY}' and t.deleted_at is null) as live_rows,
  (select b.tasks_in from private.migration_batches b where b.batch_id = '${BATCH}') as tasks_in,
  (select b.inserted from private.migration_batches b where b.batch_id = '${BATCH}') as inserted,
  (select b.replay_count from private.migration_batches b where b.batch_id = '${BATCH}') as replay_count
")"
echo "   tasks_rows|live_rows|tasks_in|inserted|replay_count = ${ROW}"

IFS='|' read -r T_ROWS LIVE TASKS_IN INSERTED REPLAY <<< "$ROW"

A_REPLAYED=$(grep -o 'A|{.*}' "$WORK/a.out" | sed -n 's/.*"replayed": *\(true\|false\).*/\1/p' | head -1)
B_REPLAYED=$(grep -o 'B|{.*}' "$WORK/b.out" | sed -n 's/.*"replayed": *\(true\|false\).*/\1/p' | head -1)

FAIL=0
chk() { # chk "설명" "실제" "기대"
  if [[ "$2" == "$3" ]]; then echo "   PASS  $1 ($2)"; else echo "   FAIL  $1 (실제=$2, 기대=$3)"; FAIL=1; fi
}
chk "적용은 한 번만(합계 inserted)"      "$INSERTED"  "1"
chk "세션 A 는 최초 적용"                "$A_REPLAYED" "false"
chk "세션 B 는 재실행으로 판정"          "$B_REPLAYED" "true"
chk "legacy_id 행은 1개"                 "$T_ROWS"    "1"
chk "살아있는 행 1개"                    "$LIVE"      "1"
chk "장부 replay_count=1"                "$REPLAY"    "1"
if [[ "$B_WAIT" -ge 2 ]]; then echo "   PASS  B 가 A 커밋을 기다렸다 (${B_WAIT}s >= 2s)"; else echo "   FAIL  B 가 기다리지 않았다 (${B_WAIT}s)"; FAIL=1; fi

echo
if [[ "$ALLOW_CLEANUP" == "1" ]]; then
  echo "④ 정리(이 실행이 만든 행만)"
  "${PSQL[@]}" -c "
  delete from public.activity_logs l
   where l.action in ('migration.import','migration.replay')
     and l.entity_id = '${BATCH}';
  delete from public.tasks t where t.legacy_id = '${LEGACY}';
  delete from private.migration_batches b where b.batch_id = '${BATCH}';
  "
  echo "   완료"
else
  cat <<TXT
④ 정리(직접 실행 — 스테이징에서만)
   delete from public.activity_logs where action in ('migration.import','migration.replay') and entity_id = '${BATCH}';
   delete from public.tasks where legacy_id = '${LEGACY}';
   delete from private.migration_batches where batch_id = '${BATCH}';
TXT
fi

echo
if [[ "$FAIL" == "0" ]]; then echo "== RESULT: PASS"; exit 0; else echo "== RESULT: FAIL"; exit 1; fi
