// SPDX-License-Identifier: GPL-3.0-or-later
// immich-deb Cockpit page: a front end over the kit's scripts. Everything runs as the
// logged-in user through cockpit.spawn; steps that use sudo run in a pseudo-terminal, and a
// password prompt from sudo is answered from a dialog (the password goes to sudo only).
// Builds run as a systemd user unit (immich-deb-build.service), so they outlive the page.
/* global cockpit */
"use strict";

(() => {
  const $ = id => document.getElementById(id);
  const BUILD_UNIT = "immich-deb-build.service";
  const REPO_KEY = "immich-deb:repo";

  let KIT = null;          // kit directory
  let USER = null;         // cockpit.user()
  let ST = null;           // lib/ui-status.sh output
  let latest = null;       // { version, newer } from watch-immich-releases.sh --check
  let task = null;         // foreground task title while one runs
  let follow = null;       // { proc, file } tail -F of a build log
  let buildOutcome = null; // { version, ok, stopped } of the last build watched on this page
  let stopRequested = false;
  let timer = null;

  // ---------------------------------------------------------------- theme (follows Cockpit)
  function applyTheme() {
    let s = null;
    try { s = localStorage.getItem("shell:style"); } catch (e) { /* storage blocked */ }
    if (s === "dark" || s === "light") document.documentElement.dataset.theme = s;
    else delete document.documentElement.dataset.theme;
  }
  window.addEventListener("storage", e => { if (e.key === "shell:style") applyTheme(); });
  applyTheme();

  // ---------------------------------------------------------------- small helpers
  function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text !== undefined && text !== null) n.textContent = text;
    return n;
  }
  const mb = b => (b / 1e6).toFixed(0) + " MB";
  const gb = b => (b / 1e9).toFixed(1) + " GB";
  const when = t => new Date(t * 1000).toLocaleString(undefined, { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" });
  const stamp = () => {  // local time, like the build's own log names: 20261128-213501
    const d = new Date(), p = n => String(n).padStart(2, "0");
    return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}${p(d.getSeconds())}`;
  };
  function repoPath() {
    try { return localStorage.getItem(REPO_KEY) || "/srv/apt/immich"; } catch (e) { return "/srv/apt/immich"; }
  }
  function setState(card, s) { $(card).dataset.s = s; }

  function banner(kind, title, text) {
    const b = $("banner");
    b.replaceChildren();
    if (!title) { b.hidden = true; return; }
    b.append(el("strong", null, title), document.createTextNode(text || ""));
    b.dataset.kind = kind;
    b.hidden = false;
  }

  // Run a command and collect its output; never rejects.
  function capture(argv, opts) {
    return new Promise(resolve => {
      let out = "";
      const p = cockpit.spawn(argv, Object.assign({ err: "out" }, opts || {}));
      p.stream(d => { out += d; });
      p.then(() => resolve({ code: 0, out }))
        .catch(ex => resolve({ code: ex.exit_status ?? 1, out, error: ex.message || ex.problem || String(ex) }));
    });
  }

  // ---------------------------------------------------------------- dialogs
  function show(dlg) {
    return new Promise(resolve => {
      dlg.returnValue = "";
      dlg.addEventListener("close", () => resolve(dlg.returnValue === "ok"), { once: true });
      dlg.showModal();
    });
  }
  function body(parts) {
    const frag = document.createDocumentFragment();
    for (const p of parts) {
      if (p === null || p === undefined) continue;
      frag.append(typeof p === "string" ? el("p", null, p) : p);
    }
    return frag;
  }
  function kv(pairs) {
    const dl = el("dl", "kv");
    for (const [k, v] of pairs) dl.append(el("dt", null, k), el("dd", null, v));
    return dl;
  }
  function confirmDialog({ title, parts, ok = "OK", danger = false }) {
    const d = $("dlg-confirm");
    $("confirm-title").textContent = title;
    $("confirm-body").replaceChildren(body(parts));
    $("confirm-ok").textContent = ok;
    if (danger) d.dataset.danger = ""; else delete d.dataset.danger;
    return show(d);
  }
  async function ask({ title, text, label, value }) {
    $("ask-title").textContent = title;
    $("ask-text").textContent = text;
    $("ask-label").textContent = label;
    $("ask-input").value = value;
    return (await show($("dlg-ask"))) ? $("ask-input").value.trim() : null;
  }
  async function askPassword(prompt) {
    $("password-prompt").textContent = prompt.replace(/:\s*$/, "");
    $("password-input").value = "";
    const ok = await show($("dlg-password"));
    const v = $("password-input").value;
    $("password-input").value = "";
    return ok ? v : null;
  }

  // ---------------------------------------------------------------- output pane
  let logPartial = "";
  let logLines = 0;
  function logReset(title) {
    $("log").replaceChildren();
    $("log-title").textContent = title;
    logPartial = ""; logLines = 0;
  }
  function logAppend(text) {
    const pre = $("log");
    const atEnd = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 30;
    text = logPartial + text.replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "").replace(/\r\n/g, "\n").replace(/\r/g, "");
    const lines = text.split("\n");
    logPartial = lines.pop();
    const frag = document.createDocumentFragment();
    for (const line of lines) {
      const cls = /^=== \[/.test(line) ? "step-line" : /(^|\s)(ERROR|FAILED|FAIL)\b|^E: /.test(line) ? "err-line" : null;
      frag.append(cls ? el("span", cls, line + "\n") : document.createTextNode(line + "\n"));
      logLines++;
    }
    pre.append(frag);
    while (logLines > 6000 && pre.firstChild) { pre.firstChild.remove(); logLines--; }
    if (atEnd) pre.scrollTop = pre.scrollHeight;
  }
  function logFlush() { if (logPartial) { logAppend("\n"); } }

  // A foreground task in a pseudo-terminal; answers sudo's password prompt from the dialog.
  function runTask(title, argv) {
    return new Promise(resolve => {
      stopFollow();
      task = title;
      setBusy();
      logReset(title);
      $("log-pick").value = "";
      let out = "";
      let tail = "";
      const proc = cockpit.spawn(argv, { pty: true, err: "out", environ: ["LC_ALL=C", "LANG=C", "TERM=dumb"] });
      proc.stream(d => {
        out += d;
        logAppend(d);
        tail = (tail + d).slice(-400);
        const m = tail.match(/(\[sudo\] password for [^:\n]*:|Password:)\s*$/);
        if (m) {
          tail = "";
          askPassword(m[1]).then(pw => {
            if (pw === null) { proc.close("terminated"); } else { proc.input(pw + "\n", true); }
          });
        }
      });
      const done = code => {
        logFlush();
        logAppend(code === 0 ? "\n— finished —\n" : `\n— stopped (exit ${code}) —\n`);
        task = null;
        setBusy();
        resolve({ code, out });
      };
      proc.then(() => done(0)).catch(ex => done(ex.exit_status ?? 1));
    });
  }

  // ---------------------------------------------------------------- build log following
  function stopFollow() {
    if (follow) { try { follow.proc.close(); } catch (e) { /* closed */ } follow = null; }
  }
  const STEP_RE = /^=== \[(\S+) \+(\d+)s\] (.*)$/;
  let steps = [];
  function trackSteps(text) {
    for (const line of text.split("\n")) {
      const m = line.match(STEP_RE);
      if (m) steps.push({ name: m[3], at: +m[2] });
    }
  }
  function followLog(file, title) {
    if (follow && follow.file === file) return;
    stopFollow();
    logReset(title);
    steps = [];
    const proc = cockpit.spawn(["tail", "-n", "+1", "-F", file], { err: "ignore" });
    proc.stream(d => { trackSteps(d); logAppend(d); renderBuild(); });
    proc.catch(() => { /* closed */ });
    follow = { proc, file };
  }

  // ---------------------------------------------------------------- status
  async function refresh() {
    const r = await capture([KIT + "/lib/ui-status.sh", repoPath()]);
    if (r.code !== 0) { banner("error", "Status failed", " " + (r.out || r.error)); return; }
    try { ST = JSON.parse(r.out); } catch (e) { banner("error", "Status failed", " unreadable answer from lib/ui-status.sh"); return; }
    render();
    // Follow a running build (started here, by the watcher, or in a terminal).
    if (buildRunning() && !task) {
      const logs = ST.workspace.logs;
      const pick = ST.workspace.ui_build === "active"
        ? logs.find(l => l.name.startsWith("ui-build-")) : logs.find(l => l.name.startsWith("watch-")) || logs[0];
      if (pick) followLog(pick.file, "Build output — " + pick.name);
    } else if (follow && !task) {
      // The build ended: read the outcome from what was followed.
      const text = $("log").textContent;
      const ok = /=== .*Done: /.test(text);
      const ver = (follow.file.match(/-(\d+\.\d+\.\d+)-/) || [])[1];
      buildOutcome = { version: ver, ok, stopped: !ok && stopRequested };
      stopRequested = false;
      setTimeout(stopFollow, 1500);
      if (ok) banner("done", "Build finished", ` ${ver || ""}: the package is in Built packages. Test it, then publish it.`);
      else if (buildOutcome.stopped) banner("done", "Build stopped", ` ${ver || ""}: nothing was published; cached parts are kept for the next build.`);
      else banner("error", "Build failed", ` ${ver || ""}: see the output below.`);
      render();
    }
    schedule();
  }
  function schedule() {
    clearTimeout(timer);
    timer = setTimeout(refresh, buildRunning() ? 8000 : 30000);
  }
  const buildRunning = () => ST && (ST.workspace.ui_build === "active" || ST.workspace.locked);

  async function checkRelease() {
    $("btn-check").disabled = true;
    $("rel-status").textContent = "Asking GitHub…";
    const r = await capture([KIT + "/watch-immich-releases.sh", "--check"]);
    $("btn-check").disabled = false;
    let m;
    if (r.code === 4 && (m = r.out.match(/new Immich release: (\S+)/))) latest = { version: m[1], newer: true };
    else if (r.code === 0 && (m = r.out.match(/Immich (\S+) is the latest release/))) latest = { version: m[1], newer: false };
    else if (r.code === 0) { $("rel-status").textContent = "A check is already running; try again in a minute."; return; }
    else { latest = null; $("rel-status").textContent = "Could not reach GitHub: " + (r.out.trim().split("\n").pop() || r.error); setState("card-release", "warn"); return; }
    render();
  }

  // ---------------------------------------------------------------- rendering
  function render() {
    if (!ST) return;
    const h = ST.host, w = ST.workspace, k = ST.kit;
    $("sub").textContent = [h.name, h.arch, k.commit ? "kit " + k.commit.split(" ").slice(0, 2).join(" ") : "kit " + k.path,
      k.dirty ? "modified" : null].filter(Boolean).join("  ·  ");

    if (!k.config) banner("error", "Not set up", " config.env is missing in " + k.path + ": copy config.env.example to config.env and set MAINTAINER.");
    else if (!k.maintainer_set) banner("error", "Not set up", " set MAINTAINER in " + k.path + "/config.env (it goes into every package).");

    // Upstream release
    const built = w.last_version ? w.last_version + (w.last_revision ? "-" + w.last_revision : "") : "none";
    $("rel-built").textContent = built;
    if (latest) {
      $("rel-latest").textContent = latest.version;
      $("rel-latest").classList.toggle("hot", latest.newer);
      $("rel-status").textContent = latest.newer
        ? `Immich ${latest.version} is out and not built here yet.`
        : "Up to date: the latest release is built.";
      setState("card-release", latest.newer ? "warn" : "ok");
    }

    renderBuild();

    // Built packages
    const rows = $("pkg-rows");
    rows.replaceChildren();
    $("pkg-count").textContent = w.out.length ? `${w.out.length} in out/` : "";
    let ready = false;
    if (!w.out.length && !w.incoming.length) rows.append(el("div", "empty", "No packages yet. Build one first."));
    for (const p of w.out) {
      const row = el("div", "row");
      const left = el("div");
      left.append(el("div", "ver", p.version), el("div", "meta", `${mb(p.size)} · ${when(p.mtime)}`));
      const right = el("div", "right");
      const canPublish = p.checked && !p.published && ST.repo.exists;
      if (p.published) right.append(el("span", "tag ok", "Published"));
      else if (!p.checked) right.append(el("span", "tag warn", "Not checked"));
      else if (p.older_than_published) right.append(el("span", "tag", "Older"));
      else { right.append(el("span", "tag info", "Ready")); ready = true; }
      if (canPublish) {
        const b = el("button", "btn small" + (p.older_than_published ? "" : " primary"), "Publish");
        b.type = "button";
        b.dataset.action = "publish";
        b.addEventListener("click", () => publish(p));
        right.append(b);
      }
      row.title = p.name;
      row.append(left, el("span", "arch", p.arch), right);
      rows.append(row);
    }
    if (w.incoming.length) {
      rows.append(el("div", "group label", "Unfinished builds — cannot be published"));
      for (const p of w.incoming) {
        const row = el("div", "row");
        const left = el("div");
        left.append(el("div", "ver", p.version), el("div", "meta", when(p.mtime)));
        const right = el("div", "right");
        right.append(el("span", "tag danger", "Failed"));
        row.title = p.file;
        row.append(left, el("span", "arch", p.arch), right);
        rows.append(row);
      }
    }
    setState("card-packages", ready ? "warn" : w.out.length ? "ok" : "off");

    // Repository
    $("repo-path").textContent = ST.repo.path;
    const rr = $("repo-rows");
    rr.replaceChildren();
    if (!ST.repo.exists) {
      rr.append(el("div", "empty", `No repository at ${ST.repo.path}. Create it once in a terminal (README: “Setting up a repository”), or choose another folder.`));
      setState("card-repo", "warn");
    } else {
      for (const arch of ["amd64", "arm64"]) {
        const list = (ST.repo.published[arch] || []).filter(e => e.package === "immich");
        if (!list.length) continue;
        rr.append(el("div", "group label", arch));
        list.forEach((e, i) => {
          const row = el("div", "row");
          const left = el("div");
          left.append(el("div", "ver", e.version), el("div", "meta", mb(e.size)));
          row.append(left, el("span", "arch", arch));
          const right = el("div", "right");
          right.append(el("span", i === 0 ? "tag ok" : "tag", i === 0 ? "Offered" : "Kept"));
          row.append(right);
          rr.append(row);
        });
      }
      const other = [];
      for (const arch of ["amd64", "arm64"]) {
        for (const e of ST.repo.published[arch] || []) if (e.package !== "immich") other.push([e, arch]);
      }
      if (other.length) {
        rr.append(el("div", "group label", "Other packages"));
        for (const [e, arch] of other) {
          const row = el("div", "row");
          const left = el("div");
          left.append(el("div", "meta", e.package), el("div", "meta", e.version));
          row.append(left, el("span", "arch", arch), el("div", "right"));
          rr.append(row);
        }
      }
      if (!rr.children.length) rr.append(el("div", "empty", "The repository is empty."));
      setState("card-repo", "ok");
    }

    // Watcher
    const on = ST.watcher.timer === "enabled";
    $("watch-timer").textContent = on ? "On" : "Off";
    $("watch-next").textContent = on && ST.watcher.next ? ST.watcher.next.replace(/^\w+ /, "") : "—";
    $("watch-last").textContent = ST.watcher.tried ? `${ST.watcher.tried} · ${ST.watcher.result}` : "—";
    $("watch-last").classList.toggle("hot", /failed|needs-review/.test(ST.watcher.result || ""));
    $("btn-watch").textContent = on ? "Turn off" : "Turn on";
    $("btn-linger").hidden = h.linger;
    setState("card-watch", /failed|needs-review/.test(ST.watcher.result || "") || (on && !h.linger) ? "warn" : on ? "ok" : "off");

    // This machine
    $("host-immich").textContent = h.immich || "Not installed";
    $("host-service").textContent = h.service || "—";
    $("host-service").classList.toggle("hot", !!h.immich && h.service !== "active");
    $("host-free").textContent = gb(w.free);
    $("host-free").classList.toggle("hot", w.free < 5e9);
    $("btn-upgrade").hidden = !h.behind;
    if (h.behind) $("btn-upgrade").textContent = `Update to ${ST.repo.newest[h.arch]}…`;
    setState("card-host", !h.immich ? "off" : h.service !== "active" || h.behind || w.free < 5e9 ? "warn" : "ok");

    // Log list
    const pick = $("log-pick");
    const cur = pick.value;
    pick.replaceChildren(el("option", null, task || follow ? "Current output" : "Log files…"));
    pick.firstChild.value = "";
    for (const l of w.logs) {
      const o = el("option", null, `${l.name}  (${when(l.mtime)})`);
      o.value = l.file;
      pick.append(o);
    }
    pick.value = [...pick.options].some(o => o.value === cur) ? cur : "";

    setBusy();
  }

  function renderBuild() {
    if (!ST) return;
    const running = buildRunning();
    const dots = $("build-dots");
    dots.replaceChildren();
    if (running) {
      const s = steps[steps.length - 1];
      $("build-state").textContent = "Running";
      $("build-step").textContent = s ? `${s.name} · ${Math.round(s.at / 60)} min` : "starting…";
      steps.forEach((_, i) => dots.append(el("i", i === steps.length - 1 ? "now" : "done")));
      setState("card-build", "run");
    } else if (buildOutcome) {
      $("build-state").textContent = buildOutcome.ok ? "Done" : buildOutcome.stopped ? "Stopped" : "Failed";
      $("build-step").textContent = buildOutcome.version || "";
      steps.forEach((_, i) => dots.append(el("i", !buildOutcome.ok && i === steps.length - 1 ? "bad" : "done")));
      setState("card-build", buildOutcome.ok ? "ok" : buildOutcome.stopped ? "off" : "crit");
    } else {
      $("build-state").textContent = "Idle";
      $("build-step").textContent = ST.workspace.drift ? "upstream changes waiting for review" : "";
      setState("card-build", ST.workspace.drift ? "warn" : "off");
    }
    $("btn-build").textContent = latest && latest.newer ? `Build ${latest.version}…` : "Build…";
    $("btn-stop").hidden = ST.workspace.ui_build !== "active";
  }

  function setBusy() {
    const fg = !!task;
    for (const b of document.querySelectorAll(".card .btn, #btn-refresh")) {
      if (b.id === "btn-stop") continue;
      b.disabled = fg || (b.id === "btn-build" && buildRunning());
    }
    $("log-pick").disabled = fg;
  }

  // ---------------------------------------------------------------- actions
  async function startBuild() {
    $("build-version").value = latest && latest.newer ? latest.version : (ST.workspace.last_version || (latest && latest.version) || "");
    $("build-message").value = "";
    if (!(await show($("dlg-build")))) return;
    const ver = $("build-version").value.trim().replace(/^v/, "");
    if (!/^\d+\.\d+\.\d+$/.test(ver)) { banner("error", "Not started", " the version must look like 3.5.0."); return; }
    const args = [];
    if ($("build-prune").checked) args.push("--prune", "2");
    if ($("build-nolintian").checked) args.push("--no-lintian");
    const msg = $("build-message").value.trim();
    if (msg) args.push("--message", msg);
    if (!ST.host.linger) {
      const go = await confirmDialog({
        title: "Keep this page open?",
        parts: ["“Keep running when logged out” is off, so the build stops when your Cockpit session ends (closing the browser ends it after a while).",
          "Turn it on under Automatic builds to let builds finish on their own, or keep this page open until the build is done."],
        ok: "Build anyway",
      });
      if (!go) return;
    }
    banner();
    buildOutcome = null;
    const build = KIT + "/build-immich-deb.sh";
    let r = await runTask(`Preflight for ${ver}`, [build, ver, "--check"]);
    if (r.code !== 0 && /release \S+ is not yet reviewed/.test(r.out)) {
      if (!(await reviewRelease(ver))) { banner("error", "Not started", ` release ${ver} was not accepted.`); return; }
      r = await runTask(`Recording the review for ${ver}`, [build, ver, "--check", "--accept-upstream"]);
    } else if (r.code !== 0 && /upstream build recipes changed since they were last reviewed/.test(r.out)) {
      if (!(await reviewDrift(ver))) { banner("error", "Not started", " upstream changes were not accepted."); return; }
      r = await runTask(`Recording the review for ${ver}`, [build, ver, "--check", "--accept-upstream"]);
    }
    if (r.code !== 0) { banner("error", "Preflight failed", " see the output below; nothing was built."); await refresh(); return; }
    const logDir = ST.workspace.path + "/logs";
    const log = `${logDir}/ui-build-${ver}-${stamp()}.log`;
    await capture(["mkdir", "-p", logDir]);
    // No shell: systemd expands $ in command lines, so it writes the log itself.
    const s = await capture(["systemd-run", "--user", "--unit=" + BUILD_UNIT, "--collect", "--quiet",
      "--description=Immich package build " + ver, "--property=Nice=10", "--property=IOSchedulingClass=idle",
      "--property=StandardInput=null", "--property=StandardOutput=file:" + log, "--property=StandardError=inherit",
      "--", build, ver, ...args]);
    if (s.code !== 0) { banner("error", "Not started", " " + (s.out || s.error)); return; }
    steps = [];
    followLog(log, "Build output — " + log.split("/").pop());
    await refresh();
  }

  async function reviewDrift(ver) {
    const diff = await capture(["cat", ST.workspace.path + "/logs/upstream-drift.diff"]);
    const pre = el("pre", null, diff.out.slice(0, 60000) || "(no diff file)");
    return confirmDialog({
      title: "Upstream changed its build recipe",
      parts: [
        `Immich ${ver} (or its image library recipes) changed something the kit re-implements. The diff is below.`,
        "Accept only if you have checked that the kit still builds the same thing (normally a developer's review: if unsure, ask before accepting). Accepting records these recipes as reviewed in the kit.",
        pre,
      ],
      ok: "Accept and build",
      danger: true,
    });
  }

  // A release the kit has not built before: its release notes, and the recipe diff if any.
  async function reviewRelease(ver) {
    const url = `https://github.com/immich-app/immich/releases/tag/v${ver}`;
    const link = el("a", null, url);
    link.href = url; link.target = "_blank"; link.rel = "noopener noreferrer";
    const linkLine = el("p"); linkLine.append(link);
    const diff = await capture(["cat", ST.workspace.path + "/logs/upstream-drift.diff"]);
    const parts = [
      `Immich ${ver} has not been reviewed for this kit yet. Read its release notes (breaking changes, database migrations, new requirements) before building it:`,
      linkLine,
    ];
    if (diff.out.trim()) {
      parts.push("It also changes build recipes the kit re-implements (diff below): accept only if you have checked that the kit still builds the same thing; if unsure, ask before accepting.");
      parts.push(el("pre", null, diff.out.slice(0, 60000)));
    }
    parts.push("Accepting records the release and its commit in the kit's upstream-reviewed/ folder; commit that change afterwards.");
    return confirmDialog({ title: `Review Immich ${ver}`, parts, ok: "Accept and build", danger: true });
  }

  async function stopBuild() {
    if (!(await confirmDialog({
      title: "Stop the build?",
      parts: ["The build is stopped now. Nothing is published or changed in the repository; a later build starts that step again (cached parts are kept)."],
      ok: "Stop build", danger: true,
    }))) return;
    stopRequested = true;
    await capture(["systemctl", "--user", "stop", BUILD_UNIT]);
    await refresh();
  }

  async function publish(p) {
    const newest = ST.repo.newest[p.arch];
    const older = p.older_than_published;
    const ok = await confirmDialog({
      title: `Publish ${p.version}?`,
      parts: [
        kv([["Package", `immich ${p.version}`], ["Architecture", p.arch], ["Repository", ST.repo.path],
          ["Offered now", newest || "nothing yet"]]),
        older
          ? `This is older than ${newest}, so machines will not install it; it is only kept for rollbacks.`
          : `Machines using this repository will be offered ${p.version} at their next apt upgrade. Each saves a backup of its Immich database before upgrading.`,
        "There is no un-publish button: a published version stays in the repository until old versions are removed.",
      ],
      ok: "Publish", danger: true,
    });
    if (!ok) return;
    const r = await runTask(`Publishing ${p.version}`, [KIT + "/publish-immich-deb.sh", "--repo", ST.repo.path, p.file]);
    if (r.code === 0) banner("done", "Published", ` ${p.version} (${p.arch}) is now in ${ST.repo.path}.`);
    else banner("error", "Not published", " see the output below; the repository was not changed.");
    await refresh();
  }

  async function mirror() {
    if (!(await confirmDialog({
      title: "Update VectorChord?",
      parts: ["Downloads the newest VectorChord 1.x (the PostgreSQL extension Immich needs) from the Pigsty repository, checks its signature and publishes it here. Machines get it at their next apt upgrade; the Immich package only accepts versions this Immich supports."],
      ok: "Update",
    }))) return;
    const r = await runTask("Updating VectorChord", [KIT + "/publish-immich-deb.sh", "--repo", ST.repo.path, "--mirror"]);
    banner(r.code === 0 ? "done" : "error", r.code === 0 ? "Done" : "Failed", r.code === 0 ? " the repository has the newest VectorChord." : " see the output below.");
    await refresh();
  }

  async function prunePool() {
    const n = await ask({
      title: "Remove old versions",
      text: "Keeps the newest versions of each package and architecture and deletes older files from the repository. At least 2, so the previous version stays available for a rollback.",
      label: "Versions to keep", value: "3",
    });
    if (n === null) return;
    if (!/^\d+$/.test(n) || +n < 2) { banner("error", "Not changed", " keep at least 2 versions."); return; }
    if (!(await confirmDialog({
      title: `Keep only ${n} versions?`,
      parts: [`Older versions are deleted from ${ST.repo.path}. Machines can then no longer reinstall them from here.`],
      ok: "Remove old versions", danger: true,
    }))) return;
    const r = await runTask(`Keeping ${n} versions`, [KIT + "/publish-immich-deb.sh", "--repo", ST.repo.path, "--prune-pool", n]);
    banner(r.code === 0 ? "done" : "error", r.code === 0 ? "Done" : "Failed", r.code === 0 ? ` old versions removed; ${n} kept.` : " see the output below.");
    await refresh();
  }

  async function chooseRepo() {
    const v = await ask({ title: "Repository folder", text: "Where the APT repository lives on this machine.", label: "Folder", value: repoPath() });
    if (v === null) return;
    if (!v.startsWith("/")) { banner("error", "Not changed", " give a full path, like /srv/apt/immich."); return; }
    try { localStorage.setItem(REPO_KEY, v); } catch (e) { /* storage blocked */ }
    await refresh();
  }

  async function toggleWatch() {
    if (ST.watcher.timer === "enabled") {
      if (!(await confirmDialog({ title: "Turn off automatic builds?", parts: ["New releases are then only built when you start a build here."], ok: "Turn off" }))) return;
      await capture(["systemctl", "--user", "disable", "--now", "immich-deb-watch.timer"]);
    } else {
      if (!(await confirmDialog({
        title: "Turn on automatic builds?",
        parts: ["Once a day this machine asks GitHub for the newest Immich release. When there is a new one, it builds it (15–45 minutes, about 235 MB) and keeps only the 2 newest versions in the workspace.",
          "It never publishes: new packages wait in Built packages until you publish them."],
        ok: "Turn on",
      }))) return;
      const script = 'set -e; d=$HOME/.config/systemd/user; mkdir -p "$d"; ' +
        'sed "s|%h/immich-deb/|$1/|" "$1/systemd/immich-deb-watch.service" > "$d/immich-deb-watch.service"; ' +
        'cp "$1/systemd/immich-deb-watch.timer" "$d/"; systemctl --user daemon-reload; ' +
        "systemctl --user enable --now immich-deb-watch.timer";
      const r = await capture(["/bin/sh", "-c", script, "sh", KIT]);
      if (r.code !== 0) banner("error", "Not turned on", " " + r.out);
    }
    await refresh();
  }

  async function linger() {
    if (!(await confirmDialog({
      title: "Keep running when logged out?",
      parts: [`Lets builds and the daily check run while nobody is logged in to this machine (loginctl enable-linger ${USER.name}). Needs the administrator password.`],
      ok: "Turn on",
    }))) return;
    const r = await runTask("Keep running when logged out", ["sudo", "loginctl", "enable-linger", USER.name]);
    if (r.code !== 0) banner("error", "Not changed", " see the output below.");
    await refresh();
  }

  async function upgradeHere() {
    const v = ST.repo.newest[ST.host.arch];
    if (!(await confirmDialog({
      title: `Update Immich to ${v}?`,
      parts: [kv([["Installed", ST.host.immich], ["New", v]]),
        "Immich on this machine stops for a few minutes: the package saves a backup of the database, installs the new version and starts Immich again. Needs the administrator password."],
      ok: "Update", danger: true,
    }))) return;
    const r = await runTask(`Updating Immich to ${v}`, ["sudo", "/bin/sh", "-c",
      "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade immich"]);
    banner(r.code === 0 ? "done" : "error", r.code === 0 ? "Updated" : "Update failed",
      r.code === 0 ? ` Immich ${v} is installed here.` : " see the output below; README.Debian explains how to recover.");
    await refresh();
  }

  async function showLog() {
    const f = $("log-pick").value;
    if (!f) return;
    stopFollow();
    const r = await capture(["tail", "-n", "3000", f]);
    logReset(f.split("/").pop());
    logAppend(r.out);
    logFlush();
  }

  // ---------------------------------------------------------------- start
  async function findKit() {
    for (const p of [USER.home + "/.local/share/cockpit/immich-deb", "/usr/local/share/cockpit/immich-deb", "/usr/share/cockpit/immich-deb"]) {
      const r = await capture(["readlink", "-e", p]);
      const dir = r.out.trim().replace(/\/cockpit$/, "");
      if (r.code === 0 && dir && (await capture(["test", "-x", dir + "/build-immich-deb.sh"])).code === 0) return dir;
    }
    return null;
  }

  async function init() {
    USER = await cockpit.user();
    KIT = await findKit();
    if (!KIT) {
      banner("error", "Kit not found", " install this page as a link to the kit's cockpit folder: ln -s ~/immich-deb/cockpit ~/.local/share/cockpit/immich-deb");
      $("sub").textContent = "";
      return;
    }
    $("btn-refresh").addEventListener("click", () => { banner(); refresh(); });
    $("btn-check").addEventListener("click", checkRelease);
    $("btn-build").addEventListener("click", startBuild);
    $("btn-stop").addEventListener("click", stopBuild);
    $("btn-mirror").addEventListener("click", mirror);
    $("btn-prune-pool").addEventListener("click", prunePool);
    $("btn-repo-path").addEventListener("click", chooseRepo);
    $("btn-watch").addEventListener("click", toggleWatch);
    $("btn-linger").addEventListener("click", linger);
    $("btn-upgrade").addEventListener("click", upgradeHere);
    $("log-pick").addEventListener("change", showLog);
    document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh(); });
    await refresh();
    checkRelease();
  }

  init();
})();
