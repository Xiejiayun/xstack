import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { execute } from "../skills/quality-autopilot/scripts/audit.mjs";

const scripts = fileURLToPath(new URL("../skills/quality-autopilot/scripts/", import.meta.url));
const git = (...args) => execFileSync("git", args, { encoding: "utf8", stdio: "pipe" }).trim();
const commit = (name) => {
  writeFileSync("sample.txt", name);
  git("add", "sample.txt");
  git("commit", "-m", name);
  return git("rev-parse", "HEAD");
};

// Real origin, commits and squash merges. Only the GitHub PR response is a fixture.
function fixture(t, objectFormat = "sha1") {
  const cwd = process.cwd();
  const root = mkdtempSync(join(tmpdir(), "quality tests "));
  t.after(() => {
    process.chdir(cwd);
    rmSync(root, { recursive: true, force: true, maxRetries: 3 });
  });
  const bare = join(root, "origin.git").replaceAll("\\", "/");
  const repo = join(root, "repo");
  const dir = join(root, "my audit");
  const remote = "https://github.com/Example/Toolkit.git";
  const format = `--object-format=${objectFormat}`;
  git("init", "--bare", format, "--initial-branch=main", bare);
  git("init", format, "--initial-branch=main", repo);
  process.chdir(repo);
  git("config", "user.name", "Quality Test");
  git("config", "user.email", "test@example.org");
  git("config", "commit.gpgsign", "false");
  git("remote", "add", "origin", remote);
  git("config", `url.${bare}.insteadOf`, remote);
  assert.equal(git("remote", "get-url", "origin"), bare);
  const base = commit("base");
  git("push", bare, "main");
  const pr = { url: "https://github.com/Example/Toolkit/pull/12", baseRefName: "main", state: "OPEN",
    headRefName: "fix/first", isCrossRepository: false,
    statusCheckRollup: [{ __typename: "CheckRun", status: "COMPLETED", conclusion: "SUCCESS" }] };
  const audit = (action, ...args) => execute(dir, action, args, (slug, number) => {
    assert.equal(slug, "example/toolkit");
    assert.ok(pr.url.endsWith("/pull/" + number));
    return { ...pr };
  });
  const add = (id, severity = "P1") => audit("add", id, severity, "CLI", "多行 <title> | path",
    "Run the CLI\nExpected 1, got 0", "Incorrect exit");
  const fix = () => {
    git("switch", "-c", pr.headRefName);
    pr.headRefOid = commit(pr.headRefName);
  };
  const read = file => readFileSync(join(dir, file), "utf8");
  return { audit, add, fix, base, bare, dir, read, pr, root };
}

test("real Git delivery, restart, head validation, main inclusion and regression evidence", t => {
  const { audit, add, fix, base, bare, dir, read, pr } = fixture(t);
  assert.equal(audit("init").limit, 200);
  assert.throws(() => audit("init"));
  assert.equal(audit("status").base, base);
  assert.throws(() => add("bad", "P9"), /Severity/);
  add("LOW", "P3");
  add("FIRST");
  assert.throws(() => add("FIRST"), /unique/);
  assert.throws(() => audit("reserve", "LOW", "checks"), /priority/);
  assert.throws(() => audit("reserve", "FIRST", "checks"), /fix branch/);
  fix();
  const booked = audit("reserve", "FIRST", "red then green");
  assert.equal(booked.used, 1);
  assert.equal(booked.created, 0);
  assert.equal(booked.reserved, 1);
  // Simulate a restart after creating the PR but before recording its number.
  assert.deepEqual(execute(dir, "status"), booked);
  assert.throws(() => audit("reserve", "LOW", "checks"), /previous/);
  assert.throws(() => audit("defer", "FIRST", "ignore"), /queued/);
  assert.throws(() => audit("solution", "FIRST", "too early"), /confirmed fix/);
  for (const [field, value] of Object.entries({ isCrossRepository: true, headRefName: "fix/other",
    headRefOid: base, baseRefName: "other", url: "https://github.com/Else/Repo/pull/12" })) {
    const old = pr[field];
    pr[field] = value;
    assert.throws(() => audit("pr", "12"), /match/);
    pr[field] = old;
  }
  assert.equal(audit("pr", "12", "pending approval").active.state, "open");
  assert.equal(audit("status").created, 1);
  assert.equal(audit("status").reserved, 0);
  audit("report");
  assert.match(read("unresolved.md"), /pending approval/);
  assert.throws(() => audit("pr", "13"), /number/);
  pr.headRefOid = commit("updated fix");
  assert.throws(() => audit("pr", "12"), /match/);
  assert.equal(audit("revise", "second verification").active.evidence, undefined);
  assert.equal(audit("pr", "12").used, 1);
  git("switch", "main");
  git("merge", "--squash", "fix/first");
  git("commit", "-m", "squashed");
  pr.state = "MERGED";
  pr.mergeCommit = { oid: git("rev-parse", "HEAD") };
  assert.throws(() => audit("pr", "12"), /CI evidence/);
  const checks = pr.statusCheckRollup;
  for (const bad of [null, [], [{ __typename: "StatusContext", state: "PENDING" }],
    [{ __typename: "CheckRun", status: "COMPLETED", conclusion: "CANCELLED" }],
    [...checks, { __typename: "CheckRun", status: "COMPLETED", conclusion: "FAILURE" }]]) {
    pr.statusCheckRollup = bad;
    assert.throws(() => audit("pr", "12", "CI passed"), /checks/);
    assert.equal(audit("status").active.state, "open");
  }
  pr.statusCheckRollup = [...checks, { __typename: "StatusContext", state: "SUCCESS" }];
  assert.equal(audit("pr", "12", "CI passed").next, "refresh");
  assert.throws(() => audit("refresh"), /unconfirmed on main/);
  assert.equal(audit("report").merged, 0);
  assert.match(read("unresolved.md"), /awaiting-main/);
  git("push", bare, "main");
  assert.equal(audit("refresh").merged, 1);
  assert.equal(audit("solution", "FIRST", "Stopped writing after cancellation.").resolved, 1);
  audit("dismiss", "LOW", "Fixed by the same upstream change.");
  assert.throws(() => audit("review", "skim"), /E2E/);
  assert.equal(audit("e2e", "fail", "test", "regression").next, "review");
  assert.equal(audit("review", "interactions").next, "blocked");
  audit("e2e", "pass", "test", "verified after fixture repair");
  assert.equal(audit("review", "CLI and output files").next, "complete");
  audit("report");
  assert.match(read("resolved.md"), /second verification/);
  assert.match(read("resolved.md"), /Stopped writing after cancellation/);
  assert.ok(read("resolved.md").includes(pr.mergeCommit.oid));
  assert.ok(read("resolved.md").includes(pr.url));
  assert.doesNotMatch(read("resolved.md"), /<title>/);
  assert.match(read("unresolved.md"), /Fixed by the same upstream change/);
  assert.equal(JSON.parse(read("run.json")).rounds.length, 2);
});

test("two consecutive PRs with full SHA-256 IDs and a regression after the first", t => {
  const { audit, add, fix, bare, pr, read } = fixture(t, "sha256");
  let last = audit("init", "2");
  assert.equal(last.base.length, 64);
  for (const number of ["12", "13"]) {
    const id = "Q" + number;
    add(id);
    pr.headRefName = "fix/issue-" + number;
    pr.url = "https://github.com/example/toolkit/pull/" + number;
    pr.state = "OPEN";
    fix();
    const reservation = audit("reserve", id, "targeted tests");
    assert.equal(reservation.active.base, last.base);
    assert.equal(audit("pr", number).active.state, "open");
    git("switch", "main");
    git("merge", "--ff-only", pr.headRefName);
    git("push", bare, "main");
    pr.state = "MERGED";
    const oid = git("rev-parse", "HEAD");
    pr.mergeCommit = { oid: oid.slice(0, 40) };
    assert.throws(() => audit("pr", number, "CI passed"), /full merge commit/);
    pr.mergeCommit = { oid };
    audit("pr", number, "CI passed");
    assert.equal(audit("refresh").base, oid);
    audit("e2e", number === "12" ? "fail" : "pass", "test", "CLI journeys");
    last = audit("review", "CLI and integration review");
  }
  assert.equal(last.next, "complete");
  assert.equal(last.used, 2);
  assert.equal(last.merged, 2);
  audit("report");
  assert.match(read("resolved.md"), /pull\/13/);
});

test("closed PRs count, retries cannot exceed the budget and reports survive a lock", t => {
  const { audit, add, fix, dir, read, pr } = fixture(t);
  for (const value of ["00", "201", "1.5", "2x", "-3"]) {
    assert.throws(() => audit("init", value), /0\.\.200/);
  }
  audit("init", "1");
  add("A");
  add("B");
  fix();
  audit("reserve", "A", "local OK");
  pr.state = "CLOSED";
  assert.equal(audit("pr", "12", "owner declined").next, "refresh");
  assert.throws(() => audit("reserve", "B", "checks"), /previous/);
  git("switch", "main");
  audit("refresh");
  audit("resume", "A");
  assert.throws(() => audit("reserve", "A", "again"), /limit/);
  audit("defer", "A", "Needs maintainer input");
  audit("e2e", "pass", "test", "ok");
  assert.equal(audit("review", "full review").next, "limit");
  assert.deepEqual(audit("report").latestE2E, { result: "pass", sha: git("rev-parse", "HEAD") });
  assert.match(read("unresolved.md"), /owner declined/);
  assert.match(read("unresolved.md"), /Needs maintainer input/);
  assert.match(read("unresolved.md"), /closed/);
  assert.doesNotMatch(read("resolved.md"), /pull\/12/);
  const saved = read("run.json");
  writeFileSync(join(dir, "run.lock"), "another process");
  assert.throws(() => audit("resume", "A"), /EEXIST/);
  assert.equal(read("run.json"), saved);
  assert.equal(read("run.lock"), "another process");
});

test("stale evidence, dirty checkouts, unavailable E2E and repository mix-ups", t => {
  const { audit, base, bare, read } = fixture(t);
  audit("init");
  audit("e2e", "pass", "smoke", "OK");
  audit("review", "CLI");
  commit("concurrent work");
  git("push", bare, "main");
  git("switch", "--detach", base);
  assert.throws(() => audit("e2e", "pass", "smoke", "OK"), /moved/);
  assert.equal(audit("refresh").next, "e2e");
  assert.throws(() => audit("e2e", "pass", "smoke", "OK"), /recorded main/);
  git("switch", "main");
  writeFileSync("dirty", "local work");
  assert.throws(() => audit("e2e", "pass", "smoke", "OK"), /clean/);
  rmSync("dirty");
  audit("e2e", "blocked", "smoke", "Missing fixture");
  assert.equal(audit("review", "static only").next, "blocked");
  git("remote", "set-url", "origin", "git@github.com:other/repo.git");
  assert.throws(() => audit("refresh"), /origin/);
  audit("report");
  assert.match(read("unresolved.md"), /Missing fixture/);
});

test("zero budget reviews remain read-only and a lower cap cannot reset earlier use", t => {
  const { audit, add, fix, read } = fixture(t);
  assert.equal(audit("init", "0").limit, 0);
  add("ONE");
  fix();
  assert.throws(() => audit("reserve", "ONE", "checks"), /limit/);
  assert.throws(() => audit("limit", "1"), /lower/);
  git("switch", "main");
  audit("e2e", "pass", "test", "all OK");
  assert.equal(audit("review", "read-only").next, "limit");
  assert.equal(audit("report", "zh").created, 0);
  assert.match(read("unresolved.md"), /ONE/);
  assert.match(read("unresolved.md"), /未解决/);
  assert.doesNotMatch(read("resolved.md"), /ONE/);
});

test("authorized deliverables consume the same budget without inflating defect totals", t => {
  const { audit, add, fix, bare, read, pr } = fixture(t);
  audit("init", "10");
  audit("deliverable", "DOC", "交付文档");
  add("DEFECT", "P3");
  assert.equal(audit("status").queued, "DEFECT");
  audit("dismiss", "DEFECT", "Already fixed on main.");
  fix();
  audit("reserve", "DOC", "markdown links verified");
  assert.throws(() => audit("limit", "0"), /used/);
  assert.equal(audit("limit", "1").used, 1);
  assert.throws(() => audit("limit", "2"), /lower/);
  git("switch", "main");
  git("merge", "--ff-only", pr.headRefName);
  git("push", bare, "main");
  pr.state = "MERGED";
  pr.mergeCommit = { oid: git("rev-parse", "HEAD") };
  pr.statusCheckRollup = [];
  audit("pr", "12", "NO_CHECKS no workflows apply to this repository");
  audit("refresh");
  audit("e2e", "pass", "links", "ok");
  audit("review", "docs");
  const final = audit("report", "zh");
  assert.equal(final.next, "complete");
  assert.equal(final.created, 1);
  assert.equal(final.merged, 1);
  assert.equal(final.resolved, 0);
  assert.match(read("resolved.md"), /交付文档/);
  assert.match(read("resolved.md"), /pull\/12/);
  assert.doesNotMatch(read("unresolved.md"), /交付文档/);
});

test("real CLI through a skills junction or symlink can initialize and resume", t => {
  const { root, dir } = fixture(t);
  const alias = join(root, "skills link");
  symlinkSync(scripts, alias, process.platform === "win32" ? "junction" : "dir");
  const cli = (...args) => execFileSync(process.execPath, [resolve(alias, "audit.mjs"), ...args],
    { encoding: "utf8", stdio: "pipe" });
  assert.match(cli("--help"), /RUN_DIRECTORY/);
  assert.equal(JSON.parse(cli(dir, "init", "3")).limit, 3);
  assert.equal(JSON.parse(cli(dir, "status")).next, "e2e");
  assert.throws(() => cli(dir, "e2e", "pass"));
  assert.equal(JSON.parse(cli(dir, "report")).used, 0);
});
