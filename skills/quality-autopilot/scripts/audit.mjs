#!/usr/bin/env node
// Read Git/GitHub evidence, record one serialized delivery at a time, and render reports.
// Only refreshes origin/main. Never pushes, opens, merges or deletes anything.
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const MAX_PRS = 200;
const usage = `node audit.mjs RUN_DIRECTORY COMMAND [arguments]
  init [1..200]                 refresh                       status
  add ID P0..P3 AREA TITLE REPRODUCTION IMPACT
  defer ID REASON_AND_NEXT_STEP  resume ID                     dismiss ID EVIDENCE
  reserve ID VERIFICATION       revise VERIFICATION           pr NUMBER [CI_OR_BLOCKER]
  e2e pass|fail|blocked COMMANDS RESULTS                       review COVERAGE
  report`;

function requireThat(ok, message) {
  if (!ok) throw new Error(message);
}

function command(program, args) {
  return execFileSync(program, args, {
    encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 120_000,
    windowsHide: true, env: { ...process.env, GIT_TERMINAL_PROMPT: "0", GH_PROMPT_DISABLED: "1" },
  }).trim();
}

const git = (...args) => command("git", args);
const tip = () => git("rev-parse", "--verify", "refs/remotes/origin/main^{commit}");
const head = () => git("rev-parse", "--verify", "HEAD^{commit}");

function repository() {
  const url = git("config", "--get", "remote.origin.url");
  const match = /^(?:https:\/\/github\.com\/|git@github\.com:|ssh:\/\/git@github\.com\/)([\w.-]+\/[\w.-]+?)\/?$/i.exec(url);
  requireThat(match, "Expected a GitHub origin URL for this run.");
  return match[1].replace(/\.git$/i, "").toLowerCase();
}

function freshTip() {
  git("fetch", "--no-tags", "origin", "refs/heads/main:refs/remotes/origin/main");
  return tip();
}

function checkBase(expected) {
  requireThat(freshTip() === expected, "main moved. Refresh the run, sync and verify again.");
}

function cleanHead() {
  requireThat(!git("status", "--porcelain", "--untracked-files=all"), "Expected a clean verification checkout.");
  return head();
}

function readPr(repo, number) {
  return JSON.parse(command("gh", ["pr", "view", number, "--repo", repo, "--json",
    "url,state,baseRefName,headRefName,headRefOid,isCrossRepository,mergeCommit"]));
}

function current(run) {
  return run.attempts.find(a => ["reserved", "open", "awaiting-main"].includes(a.state));
}

function ordered(run) {
  return [...run.issues].sort((a, b) => a.severity.localeCompare(b.severity));
}

function findIssue(run, id) {
  const item = run.issues.find(i => i.id === id);
  requireThat(item, `Unknown issue ${id}`);
  return item;
}

function snapshot(run, previousBranch) {
  checkBase(run.base);
  const branch = git("branch", "--show-current");
  requireThat(branch && branch !== "main" && (!previousBranch || branch === previousBranch),
    "Verify in the selected fix branch.");
  const sha = cleanHead();
  requireThat(sha !== run.base && git("diff", "--name-only", run.base, sha), "No changes to deliver.");
  git("merge-base", "--is-ancestor", run.base, sha);
  return { branch, sha, base: run.base };
}

function recordPr(run, attempt, number, ci, lookup) {
  requireThat(attempt && attempt.state !== "awaiting-main", "Reserve a PR first.");
  requireThat(/^[1-9]\d*$/.test(number) && (!attempt.number || attempt.number === number), "Wrong PR number.");
  requireThat(!run.attempts.some(a => a !== attempt && a.number === number), "PR already counted.");
  const pr = lookup(run.repo, number);
  requireThat(pr.url?.toLowerCase() === `https://github.com/${run.repo}/pull/${number}` &&
    pr.baseRefName === "main" && pr.headRefName === attempt.branch && pr.isCrossRepository === false &&
    pr.headRefOid === attempt.sha, "PR does not match this repository, branch, base or verified head.");
  requireThat(["OPEN", "CLOSED", "MERGED"].includes(pr.state), "Unknown PR state.");
  attempt.number = number;
  attempt.url = pr.url;
  if (ci) attempt.evidence = ci;
  const item = findIssue(run, attempt.id);
  if (pr.state === "MERGED") {
    const merge = pr.mergeCommit?.oid;
    requireThat(ci && typeof merge === "string" && merge.length === attempt.sha.length && /^[0-9a-f]+$/.test(merge),
      "Need CI evidence and a full merge commit ID in this repository's object format.");
    attempt.merge = merge;
    attempt.state = item.state = "awaiting-main";
  } else if (pr.state === "CLOSED") {
    attempt.state = "closed";
    item.state = "deferred";
    item.note = "PR closed without merging. Reassess on refreshed main before retry.";
    run.needsRefresh = true;
  } else {
    attempt.state = item.state = "open";
  }
}

const arity = { init: [0, 1], refresh: [0], add: [6], defer: [2], resume: [1], dismiss: [2],
  reserve: [2], revise: [1], pr: [1, 2], e2e: [3], review: [1], status: [0], report: [0] };

function transition(run, action, args, lookup) {
  requireThat(Object.hasOwn(arity, action) && arity[action].includes(args.length) &&
    args.every(arg => typeof arg === "string" && arg.trim()), usage);
  const [first, second, third] = args;
  if (action === "init") {
    const limit = Number(first ?? MAX_PRS);
    requireThat(/^[1-9]\d*$/.test(first ?? "200") && limit <= MAX_PRS, "PR limit must be 1..200.");
    return { version: 1, repo: repository(), limit, base: freshTip(), issues: [], attempts: [], rounds: [], reviews: [] };
  }
  requireThat(run?.version === 1 && Number.isInteger(run.limit) && run.limit > 0 && run.limit <= MAX_PRS &&
    run.attempts.length <= run.limit, "Missing or invalid audit state.");
  if (action === "status" || action === "report") return run;
  requireThat(repository() === run.repo, "Wrong origin for this run.");
  const active = current(run);
  switch (action) {
    case "refresh": {
      const latest = freshTip();
      if (active?.state === "awaiting-main") {
        try {
          git("merge-base", "--is-ancestor", active.merge, latest);
        } catch {
          throw new Error(`Merge ${active.merge} is unconfirmed on main. Check the remote and retry refresh.`);
        }
        active.state = findIssue(run, active.id).state = "merged";
        active.integratedOn = latest;
      }
      run.base = latest;
      run.needsRefresh = false;
      break;
    }
    case "add": {
      const [id, severity, area, title, repro, impact] = args;
      requireThat(/^[A-Za-z0-9][\w.-]{0,63}$/.test(id) && !run.issues.some(i => i.id === id),
        "Use a unique short issue ID.");
      requireThat(/^P[0-3]$/.test(severity), "Severity must be P0, P1, P2 or P3.");
      run.issues.push({ id, severity, area, title, repro, impact, foundOn: run.base, state: "queued" });
      break;
    }
    case "defer":
    case "resume":
    case "dismiss": {
      const item = findIssue(run, first);
      requireThat(["queued", "deferred"].includes(item.state), "Only queued or deferred issues can be reclassified.");
      if (action === "resume") requireThat(item.state === "deferred", "Only deferred issues can resume.");
      item.state = { defer: "deferred", resume: "queued", dismiss: "dismissed" }[action];
      item.note = second;
      break;
    }
    case "reserve": {
      requireThat(!active && !run.needsRefresh, "Resolve the previous reservation and refresh main first.");
      requireThat(run.attempts.length < run.limit, "PR limit reached. Finish E2E and report.");
      const item = findIssue(run, first);
      requireThat(ordered(run).find(i => i.state === "queued") === item, "Choose the highest-priority queued issue.");
      const verified = snapshot(run);
      requireThat(!run.attempts.some(a => a.branch === verified.branch), "Choose a fresh branch.");
      item.state = "reserved";
      run.attempts.push({ id: first, ...verified, verification: second, state: "reserved" });
      break;
    }
    case "revise":
      requireThat(active && active.state !== "awaiting-main", "No editable reservation.");
      Object.assign(active, snapshot(run, active.branch), { verification: first });
      delete active.evidence;
      break;
    case "pr":
      recordPr(run, active, first, second, lookup);
      break;
    case "e2e":
    case "review": {
      requireThat(!active && !run.needsRefresh, "Finish the current delivery and refresh main first.");
      requireThat(cleanHead() === run.base, "Use a clean checkout of the recorded main commit.");
      checkBase(run.base);
      const evidence = { sha: run.base, time: new Date().toISOString() };
      if (action === "e2e") {
        requireThat(["pass", "fail", "blocked"].includes(first), "Expected pass, fail or blocked.");
        run.rounds.push({ ...evidence, result: first, commands: second, detail: third });
      } else {
        requireThat(run.rounds.at(-1)?.sha === run.base, "Record this round's E2E outcome first.");
        run.reviews.push({ ...evidence, coverage: first, round: run.rounds.length });
      }
      break;
    }
  }
  return run;
}

function summary(run) {
  const issue = ordered(run).find(i => i.state === "queued");
  const last = run.rounds.at(-1);
  const review = run.reviews.at(-1);
  const active = current(run);
  let next;
  if (active) next = active.state === "awaiting-main" ? "refresh" : "reconcile-pr";
  else if (run.needsRefresh) next = "refresh";
  else if (issue && run.attempts.length < run.limit) next = "fix";
  else if (last?.sha !== run.base) next = "e2e";
  else if (review?.round !== run.rounds.length || review.sha !== run.base) next = "review";
  else if (issue) next = "limit";
  else if (last.result !== "pass" || run.issues.some(i => i.state === "deferred")) next = "blocked";
  else next = "complete";
  return { repo: run.repo, base: run.base, used: run.attempts.length, limit: run.limit, next,
    active, latestE2E: last ? { sha: last.sha, result: last.result } : null,
    queued: issue?.id, merged: run.issues.filter(i => i.state === "merged").length,
    remaining: ordered(run).filter(i => !["merged", "dismissed"].includes(i.state)).map(i => i.id) };
}

// Keep findings as text, including pipes, newlines and Markdown copied from CLI output.
const plain = value => String(value).replace(/\s+/g, " ").trim()
  .replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
  .replace(/[\\`*_[\]|~]/g, "\\$&");

function markdown(run, resolved) {
  const status = summary(run);
  const title = resolved ? "Resolved findings" : "Outstanding findings";
  const items = ordered(run).filter(i => i.state !== "dismissed" && (i.state === "merged") === resolved);
  const out = [`# ${title} (${items.length})`, "",
    `${run.repo} · main ${run.base} · ${status.used}/${run.limit} PR slots used · ${status.next}`, ""];
  if (!items.length) out.push(resolved ? "No confirmed merges." : "No outstanding findings recorded.", "");
  for (const item of items) {
    out.push(`## ${item.severity} · ${plain(item.id)} · ${plain(item.title)}`, "",
      `- **Area** ${plain(item.area)} · ${item.state} · found on ${item.foundOn}`,
      `- **Reproduction** ${plain(item.repro)}`, `- **Impact** ${plain(item.impact)}`);
    if (item.note) out.push(`- **Disposition** ${plain(item.note)}`);
    for (const a of run.attempts.filter(a => a.id === item.id)) {
      const ref = a.url ? `[PR #${a.number}](${a.url})` : "Reserved";
      out.push(`- ${ref} · ${a.state} · ${plain(a.branch)} @ ${a.sha}`,
        `  - **Verification** ${plain(a.verification)}`);
      if (a.evidence) out.push(`  - **PR checks and blockers** ${plain(a.evidence)}`);
      if (a.merge) out.push(`  - **Merge** ${a.merge}`);
      if (a.integratedOn) out.push(`  - **Confirmed in main** ${a.integratedOn}`);
    }
    out.push("");
  }
  if (!resolved) {
    const dismissed = run.issues.filter(i => i.state === "dismissed");
    if (dismissed.length) {
      out.push("## Excluded after rechecking", "");
      for (const i of dismissed) out.push(`- ${plain(i.id)} · ${plain(i.title)} · ${plain(i.note)}`);
      out.push("");
    }
  }
  out.push("## E2E and review history", "");
  if (!run.rounds.length) out.push("No E2E evidence recorded.");
  run.rounds.forEach((r, i) => {
    out.push(`- ${r.time} · ${r.sha} · **${r.result}** · ${plain(r.commands)} · ${plain(r.detail)}`);
    for (const v of run.reviews.filter(v => v.round === i + 1)) out.push(`  - **Review** ${plain(v.coverage)}`);
  });
  return out.join("\n") + "\n";
}

function save(path, content) {
  const temporary = `${path}.${process.pid}.tmp`;
  writeFileSync(temporary, content, { flag: "wx", mode: 0o600 });
  renameSync(temporary, path);
}

export function execute(directory, action, args = [], lookup = readPr) {
  const statePath = join(directory, "run.json");
  const lock = join(directory, "run.lock");
  let initial;
  if (action === "init") {
    requireThat(!existsSync(directory), "Choose a new directory or use status to resume.");
    initial = transition(null, action, args, lookup);
    // Own a new directory so reports can never replace unrelated files.
    mkdirSync(directory, { mode: 0o700 });
  }
  writeFileSync(lock, String(process.pid), { flag: "wx", mode: 0o600 });
  try {
    const next = initial ?? transition(JSON.parse(readFileSync(statePath, "utf8")), action, args, lookup);
    if (action === "report") {
      for (const [file, resolved] of [["resolved.md", true], ["unresolved.md", false]]) {
        save(join(directory, file), markdown(next, resolved));
      }
    } else if (action !== "status") {
      save(statePath, JSON.stringify(next, null, 2) + "\n");
    }
    return summary(next);
  } finally {
    unlinkSync(lock);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  const [, , dir, action, ...args] = process.argv;
  try {
    if (!dir || !action || dir === "--help") {
      console.log(usage);
      if (dir !== "--help") process.exitCode = 1;
    } else {
      console.log(JSON.stringify(execute(resolve(dir), action, args), null, 2));
    }
  } catch (error) {
    console.error(`Audit stopped. ${error.message}`);
    process.exitCode = 1;
  }
}
