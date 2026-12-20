.pragma library

// A hard time limit on each one-off command the plugin starts.
//
// Each of these commands has one Process, started only when it is not
// already running. A command that hung would keep its Process running, and
// nothing would start it again until the shell restarts; a stuck settings
// helper would also hold up every change queued after it. So each one runs
// under coreutils' timeout: TERM at the limit, KILL a little later if that
// was not enough. Both go to the command's whole process group, so a script
// takes the commands it started with it.
//
// What runs without a limit says why where it starts: the lid inhibitor is
// meant to keep running, the password prompt and the setup terminal wait for
// the user, and a request to sleep, hibernate or shut down must not be cut.

// Seconds between the TERM and the KILL.
var killAfterSeconds = 2

// Seconds a run may take, by kind of command. Each is far above what the
// command took on a ThinkPad running Omarchy 4.6 (warm, December 2026), so
// only a run that hangs reaches it.
var limitSeconds = {
  // busctl, hyprctl, or sh testing a file: 1 to 15 ms.
  query: 5,
  // Omarchy's scripts (the lock's state, the power profiles, the battery
  // status): 20 to 85 ms; a notification's call to the server takes 3 ms.
  // omarchy-shell gives up by itself after 2 s, and 1 s more to kill, on
  // each of the two ways it tries.
  omarchy: 10,
  // omapowerplan.py, reading or saving: 40 to 65 ms, most of it Python
  // starting. Its own commands give up after 1 to 10 s each, about 20 s at
  // most in all, so the helper's own fallbacks come first.
  helper: 30,
  // A change through another tool: switching the power profile (about
  // 0.2 s), the displays off or on (about 10 ms), the charge limit.
  change: 30
}

// The command to start: argv under timeout, with the limit for its kind.
function limited(kind, argv) {
  var seconds = limitSeconds[kind]
  if (!(seconds > 0)) throw new Error("omapowerplan: no time limit for \"" + kind + "\"")
  return ["timeout", "-k", String(killAfterSeconds), String(seconds)].concat(argv)
}

// The limit a command was started with, in seconds, or 0 for none.
function limitOf(command) {
  if (!command || command[0] !== "timeout" || command[1] !== "-k") return 0
  var seconds = Number(command[3])
  return seconds > 0 ? seconds : 0
}

// The command as it was given to limited().
function withoutLimit(command) {
  var argv = Array.prototype.slice.call(command || [])
  return limitOf(argv) > 0 ? argv.slice(4) : argv
}

// QProcess's exit status for a process that a signal ended.
var crashExit = 1

// Whether a run ended because it reached its limit. timeout exits with 124
// when the TERM ended the command. The KILL takes timeout down with the
// command, which Quickshell reports as a crash by signal 9 (a shell would
// say 137). A command without a limit never counts.
function timedOut(command, exitCode, exitStatus) {
  if (limitOf(command) === 0) return false
  if (exitStatus === crashExit) return exitCode === 9
  return exitCode === 124 || exitCode === 137
}

// What status() reports: how many runs of each command reached the limit,
// and the last one. A new record each time, so a QML property sees the change.
function noHits() {
  return { counts: {}, last: null }
}

function noteHit(record, name, command, at) {
  var counts = {}
  var previous = record && record.counts ? record.counts : {}
  for (var key in previous) counts[key] = previous[key]
  counts[name] = (counts[name] || 0) + 1
  return {
    counts: counts,
    last: { name: name, command: withoutLimit(command).join(" "), limit: limitOf(command), at: at }
  }
}

// The line for the shell's log.
function hitMessage(hit) {
  return "omapowerplan: " + hit.name + " (" + hit.command + ") took longer than "
    + hit.limit + " s and was stopped"
}
