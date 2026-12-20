const assert = require("node:assert/strict");
const childProcess = require("node:child_process");
const fs = require("node:fs");
const vm = require("node:vm");
const test = require("node:test");

const source = fs.readFileSync(new URL("../TimeLimit.js", `file://${__dirname}/`), "utf8")
  .replace(/^\.pragma library\s*/m, "");
const limit = {};
vm.createContext(limit);
vm.runInContext(source, limit);

// Quickshell's exit status for a process ended by a signal (QProcess::CrashExit).
const normal = 0;
const crash = 1;

test("a limited command runs under timeout, with a KILL after the TERM", () => {
  assert.deepEqual([...limit.limited("query", ["busctl", "get-property", "x"])],
    ["timeout", "-k", "2", "5", "busctl", "get-property", "x"]);
  assert.deepEqual([...limit.limited("helper", ["python3", "omapowerplan.py", "init"])].slice(0, 4),
    ["timeout", "-k", "2", "30"]);
  assert.throws(() => limit.limited("nonsense", ["true"]), /no time limit/);
});

test("every kind has a limit of at least 2 s, and writes and the helper get the most", () => {
  const kinds = Object.keys(limit.limitSeconds);
  assert.deepEqual(kinds.sort(), ["change", "helper", "omarchy", "query"]);
  for (const kind of kinds) assert.ok(limit.limitSeconds[kind] >= 2, kind);
  assert.ok(limit.killAfterSeconds >= 1);
  for (const quick of ["query", "omarchy"]) {
    assert.ok(limit.limitSeconds.helper > limit.limitSeconds[quick]);
    assert.ok(limit.limitSeconds.change > limit.limitSeconds[quick]);
  }
  // omarchy-shell gives up by itself after 2 s plus 1 s to kill, on each of
  // its two ways to the shell, and the helper's own commands after about 20 s at
  // most: their own errors come first.
  assert.ok(limit.limitSeconds.omarchy > 2 * (2 + 1));
  assert.ok(limit.limitSeconds.helper > 20);
});

test("limitOf and withoutLimit read a command back", () => {
  const command = limit.limited("omarchy", ["omarchy-shell", "lock", "isLocked"]);
  assert.equal(limit.limitOf(command), 10);
  assert.deepEqual([...limit.withoutLimit(command)], ["omarchy-shell", "lock", "isLocked"]);
  // A command started without a limit.
  assert.equal(limit.limitOf(["systemctl", "suspend"]), 0);
  assert.equal(limit.limitOf(["timeout", "5", "sleep", "9"]), 0);
  assert.equal(limit.limitOf(null), 0);
  assert.deepEqual([...limit.withoutLimit(["systemctl", "suspend"])], ["systemctl", "suspend"]);
});

test("timedOut tells a run stopped at its limit from one that failed", () => {
  const command = limit.limited("query", ["busctl"]);
  // timeout's own status once the TERM ended the command.
  assert.equal(limit.timedOut(command, 124, normal), true);
  // The KILL takes timeout down too: Quickshell sees a crash by signal 9.
  assert.equal(limit.timedOut(command, 9, crash), true);
  assert.equal(limit.timedOut(command, 137, normal), true);
  // A failure of the command itself, or of timeout starting it.
  for (const code of [0, 1, 2, 125, 126, 127])
    assert.equal(limit.timedOut(command, code, normal), false, String(code));
  assert.equal(limit.timedOut(command, 15, crash), false);
  // Without a limit, nothing is a timeout: a sleep request ending with 124.
  assert.equal(limit.timedOut(["python3", "omapowerplan.py", "sleep"], 124, normal), false);
  assert.equal(limit.timedOut(["systemctl", "poweroff"], 9, crash), false);
});

test("noteHit counts each command and keeps the last, in a new record", () => {
  const empty = limit.noHits();
  const lock = limit.limited("omarchy", ["omarchy-shell", "lock", "isLocked"]);
  const save = limit.limited("helper", ["python3", "omapowerplan.py", "set-sleep", "900"]);
  const first = limit.noteHit(empty, "lockProbe", lock, "2026-12-20T10:00:00.000Z");
  const second = limit.noteHit(first, "settingsProcess", save, "2026-12-20T10:01:00.000Z");
  const third = limit.noteHit(second, "lockProbe", lock, "2026-12-20T10:02:00.000Z");
  assert.deepEqual(JSON.parse(JSON.stringify(third)), {
    counts: { lockProbe: 2, settingsProcess: 1 },
    last: { name: "lockProbe", command: "omarchy-shell lock isLocked", limit: 10, at: "2026-12-20T10:02:00.000Z" }
  });
  // Earlier records are left alone, so a QML property sees each change.
  assert.deepEqual(JSON.parse(JSON.stringify(empty)), { counts: {}, last: null });
  assert.deepEqual(JSON.parse(JSON.stringify(first.counts)), { lockProbe: 1 });
  assert.equal(second.last.command, "python3 omapowerplan.py set-sleep 900");
  assert.equal(limit.hitMessage(second.last),
    "omapowerplan: settingsProcess (python3 omapowerplan.py set-sleep 900) took longer than 30 s and was stopped");
});

// The real coreutils timeout, with a limit of 1 s: what the shell sees.
test("timeout stops a command that hangs, and one that ignores the TERM", () => {
  const run = (argv) => {
    const command = ["timeout", "-k", "1", "1", ...argv];
    const result = childProcess.spawnSync(command[0], command.slice(1), { encoding: "utf8" });
    // Node gives a signal name where Quickshell gives a crash with its number.
    return result.signal === "SIGKILL"
      ? limit.timedOut(command, 9, crash)
      : limit.timedOut(command, result.status, normal);
  };
  assert.equal(run(["sleep", "5"]), true);
  assert.equal(run(["sh", "-c", "trap '' TERM; sleep 5"]), true);
  assert.equal(run(["sh", "-c", "exit 3"]), false);
  assert.equal(run(["true"]), false);
});
