.pragma library

// The battery's charge limits in the firmware: where charging stops (the
// end) and where it starts again (the start). They are the kernel's
// thresholds in /sys/class/power_supply/BAT*/, which only root can write, and
// each driver has its own rules for them. So each driver is a backend here,
// and the panel, the service and the IPC go only through the functions below,
// never through a backend's own fields.
//
// Everywhere, an end of 100 means no limit and a start of 0 means none, as
// the kernel's charge_control_* attributes do; a start, when set, is below
// the end. "Off" is end 100, start 0.
//
// To add a backend (see also README, Development):
// 1. omapowerplan.py CHARGE_LIMIT_BACKENDS: how the helper detects it (the
//    driver's module and the attribute names), under a new id.
// 2. Here, an entry in `backends` with the same id: the driver, the
//    attribute names, the ranges (min and max, or the only values it
//    takes), the presets, whether the hardware keeps the values across
//    restarts, and its root script (thresholdScript, or a script of its own).
// 3. Rows in the tables of test/model.test.js and test/test_helper.py. The
//    tests check that both halves name the same driver and attributes.
// Add only drivers seen working on real hardware: some take only a few
// values (some LG, Huawei and Samsung models), and a write they refuse is
// not safe to guess at.
//
// Where UPower manages percentage thresholds itself (Omarchy's "threshold"
// Battery saver, or the helper's `upower` flag), Omarchy's switch has UPower
// write them, and a second writer would fight it: editable() is false there.
// A backend for those batteries would have to set UPower's
// ChargeStartThreshold and ChargeEndThreshold instead, with no root script.

var endOff = 100
var startNone = 0
// The battery names a script accepts, checked again by the script itself.
var batteryPattern = /^BAT[0-9]+$/
// The directories the scripts write and read in. Tests run the scripts
// against scratch copies by replacing these strings.
var powerSupplyDir = "/sys/class/power_supply"
var moduleDir = "/sys/module"

// The root script for a driver that takes a percentage per threshold
// attribute. pkexec runs it with the system's own sh and coreutils, so what
// the password prompt authorizes is exactly what runs as root: nothing from
// the plugin's folder. It checks its arguments itself (battery, end, start),
// writes only that battery's threshold files, and only while the backend's
// driver is loaded.
//
// The order of the writes: drivers refuse a start at or above the end in
// force, and an end at or below the start in force (thinkpad_acpi does).
// When the new start is below the end in force, the start goes first; else
// the end. Either way each write is valid when it is made.
function thresholdScript(backend) {
  function bad(what) { return 'echo "omapowerplan: ' + what + '" >&2; exit 2' }
  function rangeCheck(name, spec) {
    if (spec.values)
      return 'case $' + name + ' in ' + spec.values.join("|") + ') ;; *) ' + bad("unsupported " + name + ": $" + name) + ' ;; esac'
    return 'if [ "$' + name + '" -lt ' + spec.min + ' ] || [ "$' + name + '" -gt ' + spec.max + ' ]; then '
      + bad(name + " out of range: $" + name) + '; fi'
  }
  function findFile(variable, names) {
    return [
      variable + '=',
      'for name in ' + names.join(" ") + '; do',
      '  if [ -z "$' + variable + '" ] && [ -f "$dir/$name" ]; then ' + variable + '=$dir/$name; fi',
      'done'
    ]
  }
  var lines = [
    'set -eu',
    'if [ "$#" -ne 3 ]; then ' + bad("expected: battery end start") + '; fi',
    'battery=$1',
    'end=$2',
    'start=$3',
    // ^BAT[0-9]+$
    'case $battery in BAT*) ;; *) ' + bad("bad battery: $battery") + ' ;; esac',
    'case ${battery#BAT} in ""|*[!0-9]*) ' + bad("bad battery: $battery") + ' ;; esac',
    // Digits only, no leading zero, at most three.
    'case $end in ""|*[!0-9]*|0?*|????*) ' + bad("bad end: $end") + ' ;; esac',
    'case $start in ""|*[!0-9]*|0?*|????*) ' + bad("bad start: $start") + ' ;; esac',
    rangeCheck("end", backend.end),
    backend.start ? rangeCheck("start", backend.start)
      : 'if [ "$start" -ne 0 ]; then ' + bad("this battery has no start threshold") + '; fi',
    'if [ "$start" -ne 0 ] && [ "$start" -ge "$end" ]; then ' + bad("start $start is not below end $end") + '; fi',
    'if [ ! -d ' + moduleDir + '/' + backend.driver + ' ]; then echo "omapowerplan: ' + backend.driver
      + ' is not loaded" >&2; exit 3; fi',
    'dir=' + powerSupplyDir + '/$battery',
    'if [ "$(cat -- "$dir/type" 2>/dev/null)" != Battery ]; then echo "omapowerplan: $battery is not a battery" >&2; exit 3; fi'
  ]
  lines = lines.concat(findFile("endfile", backend.files.end))
  lines = lines.concat(backend.start ? findFile("startfile", backend.files.start) : ['startfile='])
  lines = lines.concat([
    'if [ -z "$endfile" ]; then echo "omapowerplan: $battery has no end threshold" >&2; exit 3; fi',
    'if [ -z "$startfile" ] && [ "$start" -ne 0 ]; then echo "omapowerplan: $battery has no start threshold" >&2; exit 3; fi',
    'current=$(cat -- "$endfile")',
    'case $current in ""|*[!0-9]*) echo "omapowerplan: cannot read $endfile" >&2; exit 3 ;; esac',
    // Some firmware reports no limit as 0.
    'if [ "$current" -eq 0 ]; then current=' + endOff + '; fi',
    // A refused write ends the script with 1 in every sh: under set -e, bash
    // exits with 1 and dash with 2 when a redirection fails.
    'write() { printf \'%s\\n\' "$2" > "$1" || { echo "omapowerplan: could not write $2 to $1" >&2; exit 1; }; }',
    'if [ -n "$startfile" ] && [ "$start" -lt "$current" ]; then',
    '  write "$startfile" "$start"',
    '  write "$endfile" "$end"',
    'else',
    '  write "$endfile" "$end"',
    '  if [ -n "$startfile" ]; then write "$startfile" "$start"; fi',
    'fi'
  ])
  return lines.join("\n")
}

// What each backend supports. `end` and `start` are ranges ({ min, max }) or
// the only values the driver takes ({ values: [...] }); `start` is null for a
// driver with an end threshold only. `persistent`: the hardware keeps the
// values across restarts. Where it does not, the panel says when the limit
// was reset and offers Apply… again; nothing is written without a click.
var backends = [
  {
    id: "thinkpad",
    name: "ThinkPad",
    driver: "thinkpad_acpi",
    // The kernel's names first, then the older ones thinkpad_acpi still uses
    // on some models (UPower then sees only a firmware mode).
    files: {
      end: ["charge_control_end_threshold", "charge_stop_threshold"],
      start: ["charge_control_start_threshold", "charge_start_threshold"]
    },
    end: { min: 1, max: 100 },
    start: { min: 0, max: 99 },
    presets: { end: [60, 70, 75, 80, 85, 90, 100], start: [40, 50, 60, 70, 75, 80, 85] },
    // The embedded controller keeps them: across restarts, and in Windows too.
    persistent: true
  }
]
for (var b = 0; b < backends.length; b++)
  if (!backends[b].script) backends[b].script = thresholdScript(backends[b])

function backendFor(id) {
  for (var i = 0; i < backends.length; i++) if (backends[i].id === id) return backends[i]
  return null
}

function wholeNumber(value) {
  return typeof value === "number" && Math.round(value) === value
}

// The thresholds the battery holds now ({ end, start }), from the helper's
// charge-limit, or null.
function actual(info) {
  var held = info && info.actual
  if (!held || !wholeNumber(held.end)) return null
  return { end: held.end === 0 ? endOff : held.end, start: wholeNumber(held.start) ? held.start : startNone }
}

function backendOf(info) {
  return info ? backendFor(info.backend) : null
}

// Whether the panel and the IPC may change the limit here: a backend was
// detected, its thresholds could be read, and UPower does not manage them.
function editable(info) {
  return !!(backendOf(info) && actual(info) && info.upower !== true && batteryPattern.test(String(info.battery)))
}

// Whether the hardware keeps the limit across restarts.
function persistent(info) {
  var backend = backendOf(info)
  return !!(backend && backend.persistent)
}

function startSupported(info) {
  var backend = backendOf(info)
  return !!(backend && backend.start && info.startSupported === true)
}

function allowed(spec, value) {
  if (!spec || !wholeNumber(value)) return false
  if (spec.values) return spec.values.indexOf(value) >= 0
  return value >= spec.min && value <= spec.max
}

// Whether a backend takes this end and start together.
function valid(backend, end, start, hasStart) {
  if (!backend || !allowed(backend.end, end)) return false
  if (start === startNone) return true
  if (!hasStart || !allowed(backend.start, start)) return false
  return start < end
}

// A limit asked for (the panel, IPC) as { end, start }, or null when this
// battery does not take it. A start of -1, or none given, is none.
function request(info, end, start) {
  if (!editable(info)) return null
  var wantedEnd = Number(end)
  var wantedStart = start === undefined || start === null || Number(start) === -1 ? startNone : Number(start)
  if (!valid(backendOf(info), wantedEnd, wantedStart, startSupported(info))) return null
  return { end: wantedEnd, start: wantedStart }
}

function same(a, b) {
  return !!(a && b && a.end === b.end && a.start === b.start)
}

function sortedWith(list, value) {
  var result = list.slice()
  if (wholeNumber(value) && result.indexOf(value) < 0) result.push(value)
  return result.sort(function(x, y) { return x - y })
}

// The ends to offer: the presets, and the current one if it is not among them.
function endChoices(info, current) {
  var backend = backendOf(info)
  if (!backend) return []
  var hasStart = startSupported(info)
  return sortedWith(backend.presets.end, current).filter(function(end) { return valid(backend, end, startNone, hasStart) })
}

// The starts to offer below an end: none first, then the presets below it.
// With no limit (Off) there is nothing to start again from.
function startChoices(info, end, current) {
  var backend = backendOf(info)
  if (!backend || !startSupported(info) || end === endOff) return [startNone]
  var choices = sortedWith(backend.presets.start, current)
    .filter(function(start) { return start !== startNone && valid(backend, end, start, true) })
  return [startNone].concat(choices)
}

// The limit after picking one part: a start that no longer fits under a new
// end, or any start with Off, goes back to none.
function withChoice(info, limit, part, value) {
  var base = limit || { end: endOff, start: startNone }
  var choice = Number(value)
  if (part === "start") return { end: base.end, start: choice }
  var start = choice !== endOff && valid(backendOf(info), choice, base.start, startSupported(info)) ? base.start : startNone
  return { end: choice, start: start }
}

// The pkexec command line: the backend's script, then $0 for messages, then
// the battery, the end and the start. null when the limit is not one to ask.
function command(info, end, start) {
  var limit = request(info, end, start)
  if (!limit) return null
  return ["pkexec", "/usr/bin/sh", "-c", backendOf(info).script, "omapowerplan",
    String(info.battery), String(limit.end), String(limit.start)]
}

// How an Apply… ended, from pkexec's exit code and the thresholds read
// afterwards: "applied", "different" (the hardware holds something else),
// "cancelled" (pkexec: 126 when the prompt was dismissed, 127 when it was
// refused) or "failed".
function outcome(exitCode, asked, held) {
  if (exitCode === 126 || exitCode === 127) return "cancelled"
  if (exitCode !== 0 || !held) return "failed"
  return same(asked, held) ? "applied" : "different"
}

// The limit saved in omapowerplan.json once applied, or null.
function stored(info, end, start) {
  return { backend: String(info.backend), battery: String(info.battery), end: end, start: start }
}

// On a backend whose hardware forgets, the saved limit when the battery holds
// something else now: the panel offers to apply it again. null otherwise.
function forgotten(info, saved) {
  var backend = backendOf(info)
  if (!backend || backend.persistent || !saved || !editable(info)) return null
  if (saved.backend !== backend.id || saved.battery !== info.battery) return null
  var limit = { end: saved.end, start: saved.start }
  if (same(limit, actual(info)) || !valid(backend, limit.end, limit.start, startSupported(info))) return null
  return limit
}

// What status() reports.
function status(info, saved, applying, result) {
  var backend = backendOf(info)
  return {
    battery: info ? info.battery || null : null,
    backend: backend ? backend.id : null,
    editable: editable(info),
    upower: !!(info && info.upower === true),
    persistent: backend ? backend.persistent : null,
    end: backend ? backend.end : null,
    start: backend && startSupported(info) ? backend.start : null,
    presets: backend ? { end: endChoices(info), start: startSupported(info) ? backend.presets.start : [] } : null,
    actual: actual(info),
    stored: saved || null,
    applying: !!applying,
    result: result || ""
  }
}
