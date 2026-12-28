/* =============================================================================
   B. Office V1.3a — Executive Desk UI (승인함 · 보고서 · 붙여넣기 수신함 · 재설정)

   이 파일은 앱의 메인 IIFE 안쪽에 인라인된다(tools/build_v13.py).
   그래서 $, el, api, authRequest, token, toast, cloud, cfg, DEPLOY_ENV, decodeJwt 같은
   기존 도우미를 그대로 쓴다. 새 전역을 만들지 않는다.

   원칙
     · 읽기는 PostgREST select(RLS: 대표 본인 행만) — 새 API 없음
     · 쓰기는 security definer RPC 만(import_desk_item · create_report · decide_approval)
     · 저장 전에는 아무것도 쓰지 않는다(미리보기 → 선택 → 저장)
     · 표 테이블이 아직 없으면(05 SQL 미적용) 숨기지 않고 그대로 알린다
   ============================================================================= */

  var deskV = {
    sub: "inbox",
    items: [],
    parsed: null,
    previewOk: false,
    applying: false,
    apprFilter: "pending",
    apprRows: null,
    apprLoadedAt: 0,
    apprError: "",
    repFilter: "all",
    repRows: null,
    repLoadedAt: 0,
    repError: "",
    sqlState: null,          // "ok" | "missing" | "unknown"
    apprPending: 0,
    recoveryToken: "",
    cooldownUntil: 0,
    bound: false
  };

  function dEl(tag, cls, text) {
    var n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text !== undefined && text !== null) n.textContent = String(text);
    return n;
  }

  function deskErrText(r) {
    if (!r) return "알 수 없는 오류";
    if (r.netError) return "서버에 연결하지 못했습니다";
    var d = r.data || {};
    var msg = d.message || d.error_description || d.msg || d.error || (r.text || "").slice(0, 160);
    var code = d.code || "";
    if (code === "PGRST202" || code === "PGRST205") {
      return "V1.3a SQL(supabase/05_v13_rpc.sql)이 아직 적용되지 않았습니다";
    }
    if (code === "P0002") return "대상 항목을 찾지 못했습니다(이미 삭제됐거나 없습니다)";
    if (code === "42501" || r.status === 401 || r.status === 403) return "권한이 없습니다(대표 세션 필요)";
    if (code === "40001") return "다른 곳에서 먼저 바뀌었습니다(버전 충돌) — 새로고침 후 다시 시도";
    if (r.status === 429) return "요청이 너무 많습니다. 잠시 후 다시 시도해 주세요";
    return msg || ("오류 (" + (r.status || "network") + ")");
  }

  /* ---------------------------------------------------------------- 연결 */
  function deskReady() {
    return !!(cloud.session && cfg().url && cfg().key);
  }

  function deskAuthToken() {
    return token();
  }

  function deskGet(path) {
    return ensureToken().then(function () {
      return api(path, { token: deskAuthToken() });
    });
  }

  function deskRpc(name, body) {
    return ensureToken().then(function () {
      return api("/rest/v1/rpc/" + name, { method: "POST", token: deskAuthToken(), body: body || {} });
    });
  }

  function inList(values) {
    return "(" + values.map(function (v) { return '"' + String(v).replace(/"/g, '\\"') + '"'; }).join(",") + ")";
  }

  /* ---------------------------------------------------------------- SQL 상태 */
  function deskProbeSql() {
    if (!deskReady()) { deskV.sqlState = "unknown"; return Promise.resolve(deskV.sqlState); }
    return deskGet("/rest/v1/desk_inbox?select=id&limit=1").then(function (r) {
      if (r.ok || r.status === 200 || r.status === 206) deskV.sqlState = "ok";
      else if (r.status === 404 || (r.data && (r.data.code === "PGRST205" || r.data.code === "42P01"))) deskV.sqlState = "missing";
      else deskV.sqlState = "unknown";
      renderDeskChips();
      return deskV.sqlState;
    });
  }

  function renderDeskChips() {
    var env = $("deskEnvChip");
    if (env) env.textContent = "ENV " + String(DEPLOY_ENV || "").toUpperCase();
    var sql = $("deskSqlChip");
    if (!sql) return;
    if (deskV.sqlState === "ok") {
      sql.textContent = "V1.3a SQL 적용됨";
      sql.style.color = "#027a48";
    } else if (deskV.sqlState === "missing") {
      sql.textContent = "SQL 05 미적용 — 저장 불가";
      sql.style.color = "#b42318";
    } else {
      sql.textContent = "SQL 상태 확인 중";
      sql.style.color = "";
    }
  }

  /* ---------------------------------------------------------------- 탭 */
  function deskSetSub(name) {
    deskV.sub = name;
    var tabs = document.querySelectorAll(".desk-tab");
    for (var i = 0; i < tabs.length; i++) {
      var on = tabs[i].getAttribute("data-desk") === name;
      tabs[i].classList.toggle("on", on);
      tabs[i].setAttribute("aria-selected", on ? "true" : "false");
    }
    var views = { inbox: "deskViewInbox", approvals: "deskViewApprovals", reports: "deskViewReports" };
    Object.keys(views).forEach(function (k) {
      var n = $(views[k]);
      if (n) n.hidden = k !== name;
    });
    renderDesk();
  }

  function renderDesk() {
    if (!deskReady()) return;
    renderDeskChips();
    if (deskV.sub === "approvals") loadApprovals();
    else if (deskV.sub === "reports") loadReports();
  }

  /* ---------------------------------------------------------------- 승인함 */
  function loadApprovals(force) {
    var now = Date.now();
    if (!force && deskV.apprRows && now - deskV.apprLoadedAt < 15000) { renderApprovals(); return; }
    var box = $("deskApprList");
    if (box && !deskV.apprRows) box.innerHTML = "";
    if (box && !deskV.apprRows) box.appendChild(dEl("div", "desk-empty", "불러오는 중…"));
    deskGet("/rest/v1/approvals?select=*&order=created_at.desc&limit=100").then(function (r) {
      if (r.ok && Array.isArray(r.data)) {
        deskV.apprRows = r.data;
        deskV.apprError = "";
        deskV.apprLoadedAt = now;
        deskV.apprPending = r.data.filter(function (a) { return a.status === "pending"; }).length;
      } else {
        deskV.apprError = deskErrText(r);
        if (!deskV.apprRows) deskV.apprRows = [];
      }
      renderApprovals();
      renderApprBadge();
    });
  }

  function renderApprBadge() {
    var b = $("deskApprBadge");
    if (b) {
      if (deskV.apprPending > 0) { b.textContent = String(deskV.apprPending); b.hidden = false; }
      else b.hidden = true;
    }
    /* V1.3b — 오피스·현황 상단 「오늘 액션 요약 바」의 승인 대기 숫자도 같이 맞춘다. */
    if (typeof renderActionBars === "function") renderActionBars();
  }

  function apprVisible(a) {
    if (deskV.apprFilter === "all") return true;
    if (deskV.apprFilter === "pending") return a.status === "pending";
    return a.status !== "pending";
  }

  function apprStatusText(a) {
    var map = {
      pending: "대기", approved: "승인", rejected: "반려", expired: "만료", executing: "실행 중",
      reconciling: "확인 중", executed: "실행 완료", failed: "실패", canceled: "취소"
    };
    var t = map[a.status] || a.status;
    if (a.status === "pending" && a.expires_at && new Date(a.expires_at).getTime() < Date.now()) return "만료(대기)";
    return t;
  }

  function renderApprovals() {
    var box = $("deskApprList");
    if (!box) return;
    box.innerHTML = "";
    if (deskV.apprError) {
      box.appendChild(dEl("p", "desk-note", "승인함을 불러오지 못했습니다: " + deskV.apprError));
    }
    var rows = (deskV.apprRows || []).filter(apprVisible);
    if (!rows.length) {
      box.appendChild(dEl("div", "desk-empty", deskV.apprError ? "표시할 항목이 없습니다." : "표시할 승인 항목이 없습니다."));
      return;
    }
    rows.forEach(function (a) {
      var card = dEl("div", "desk-appr");
      var expired = a.status === "pending" && a.expires_at && new Date(a.expires_at).getTime() < Date.now();
      if (expired) card.className += " exp";

      var top = dEl("div", "desk-item-top");
      var main = dEl("div", "desk-item-main");
      main.appendChild(dEl("div", "desk-appr-title", a.title || "(제목 없음)"));
      if (a.summary) main.appendChild(dEl("div", "desk-appr-sum", a.summary));
      var meta = dEl("div", "desk-item-meta");
      var risk = dEl("span", "desk-risk " + (a.risk_level || "low"), "위험도 " + (a.risk_level || "low"));
      meta.appendChild(risk);
      meta.appendChild(dEl("span", "desk-tag", "상태 " + apprStatusText(a)));
      meta.appendChild(dEl("span", "desk-tag", "요청 " + (a.requested_by || "ceo")));
      if (a.expires_at) meta.appendChild(dEl("span", "desk-tag", "마감 " + String(a.expires_at).slice(0, 10)));
      main.appendChild(meta);
      top.appendChild(main);
      card.appendChild(top);

      if (a.status === "pending") {
        var foot = dEl("div", "desk-appr-foot");
        var note = document.createElement("input");
        note.type = "text";
        note.className = "desk-appr-note";
        note.maxLength = 200;
        note.placeholder = "결정 메모(선택)";
        note.setAttribute("aria-label", "결정 메모");
        var ok = dEl("button", "btn small primary", "승인");
        ok.type = "button";
        var no = dEl("button", "btn small ghost", "반려");
        no.type = "button";
        if (expired) { ok.disabled = true; ok.title = "마감이 지난 요청은 승인할 수 없습니다"; }
        ok.addEventListener("click", function () { decideApproval(a, "approved", note.value, ok, no); });
        no.addEventListener("click", function () { decideApproval(a, "rejected", note.value, ok, no); });
        foot.appendChild(note); foot.appendChild(ok); foot.appendChild(no);
        card.appendChild(foot);
      }
      box.appendChild(card);
    });
  }

  function decideApproval(a, decision, note, okBtn, noBtn) {
    if (deskV.applying) return;
    okBtn.disabled = true; noBtn.disabled = true;
    var label = decision === "approved" ? "승인" : "반려";
    deskRpc("decide_approval", {
      p_approval_id: a.id, p_decision: decision, p_note: (note || "").slice(0, 200) || null
    }).then(function (r) {
      okBtn.disabled = false; noBtn.disabled = false;
      if (r.ok && r.data && r.data.status === decision) {
        a.status = r.data.status;
        a.decided_at = r.data.decided_at;
        a.decided_note = r.data.decided_note;
        deskV.apprPending = Math.max(0, deskV.apprPending - 1);
        renderApprBadge();
        renderApprovals();
        toast(label + " 처리했습니다");
        return;
      }
      toast(label + "하지 못했습니다: " + deskErrText(r));
    });
  }

  /* ---------------------------------------------------------------- 보고서 */
  function loadReports(force) {
    var now = Date.now();
    if (!force && deskV.repRows && now - deskV.repLoadedAt < 15000) { renderReports(); return; }
    var box = $("deskRepList");
    if (box && !deskV.repRows) { box.innerHTML = ""; box.appendChild(dEl("div", "desk-empty", "불러오는 중…")); }
    deskGet("/rest/v1/reports?select=*&deleted_at=is.null&order=published_at.desc&limit=80").then(function (r) {
      if (r.ok && Array.isArray(r.data)) {
        deskV.repRows = r.data; deskV.repError = ""; deskV.repLoadedAt = now;
      } else {
        deskV.repError = deskErrText(r);
        if (!deskV.repRows) deskV.repRows = [];
      }
      renderReports();
    });
  }

  function repKindText(k) {
    var map = { daily_brief: "일일 브리핑", weekly: "주간 보고", task_report: "업무 보고", execution_result: "실행 결과", audit: "감사" };
    return map[k] || k;
  }

  function renderReports() {
    var box = $("deskRepList");
    if (!box) return;
    box.innerHTML = "";
    if (deskV.repError) box.appendChild(dEl("p", "desk-note", "보고서를 불러오지 못했습니다: " + deskV.repError));
    var rows = (deskV.repRows || []).filter(function (r) {
      return deskV.repFilter === "all" || r.kind === deskV.repFilter;
    });
    if (!rows.length) {
      box.appendChild(dEl("div", "desk-empty", "아직 보고서가 없습니다. [새 보고서] 또는 수신함으로 추가하세요."));
      return;
    }
    rows.forEach(function (r) {
      var d = document.createElement("details");
      d.className = "desk-rep";
      var s = document.createElement("summary");
      s.textContent = (r.title || "(제목 없음)");
      d.appendChild(s);
      var meta = dEl("div", "desk-item-meta");
      meta.appendChild(dEl("span", "desk-tag k", repKindText(r.kind)));
      meta.appendChild(dEl("span", "desk-tag", String(r.published_at || "").slice(0, 10)));
      if (r.metadata && r.metadata.department) meta.appendChild(dEl("span", "desk-tag", r.metadata.department));
      if (r.period_start) {
        meta.appendChild(dEl("span", "desk-tag", r.period_start + (r.period_end && r.period_end !== r.period_start ? " ~ " + r.period_end : "")));
      }
      d.appendChild(meta);
      var md = dEl("div", "desk-md");
      md.innerHTML = BOfficeDeskCore.renderMarkdown(r.body_md || "");
      d.appendChild(md);
      box.appendChild(d);
    });
  }

  function saveReport() {
    var kind = $("deskRepKind").value;
    var title = ($("deskRepTitle").value || "").trim();
    var body = $("deskRepBody").value || "";
    var period = ($("deskRepPeriod").value || "").trim();
    var hint = $("deskRepHint");
    var res = $("deskRepResult");
    res.hidden = true;
    if (!title) { toast("제목을 넣어 주세요"); return; }
    if (!body.trim()) { toast("본문을 넣어 주세요"); return; }
    var p = BOfficeDeskCore.parsePeriod(period);
    if (p.error) { toast(p.error); return; }
    var btn = $("deskRepSave");
    btn.disabled = true;
    if (hint) hint.textContent = "저장 중…";
    deskRpc("create_report", {
      p_kind: kind, p_title: title.slice(0, 200), p_body_md: body,
      p_period_start: p.start, p_period_end: p.end, p_source: "ceo",
      p_metadata: { department: "CHIEF", entry: "desk_form" }
    }).then(function (r) {
      btn.disabled = false;
      if (hint) hint.textContent = "";
      if (r.ok && r.data && r.data.id) {
        res.hidden = false;
        res.textContent = "저장했습니다 · " + (r.data.title || title) + " (v" + (r.data.version || 1) + ")";
        $("deskRepTitle").value = ""; $("deskRepBody").value = ""; $("deskRepPeriod").value = "";
        loadReports(true);
        return;
      }
      res.hidden = false;
      res.textContent = "저장하지 못했습니다: " + deskErrText(r);
    });
  }

  /* ---------------------------------------------------------------- 수신함 */
  function inboxCount() {
    var n = $("deskInboxCount");
    if (!n) return;
    var t = $("deskInboxText").value || "";
    n.textContent = t.length ? t.length.toLocaleString() + "자" : "";
  }

  function showInboxNote(msg, ok) {
    var n = $("deskInboxNote");
    if (!n) return;
    n.hidden = !msg;
    n.textContent = msg || "";
    n.className = "desk-note" + (ok ? " ok" : "");
  }

  function previewInbox() {
    showInboxNote("");
    var wrap = $("deskPreviewWrap");
    var res = $("deskApplyResult");
    if (res) { res.hidden = true; res.innerHTML = ""; }
    var text = $("deskInboxText").value || "";
    var parsed = BOfficeDeskCore.parseItems(text);
    deskV.parsed = parsed;
    deskV.items = parsed.items || [];
    deskV.previewOk = false;
    if (!deskV.items.length) {
      if (wrap) wrap.hidden = true;
      showInboxNote((parsed.errors && parsed.errors[0]) || "붙여넣은 내용이 없습니다.");
      return;
    }
    renderPreview();                       // 먼저 로컬 분류·검증 결과를 그린다
    if (wrap) wrap.hidden = false;

    if (!deskReady()) { showInboxNote("로그인과 연결 확인 뒤에 미리볼 수 있습니다."); return; }

    var keys = deskV.items.map(function (it) { return it.dedupeKey; });
    var uniq = keys.filter(function (v, i) { return keys.indexOf(v) === i; });
    var path = "/rest/v1/desk_inbox?select=kind,dedupe_key,content_hash,target_id,target_version&dedupe_key=in." + inList(uniq);
    showInboxNote("서버와 중복을 확인하는 중…", true);
    deskGet(path).then(function (r) {
      if (r.ok && Array.isArray(r.data)) {
        var byKey = {};
        r.data.forEach(function (row) { byKey[row.kind + "|" + row.dedupe_key] = row; });
        deskV.items.forEach(function (it) {
          BOfficeDeskCore.applyServerState(it, byKey[it.kind + "|" + it.dedupeKey] || null);
          if (it.status === "duplicate") it.include = false;
          if (it.status === "changed") it.include = false;   // 덮어쓰기는 명시적으로 체크해야 한다
          if (it.status === "error") it.include = false;
        });
        deskV.sqlState = "ok";
        showInboxNote("");
      } else if (r.status === 404 || (r.data && (r.data.code === "PGRST205" || r.data.code === "PGRST202"))) {
        deskV.sqlState = "missing";
        deskV.items.forEach(function (it) {
          BOfficeDeskCore.applyServerState(it, null);
          if (it.status === "error") it.include = false;
        });
        showInboxNote("중복 확인용 표(desk_inbox)가 없습니다 — 05 SQL 적용 전에는 저장할 수 없습니다. 아래 미리보기는 분류·검증 결과만 보여 줍니다.");
      } else {
        deskV.items.forEach(function (it) {
          BOfficeDeskCore.applyServerState(it, null);
          if (it.status === "error") it.include = false;
        });
        showInboxNote("중복 확인에 실패했습니다: " + deskErrText(r) + " — 저장 전에 다시 시도해 주세요.");
      }
      renderDeskChips();
      renderPreview();
    });
  }

  /* 분류를 바꿨을 때: 그 항목만 서버 중복 상태를 다시 확인하고 미리보기를 다시 그린다. */
  function recheckAndRender(it) {
    it.status = it.errors.length ? "error" : "new";
    it.include = it.status === "new";
    if (!deskReady()) { renderPreview(); return; }
    deskGet("/rest/v1/desk_inbox?select=kind,dedupe_key,content_hash,target_id,target_version&dedupe_key=in." + inList([it.dedupeKey]))
      .then(function (r) {
        var row = null;
        if (r.ok && Array.isArray(r.data)) {
          r.data.forEach(function (x) { if (x.kind === it.kind && x.dedupe_key === it.dedupeKey) row = x; });
        }
        BOfficeDeskCore.applyServerState(it, row);
        if (it.status === "duplicate") it.include = false;
        if (it.status === "changed") it.include = false;
        if (it.status === "error") it.include = false;
        renderPreview();
      });
  }

  function renderPreview() {
    var sum = $("deskPreviewSummary");
    var list = $("deskPreviewItems");
    var hint = $("deskApplyHint");
    if (!sum || !list) return;
    var s = BOfficeDeskCore.summarize(deskV.items);
    sum.innerHTML = "";
    [["전체", s.total], ["신규", s.new], ["중복", s.duplicate], ["변경", s.changed], ["오류", s.error], ["저장 대상", s.selected]]
      .forEach(function (p) {
        var sp = document.createElement("span");
        sp.textContent = p[0] + " " + p[1];
        sum.appendChild(sp);
      });
    if (hint) hint.textContent = s.selected ? s.selected + "건을 저장합니다" : "저장할 항목을 선택하세요";
    list.innerHTML = "";

    deskV.items.forEach(function (it) {
      var card = dEl("div", "desk-item" + (it.include ? " sel" : "") + (it.status === "error" ? " err" : ""));
      var top = dEl("div", "desk-item-top");

      var cb = document.createElement("input");
      cb.type = "checkbox";
      cb.checked = !!it.include;
      cb.disabled = it.status === "error" || it.status === "duplicate";
      cb.setAttribute("aria-label", "저장 대상에 포함");
      cb.addEventListener("change", function () {
        it.include = cb.checked;
        card.classList.toggle("sel", cb.checked);
        refreshPreviewSummary();
      });
      top.appendChild(cb);

      var main = dEl("div", "desk-item-main");
      main.appendChild(dEl("div", "desk-item-title", it.title || "(제목 없음)"));
      var meta = dEl("div", "desk-item-meta");
      meta.appendChild(dEl("span", "desk-tag k", it.kind === "approval" ? "승인 요청" : repKindText(it.rkind)));
      meta.appendChild(dEl("span", "desk-tag", it.dept + (it.deptAuto ? " ·자동" : "")));
      var st = dEl("span", "desk-tag " + (it.status === "new" ? "new" : it.status === "duplicate" ? "dup" : it.status === "changed" ? "chg" : "err"),
        BOfficeDeskCore.statusLabel(it.status));
      meta.appendChild(st);
      if (it.periodStart) meta.appendChild(dEl("span", "desk-tag", it.periodStart + (it.periodEnd && it.periodEnd !== it.periodStart ? " ~ " + it.periodEnd : "")));
      if (it.kind === "approval") meta.appendChild(dEl("span", "desk-tag", "위험도 " + it.risk));
      meta.appendChild(dEl("span", "desk-tag", it.dedupeKey));
      main.appendChild(meta);

      if (it.errors.length) {
        main.appendChild(dEl("div", "desk-item-why", "저장 불가: " + it.errors.join(" · ")));
      }
      if (it.status === "changed") {
        main.appendChild(dEl("div", "desk-item-why", "같은 dedupe 키에 다른 내용이 이미 있습니다. 체크하면 기존 보고서·요청을 덮어씁니다(서버 버전 확인 후)."));
      }
      if (it.warnings.length) {
        main.appendChild(dEl("div", "desk-item-body", "참고: " + it.warnings.join(" · ")));
      }
      if (it.body) main.appendChild(dEl("div", "desk-item-body", it.body));

      var choose = dEl("div", "desk-item-choose");
      var kl = dEl("span", null, "분류");
      var ks = document.createElement("select");
      ks.setAttribute("aria-label", "데이터 유형");
      [["report", "보고서"], ["approval", "승인 요청"]].forEach(function (o) {
        var op = document.createElement("option");
        op.value = o[0]; op.textContent = o[1];
        if (it.kind === o[0]) op.selected = true;
        ks.appendChild(op);
      });
      ks.addEventListener("change", function () {
        BOfficeDeskCore.reclassify(it, ks.value, null);
        recheckAndRender(it);
      });
      var ds = document.createElement("select");
      ds.setAttribute("aria-label", "부서");
      BOfficeDeskCore.DEPTS.forEach(function (d) {
        var op = document.createElement("option");
        op.value = d; op.textContent = d;
        if (it.dept === d) op.selected = true;
        ds.appendChild(op);
      });
      ds.addEventListener("change", function () {
        BOfficeDeskCore.reclassify(it, null, ds.value);
        recheckAndRender(it);
      });
      choose.appendChild(kl); choose.appendChild(ks); choose.appendChild(ds);
      main.appendChild(choose);

      top.appendChild(main);
      card.appendChild(top);
      list.appendChild(card);
    });
  }

  function refreshPreviewSummary() {
    var sum = $("deskPreviewSummary");
    var hint = $("deskApplyHint");
    if (!sum) return;
    var s = BOfficeDeskCore.summarize(deskV.items);
    sum.innerHTML = "";
    [["전체", s.total], ["신규", s.new], ["중복", s.duplicate], ["변경", s.changed], ["오류", s.error], ["저장 대상", s.selected]]
      .forEach(function (p) {
        var sp = document.createElement("span");
        sp.textContent = p[0] + " " + p[1];
        sum.appendChild(sp);
      });
    if (hint) hint.textContent = s.selected ? s.selected + "건을 저장합니다" : "저장할 항목을 선택하세요";
  }

  function applyInbox() {
    if (deskV.applying) return;
    var targets = deskV.items.filter(function (it) {
      return it.include && (it.status === "new" || it.status === "changed");
    });
    if (!targets.length) { toast("저장할 항목을 선택하세요"); return; }
    if (deskV.sqlState === "missing") { toast("05 SQL 적용 전에는 저장할 수 없습니다"); return; }

    var btn = $("deskApplyBtn");
    var res = $("deskApplyResult");
    deskV.applying = true;
    if (btn) { btn.disabled = true; btn.textContent = "저장 중…"; }
    if (res) { res.hidden = false; res.innerHTML = ""; res.appendChild(dEl("b", null, "저장 중… 0/" + targets.length)); }

    var results = [];
    var i = 0;

    function step() {
      if (i >= targets.length) return Promise.resolve();
      var it = targets[i++];
      var mode = it.status === "changed" ? "update" : "create";
      var expect = mode === "update" && it.server ? it.server.target_version : null;
      var body = {
        p_kind: it.kind,
        p_dedupe_key: it.dedupeKey,
        p_content_hash: it.contentHash,
        p_payload: BOfficeDeskCore.buildPayload(it),
        p_mode: mode,
        p_expected_version: expect
      };
      return deskRpc("import_desk_item", body).then(function (r) {
        var rec = { item: it, ok: false, status: "failed", message: "" };
        if (r.ok && r.data && r.data.status) {
          rec.status = r.data.status;
          rec.ok = (r.data.status === "created" || r.data.status === "updated" || r.data.status === "unchanged");
          rec.message = r.data.message || "";
          if (r.data.target_id) {
            it.server = { target_id: r.data.target_id, target_version: r.data.target_version || null };
          }
        } else {
          rec.message = deskErrText(r);
        }
        results.push(rec);
        if (res) {
          res.innerHTML = "";
          res.appendChild(dEl("b", null, "저장 중… " + results.length + "/" + targets.length));
        }
        return step();
      });
    }

    step().then(function () {
      deskV.applying = false;
      if (btn) { btn.disabled = false; btn.textContent = "선택 항목 저장"; }
      renderApplyResult(results, targets.length);
      // 저장된 항목은 다시 미리보기로 상태를 맞춘다.
      var saved = results.filter(function (r) { return r.ok; }).length;
      if (saved) {
        deskV.apprLoadedAt = 0; deskV.repLoadedAt = 0;
        setTimeout(function () { previewInbox(); }, 60);
      }
    });
  }

  function renderApplyResult(results, total) {
    var res = $("deskApplyResult");
    if (!res) return;
    res.hidden = false;
    res.innerHTML = "";
    var counts = { created: 0, updated: 0, unchanged: 0, blocked_overwrite: 0, failed: 0, invalid: 0 };
    results.forEach(function (r) {
      if (counts[r.status] === undefined) counts[r.status] = 0;
      counts[r.status]++;
    });
    var okN = counts.created + counts.updated;
    res.appendChild(dEl("b", null, "저장 결과 — 성공 " + okN + " / 시도 " + total));
    var ul = document.createElement("ul");
    function li(text) { ul.appendChild(dEl("li", null, text)); }
    if (counts.created) li("신규 저장 " + counts.created + "건");
    if (counts.updated) li("기존 데이터 변경 반영 " + counts.updated + "건");
    if (counts.unchanged) li("이미 같은 내용 " + counts.unchanged + "건(쓰지 않음)");
    if (counts.blocked_overwrite) li("기존 값과 달라 저장하지 않음 " + counts.blocked_overwrite + "건 — 변경 반영을 켜고 다시 시도하세요");
    if (counts.invalid) li("형식 오류 " + counts.invalid + "건");
    if (counts.failed) li("실패 " + counts.failed + "건");
    results.forEach(function (r) {
      if (r.ok) return;
      li("· " + (r.item.title || "(제목 없음)") + " — " + (r.message || r.status));
    });
    res.appendChild(ul);
    var failed = results.filter(function (r) { return !r.ok; });
    if (failed.length) {
      var again = dEl("button", "btn small", "실패 항목만 다시 시도");
      again.type = "button";
      again.addEventListener("click", function () {
        again.disabled = true;
        deskV.items.forEach(function (it) {
          if (failed.some(function (f) { return f.item === it; })) it.include = true;
        });
        applyInbox();
      });
      res.appendChild(again);
    }
  }

  function inboxSample() {
    var t = $("deskInboxText");
    if (!t) return;
    t.value = [
      "@@ kind: report",
      "@@ 부서: BUSINESS",
      "@@ 유형: 주간보고",
      "@@ 제목: 폴라보레이션 12월 1주차 진행 보고",
      "@@ 기간: 2026-12-05 ~ 2026-12-11",
      "@@ dedupe: polelaboration-2026-w49",
      "---",
      "## 이번 주 완료",
      "- 중남미 사절단 운영지원 계약 조건 확인",
      "- EQL 기획전 종결 정리",
      "",
      "## 다음 주",
      "1. 출국 준비 서류 점검",
      "2. 미하 4분기 정산 자료 요청",
      "@@@",
      "@@ kind: approval",
      "@@ 부서: LIFE",
      "@@ 제목: 출국 전 리오 돌봄 일정 확정",
      "@@ 위험도: medium",
      "@@ 마감: 2026-12-12",
      "---",
      "12/13 출국 전까지 리오 돌봄 일정을 확정해야 합니다. 확정안을 승인해 주세요."
    ].join("\n");
    inboxCount();
    showInboxNote("");
  }

  /* ---------------------------------------------------------------- 재설정 */
  function v13Auth(method, path, body, tokenValue) {
    var c = cfg();
    var h = { "apikey": c.key, "Content-Type": "application/json", "Accept": "application/json" };
    if (tokenValue) h["Authorization"] = "Bearer " + tokenValue;
    var init = { method: method, headers: h };
    if (body !== undefined) init.body = JSON.stringify(body);
    return fetch(c.url + path, init).then(function (res) {
      return res.text().then(function (t) {
        var d = null; try { d = JSON.parse(t); } catch (e) {}
        return { status: res.status, ok: res.ok, data: d, text: t };
      });
    }).catch(function (e) {
      return { status: 0, ok: false, data: null, text: String(e), netError: true };
    });
  }

  function authShowStep(step) {
    var login = $("loginForm");
    var alt = $("authAlt");
    var conn = $("connBox");
    var foot = document.querySelector(".auth-foot");
    var title = $("authTitle");
    var lead = $("authLead");
    var req = $("resetReqBox");
    var nw = $("resetNewBox");
    var notice = $("authNotice");

    if (login) login.hidden = step !== "login";
    if (alt) alt.hidden = step !== "login";
    if (conn) conn.hidden = step !== "login";
    if (foot) foot.hidden = step !== "login";
    if (req) req.hidden = step !== "req";
    if (nw) nw.hidden = step !== "new";
    if (title) title.textContent = step === "req" ? "비밀번호 재설정" : step === "new" ? "새 비밀번호" : "로그인";
    if (lead) lead.hidden = step !== "login";
    if (notice && step !== "login") { notice.hidden = true; notice.textContent = ""; }
    if (step === "req") {
      var e = $("resetEmail");
      if (e) { if (!e.value) e.value = ($("loginEmail") && $("loginEmail").value) || ""; e.focus(); }
    }
    if (step === "new") {
      var p1 = $("resetPw1");
      if (p1) p1.focus();
    }
  }

  function v13RecoveryStart() {
    var hash = location.hash || "";
    if (hash.length < 2) return false;
    var raw = hash.slice(1);
    var params = {};
    raw.split("&").forEach(function (kv) {
      var i = kv.indexOf("=");
      if (i < 0) return;
      params[decodeURIComponent(kv.slice(0, i))] = decodeURIComponent(kv.slice(i + 1));
    });
    var isRecovery = params.type === "recovery" && !!params.access_token;
    var failedLink = (params.error || params.error_code) && /otp_expired|access_denied|expired/i.test(raw);
    if (!isRecovery && !failedLink) return false;

    // 토큰은 읽은 즉시 주소창에서 지운다(뒤로가기·공유로 새지 않게).
    try {
      history.replaceState(null, "", location.pathname + location.search);
    } catch (e) {
      location.hash = "";
    }

    var a = $("authScreen"); if (a) a.hidden = false;
    var shell = $("appShell"); if (shell) shell.hidden = true;
    var boot = $("bootScreen"); if (boot) boot.hidden = true;

    if (failedLink && !isRecovery) {
      authShowStep("login");
      var n = $("authNotice");
      if (n) { n.textContent = "재설정 링크가 만료되었거나 이미 사용되었습니다. 다시 요청해 주세요."; n.hidden = false; }
      var alt = $("authAlt");
      if (alt) alt.hidden = false;
      return true;
    }

    var claim = decodeJwt(params.access_token);
    if (claim && claim.exp && claim.exp * 1000 < Date.now()) {
      authShowStep("login");
      var n2 = $("authNotice");
      if (n2) { n2.textContent = "재설정 링크가 만료되었습니다. 다시 요청해 주세요."; n2.hidden = false; }
      return true;
    }

    deskV.recoveryToken = params.access_token;
    authShowStep("new");
    return true;
  }

  function requestRecover(ev) {
    if (ev) ev.preventDefault();
    var email = ($("resetEmail").value || "").trim();
    var err = $("resetReqErr"), ok = $("resetReqOk"), btn = $("resetReqBtn");
    err.hidden = true; ok.hidden = true;
    if (!email) { err.textContent = "이메일을 넣어 주세요."; err.hidden = false; return; }
    if (Date.now() < deskV.cooldownUntil) {
      err.textContent = "잠시 후 다시 시도해 주세요(60초 제한).";
      err.hidden = false; return;
    }
    btn.disabled = true;
    btn.textContent = "보내는 중…";
    v13Auth("POST", "/auth/v1/recover", {
      email: email,
      redirect_to: location.origin + location.pathname
    }).then(function (r) {
      btn.disabled = false;
      btn.textContent = "재설정 메일 보내기";
      deskV.cooldownUntil = Date.now() + 60000;
      if (r.netError) {
        err.textContent = "서버에 연결할 수 없습니다. 네트워크를 확인해 주세요.";
        err.hidden = false; return;
      }
      if (r.status === 429) {
        err.textContent = "재설정 메일 요청이 너무 많습니다(내장 메일은 시간당 2통). 잠시 후 다시 시도해 주세요.";
        err.hidden = false; return;
      }
      if (r.ok) {
        ok.textContent = "메일을 보냈습니다. 받은편지함과 스팸함을 확인해 주세요. 링크는 한 번만 쓸 수 있습니다.";
        ok.hidden = false;
        return;
      }
      var msg = (r.data && (r.data.error_description || r.data.msg || r.data.error)) || r.text || "";
      if (/redirect/i.test(msg)) {
        err.textContent = "재설정 주소가 Supabase Redirect URLs에 등록되어 있지 않습니다. 대표가 대시보드에서 " + (location.origin + location.pathname) + " 를 추가해야 합니다.";
      } else {
        err.textContent = "보내지 못했습니다: " + (msg || r.status);
      }
      err.hidden = false;
    });
  }

  function applyNewPassword(ev) {
    if (ev) ev.preventDefault();
    var p1 = $("resetPw1").value || "";
    var p2 = $("resetPw2").value || "";
    var err = $("resetNewErr"), ok = $("resetNewOk"), btn = $("resetNewBtn");
    err.hidden = true; ok.hidden = true;
    if (p1.length < 8) { err.textContent = "비밀번호는 8자 이상이어야 합니다."; err.hidden = false; return; }
    if (p1 !== p2) { err.textContent = "두 비밀번호가 다릅니다."; err.hidden = false; return; }
    if (!deskV.recoveryToken) {
      err.textContent = "재설정 링크가 없습니다. 로그인 화면에서 다시 요청해 주세요.";
      err.hidden = false; return;
    }
    btn.disabled = true;
    btn.textContent = "저장 중…";
    v13Auth("PUT", "/auth/v1/user", { password: p1 }, deskV.recoveryToken).then(function (r) {
      if (r.netError || r.status >= 500) {
        btn.disabled = false; btn.textContent = "새 비밀번호 저장";
        err.textContent = "서버에 연결하지 못했습니다. 잠시 후 다시 시도해 주세요.";
        err.hidden = false; return;
      }
      if (!r.ok) {
        btn.disabled = false; btn.textContent = "새 비밀번호 저장";
        var msg = (r.data && (r.data.error_description || r.data.msg || r.data.error)) || r.text || "";
        if (r.status === 401 || r.status === 403 || /expired|invalid|used/i.test(msg)) {
          err.textContent = "링크가 만료되었거나 이미 사용되었습니다. 재설정을 다시 요청해 주세요.";
        } else if (/password/i.test(msg)) {
          err.textContent = "비밀번호 규칙을 충족하지 못했습니다: " + msg;
        } else {
          err.textContent = "바꾸지 못했습니다: " + (msg || r.status);
        }
        err.hidden = false;
        return;
      }
      // 복구 세션 폐기 → 같은 토큰 재사용이 거부되는지 실측한다.
      var usedToken = deskV.recoveryToken;
      deskV.recoveryToken = "";
      v13Auth("POST", "/auth/v1/logout", {}, usedToken).then(function () {
        return v13Auth("GET", "/auth/v1/user", undefined, usedToken);
      }).then(function (check) {
        btn.disabled = false;
        btn.textContent = "새 비밀번호 저장";
        $("resetPw1").value = ""; $("resetPw2").value = "";
        ok.textContent = "비밀번호를 바꿨습니다." +
          (check && (check.status === 401 || check.status === 403)
            ? " 복구 세션도 폐기되었습니다(같은 링크는 다시 쓸 수 없습니다)."
            : " 다만 복구 세션 폐기를 확인하지 못했습니다 — 열려 있는 창이 있으면 로그아웃해 주세요.") +
          " 이제 새 비밀번호로 로그인하세요.";
        ok.hidden = false;
        setTimeout(function () {
          authShowStep("login");
          var n = $("authNotice");
          if (n) { n.textContent = ok.textContent; n.hidden = false; }
          var e = $("loginEmail"); if (e) e.focus();
        }, 1200);
      });
    });
  }

  /* ---------------------------------------------------------------- 바인딩 */
  function bindAuthV13() {
    var forgot = $("forgotBtn");
    if (forgot && !forgot.__v13) {
      forgot.__v13 = true;
      forgot.addEventListener("click", function () {
        authShowStep("req");
        var n = $("authNotice"); if (n) n.hidden = true;
      });
    }
    var back = $("resetReqBack");
    if (back && !back.__v13) {
      back.__v13 = true;
      back.addEventListener("click", function () { authShowStep("login"); });
    }
    var rf = $("resetReqForm");
    if (rf && !rf.__v13) { rf.__v13 = true; rf.addEventListener("submit", requestRecover); }
    var nf = $("resetNewForm");
    if (nf && !nf.__v13) { nf.__v13 = true; nf.addEventListener("submit", applyNewPassword); }
  }

  function bindDesk() {
    if (deskV.bound) return;
    deskV.bound = true;

    var tabs = document.querySelectorAll(".desk-tab");
    for (var i = 0; i < tabs.length; i++) {
      tabs[i].addEventListener("click", function () { deskSetSub(this.getAttribute("data-desk")); });
    }

    if ($("deskPreviewBtn")) $("deskPreviewBtn").addEventListener("click", previewInbox);
    if ($("deskClearBtn")) $("deskClearBtn").addEventListener("click", function () {
      $("deskInboxText").value = "";
      $("deskPreviewWrap").hidden = true;
      deskV.items = []; deskV.parsed = null;
      inboxCount(); showInboxNote("");
    });
    if ($("deskSampleBtn")) $("deskSampleBtn").addEventListener("click", inboxSample);
    if ($("deskInboxText")) $("deskInboxText").addEventListener("input", inboxCount);
    if ($("deskApplyBtn")) $("deskApplyBtn").addEventListener("click", applyInbox);

    var af = document.querySelectorAll("#deskApprFilters .chip");
    for (var j = 0; j < af.length; j++) {
      af[j].addEventListener("click", function () {
        deskV.apprFilter = this.getAttribute("data-appr");
        for (var k = 0; k < af.length; k++) af[k].classList.toggle("sel", af[k] === this);
        renderApprovals();
      });
    }
    var ar = $("deskApprRefresh");
    if (ar) ar.addEventListener("click", function () { loadApprovals(true); });

    var rf = document.querySelectorAll("#deskRepFilters .chip");
    for (var m = 0; m < rf.length; m++) {
      rf[m].addEventListener("click", function () {
        deskV.repFilter = this.getAttribute("data-rep");
        for (var k = 0; k < rf.length; k++) rf[k].classList.toggle("sel", rf[k] === this);
        renderReports();
      });
    }
    var rr = $("deskRepRefresh");
    if (rr) rr.addEventListener("click", function () { loadReports(true); });
    var togg = $("deskRepNewToggle");
    if (togg) togg.addEventListener("click", function () {
      var f = $("deskRepForm");
      f.hidden = !f.hidden;
      if (!f.hidden) $("deskRepTitle").focus();
    });
    if ($("deskRepSave")) $("deskRepSave").addEventListener("click", saveReport);
    if ($("deskRepCancel")) $("deskRepCancel").addEventListener("click", function () {
      $("deskRepForm").hidden = true;
    });
  }

  /* 워크스페이스가 열린 뒤: 배지·SQL 상태를 조용히 확인한다(실패해도 화면을 막지 않는다). */
  function v13AfterWorkspace() {
    bindAuthV13();
    if (!deskReady()) return;
    deskProbeSql().then(function () {
      if (deskV.sub === "inbox") renderDeskChips();
    });
    loadApprovals();
  }

  bindAuthV13();
