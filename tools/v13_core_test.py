#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
B. Office V1.3a — 수신함 파서·분류·검증 로직 단위 검증 (quickjs, 브라루저 없이)

  python3 tools/v13_core_test.py

src/v13-core.js 는 DOM 을 쓰지 않으므로 그대로 실행해 검증할 수 있다.
여기서 확인하는 것: 블록 분리·메타 해석·자동 분류·기간/위험도 검증·dedupe/해시 결정성·
중복/변경 판정·저장 payload·마크다운 XSS escape.
"""
from __future__ import annotations

import json
import pathlib
import sys

try:
    import quickjs
except ImportError:
    print("quickjs 가 필요합니다: python3 -m pip install quickjs", file=sys.stderr)
    raise SystemExit(2)

ROOT = pathlib.Path(__file__).resolve().parents[1]
CORE = (ROOT / "src" / "v13-core.js").read_text(encoding="utf-8")

TESTS = r"""
var R = [];
function ok(name, cond, detail) { R.push({name: name, ok: !!cond, detail: detail === undefined ? "" : String(detail)}); }
function eq(name, a, b) { ok(name, JSON.stringify(a) === JSON.stringify(b), JSON.stringify(a) + " != " + JSON.stringify(b)); }

var C = BOfficeDeskCore;

/* 1. 두 블록 분리 + 메타 + 본문 */
var two = [
  "@@ kind: report",
  "@@ 부서: BUSINESS",
  "@@ 유형: 주간보고",
  "@@ 제목: 폴라보 12월 1주차",
  "@@ 기간: 2026-12-05 ~ 2026-12-11",
  "---",
  "## 완료",
  "- 계약 조건 확인",
  "@@@",
  "@@ kind: approval",
  "@@ 제목: 돌봄 일정 확정",
  "@@ 위험도: medium",
  "---",
  "확정안을 승인해 주세요."
].join("\n");
var p = C.parseItems(two);
ok("블록 2개 분리", p.items.length === 2, p.items.length);
ok("1번 kind=report", p.items[0].kind === "report");
ok("1번 부서=BUSINESS", p.items[0].dept === "BUSINESS");
ok("1번 유형=weekly", p.items[0].rkind === "weekly", p.items[0].rkind);
ok("1번 기간 시작", p.items[0].periodStart === "2026-12-05", p.items[0].periodStart);
ok("1번 기간 끝", p.items[0].periodEnd === "2026-12-11");
ok("1번 본문에 제목 없음", p.items[0].body.indexOf("제목") < 0);
ok("1번 본문 유지", p.items[0].body.indexOf("- 계약 조건 확인") >= 0, p.items[0].body);
ok("2번 kind=approval", p.items[1].kind === "approval");
ok("2번 위험도 medium", p.items[1].risk === "medium");
ok("2번 오류 없음", p.items[1].errors.length === 0, p.items[1].errors.join(","));

/* 2. 자동 분류 */
var a = C.parseItems("@@ 제목: 지원사업 참여 승인 요청\n\n진행 여부를 결정해 주세요.").items[0];
ok("자동 분류 → approval", a.kind === "approval", a.kind + "/" + a.kindReason);
ok("자동 분류 표시", a.kindAuto === true);
var b = C.parseItems("@@ 제목: 이번 주 실적 정리\n\n매출 현황 보고입니다.").items[0];
ok("자동 분류 → report", b.kind === "report", b.kind);
ok("부서 자동: 사업", b.dept === "BUSINESS", b.dept + "/" + b.deptReason);
var c2 = C.parseItems("@@ 제목: 가계부 정산\n\n카드 비용 정리").items[0];
ok("부서 자동: 재무", c2.dept === "FINANCE", c2.dept);

/* 3. 메타 없이 붙여넣기 */
var plain = C.parseItems("# 제목줄입니다\n본문 첫 줄\n둘째 줄").items[0];
ok("메타 없음 → 보고서", plain.kind === "report");
ok("메타 없음 → 제목은 첫 줄", plain.title === "제목줄입니다", plain.title);
ok("메타 없음 → 제목 자동 표시", plain.titleAuto === true);

/* 4. 검증 */
var longTitle = C.parseItems("@@ 제목: " + new Array(210).join("가") + "\n본문").items[0];
ok("제목 200자 초과 거부", longTitle.errors.join(",").indexOf("200") >= 0, longTitle.errors.join(","));
var noBody = C.parseItems("@@ kind: report\n@@ 제목: 본문없음").items[0];
ok("보고서 본문 없음 거부", noBody.errors.length === 1, noBody.errors.join(","));
var badRisk = C.parseItems("@@ kind: approval\n@@ 제목: 승인\n@@ 위험도: critical\n본문").items[0];
ok("위험도 오류 거부", badRisk.errors.join(",").indexOf("위험도") >= 0, badRisk.errors.join(","));
var badPeriod = C.parseItems("@@ 제목: 기간\n@@ 기간: 2026-13-40\n본문").items[0];
ok("잘못된 날짜 거부", badPeriod.errors.length >= 1, badPeriod.errors.join(","));
var revPeriod = C.parseItems("@@ 제목: 기간\n@@ 기간: 2026-12-20 ~ 2026-12-01\n본문").items[0];
ok("역순 기간 거부", revPeriod.errors.join(",").indexOf("늦") >= 0, revPeriod.errors.join(","));
var badKey = C.parseItems("@@ 제목: 키\n@@ dedupe: short\n본문").items[0];
ok("짧은 dedupe 거부", badKey.errors.join(",").indexOf("dedupe") >= 0, badKey.errors.join(","));
var unknownMeta = C.parseItems("@@ 제목: x\n@@ 알수없는키: 1\n본문").items[0];
ok("모르는 메타는 경고", unknownMeta.warnings.join(",").indexOf("알수없는키") >= 0, unknownMeta.warnings.join(","));

/* 5. dedupe/해시 결정성 */
var x1 = C.parseItems("@@ 제목: 같은 제목\n본문 A").items[0];
var x2 = C.parseItems("@@ 제목: 같은 제목\n본문 A\n\n").items[0];
ok("같은 내용 → 같은 dedupe", x1.dedupeKey === x2.dedupeKey, x1.dedupeKey + " / " + x2.dedupeKey);
ok("같은 내용 → 같은 해시", x1.contentHash === x2.contentHash);
var x3 = C.parseItems("@@ 제목: 같은 제목\n본문 B").items[0];
ok("내용 바뀌면 해시 달라짐", x1.contentHash !== x3.contentHash);
ok("내용 바뀌어도 dedupe 같음", x1.dedupeKey === x3.dedupeKey);
var g = C.parseItems("@@ 제목: 키 지정\n@@ dedupe: report-2026-w49\n본문").items[0];
ok("지정 dedupe 유지", g.dedupeKey === "report-2026-w49", g.dedupeKey);

/* 6. 서버 상태 판정 */
var n1 = C.parseItems("@@ 제목: 신규\n본문").items[0];
C.applyServerState(n1, null);
ok("서버 없음 → 신규", n1.status === "new", n1.status);
var dup = C.parseItems("@@ 제목: 신규\n본문").items[0];
C.applyServerState(dup, {target_id: "u1", target_version: 3, content_hash: dup.contentHash});
ok("같은 해시 → 중복", dup.status === "duplicate", dup.status);
ok("중복 target_version 보존", dup.server.target_version === 3);
var chg = C.parseItems("@@ 제목: 신규\n본문").items[0];
C.applyServerState(chg, {target_id: "u1", target_version: 2, content_hash: "deadbeefdeadbeef"});
ok("다른 해시 → 변경", chg.status === "changed", chg.status);
var errIt = C.parseItems("@@ kind: report\n@@ 제목: 본문없음").items[0];
C.applyServerState(errIt, null);
ok("오류 항목은 error", errIt.status === "error", errIt.status);

/* 7. 요약 */
var items = C.parseItems(two).items;
items.forEach(function (it) { C.applyServerState(it, null); });
items[0].include = true; items[1].include = true;
var s = C.summarize(items);
eq("요약 total", s.total, 2);
eq("요약 new", s.new, 2);
eq("요약 selected", s.selected, 2);
items[1].include = false;
eq("체크 해제 반영", C.summarize(items).selected, 1);

/* 8. payload */
var rp = C.buildPayload(C.parseItems("@@ kind: report\n@@ 제목: 보고\n@@ 유형: 주간\n@@ 기간: 2026-12-01 ~ 2026-12-07\n본문").items[0]);
eq("report payload kind", rp.report_kind, "weekly");
eq("report payload 시작", rp.period_start, "2026-12-01");
ok("report payload 에 body", rp.body_md === "본문", rp.body_md);
var ap = C.buildPayload(C.parseItems("@@ kind: approval\n@@ 제목: 승인\n@@ 위험도: high\n@@ 마감: 2026-12-20\n본문 요약").items[0]);
eq("approval risk", ap.risk_level, "high");
eq("approval expires", ap.expires_at, "2026-12-20T23:59:59+09:00");
eq("approval summary", ap.summary, "본문 요약");

/* 9. 마크다운 & XSS */
var md = C.renderMarkdown("## 제목\n- 하나\n- 둘\n**굵게** `코드` [링크](https://example.com/a?b=1)");
ok("md h2", md.indexOf("<h2>제목</h2>") >= 0, md);
ok("md ul", md.indexOf("<ul><li>하나</li><li>둘</li></ul>") >= 0, md);
ok("md bold", md.indexOf("<b>굵게</b>") >= 0, md);
ok("md code", md.indexOf("<code>코드</code>") >= 0, md);
ok("md 링크", md.indexOf('href="https://example.com/a?b=1"') >= 0, md);
var xss1 = C.renderMarkdown("<script>alert(1)</script>");
ok("script escape", xss1.indexOf("<script>") < 0 && xss1.indexOf("&lt;script&gt;") >= 0, xss1);
var xss2 = C.renderMarkdown('<img src=x onerror="alert(1)">');
ok("img escape", xss2.indexOf("<img") < 0, xss2);
var xss3 = C.renderMarkdown("[클릭](javascript:alert(1))");
ok("javascript: 링크 차단", xss3.indexOf("javascript:") < 0 || xss3.indexOf("<a ") < 0, xss3);
var quote = C.renderMarkdown('"인용" & <b>');
ok("따옴표·앰퍼샌드 escape", quote.indexOf("&quot;인용&quot; &amp; &lt;b&gt;") >= 0, quote);

/* 10. 상태 라벨 */
eq("라벨 신규", C.statusLabel("new"), "신규");
eq("라벨 중복", C.statusLabel("duplicate"), "중복(변경 없음)");

/* 11. V1.3b — 4인 에이전트 출처 배지·마감일 배지·오늘 액션 요약 */
ok("AGENTS 4명", C.AGENTS.length === 4 && C.AGENTS.map(function (a) { return a.key; }).join(",") === "bella,cel,dot,muse", C.AGENTS.length);
var muse = C.mainAgentOf("MEDIA");
ok("뮤즈 = MEDIA 메인", !!muse && muse.key === "muse" && muse.name === "뮤즈", muse && muse.key);
ok("MEDIA 가 아닌 파트엔 메인 없음", C.mainAgentOf("FINANCE") === null);
eq("metadata.agent=muse → ⚡ 뮤즈", C.agentOf({ metadata: { agent: "muse" }, source: "pickle" }).label, "⚡ 뮤즈");
eq("metadata.agent=dot → 닷", C.agentOf({ metadata: { agent: "dot" } }).name, "닷");
eq("metadata.agent=celeste → 셀", C.agentOf({ metadata: { agent: "celeste" } }).key, "cel");
eq("metadata.agent=벨라 → bella", C.agentOf({ metadata: { agent: "벨라" } }).key, "bella");
eq("agent 없음·source=pickle → 벨라", C.agentOf({ source: "pickle" }).key, "bella");
eq("agent 없음·source=gpt → 셀", C.agentOf({ source: "gpt" }).key, "cel");
eq("source=web → 직접", C.agentOf({ source: "web" }).key, "ceo");
eq("출처 없음 → 직접", C.agentOf({}).key, "ceo");
eq("출처 배지 tone", C.agentOf({ metadata: { agent: "muse" } }).tone, "muse");

eq("마감 지남", C.dueState("2026-12-27", "2026-12-28").state, "over");
eq("마감 지남 라벨", C.dueState("2026-12-27", "2026-12-28").label, "지남");
eq("마감 오늘", C.dueState("2026-12-28", "2026-12-28").state, "today");
eq("마감 예정", C.dueState("2026-12-29", "2026-12-28").state, "soon");
ok("마감 없음 → null", C.dueState("", "2026-12-28") === null);
var db1 = C.dueBadge({ dueDate: "2026-12-28" }, "2026-12-28");
eq("dueBadge 오늘 문구", db1 && db1.text, "12/28 오늘");
var db2 = C.dueBadge({ dueDate: "2027-01-05" }, "2026-12-28");
eq("dueBadge 예정 문구", db2 && db2.text, "01/05 예정");
ok("dueBadge 날짜 없으면 null", C.dueBadge({ due: "매일" }, "2026-12-28") === null);

var cnt = C.actionCounts([
  { done: false, assignee: "ceo", dueDate: "2026-12-28" },
  { done: false, assignee: "ceo", dueDate: "2026-12-27" },
  { done: false, assignee: "ceo", dueDate: "2026-12-29" },
  { done: false, assignee: "pickle", dueDate: "2026-12-20" },
  { done: true, assignee: "ceo", dueDate: "2026-12-20" },
  { done: false, assignee: "ceo" }
], "2026-12-28");
eq("내가 체크할 일 4건(미완료 ceo)", cnt.mine, 4);
eq("오늘 마감 3건(due<=today 미완료)", cnt.today, 3);
eq("빈 목록은 0건", C.actionCounts([], "2026-12-28"), { mine: 0, today: 0 });

/* 12. V1.3d — 승인(in_progress)·완료(done)·보류(blocked)·패스(archived) 4단 결정 */
eq("결정 버튼 4개", C.DECISIONS.map(function (d) { return d.label + "=" + d.status; }), ["승인=in_progress", "완료=done", "보류=blocked", "패스=archived"]);
eq("결정 버튼 배지", C.DECISIONS.map(function (d) { return d.badge; }), ["승인됨", "완료", "보류", "패스"]);
eq("결정 키", C.DECISIONS.map(function (d) { return d.key; }), ["approve", "complete", "hold", "pass"]);
eq("status 없음 + done=true → done", C.taskStatus({ done: true }), "done");
eq("status 없음 + done=false → open", C.taskStatus({ done: false }), "open");
eq("status=in_progress 우선", C.taskStatus({ status: "in_progress", done: false }), "in_progress");
eq("status=blocked 우선", C.taskStatus({ status: "blocked", done: false }), "blocked");
eq("status=archived 우선", C.taskStatus({ status: "archived", done: true }), "archived");
ok("open 만 미결정", C.isUndecided({ status: "open" }) === true && C.isDecided({ status: "open" }) === false);
ok("in_progress(승인)는 결정 완료", C.isUndecided({ status: "in_progress" }) === false && C.isDecided({ status: "in_progress" }) === true);
ok("done·blocked·archived 모두 결정", C.isDecided({ status: "done" }) && C.isDecided({ status: "blocked" }) && C.isDecided({ status: "archived" }));
eq("같은 버튼 다시 → open (승인)", C.nextDecisionStatus("in_progress", "in_progress"), "open");
eq("같은 버튼 다시 → open (완료)", C.nextDecisionStatus("done", "done"), "open");
eq("같은 버튼 다시 → open (보류)", C.nextDecisionStatus("blocked", "blocked"), "open");
eq("같은 버튼 다시 → open (패스)", C.nextDecisionStatus("archived", "archived"), "open");
eq("다른 결정으로 전환 (승인→완료)", C.nextDecisionStatus("in_progress", "done"), "done");
eq("다른 결정으로 전환 (완료→보류)", C.nextDecisionStatus("done", "blocked"), "blocked");
eq("다른 결정으로 전환 (보류→패스)", C.nextDecisionStatus("blocked", "archived"), "archived");
eq("미결정→승인", C.nextDecisionStatus("open", "in_progress"), "in_progress");
eq("statusBadge: open → null", C.statusBadge({ status: "open" }), null);
eq("statusBadge: in_progress → 승인됨(파랑 approve)", C.statusBadge({ status: "in_progress" }), { key: "approve", status: "in_progress", label: "승인됨" });
eq("statusBadge: done → 완료(초록 complete)", C.statusBadge({ status: "done" }), { key: "complete", status: "done", label: "완료" });
eq("statusBadge: blocked → 보류", C.statusBadge({ status: "blocked" }), { key: "hold", status: "blocked", label: "보류" });
eq("statusBadge: archived → 패스", C.statusBadge({ status: "archived" }), { key: "pass", status: "archived", label: "패스" });
eq("decisionOf", [C.decisionOf({ status: "in_progress" }), C.decisionOf({ status: "done" }), C.decisionOf({ status: "blocked" }), C.decisionOf({ status: "archived" }), C.decisionOf({ status: "open" })], ["approve", "complete", "hold", "pass", ""]);
var dc = C.decisionCounts([
  { status: "open" }, { status: "in_progress" }, { status: "done" }, { status: "blocked" },
  { status: "archived" }, { done: true }, { done: false }
]);
eq("decisionCounts 집계 — 결정=승인+완료+보류+패스", dc, { total: 7, open: 2, in_progress: 1, done: 2, blocked: 1, archived: 1, decided: 5, undecided: 2 });
var ac2 = C.actionCounts([
  { status: "done", assignee: "ceo", dueDate: "2026-12-27" },
  { status: "blocked", assignee: "ceo", dueDate: "2026-12-27" },
  { status: "archived", assignee: "ceo", dueDate: "2026-12-27" },
  { status: "open", assignee: "ceo", dueDate: "2026-12-27" },
  { status: "in_progress", assignee: "ceo", dueDate: "2026-12-30" }
], "2026-12-28");
eq("actionCounts: open 만 집계(승인·완료·보류·패스 제외)", ac2, { mine: 1, today: 1 });
var ac3 = C.actionCounts([
  { status: "in_progress", assignee: "ceo", dueDate: "2026-12-27" },
  { status: "open", assignee: "pickle", dueDate: "2026-12-27" },
  { status: "open", assignee: "ceo", dueDate: "2026-12-29" }
], "2026-12-28");
eq("actionCounts: 승인은 제외, 미결정만 mine·today", ac3, { mine: 1, today: 1 });

JSON.stringify(R);
"""


def main() -> int:
    ctx = quickjs.Context()
    ctx.eval(CORE)
    results = json.loads(ctx.eval(TESTS))
    bad = [r for r in results if not r["ok"]]
    for r in results:
        print(("PASS " if r["ok"] else "FAIL ") + r["name"] + ("" if r["ok"] else "  ← " + str(r["detail"])[:300]))
    print(f"\n총 {len(results)}개 · PASS {len(results) - len(bad)} · FAIL {len(bad)}")
    return 0 if not bad else 1


if __name__ == "__main__":
    raise SystemExit(main())
