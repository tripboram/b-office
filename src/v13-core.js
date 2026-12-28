/* =============================================================================
   B. Office V1.3a — Executive Desk 순수 로직 (파서·분류·검증·해시·마크다운)

   이 파일은 DOM·네트워크에 의존하지 않는다. 그래야 서버 없이·브라우저 없이
   그대로 실행해 검증할 수 있다(tools/v13_core_test.py, quickjs).
   tools/build_v13.py 가 src/index.html 의 @@INCLUDE:v13-core.js@@ 위치에 인라인한다.

   입력 규격(붙여넣기 블록)
     @@ kind: report | approval      (생략하면 본문으로 자동 분류)
     @@ 부서: CHIEF|BUSINESS|BRAND|MEDIA|FINANCE|LIFE|LAB
     @@ 유형: 주간보고               (report 종류)
     @@ 제목: ...
     @@ 기간: 2026-12-05 ~ 2026-12-11
     @@ 위험도: low|medium|high      (approval)
     @@ 마감: 2026-12-20             (approval)
     @@ dedupe: report-2026-w49      (선택, 8자 이상)
     ---
     본문(마크다운)
     @@@                            (다음 블록 구분)
   ============================================================================= */
var BOfficeDeskCore = (function () {
  "use strict";

  var KINDS = ["report", "approval"];
  var DEPTS = ["CHIEF", "BUSINESS", "BRAND", "MEDIA", "FINANCE", "LIFE", "LAB"];
  var REPORT_KINDS = ["daily_brief", "weekly", "task_report", "execution_result", "audit"];
  var RISKS = ["low", "medium", "high"];
  var MAX_BODY = 20000;

  var DEPT_WORDS = {
    CHIEF: ["보고", "승인", "결재", "회의", "브리핑", "지시", "총괄", "비서"],
    BUSINESS: ["사업", "매출", "입점", "유통", "거래처", "수출", "계약", "지원사업", "공고", "폴라보", "미하"],
    BRAND: ["브랜드", "디자인", "제품", "원단", "봉제", "생산", "카페24", "쇼핑몰", "상세페이지"],
    MEDIA: ["콘텐츠", "인스타", "sns", "촬영", "릴스", "유튜브", "홍보", "광고"],
    FINANCE: ["정산", "비용", "세금", "가계부", "급여", "예산", "현금", "손익", "원가"],
    LIFE: ["가족", "리오", "아이", "학교", "건강", "병원", "일정", "여행", "출장"],
    LAB: ["신사업", "조사", "플랫폼", "ai", "자동화", "업사이클", "아이템", "실험"]
  };
  /* CHIEF 단어(보고·회의)는 모든 문서에 흔하게 나오므로 가중치를 낮춘다. */
  var DEPT_WEIGHT = { CHIEF: 0.5 };

  var KIND_WORDS = {
    approval: ["승인", "결재", "허가", "진행 여부", "진행여부", "결정해", "승인 요청", "승인요청", "반려"],
    report: ["보고", "브리핑", "실적", "결과", "현황", "요약", "정리", "리포트", "분석"]
  };

  /* ---------------------------------------------------------------- 문자열 */
  function str(v) { return v === null || v === undefined ? "" : String(v); }
  function trim(s) { return str(s).replace(/^\s+/, "").replace(/\s+$/, ""); }
  function collapse(s) { return str(s).replace(/\r\n?/g, "\n").replace(/[ \t]+$/gm, "").replace(/^\n+|\n+$/g, ""); }

  function clip(s, n) { s = str(s); return s.length > n ? s.slice(0, n - 1) + "…" : s; }

  /* ---------------------------------------------------------------- 해시
     암호용이 아니다. 같은 내용을 같은 키로 묶기 위한 결정적 16자리 해시다.
     서버(md5)와 값이 달라도 되고, 클라이언트끼리만 일치하면 된다. */
  function hash16(s) {
    var t = str(s), h1 = 0x811c9dc5, h2 = 0xc2b2ae35, i, c;
    for (i = 0; i < t.length; i++) {
      c = t.charCodeAt(i);
      h1 ^= c; h1 = (h1 + ((h1 << 1) + (h1 << 4) + (h1 << 7) + (h1 << 8) + (h1 << 24))) >>> 0;
      h2 = (h2 ^ c) >>> 0; h2 = (h2 + (h2 << 5) + (c << 3)) >>> 0;
      h2 = ((h2 << 13) | (h2 >>> 19)) >>> 0;
    }
    function hex8(n) { var x = (n >>> 0).toString(16); while (x.length < 8) x = "0" + x; return x; }
    return hex8(h1) + hex8(h2);
  }

  /* ---------------------------------------------------------------- 날짜 */
  function parseDate(s) {
    var m = /^(\d{4})-(\d{1,2})-(\d{1,2})$/.exec(trim(s));
    if (!m) return null;
    var y = +m[1], mo = +m[2], d = +m[3];
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    var dt = new Date(Date.UTC(y, mo - 1, d));
    if (dt.getUTCFullYear() !== y || dt.getUTCMonth() !== mo - 1 || dt.getUTCDate() !== d) return null;
    return { y: y, m: mo, d: d, iso: y + "-" + (mo < 10 ? "0" : "") + mo + "-" + (d < 10 ? "0" : "") + d };
  }

  function parsePeriod(s) {
    var t = trim(s);
    if (!t) return { start: null, end: null, error: null };
    var parts = t.split(/\s*(?:~|～|-{1,2}>|부터|to)\s*/i).filter(function (x) { return trim(x) !== ""; });
    if (parts.length === 1) {
      var one = parseDate(parts[0]);
      if (!one) return { start: null, end: null, error: "기간 형식이 아닙니다(YYYY-MM-DD)" };
      return { start: one.iso, end: one.iso, error: null };
    }
    if (parts.length !== 2) return { start: null, end: null, error: "기간은 '시작 ~ 끝' 두 날짜입니다" };
    var a = parseDate(parts[0]), b = parseDate(parts[1]);
    if (!a || !b) return { start: null, end: null, error: "기간 날짜 형식이 아닙니다(YYYY-MM-DD)" };
    if (a.iso > b.iso) return { start: a.iso, end: b.iso, error: "기간 시작이 끝보다 늦습니다" };
    return { start: a.iso, end: b.iso, error: null };
  }

  /* ---------------------------------------------------------------- 파싱 */
  var META_KEYS = {
    "kind": "kind", "데이터유형": "kind", "data": "kind", "datatype": "kind", "data_type": "kind",
    "부서": "dept", "department": "dept", "dept": "dept",
    "유형": "rkind", "종류": "rkind", "report_kind": "rkind", "reportkind": "rkind",
    "제목": "title", "title": "title",
    "기간": "period", "period": "period",
    "위험도": "risk", "risk": "risk",
    "마감": "expires", "만료": "expires", "expires": "expires", "expires_at": "expires",
    "dedupe": "dedupe", "중복키": "dedupe", "dedupe_key": "dedupe", "key": "dedupe",
    "요약": "summary", "summary": "summary"
  };

  function metaKey(k) {
    var raw = trim(k).toLowerCase().replace(/\s+/g, "");
    return META_KEYS[raw] || META_KEYS[trim(k)] || "";
  }

  /* 블록 텍스트 → [{meta:{}, body, line}] */
  function splitBlocks(text) {
    var src = str(text).replace(/\r\n?/g, "\n");
    var lines = src.split("\n");
    var out = [], cur = { lines: [], line: 1 };
    for (var i = 0; i < lines.length; i++) {
      if (/^\s*@@@\s*$/.test(lines[i])) {
        out.push(cur);
        cur = { lines: [], line: i + 2 };
        continue;
      }
      cur.lines.push(lines[i]);
    }
    out.push(cur);
    return out.filter(function (b) {
      return b.lines.some(function (l) { return trim(l) !== ""; });
    });
  }

  function parseBlock(block) {
    var meta = {}, unknown = [], bodyLines = [], i = 0, lines = block.lines, inBody = false;
    for (i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (inBody) { bodyLines.push(line); continue; }
      if (/^\s*---\s*$/.test(line)) { inBody = true; continue; }
      var m = /^\s*@@\s*([^:：]{1,20})\s*[:：]\s*(.*)$/.exec(line);
      if (m) {
        var k = metaKey(m[1]);
        if (!k) { unknown.push(trim(m[1])); continue; }
        meta[k] = trim(m[2]);
        continue;
      }
      if (trim(line) === "") {
        // 메타 구간의 빈 줄은 무시한다(본문이 아직 시작되지 않음).
        continue;
      }
      inBody = true;
      bodyLines.push(line);
    }
    return { meta: meta, unknown: unknown, body: collapse(bodyLines.join("\n")) };
  }

  /* ---------------------------------------------------------------- 분류 */
  function scoreWords(hay, words) {
    var low = str(hay).toLowerCase(), n = 0, hit = [];
    for (var i = 0; i < words.length; i++) {
      if (low.indexOf(String(words[i]).toLowerCase()) >= 0) { n++; hit.push(words[i]); }
    }
    return { n: n, hit: hit };
  }

  function classifyKind(meta, body) {
    var given = trim(meta.kind).toLowerCase();
    if (given) {
      if (given === "report" || given === "보고" || given === "보고서") return { kind: "report", auto: false, reason: "입력값" };
      if (given === "approval" || given === "승인" || given === "결재") return { kind: "approval", auto: false, reason: "입력값" };
      return { kind: "report", auto: true, reason: "알 수 없는 kind — 보고서로 분류" };
    }
    var hay = (meta.title || "") + " " + (meta.summary || "") + " " + str(body).slice(0, 600);
    var a = scoreWords(hay, KIND_WORDS.approval), r = scoreWords(hay, KIND_WORDS.report);
    if (a.n > r.n) return { kind: "approval", auto: true, reason: "본문에 승인·결재 표현" };
    if (r.n > 0) return { kind: "report", auto: true, reason: "본문에 보고·실적 표현" };
    return { kind: "report", auto: true, reason: "기본값(보고서)" };
  }

  function classifyDept(meta, body) {
    var given = trim(meta.dept).toUpperCase();
    if (given) {
      if (DEPTS.indexOf(given) >= 0) return { dept: given, auto: false, reason: "입력값" };
      return { dept: "CHIEF", auto: true, reason: "알 수 없는 부서 — CHIEF" };
    }
    var hay = (meta.title || "") + " " + str(body).slice(0, 800);
    var best = "", bestN = 0;
    DEPTS.forEach(function (d) {
      var s = scoreWords(hay, DEPT_WORDS[d]);
      var w = s.n * (DEPT_WEIGHT[d] || 1);
      if (w > bestN || (w === bestN && best === "CHIEF" && bestN > 0)) { bestN = w; best = d; }
    });
    return best ? { dept: best, auto: true, reason: "본문 단어" } : { dept: "CHIEF", auto: true, reason: "기본값" };
  }

  var RKIND_MAP = {
    "주간": "weekly", "주간보고": "weekly", "weekly": "weekly",
    "일일": "daily_brief", "일일브리핑": "daily_brief", "브리핑": "daily_brief", "daily": "daily_brief", "daily_brief": "daily_brief",
    "업무": "task_report", "업무보고": "task_report", "task": "task_report", "task_report": "task_report",
    "실행": "execution_result", "실행결과": "execution_result", "결과": "execution_result", "execution_result": "execution_result",
    "감사": "audit", "audit": "audit"
  };

  function classifyReportKind(meta) {
    var given = trim(meta.rkind);
    var key = given.toLowerCase().replace(/\s+/g, "");
    if (!given) return { rkind: "task_report", auto: true, reason: "기본값" };
    if (RKIND_MAP[key]) return { rkind: RKIND_MAP[key], auto: false, reason: "입력값" };
    return { rkind: "task_report", auto: true, reason: "알 수 없는 유형 — 업무 보고" };
  }

  /* ---------------------------------------------------------------- 아이템 */
  function parseItems(text) {
    var blocks = splitBlocks(text), items = [], errors = [];
    if (!blocks.length) {
      return { items: [], errors: ["붙여넣은 내용이 없습니다."] };
    }
    blocks.forEach(function (b, idx) {
      var p = parseBlock(b);
      items.push(buildItem(p, idx + 1));
    });
    return { items: items, errors: errors };
  }

  function buildItem(parsed, index) {
    var meta = parsed.meta || {}, body = parsed.body || "";
    var kindC = classifyKind(meta, body);
    var deptC = classifyDept(meta, body);
    var rkC = classifyReportKind(meta);
    var period = parsePeriod(meta.period);
    var title = trim(meta.title);
    var titleAuto = false;
    if (!title) {
      var first = trim(body.split("\n")[0] || "");
      first = first.replace(/^#+\s*/, "");
      title = clip(first, 120);
      titleAuto = true;
    }
    var it = {
      index: index,
      kind: kindC.kind, kindAuto: kindC.auto, kindReason: kindC.reason,
      dept: deptC.dept, deptAuto: deptC.auto, deptReason: deptC.reason,
      rkind: rkC.rkind, rkindAuto: rkC.auto,
      title: title, titleAuto: titleAuto,
      body: body,
      summary: trim(meta.summary),
      periodStart: period.start, periodEnd: period.end, periodError: period.error,
      risk: trim(meta.risk).toLowerCase() || "low",
      expires: trim(meta.expires),
      dedupeGiven: trim(meta.dedupe),
      unknownMeta: parsed.unknown || [],
      errors: [], warnings: [],
      status: "new", include: true, server: null, result: null
    };
    if (it.periodError) it.errors.push(it.periodError);
    validate(it);
    it.dedupeKey = it.dedupeGiven || autoKey(it);
    it.contentHash = contentHash(it);
    return it;
  }

  function autoKey(it) {
    return "auto-" + hash16([it.kind, it.dept, it.kind === "report" ? it.rkind : "", it.title, it.periodStart || ""].join("|"));
  }

  function contentHash(it) {
    return hash16([it.kind, it.title, it.periodStart || "", it.periodEnd || "", collapse(it.body)].join("|"));
  }

  function validate(it) {
    it.errors = it.errors.filter(Boolean);
    it.warnings = [];

    if (KINDS.indexOf(it.kind) < 0) it.errors.push("kind 는 report 또는 approval 입니다");

    if (!it.title) it.errors.push("제목이 필요합니다(입력값 또는 본문 첫 줄)");
    else if (it.title.length > 200) it.errors.push("제목은 200자까지입니다(" + it.title.length + "자)");

    if (it.kind === "report") {
      if (!it.body) it.errors.push("보고서 본문이 비어 있습니다");
      if (it.body.length > MAX_BODY) it.errors.push("본문은 " + MAX_BODY + "자까지입니다(" + it.body.length + "자)");
      if (REPORT_KINDS.indexOf(it.rkind) < 0) it.errors.push("보고서 유형이 올바르지 않습니다");
    } else {
      if (it.body.length > MAX_BODY) it.errors.push("본문은 " + MAX_BODY + "자까지입니다(" + it.body.length + "자)");
      if (RISKS.indexOf(it.risk) < 0) it.errors.push("위험도는 low·medium·high 중 하나입니다");
      if (!it.summary && it.body) it.summary = clip(it.body.split("\n")[0], 200);
      if (!it.summary && !it.body) it.warnings.push("요약이 비어 있습니다(제목만 저장됩니다)");
    }

    if (it.expires) {
      var d = parseDate(it.expires);
      if (!d) it.errors.push("마감 날짜 형식이 아닙니다(YYYY-MM-DD)");
      else {
        it.expires = d.iso;
        var today = new Date();
        var todayIso = today.getFullYear() + "-" + pad(today.getMonth() + 1) + "-" + pad(today.getDate());
        if (d.iso < todayIso) it.warnings.push("마감이 이미 지난 날짜입니다(" + d.iso + ")");
      }
    }

    if (it.dedupeGiven && !/^[A-Za-z0-9._:-]{8,80}$/.test(it.dedupeGiven)) {
      it.errors.push("dedupe 키는 영문·숫자·._:- 8~80자입니다");
    }
    if (it.unknownMeta.length) {
      it.warnings.push("모르는 항목은 무시했습니다: " + it.unknownMeta.join(", "));
    }
    return it.errors.length === 0;
  }

  function pad(n) { return n < 10 ? "0" + n : String(n); }

  /* 미리보기에서 사용자가 kind·부서를 바꿨을 때 다시 계산한다. */
  function reclassify(it, kind, dept) {
    if (kind) { it.kind = kind; it.kindAuto = false; it.kindReason = "직접 선택"; }
    if (dept) { it.dept = dept; it.deptAuto = false; it.deptReason = "직접 선택"; }
    validate(it);
    it.dedupeKey = it.dedupeGiven || autoKey(it);
    it.contentHash = contentHash(it);
    return it;
  }

  function applyServerState(it, row) {
    if (!row) { it.status = it.errors.length ? "error" : "new"; it.server = null; return it; }
    it.server = { target_id: row.target_id || null, target_version: row.target_version || null };
    if (row.content_hash === it.contentHash) it.status = "duplicate";
    else it.status = "changed";
    if (it.errors.length) it.status = "error";
    return it;
  }

  /* 저장 요청 본문(PostgREST rpc/import_desk_item) */
  function buildPayload(it) {
    var payload = {
      title: it.title,
      body_md: it.body,
      department: it.dept,
      dedupe_key: it.dedupeKey
    };
    if (it.kind === "report") {
      payload.report_kind = it.rkind;
      payload.period_start = it.periodStart || null;
      payload.period_end = it.periodEnd || null;
    } else {
      payload.summary = it.summary || "";
      payload.risk_level = it.risk;
      payload.expires_at = it.expires ? it.expires + "T23:59:59+09:00" : null;
    }
    return payload;
  }

  function summarize(items) {
    var s = { total: items.length, new: 0, duplicate: 0, changed: 0, error: 0, selected: 0 };
    items.forEach(function (it) {
      if (it.status === "new") s.new++;
      else if (it.status === "duplicate") s.duplicate++;
      else if (it.status === "changed") s.changed++;
      else s.error++;
      if (it.include && it.status !== "error" && it.status !== "duplicate") s.selected++;
    });
    return s;
  }

  /* ---------------------------------------------------------------- 마크다운
     먼저 전부 escape 하고, escape 된 텍스트에만 최소 문법을 적용한다(HTML 주입 불가).
     링크는 http(s) 만 허용한다. */
  function escapeHtml(s) {
    return str(s)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function inline(s) {
    var out = s;
    out = out.replace(/`([^`]{1,200})`/g, "<code>$1</code>");
    out = out.replace(/\*\*([^*]{1,300})\*\*/g, "<b>$1</b>");
    out = out.replace(/\[([^\]]{1,120})\]\((https?:\/\/[^\s)]{1,400})\)/g, function (m, t, u) {
      return '<a href="' + u.replace(/"/g, "&quot;") + '" target="_blank" rel="noopener noreferrer">' + t + "</a>";
    });
    return out;
  }

  function renderMarkdown(md) {
    var src = escapeHtml(collapse(md));
    if (!src) return "";
    var lines = src.split("\n");
    var html = [], i = 0, para = [], listType = "", inCode = false, code = [];

    function flushPara() {
      if (para.length) { html.push("<p>" + inline(para.join("<br>")) + "</p>"); para = []; }
    }
    function closeList() {
      if (listType) { html.push("</" + listType + ">"); listType = ""; }
    }

    for (i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (/^\s*```/.test(line)) {
        if (inCode) { html.push("<pre><code>" + code.join("\n") + "</code></pre>"); code = []; inCode = false; }
        else { flushPara(); closeList(); inCode = true; }
        continue;
      }
      if (inCode) { code.push(line); continue; }

      if (/^\s*$/.test(line)) { flushPara(); closeList(); continue; }

      var h = /^(#{1,3})\s+(.*)$/.exec(line);
      if (h) { flushPara(); closeList(); html.push("<h" + h[1].length + ">" + inline(h[2]) + "</h" + h[1].length + ">"); continue; }

      if (/^\s*(?:---|\*\*\*)\s*$/.test(line)) { flushPara(); closeList(); html.push("<hr>"); continue; }

      var q = /^\s*&gt;\s?(.*)$/.exec(line);
      if (q) { flushPara(); closeList(); html.push("<blockquote>" + inline(q[1]) + "</blockquote>"); continue; }

      var ul = /^\s*[-*]\s+(.*)$/.exec(line);
      if (ul) {
        flushPara();
        if (listType !== "ul") { closeList(); html.push("<ul>"); listType = "ul"; }
        html.push("<li>" + inline(ul[1]) + "</li>");
        continue;
      }
      var ol = /^\s*(\d{1,3})[.)]\s+(.*)$/.exec(line);
      if (ol) {
        flushPara();
        if (listType !== "ol") { closeList(); html.push("<ol>"); listType = "ol"; }
        html.push("<li>" + inline(ol[2]) + "</li>");
        continue;
      }
      closeList();
      para.push(line);
    }
    if (inCode) html.push("<pre><code>" + code.join("\n") + "</code></pre>");
    flushPara();
    closeList();
    return html.join("");
  }

  /* 미리보기 요약 문구 — 화면과 테스트가 같은 문구를 쓴다 */
  function statusLabel(status) {
    return status === "new" ? "신규"
      : status === "duplicate" ? "중복(변경 없음)"
        : status === "changed" ? "기존 데이터 변경"
          : "오류";
  }

  /* ---------------------------------------------------------------- 에이전트·체크리스트 배지
     대표가 2026-12-28 직접 지정한 4인 에이전트 협업 체계.
       🦉 벨라 COO·DB 창구 / 🧠 셀(Celeste) 전략·감수 / 🔎 닷(Dot) 리서치 /
       ⚡ 뮤즈(Muse) 콘텐츠 크리에이트 메인 (MEDIA)
     task.metadata.agent 로 누가 만든 항목인지 구분하고, 없으면 source 로 추정한다. */
  var AGENTS = [
    { key: "bella", emoji: "🦉", name: "벨라", role: "COO · DB 창구",
      note: "Drive 03~06 읽기/쓰기 + 유일한 B. Office DB 쓰기 담당(보고서·승인 요청·체크리스트 적재).",
      main: "", parts: [] },
    { key: "cel", emoji: "🧠", name: "셀", role: "Celeste · 전략/감수",
      note: "Drive 04 Celeste Reviews 감수본 저장.", main: "", parts: [] },
    { key: "dot", emoji: "🔎", name: "닷", role: "Dot · 리서치",
      note: "Drive 조사표·리포트 저장.", main: "", parts: [] },
    { key: "muse", emoji: "⚡", name: "뮤즈", role: "Muse · 콘텐츠 크리에이트 메인",
      note: "MEDIA 파트 메인 — 콘텐츠 기획·크리에이티브 초안 담당. Drive 또는 메일로 전달하면 벨라가 B. Office에 적재.",
      main: "MEDIA", parts: ["MEDIA"] }
  ];

  var AGENT_ALIAS = {
    "bella": "bella", "벨라": "bella", "pickle": "bella",
    "cel": "cel", "celeste": "cel", "셀": "cel", "gpt": "cel",
    "dot": "dot", "닷": "dot",
    "muse": "muse", "뮤즈": "muse"
  };

  function agentByKey(key) {
    for (var i = 0; i < AGENTS.length; i++) if (AGENTS[i].key === key) return AGENTS[i];
    return null;
  }

  function agentOf(task) {
    var t = task || {};
    var meta = (t.metadata && typeof t.metadata === "object") ? t.metadata : {};
    var raw = trim(meta.agent).toLowerCase();
    var key = raw ? (AGENT_ALIAS[raw] || "") : "";
    if (!key) {
      var src = trim(t.source).toLowerCase();
      if (src === "pickle") key = "bella";
      else if (src === "gpt") key = "cel";
      else if (src === "migration") return { key: "migration", emoji: "📦", name: "이관", label: "📦 이관", tone: "migration" };
      else return { key: "ceo", emoji: "👤", name: "직접", label: "👤 직접", tone: "ceo" };
    }
    var a = agentByKey(key);
    if (!a) return { key: "ceo", emoji: "👤", name: "직접", label: "👤 직접", tone: "ceo" };
    return { key: a.key, emoji: a.emoji, name: a.name, label: a.emoji + " " + a.name, tone: a.key };
  }

  function mainAgentOf(partCode) {
    var code = trim(partCode).toUpperCase();
    for (var i = 0; i < AGENTS.length; i++) if (AGENTS[i].main === code) return AGENTS[i];
    return null;
  }

  /* ---------------------------------------------------------------- 마감일 배지(지남/오늘/예정) */
  function normIso(v) {
    var s = str(v).slice(0, 10);
    return /^\d{4}-\d{2}-\d{2}$/.test(s) ? s : "";
  }

  function taskDueIso(t) {
    if (!t) return "";
    return normIso(t.dueDate);
  }

  function dueState(dueIso, todayIso) {
    var a = normIso(dueIso), b = normIso(todayIso);
    if (!a || !b) return null;
    if (a < b) return { state: "over", label: "지남" };
    if (a === b) return { state: "today", label: "오늘" };
    return { state: "soon", label: "예정" };
  }

  function dueBadge(t, todayIso) {
    var iso = taskDueIso(t);
    var st = dueState(iso, todayIso);
    if (!st) return null;
    var short = iso.slice(5, 7) + "/" + iso.slice(8, 10);
    return { state: st.state, label: st.label, iso: iso, short: short, text: short + " " + st.label };
  }

  /* ---------------------------------------------------------------- V1.3d 승인·완료·보류·패스 4단 결정
     tasks.status (public.task_status enum) 매핑 — DB 마이그레이션 없이 기존 enum 5값을 그대로 쓴다.
       미결정 = open
       승인   = in_progress (파랑 — 대표 승인 완료, 진행/실행 단계)
       완료   = done        (초록 — 이미 끝난 일)
       보류   = blocked     (주황·앰버)
       패스   = archived    (회색·취소선)
     이미 선택된 결정을 다시 누르면 open(미결정)으로 되돌린다.
     대표의 결정이 끝나지 않은 항목은 open 뿐이다(in_progress 포함 나머지는 모두 결정 완료). */
  var TASK_STATUSES = ["open", "in_progress", "blocked", "done", "archived"];
  var DECISIONS = [
    { key: "approve", status: "in_progress", label: "승인", badge: "승인됨" },
    { key: "complete", status: "done", label: "완료", badge: "완료" },
    { key: "hold", status: "blocked", label: "보류", badge: "보류" },
    { key: "pass", status: "archived", label: "패스", badge: "패스" }
  ];
  var TASK_STATUS_LABEL = {
    open: "미결정", in_progress: "승인됨", done: "완료", blocked: "보류", archived: "패스"
  };

  /* status 문자열이 없으면(구버전 로컬 데이터) done 불리언으로부터 유도한다. */
  function normTaskStatus(status, done) {
    var s = trim(status).toLowerCase();
    if (TASK_STATUSES.indexOf(s) >= 0) return s;
    return done ? "done" : "open";
  }

  function taskStatus(t) {
    return normTaskStatus(t && t.status, !!(t && t.done));
  }

  /* 미결정(open)만 '아직 대표가 결정하지 않은 일'이다. 승인(in_progress)·완료(done)·보류·패스는
     모두 대표의 결정이 끝난 항목이다. */
  function isUndecided(t) {
    return taskStatus(t) === "open";
  }

  function isDecided(t) { return !isUndecided(t); }

  function decisionOf(t) {
    var s = taskStatus(t);
    for (var i = 0; i < DECISIONS.length; i++) if (DECISIONS[i].status === s) return DECISIONS[i].key;
    return "";
  }

  /* 화면 상태 배지 — 미결정(open)은 배지 없음.
     승인됨(in_progress·파랑) · 완료(done·초록) · 보류(blocked·주황) · 패스(archived·회색). */
  function statusBadge(t) {
    var s = taskStatus(t);
    if (s === "open") return null;
    var key = s === "in_progress" ? "approve" : s === "done" ? "complete" : s === "blocked" ? "hold" : "pass";
    return { key: key, status: s, label: TASK_STATUS_LABEL[s] };
  }

  /* 같은 결정을 다시 누르면 미결정(open)으로 되돌린다. */
  function nextDecisionStatus(current, clicked) {
    var cur = normTaskStatus(current, false);
    if (TASK_STATUSES.indexOf(clicked) < 0) return cur;
    return cur === clicked ? "open" : clicked;
  }

  /* 파트 카드·진행률 집계 — 결정 완료(승인+완료+보류+패스)와 미결정(open)을 나눠 센다. */
  function decisionCounts(tasks) {
    var c = { total: 0, open: 0, in_progress: 0, done: 0, blocked: 0, archived: 0, decided: 0, undecided: 0 };
    (tasks || []).forEach(function (t) {
      c.total++;
      var s = taskStatus(t);
      c[s]++;
      if (s === "open") c.undecided++; else c.decided++;
    });
    return c;
  }

  /* 오늘 액션 요약 — 내가 체크할 일(assignee='ceo' 미결정) / 오늘 마감(due_date <= today 미결정).
     오직 open 만 집계한다. 승인·완료·보류·패스는 모두 대표의 결정이 끝난 항목이라 제외한다. */
  function actionCounts(tasks, todayIso) {
    var mine = 0, today = 0, b = normIso(todayIso);
    (tasks || []).forEach(function (t) {
      if (!t || !isUndecided(t)) return;
      if (trim(t.assignee).toLowerCase() === "ceo") mine++;
      var iso = taskDueIso(t);
      if (iso && b && iso <= b) today++;
    });
    return { mine: mine, today: today };
  }

  return {
    KINDS: KINDS, DEPTS: DEPTS, REPORT_KINDS: REPORT_KINDS, RISKS: RISKS, MAX_BODY: MAX_BODY,
    parseItems: parseItems,
    buildItem: buildItem,
    parsePeriod: parsePeriod,
    parseDate: parseDate,
    reclassify: reclassify,
    validate: validate,
    applyServerState: applyServerState,
    buildPayload: buildPayload,
    summarize: summarize,
    renderMarkdown: renderMarkdown,
    escapeHtml: escapeHtml,
    statusLabel: statusLabel,
    contentHash: contentHash,
    dedupeKeyOf: function (it) { return it.dedupeKey || autoKey(it); },
    hash16: hash16,
    AGENTS: AGENTS,
    agentByKey: agentByKey,
    agentOf: agentOf,
    mainAgentOf: mainAgentOf,
    taskDueIso: taskDueIso,
    dueState: dueState,
    dueBadge: dueBadge,
    actionCounts: actionCounts,
    TASK_STATUSES: TASK_STATUSES,
    DECISIONS: DECISIONS,
    TASK_STATUS_LABEL: TASK_STATUS_LABEL,
    normTaskStatus: normTaskStatus,
    taskStatus: taskStatus,
    isUndecided: isUndecided,
    isDecided: isDecided,
    decisionOf: decisionOf,
    statusBadge: statusBadge,
    nextDecisionStatus: nextDecisionStatus,
    decisionCounts: decisionCounts
  };
})();

if (typeof module !== "undefined" && module.exports) module.exports = BOfficeDeskCore;
