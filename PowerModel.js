// Battery panel helpers from Omarchy's power panel (shell/plugins/panels/power/
// Model.js), by David Heinemeier Hansson, MIT; see THIRD_PARTY_NOTICES.md.

function clampIndex(index, length) {
  if (length <= 0) return 0
  return Math.max(0, Math.min(length - 1, index))
}

function selectProfileIndex(index, delta, profiles) {
  var values = Array.isArray(profiles) ? profiles : []
  if (values.length === 0) return 0
  return clampIndex(index + delta, values.length)
}

function parseKeyValue(raw) {
  var next = {}
  var lines = String(raw || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var idx = lines[i].indexOf("\t")
    if (idx <= 0) continue
    next[lines[i].substring(0, idx)] = lines[i].substring(idx + 1).trim()
  }
  return next
}

function parseProfiles(raw, previousIndex) {
  var lines = String(raw || "").split("\n")
  var list = []
  var active = ""
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i].trim()
    if (!line) continue
    var parts = line.split("\t")
    list.push(parts[0])
    if (parts[1] === "1") active = parts[0]
  }
  return {
    profiles: list,
    activeProfile: active,
    profileIndex: clampIndex(previousIndex || 0, list.length)
  }
}

function profileIcon(name) {
  if (name === "power-saver") return "󰌪"
  if (name === "balanced") return "󰊚"
  if (name === "performance") return "󰓅"
  return "󰂄"
}

function batteryFraction(device) {
  return device && device.isPresent ? Math.max(0, Math.min(1, device.percentage)) : 0
}

// rateFresh is false while the charge rate still dates from before external
// power arrived. A battery that reports its rate every half minute reads
// "charging at 0 W" until then, which is not a threshold holding it.
function chargeThresholdActive(device, onBattery, states, rateFresh, limitState) {
  var d = device || {}
  var s = states || {}
  if (!(d && d.isPresent && !onBattery)) return false

  var fraction = batteryFraction(d)
  if (d.state === s.Discharging) return false
  if (d.state === s.PendingCharge) return true
  if (d.state === s.FullyCharged && fraction < 0.99) return true
  if (d.state !== s.Charging || fraction >= 0.99) return false
  if (rateFresh === false) return false
  if (limitState === "off" || limitState === "once") return false

  return Number(d.changeRate || 0) <= 0.2 || Number(d.timeToFull || 0) >= 8 * 60 * 60
}

function batteryIcon(device, onBattery, states, rateFresh, limitState) {
  var d = device || {}
  if (!d.isPresent) return ""

  var chargingIcons = ["󰢜", "󰂆", "󰂇", "󰂈", "󰢝", "󰂉", "󰢞", "󰂊", "󰂋", "󰂅"]
  var defaultIcons = ["󰁺", "󰁻", "󰁼", "󰁽", "󰁾", "󰁿", "󰂀", "󰂁", "󰂂", "󰁹"]
  var index = Math.max(0, Math.min(9, Math.floor(d.percentage * 10)))
  var threshold = chargeThresholdActive(d, onBattery, states, rateFresh, limitState)

  if (threshold) return defaultIcons[index]
  if (d.state === states.FullyCharged) return "󰂅"
  if (!onBattery) return chargingIcons[index]
  return defaultIcons[index]
}

function modeLabel(device, onBattery, states, tr, rateFresh, limitState) {
  var t = typeof tr === "function" ? tr : function(key, english) { return english }
  var d = device || {}
  if (!d.isPresent) return ""

  var percentage = d.isPresent ? d.percentage : 0
  if (chargeThresholdActive(d, onBattery, states, rateFresh, limitState)) return t("power.threshold", "Threshold")
  if (onBattery) return t("power.onBattery", "On battery")
  if (!onBattery && percentage >= 1) return t("power.fullyCharged", "Fully charged")
  return t("power.charging", "Charging")
}

// omarchy-battery-status --shell answers in plain digits with the unit
// attached ("13.1W", "75-80%"); the panel writes each number in the
// language's digits and decimal separator, keeping its decimals and unit.
// What the on-screen display says when a middle-click on the bar icon picks
// the next profile: its name, and, while it differs from the plan's profile
// for the source in use, when the plan takes over again. source is "battery",
// "ac", or "default" for a computer without a battery, which never switches.
function profileOsdMessage(profile, planProfile, source, tr) {
  var label = profileLabel(profile, tr)
  if (typeof tr !== "function" || !planProfile || profile === planProfile) return label
  if (source !== "battery" && source !== "ac") return label
  return tr("omapowerplan.osd.profileUntil." + source).replace("%1", label)
}

function localizeReading(raw, fmt) {
  var f = typeof fmt === "function" ? fmt : function(v, d) { return d === undefined ? String(v) : Number(v).toFixed(d) }
  return String(raw === undefined || raw === null ? "" : raw).replace(/\d+(?:\.\d+)?/g, function(number) {
    var dot = number.indexOf(".")
    return f(Number(number), dot < 0 ? undefined : number.length - dot - 1)
  })
}

function profileLabel(name, tr) {
  var t = typeof tr === "function" ? tr : function(key, english) { return english }
  var value = String(name || "")
  if (value === "power-saver") return t("power.profilePowerSaver", "Power-saver")
  if (value === "balanced") return t("power.profileBalanced", "Balanced")
  if (value === "performance") return t("power.profilePerformance", "Performance")
  return value.charAt(0).toUpperCase() + value.slice(1)
}

// UPower's hwdb defaults (CHARGE_LIMIT=75,80) can ask for more than the driver
// will hold: on some ThinkPads thinkpad_acpi accepts only 75/75%, so UPower
// reports an 80% end while sysfs holds 75%. Where the kernel reports a
// percentage limit, that is the ground truth for what the panel shows, even
// when UPower owns the switch. Returns batteryInfo unchanged when it agrees.
function effectiveChargeLimit(batteryInfo, kernelLimit) {
  var info = batteryInfo || {}
  var limit = kernelLimit || {}
  var end = Number(limit.end)
  if (!(end > 0 && end < 100) || info.limit_mode !== "threshold") return info
  var start = Number(limit.start)
  var kernelStart = start > 0 && start < end ? start : 0
  var shownEnd = Number(info.limit_end) || 0
  var shownStart = Number(info.limit_start) || 0
  if (shownEnd === end && (shownStart === kernelStart || (shownStart >= end && kernelStart === 0))) return info
  var corrected = {}
  for (var key in info) corrected[key] = info[key]
  corrected.limit_end = String(end)
  corrected.limit_start = String(kernelStart)
  return corrected
}

function chargeLimitFraction(batteryInfo) {
  var info = batteryInfo || {}
  if (info.limit_mode === "firmware") return 0
  var n = parseFloat(info.limit_end || "")
  if (isNaN(n) || n <= 0 || n >= 100) return 0
  return n / 100
}

// Where charging starts again under a percentage limit, or 0 when the
// hardware has no start threshold (UPower then reports 0) or reports one that
// cannot be right next to the end.
function chargeLimitStart(batteryInfo) {
  var info = batteryInfo || {}
  var end = chargeLimitFraction(info) * 100
  var n = parseFloat(info.limit_start || "")
  if (!end || isNaN(n) || n <= 0 || n >= end) return 0
  return Math.round(n)
}

function chargeLimitLabel(batteryInfo, tr, fmt) {
  var t = typeof tr === "function" ? tr : function(key, english) { return english }
  var info = batteryInfo || {}
  if (info.limit_mode === "firmware" || !info.limit_end) return t("power.chargeLimit", "Charge limit")
  return t("power.chargeLimitTo", "Charge to only %1").replace("%1", localizeReading(info.limit_end + "%", fmt))
}

// Under the high-battery rule, when Battery saver already spares the battery:
// limitPercent is the charge limit in force (0 for none or unknown), modeOn a
// firmware charge mode with no percentage. "" when neither is on, or the
// limit is off for a top-up to 100%.
function highRuleNote(limitPercent, modeOn, tr, fmt) {
  var t = typeof tr === "function" ? tr : function(key) { return key }
  var f = typeof fmt === "function" ? fmt : function(v) { return String(v) }
  var limit = Math.round(Number(limitPercent))
  if (limit > 0 && limit < 100) return t("omapowerplan.rules.high.limit").replace("%1", f(limit) + "%")
  return modeOn ? t("omapowerplan.rules.high.mode") : ""
}

// The line under Battery saver's header when it is folded: what the battery
// does now. kind is the panel's limitKind ("threshold", "firmware", "kernel"
// or "" when only the editor knows the numbers), active Omarchy's switch
// ("on", "once" or "off"), end and start the percentages in force (0 for none).
function saverSummary(kind, active, end, start, tr, fmt) {
  var t = typeof tr === "function" ? tr : function(key) { return key }
  var f = typeof fmt === "function" ? fmt : function(v) { return String(v) }
  if (active === "once") return t("omapowerplan.saver.summary.once")
  if (kind === "firmware") return t(active === "on" ? "omapowerplan.saver.summary.mode" : "omapowerplan.saver.summary.off")
  var stop = Math.round(Number(end))
  if (kind === "threshold" && active !== "on") stop = 0
  if (!(stop > 0 && stop < 100)) return t("omapowerplan.saver.summary.off")
  var from = Math.round(Number(start))
  return from > 0 && from < stop
    ? t("omapowerplan.saver.summary.range").replace("%1", f(stop) + "%").replace("%2", f(from) + "%")
    : t("omapowerplan.saver.summary.stop").replace("%1", f(stop) + "%")
}

function formatSleepShort(batteryInfo, fmt) {
  var info = batteryInfo || {}
  if (!info.sleep_duration) return ""
  if (info.sleep_drain_pct_hr) return localizeReading(info.sleep_drain_pct_hr, fmt)
  if (info.sleep_drain_w) return localizeReading(info.sleep_drain_w, fmt)
  return info.sleep_duration
}

function formatSleepTooltip(batteryInfo, fmt) {
  var info = batteryInfo || {}
  if (!info.sleep_duration) return ""
  var parts = [info.sleep_duration]
  if (info.sleep_drain_pct) parts.push("−" + localizeReading(info.sleep_drain_pct, fmt))
  if (info.sleep_drain_pct_hr) parts.push(localizeReading(info.sleep_drain_pct_hr, fmt))
  if (info.sleep_drain_w) parts.push(localizeReading(info.sleep_drain_w, fmt))
  if (info.sleep_mode === "s2idle" && info.sleep_s0ix) parts.push("S0ix " + localizeReading(info.sleep_s0ix, fmt))
  return parts.join(" · ")
}

function isLowS0ix(batteryInfo) {
  var info = batteryInfo || {}
  if (info.sleep_mode !== "s2idle" || !info.sleep_s0ix) return false
  var n = parseFloat(String(info.sleep_s0ix).replace("%", ""))
  return !isNaN(n) && n < 80
}

// The battery's charge cycles, or 0 when the hardware keeps no count: many
// laptops report 0 or -1, or nothing at all. omarchy-battery-status passes
// on the kernel's cycle_count, the number UPower reads too.
function chargeCycles(batteryInfo) {
  var count = Number((batteryInfo || {}).cycles)
  return count > 0 && Math.floor(count) === count ? count : 0
}

// What shows beside the bar icon, in the order a right-click steps through
// them: nothing ("icon"), the percentage, the power draw ("power"), or both.
var barLabels = ["icon", "percentage", "power", "both"]

// The choice, from the two switches saved with the bar entry. Older versions
// saved showPercentage alone, so its true still reads "percentage" and its
// false "icon".
function barLabel(settings) {
  var s = settings || {}
  var percentage = s.showPercentage === true
  if (s.showPowerDraw === true) return percentage ? "both" : "power"
  return percentage ? "percentage" : "icon"
}

function nextBarLabel(label) {
  return barLabels[(barLabels.indexOf(label) + 1) % barLabels.length]
}

// Both switches are written each time, so an older version still reads the
// percentage right.
function barLabelSettings(label) {
  return {
    showPercentage: label === "percentage" || label === "both",
    showPowerDraw: label === "power" || label === "both"
  }
}

// What the on-screen display says after a right-click: what the bar shows
// now. Plugged in, the power draw waits for the battery, and it says so.
function barLabelOsdMessage(label, onBattery, tr) {
  var t = typeof tr === "function" ? tr : function(key) { return key }
  if (label === "percentage") return t("omapowerplan.osd.percentageShown")
  if (label === "power") return t(onBattery ? "omapowerplan.osd.powerShown" : "omapowerplan.osd.powerOnBattery")
  if (label === "both") return t(onBattery ? "omapowerplan.osd.bothShown" : "omapowerplan.osd.bothOnBattery")
  return t("omapowerplan.osd.iconOnly")
}

// The power draw for the bar in whole watts, or 0 for none: at 0.2 W or less
// the battery is not measuring a draw. A new rate moves the number only once
// it is clearly off the one shown, so a draw hovering around 13.5 W stays on
// 13 or 14 rather than flipping between them at every reading.
function steadyWatts(shown, rate) {
  var watts = Math.abs(Number(rate))
  if (!(watts > 0.2)) return 0
  if (shown > 0 && Math.abs(watts - shown) < 0.75) return shown
  return Math.max(1, Math.round(watts))
}

// "14W", in the language's digits. Below 10 W a figure space keeps the
// second digit's room, so the bar doesn't shift as the draw crosses 10 W.
function powerDrawText(watts, fmt) {
  if (!(watts > 0)) return ""
  var f = typeof fmt === "function" ? fmt : String
  return (watts < 10 ? "\u2007" : "") + f(watts) + "W"
}

// The text beside the bar icon. The percentage keeps its place next to the
// icon whether the power draw shows or not; the draw comes before it.
function barLabelText(label, percentText, drawText) {
  var parts = []
  if ((label === "power" || label === "both") && drawText) parts.push(drawText)
  if ((label === "percentage" || label === "both") && percentText) parts.push(percentText)
  return parts.join(" ")
}

function moveFocus(focusRow, profileIndex, dx, dy, hasLimit, hasTopUp, profileCount) {
  var rows = []
  if (hasLimit) rows.push("limit")
  if (hasLimit && hasTopUp) rows.push("topup")
  rows.push("profile")

  var rowIdx = rows.indexOf(focusRow)
  if (rowIdx < 0) rowIdx = rows.length - 1
  var pIdx = clampIndex(profileIndex, profileCount)

  if (dy !== 0) {
    if (rows.length > 1) {
      rowIdx = clampIndex(rowIdx + (dy > 0 ? 1 : -1), rows.length)
      return { focusRow: rows[rowIdx], profileIndex: pIdx }
    }
    return { focusRow: "profile", profileIndex: clampIndex(pIdx + dy, profileCount) }
  }

  if (dx !== 0 && rows[rowIdx] === "profile") {
    pIdx = clampIndex(pIdx + dx, profileCount)
  }
  return { focusRow: rows[rowIdx], profileIndex: pIdx }
}

// The last 24 hours, oldest first, from the battery service's hourly
// tallies. An hour with no level of its own (asleep or off) sits on the line
// between its neighbours, marked unmeasured; `change` is the level against
// the hour before, and `used` adds up the drops the service counted.
function usageChart(hours, nowSeconds) {
  var tallies = hours || {}
  var current = nowSeconds - nowSeconds % 3600
  var columns = []
  for (var i = 23; i >= 0; i--) {
    var start = current - i * 3600
    var hour = tallies[start] || {}
    columns.push({
      start: start,
      level: typeof hour.level === "number" ? hour.level : -1,
      measured: typeof hour.level === "number",
      screen: Math.min(3600, hour.screen || 0),
      plugged: Math.min(3600, hour.plugged || 0),
      change: 0
    })
  }

  var before = -1
  for (var c = 0; c < columns.length; c++) {
    if (!columns[c].measured) continue
    if (before >= 0) {
      for (var gap = before + 1; gap < c; gap++)
        columns[gap].level = columns[before].level + (columns[c].level - columns[before].level) * (gap - before) / (c - before)
    }
    before = c
  }

  var screen = 0
  var used = 0
  for (var n = 0; n < columns.length; n++) {
    screen += columns[n].screen
    used += (tallies[columns[n].start] || {}).used || 0
    if (n > 0 && columns[n - 1].level >= 0 && columns[n].level >= 0)
      columns[n].change = columns[n].level - columns[n - 1].level
  }
  return { columns: columns, screen: screen, used: used }
}

if (typeof module !== "undefined") {
  module.exports = {
    clampIndex: clampIndex,
    selectProfileIndex: selectProfileIndex,
    parseKeyValue: parseKeyValue,
    parseProfiles: parseProfiles,
    profileIcon: profileIcon,
    batteryFraction: batteryFraction,
    chargeThresholdActive: chargeThresholdActive,
    batteryIcon: batteryIcon,
    modeLabel: modeLabel,
    profileLabel: profileLabel,
    profileOsdMessage: profileOsdMessage,
    localizeReading: localizeReading,
    effectiveChargeLimit: effectiveChargeLimit,
    chargeLimitFraction: chargeLimitFraction,
    chargeLimitLabel: chargeLimitLabel,
    highRuleNote: highRuleNote,
    saverSummary: saverSummary,
    formatSleepShort: formatSleepShort,
    formatSleepTooltip: formatSleepTooltip,
    isLowS0ix: isLowS0ix,
    chargeCycles: chargeCycles,
    barLabels: barLabels,
    barLabel: barLabel,
    nextBarLabel: nextBarLabel,
    barLabelSettings: barLabelSettings,
    barLabelOsdMessage: barLabelOsdMessage,
    steadyWatts: steadyWatts,
    powerDrawText: powerDrawText,
    barLabelText: barLabelText,
    moveFocus: moveFocus,
    usageChart: usageChart
  }
}
