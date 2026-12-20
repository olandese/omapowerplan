.pragma library

// Settings model. The timeout and lid parts come from Sandman by Pierre Berube
// (MIT, see THIRD_PARTY_NOTICES.md); the per-power-source plan and the
// battery rules are Omapowerplan's.

var screensaverPresets = [0, 60, 120, 300, 600, 900, 1800]
var displayPresets = [0, 60, 120, 300, 600, 900, 1800]
var lockPresets = [0, 300, 600, 900, 1800, 3600]
var sleepPresets = [0, 900, 1800, 3600, 7200]
var hibernatePresets = [0, 1800, 3600, 7200, 14400, 28800]
// Suspend then hibernate with no delay set: systemd hibernates a laptop once
// its battery runs low, and needs no system-wide setting for it.
var hibernateLowBattery = "low-battery"
var lidActions = ["system", "nothing", "display", "sleep", "hibernate"]
// The keyboard light: left alone (the default), or a level in percent, 0
// being off. Percent, not the device's steps, so a plan means the same on
// another keyboard; keyboardLevel finds the step.
var keyboardUnchanged = "unchanged"
// A keyboard with up to this many steps has them named (Low, High); one with
// more is offered percentages.
var keyboardNamedSteps = 3
var keyboardStepNames = [[], ["off", "on"], ["off", "low", "high"], ["off", "low", "medium", "high"]]
var keyboardPercentPresets = [25, 50, 75, 100]
var sources = ["ac", "battery"]
var timeoutKeys = ["screensaver", "display", "lock", "sleep"]
var batteryActions = {
  low: ["nothing", "notify", "saver", "saver-notify"],
  critical: ["nothing", "notify", "sleep", "hibernate", "poweroff"],
  high: ["nothing", "notify"]
}
// UPower takes its own last-resort action at 2%, so critical stays above it.
// High is for charging: the level to unplug at.
var batteryLevelRange = { low: [5, 80], critical: [3, 30], high: [60, 100] }
var batteryLevelPresets = { low: [10, 15, 20, 25, 30, 40, 50], critical: [3, 5, 7, 10, 15], high: [80, 85, 90, 95, 100] }
var defaultBatteryRules = {
  low: { level: 20, action: "nothing" },
  critical: { level: 5, action: "nothing" },
  high: { level: 80, action: "nothing" }
}

var maxTimeoutSeconds = 7 * 24 * 60 * 60

// Validate a caller-supplied timeout, including one arriving over IPC.
// Returns whole seconds in [0, maxTimeoutSeconds], or -1 when the value is
// unusable. Callers must treat -1 as "reject" and never as 0: coercing a bad
// value to 0 would read as "Off" and stand auto-lock down.
//
// Out-of-range values are rejected rather than clamped, matching the CLI. A
// clamp would turn an absurd setLock into a seven-day timeout, which is the
// same silent weakening this is meant to prevent.
function requestedSeconds(value) {
  var number = Number(value)
  if (!isFinite(number)) return -1
  number = Math.round(number)
  if (number < 0 || number > maxTimeoutSeconds) return -1
  return number
}

// Normalize a value already on disk. Unlike requestedSeconds there is no caller
// to report back to, so an oversized value is clamped rather than rejected -
// the bound is what keeps sleepDelaySeconds * 1000 inside a 32-bit int.
function normalizedSeconds(value, fallback, allowOff) {
  var number = Number(value)
  if (!isFinite(number)) return fallback
  number = Math.round(number)
  if (allowOff && number === 0) return 0
  if (number <= 0) return fallback
  return Math.min(number, maxTimeoutSeconds)
}

function normalizedHibernate(value) {
  return value === hibernateLowBattery ? hibernateLowBattery : normalizedSeconds(value, 0, true)
}

// A hibernate value asked for: 0 (Off), seconds, the low-battery choice, or -1.
function requestedHibernate(value) {
  return value === hibernateLowBattery ? hibernateLowBattery : requestedSeconds(value)
}

// The delay a hibernate value needs systemd to hold, or 0 when it needs none.
function timedHibernate(value) {
  return typeof value === "number" && value > 0 ? value : 0
}

function normalizedLidAction(value) {
  var action = String(value || "system")
  return lidActions.indexOf(action) >= 0 ? action : "system"
}

function isKeyboardPercent(value) {
  return typeof value === "number" && Math.round(value) === value && value >= 0 && value <= 100
}

function normalizedKeyboard(value) {
  return value === keyboardUnchanged || isKeyboardPercent(value) ? value : keyboardUnchanged
}

// A keyboard light setting asked for (the panel, IPC): "unchanged", "off" or
// a whole percent. -1 when it cannot be used.
function requestedKeyboard(value) {
  var text = String(value === undefined || value === null ? "" : value).trim()
  if (text === keyboardUnchanged) return keyboardUnchanged
  if (text === "off") return 0
  if (!/^\d{1,3}$/.test(text)) return -1
  var percent = Number(text)
  return percent <= 100 ? percent : -1
}

// The device's step for a level in percent: the nearest, but never 0 for a
// level above 0, so Low on a keyboard with few steps does not round to off.
// The same as omapowerplan.py keyboard_level, which sets it.
function keyboardLevel(percent, max) {
  var top = Math.round(Number(max))
  var value = Number(percent)
  if (!(top >= 1) || !(value > 0)) return 0
  return Math.max(1, Math.min(top, Math.floor(value * top / 100 + 0.5)))
}

// The levels offered for a keyboard, in percent: each of its steps when it
// has few, else a few percentages. Off first.
function keyboardChoices(max) {
  var top = Math.round(Number(max))
  if (!(top >= 1)) return []
  if (top > keyboardNamedSteps) return [0].concat(keyboardPercentPresets)
  var choices = [0]
  for (var step = 1; step <= top; step++) choices.push(Math.round(step * 100 / top))
  return choices
}

// What a setting is called on this keyboard: "unchanged", "off", the name of
// its step ("low", "medium", "high", "on") on one with few steps, or "" when
// it is shown as a percentage.
function keyboardStepName(value, max) {
  if (value === keyboardUnchanged) return keyboardUnchanged
  var percent = Number(value)
  if (percent === 0) return "off"
  var top = Math.round(Number(max))
  if (!(top >= 1) || top > keyboardNamedSteps) return ""
  return keyboardStepNames[top][keyboardLevel(percent, top)]
}

// The choice a setting shows as: on a keyboard with few steps, the step it
// lands on (25% on a two-step keyboard is Low, 50%), else itself.
function keyboardChoice(value, max) {
  if (value === keyboardUnchanged) return keyboardUnchanged
  var top = Math.round(Number(max))
  if (top >= 1 && top <= keyboardNamedSteps) return String(Math.round(keyboardLevel(value, top) * 100 / top))
  return String(value)
}

function lidActionLabel(action) {
  switch (normalizedLidAction(action)) {
  case "nothing": return "Do nothing"
  case "display": return "Display off"
  case "sleep": return "Sleep"
  case "hibernate": return "Hibernate"
  default: return "System default"
  }
}

// Read one of logind's Can* answers. "inhibited" means the machine supports
// the action but a sleep lock is held right now (omarchy update holds one while
// it restarts the shell). Sandman asks only at startup, so reading that answer
// as "unsupported" would hide the action until the next shell restart.
function powerActionSupported(answer) {
  return answer === "yes" || answer === "inhibited"
}

function parseConfig(raw) {
  var parsed = {}
  try { parsed = JSON.parse(String(raw || "{}")) }
  catch (error) { parsed = {} }

  var config = {
    screensaver: normalizedSeconds(parsed.screensaver, 150, true),
    display: normalizedSeconds(parsed.display, 0, true),
    lock: normalizedSeconds(parsed.lock, 300, true),
    sleep: normalizedSeconds(parsed.sleep, 0, true),
    hibernate: normalizedHibernate(parsed.hibernate),
    lid: normalizedLidAction(parsed.lid),
    keyboard: normalizedKeyboard(parsed.keyboard),
    ac: normalizedOverrides(parsed.ac),
    battery: normalizedOverrides(parsed.battery),
    lowBattery: batteryRule(parsed.lowBattery, "low"),
    criticalBattery: batteryRule(parsed.criticalBattery, "critical"),
    highBattery: batteryRule(parsed.highBattery, "high")
  }
  // Only once a charge limit has been applied (ChargeLimit.js).
  var limit = chargeLimitSetting(parsed.chargeLimit)
  if (limit) config.chargeLimit = limit
  return config
}

// The charge limit last applied, as omapowerplan.py saves it: the backend
// and battery it was applied to, the end (100: none) and the start (0: none).
function chargeLimitSetting(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null
  var end = value.end
  var start = value.start
  if (typeof value.backend !== "string" || !/^[a-z0-9-]+$/.test(value.backend)) return null
  if (typeof value.battery !== "string" || !/^BAT[0-9]+$/.test(value.battery)) return null
  if (typeof end !== "number" || Math.round(end) !== end || end < 1 || end > 100) return null
  if (typeof start !== "number" || Math.round(start) !== start || start < 0 || start > 99) return null
  if (start !== 0 && start >= end) return null
  return { backend: value.backend, battery: value.battery, end: end, start: start }
}

// A source's own values; anything unusable is dropped so it follows the
// default. The hibernate delay is one systemd setting, so a source can only
// turn hibernation off.
function normalizedOverrides(value) {
  var result = {}
  if (!value || typeof value !== "object" || Array.isArray(value)) return result
  for (var i = 0; i < timeoutKeys.length; i++) {
    var key = timeoutKeys[i]
    if (!(key in value) || typeof value[key] === "boolean") continue
    var number = Number(value[key])
    if (value[key] === null || value[key] === "" || !isFinite(number) || number < 0) continue
    result[key] = Math.min(Math.round(number), maxTimeoutSeconds)
  }
  if (value.hibernate === 0) result.hibernate = 0
  if (typeof value.lid === "string" && lidActions.indexOf(value.lid) >= 0) result.lid = value.lid
  if (value.keyboard === keyboardUnchanged || isKeyboardPercent(value.keyboard)) result.keyboard = value.keyboard
  return result
}

function batteryRule(value, kind) {
  var fallback = defaultBatteryRules[kind]
  var rule = value && typeof value === "object" ? value : {}
  var range = batteryLevelRange[kind]
  var level = rule.level
  if (typeof level !== "number" || Math.round(level) !== level || level < range[0] || level > range[1])
    level = fallback.level
  var action = batteryActions[kind].indexOf(rule.action) >= 0 ? rule.action : fallback.action
  return { level: level, action: action }
}

// The defaults with one source's own values on top.
function effectiveConfig(config, source) {
  var base = config || parseConfig("{}")
  var result = {
    screensaver: base.screensaver, display: base.display, lock: base.lock,
    sleep: base.sleep, hibernate: base.hibernate, lid: base.lid,
    keyboard: normalizedKeyboard(base.keyboard)
  }
  var own = sources.indexOf(source) >= 0 && base[source] ? base[source] : {}
  for (var key in own) result[key] = own[key]
  return result
}

// Whether going to sleep now should be suspend-then-hibernate. Sleeping while
// plugged in still uses it when hibernation is on for the battery: with the
// delay waiting for AC to go (HibernateOnACPower=no) or with no delay, a laptop
// unplugged while asleep then hibernates instead of running flat. Without a
// battery only a delay means anything; systemd would otherwise hibernate after
// its own 2 hours.
function hibernateAfterSleep(config, source, batteryPresent) {
  var base = config || parseConfig("{}")
  if (!batteryPresent) return timedHibernate(base.hibernate) > 0
  var onBattery = effectiveConfig(base, "battery").hibernate
  if (source === "battery") return onBattery !== 0
  return effectiveConfig(base, "ac").hibernate !== 0 || onBattery !== 0
}

// Whether a source sets a value of its own, rather than following the default.
function overrides(config, source, key) {
  return !!(config && config[source] && key in config[source])
}

function batteryActionLabel(action) {
  switch (action) {
  case "notify": return "Notify me"
  case "saver": return "Switch to Power saver"
  case "saver-notify": return "Power saver + notify"
  case "sleep": return "Sleep"
  case "hibernate": return "Hibernate"
  case "poweroff": return "Shut down"
  default: return "Do nothing"
  }
}

// Decide the low and critical battery actions for one battery reading.
// Each fires once per discharge: plugging in re-arms both. The low action may
// fire on the first reading (switching to Power saver at login is harmless),
// but the critical one only when the level is crossed while the shell runs,
// so a login on a nearly flat battery is not met with an instant shutdown.
// The high action is their mirror while plugged in: once per charge, when
// the level is crossed going up (previousPlugged is the reading before, on
// the charger), and unplugging re-arms it. Plugged in already past the level,
// there is nothing to say until the next charge.
function batteryStep(state) {
  var s = state || {}
  var result = { lowFired: !!s.lowFired, criticalFired: !!s.criticalFired, highFired: !!s.highFired,
    runLow: false, runCritical: false, runHigh: false }
  if (!s.onBattery) {
    result.lowFired = false
    result.criticalFired = false
    var high = s.high || defaultBatteryRules.high
    if (s.percentage >= 0 && !result.highFired && high.action !== "nothing" && s.percentage >= high.level) {
      result.highFired = true
      result.runHigh = s.previousPlugged >= 0 && s.previousPlugged < high.level
    }
    return result
  }
  result.highFired = false
  if (!(s.percentage >= 0)) return result
  var low = s.low || defaultBatteryRules.low
  var critical = s.critical || defaultBatteryRules.critical
  if (!result.lowFired && low.action !== "nothing" && s.percentage <= low.level) {
    result.lowFired = true
    result.runLow = true
  }
  if (!result.criticalFired && critical.action !== "nothing" && s.percentage <= critical.level) {
    result.criticalFired = true
    result.runCritical = s.previous > critical.level
  }
  return result
}

function formatDuration(seconds) {
  var value = Number(seconds)
  if (!isFinite(value) || value <= 0) return "Off"
  if (value < 60) return Math.round(value) + " sec"

  var minutes = value / 60
  if (minutes < 60) {
    var minuteLabel = minutes === Math.round(minutes)
      ? String(Math.round(minutes)) : minutes.toFixed(1).replace(/\.0$/, "")
    return minuteLabel + " min"
  }

  var hours = minutes / 60
  return (hours === Math.round(hours) ? String(Math.round(hours)) : hours.toFixed(1)) + (hours === 1 ? " hour" : " hours")
}

function isPreset(value, presets) {
  var seconds = Number(value)
  for (var i = 0; i < presets.length; i++) {
    if (seconds === Number(presets[i])) return true
  }
  return false
}

function shouldCancelCycle(state) {
  var current = state || {}
  if (!current.cycleRunning) return false
  if (current.idle) return false
  if (current.sessionLocked) return false
  if (Number(current.screensaverWindows) > 0) return false
  if (current.graceRunning) return false
  return true
}

function statusSummary(screensaver, display, lock, sleep, hibernate) {
  var summary = "Screen " + formatDuration(screensaver)
    + " · Displays " + formatDuration(display)
    + " · Lock " + formatDuration(lock)
    + " · Sleep " + formatDuration(sleep)
  if (hibernate === hibernateLowBattery) summary += " · Hibernate on low battery"
  else if (Number(hibernate) > 0) summary += " · Hibernate +" + formatDuration(hibernate)
  return summary
}

// How long after locking the lock screen turns the displays off, in seconds,
// from `omarchy-shell lock status`. Omarchy's own lock does it 5 s after
// locking and does not report it; Lock Screen Explorer reports its delay
// (blankMs) and whether it keeps the displays on. null: the lock screen keeps
// them on, or it could not be asked.
var stockLockBlankSeconds = 5

function lockBlankSeconds(statusText) {
  var status
  try { status = JSON.parse(String(statusText)) } catch (error) { return null }
  if (!status || typeof status !== "object") return null
  if (status.keepDisplayOn === true || status.displayBlankingSuppressed === true) return null
  if ("blankMs" in status) {
    var ms = Number(status.blankMs)
    return isFinite(ms) && ms >= 0 ? Math.round(ms / 1000) : null
  }
  return "locked" in status ? stockLockBlankSeconds : null
}

// When the lock screen has turned the displays off: the lock time plus its
// delay, or 0 when it does not (no lock, or a lock screen that keeps them on).
function displayOffCap(lockSeconds, blankSeconds) {
  var lock = Number(lockSeconds)
  if (!(lock > 0) || blankSeconds === null || blankSeconds === undefined) return 0
  return lock + Number(blankSeconds)
}

// Whether the lock screen turns the displays off before Displays off would:
// Off, or a time at or past the cap, then changes nothing.
function displayFollowsLock(displaySeconds, cap) {
  var display = Number(displaySeconds)
  return cap > 0 && (!(display > 0) || display >= cap)
}

// ---------- A hibernation test's outcome, as a notification ----------
// test is the sleep log's test (omapowerplan.py test-hibernate); clock(s)
// gives the time of day for seconds since 1970. null for a test still
// under way.
function hibernateTestMessage(test, clock) {
  if (!test) return null
  var time = function(seconds) { return typeof clock === "function" ? clock(seconds) : String(seconds) }
  var good = { glyph: "\u{F04B2}", urgency: "normal" }
  var bad = { glyph: "\u{F0026}", urgency: "critical" }
  var make = function(kind, headline, description) {
    return { glyph: kind.glyph, urgency: kind.urgency, headline: headline, description: description }
  }
  if (test.state === "resumed" && test.hibernated === true)
    return make(good, "Hibernation works", "The test hibernated and came back at " + time(test.resumedAt) + ".")
  if (test.state === "resumed")
    return make(good, "Hibernation test came back", "Back at " + time(test.resumedAt)
      + ". The system journal doesn't say whether it hibernated.")
  if (test.state === "refused")
    return make(bad, "Hibernation test didn't start", "systemctl said: " + String(test.reason || ""))
  if (test.state === "failed")
    return make(bad, "Hibernation failed", test.reason ? "The computer didn't hibernate: " + String(test.reason) + "."
      : "The computer didn't hibernate.")
  if (test.state === "no-resume")
    return make(bad, "Hibernation didn't resume", "The test at " + time(test.at)
      + " started the computer fresh. Don't rely on hibernation here yet.")
  if (test.state === "lost")
    return make(good, "Hibernation test left no trace", "Try it again from the panel.")
  return null
}

// ---------- What a sleep costs ----------
// The sleeps omapowerplan.py sleep-log keeps, oldest first. A typical rate
// for light sleep shows once this many sleeps tell it.
var lightSleepMinimum = 3

function lastSleep(sleeps) {
  return Array.isArray(sleeps) && sleeps.length > 0 ? sleeps[sleeps.length - 1] : null
}

// What light sleep costs on this computer, in % an hour: the sleeps on
// battery throughout, in light sleep only and long enough to have a rate,
// taken together, so a long night counts for more than a short nap.
// null until there are enough of them.
function lightSleepDrain(sleeps) {
  var list = Array.isArray(sleeps) ? sleeps : []
  var count = 0
  var drop = 0
  var hours = 0
  for (var i = 0; i < list.length; i++) {
    var sleep = list[i]
    if (!sleep || sleep.kind !== "light" || sleep.power !== "battery" || typeof sleep.rate !== "number") continue
    var length = (Number(sleep.end) - Number(sleep.start)) / 3600
    var used = Number(sleep.from) - Number(sleep.to)
    if (!(length > 0) || !isFinite(used)) continue
    count++
    hours += length
    drop += Math.max(0, used)
  }
  if (count < lightSleepMinimum) return null
  return { perHour: drop / hours, count: count }
}

// A percentage to show: one decimal below 10, whole above.
function roundedPercent(value) {
  var number = Math.max(0, Number(value))
  if (!isFinite(number)) return 0
  return number < 10 ? Math.round(number * 10) / 10 : Math.round(number)
}

// A time typed into a cell after picking "Custom…", in seconds, or -1 when it
// cannot be read. A bare number is minutes ("45"); "1:30" is hours and
// minutes; numbers can carry h, m or s ("1h30", "1h 30m", "90m", "30s"), and a
// bare number after hours counts as minutes. Must be above 0 and at most a week.
function parseTimeEntry(text) {
  var entry = String(text === undefined || text === null ? "" : text).trim().toLowerCase().replace(/,/g, ".")
  if (entry === "") return -1
  var seconds = 0
  var clock = /^(\d+):([0-5]\d)$/.exec(entry)
  if (clock) {
    seconds = (Number(clock[1]) * 60 + Number(clock[2])) * 60
  } else {
    var units = { h: 3600, hr: 3600, hrs: 3600, hour: 3600, hours: 3600,
      m: 60, min: 60, mins: 60, minute: 60, minutes: 60,
      s: 1, sec: 1, secs: 1, second: 1, seconds: 1 }
    var pattern = /(\d+(?:\.\d+)?)\s*([a-z]*)\s*/g
    var consumed = 0
    var match
    while ((match = pattern.exec(entry)) !== null && match[0] !== "") {
      if (match.index !== consumed) return -1
      consumed = pattern.lastIndex
      var unit = match[2]
      if (unit !== "" && !(unit in units)) return -1
      var size = unit === "" ? 60 : units[unit]
      seconds += Number(match[1]) * size
      if (unit === "" && consumed < entry.length) return -1
    }
    if (consumed !== entry.length) return -1
  }
  seconds = Math.round(seconds)
  if (!(seconds > 0) || seconds > maxTimeoutSeconds) return -1
  return seconds
}

// ---------- The one root step: systemd's hibernate delay ----------
// systemd owns the wake alarm that ends suspend-then-hibernate, so the delay
// is a system-wide drop-in. pkexec runs this fixed script with the system's
// own sh and coreutils, so what the password prompt authorizes is exactly
// what runs as root: nothing from the plugin's folder is copied or executed.
// The delay and the AC choice arrive as $1 and $2 and are checked here.
// The new drop-in is written and renamed into place first; Sandman's is
// removed only after that, so a failed write leaves the old setting in force.
// Omapowerplan 0.1.0 installed a root helper; the last line removes it.
var sleepConfigDir = "/etc/systemd/sleep.conf.d"
var sleepConfigName = "90-omapowerplan.conf"
var legacySleepConfigNames = ["90-sandman.conf"]
var legacyHibernateHelper = "/usr/local/libexec/omapowerplan-configure-hibernate"

var sleepConfigScript = [
  'set -eu',
  'delay=$1',
  'onac=$2',
  'case $delay in ""|*[!0-9]*|0?*|???????*) echo "omapowerplan: bad delay: $delay" >&2; exit 2 ;; esac',
  'case $onac in yes|no) ;; *) echo "omapowerplan: bad on-AC value: $onac" >&2; exit 2 ;; esac',
  'if [ "$delay" -gt ' + maxTimeoutSeconds + ' ]; then echo "omapowerplan: delay too long: $delay" >&2; exit 2; fi',
  'dir=' + sleepConfigDir,
  'conf=$dir/' + sleepConfigName,
  'if [ "$delay" -eq 0 ]; then',
  '  rm -f -- "$conf"',
  'else',
  '  mkdir -p -- "$dir"',
  '  tmp=$(mktemp -- "$dir/.' + sleepConfigName + '.XXXXXX")',
  '  trap \'rm -f -- "$tmp"\' EXIT',
  '  printf \'[Sleep]\\nHibernateDelaySec=%ss\\nHibernateOnACPower=%s\\n\' "$delay" "$onac" > "$tmp"',
  '  chmod 0644 -- "$tmp"',
  '  sync -- "$tmp"',
  '  mv -fT -- "$tmp" "$conf"',
  '  trap - EXIT',
  'fi',
  'for legacy in ' + legacySleepConfigNames.join(" ") + '; do rm -f -- "$dir/$legacy"; done',
  'rm -f -- ' + legacyHibernateHelper
].join("\n")

// The pkexec command line: the script, then $0 for messages, then $1 and $2.
function sleepConfigCommand(delaySeconds, onAC) {
  return ["pkexec", "/usr/bin/sh", "-c", sleepConfigScript, "omapowerplan",
    String(delaySeconds), onAC ? "yes" : "no"]
}
