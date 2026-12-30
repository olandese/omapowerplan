import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "PowerModel.js" as PowerModel
import "Model.js" as Model
import "TimeLimit.js" as TimeLimit
import "ChargeLimit.js" as ChargeLimit
import "bridge" as OmapowerplanBridge

// The bar icon and its panel. The battery part (hero, charge bar, stats,
// history, charge limit) is Omarchy's own power panel, by David Heinemeier
// Hansson (MIT, see THIRD_PARTY_NOTICES.md). The power plan grid and the low
// battery rules are Omapowerplan's.
Panel {
  id: root
  moduleName: "olandese.omapowerplan"
  ipcTarget: "olandese.omapowerplan.panel"

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }
  function tr(key) { return strings.t(key) }

  // The engine publishes itself on the Bridge (see bridge/Bridge.qml and
  // Service.qml's `engine`). The bar is asked only if none has after a few
  // seconds: Omacale's bar starts a copy of a plugin's service when asked
  // before the shell's own copy has loaded, which would make two engines.
  property bool askBar: false
  readonly property var service: {
    if (OmapowerplanBridge.Bridge.service) return OmapowerplanBridge.Bridge.service
    if (!root.askBar || !bar || !bar.shell || typeof bar.shell.serviceFor !== "function") return null
    return bar.shell.serviceFor("olandese.omapowerplan")
  }

  Timer {
    interval: 3000
    running: !OmapowerplanBridge.Bridge.service && !root.askBar
    onTriggered: root.askBar = true
  }

  property var batteryInfo: ({})
  property string activeChargeLimit: ""
  property string chargeLimitError: ""
  property bool cursorActive: false
  property string focusRow: ""
  property int focusCol: 0
  property int openPopups: 0
  // The cell where a time is being typed after "Custom…" ("lock:battery"), or "".
  property string editCell: ""
  property var dropdowns: ({})

  // The panel folds its sections, one open at a time: "history", "saver",
  // "plan", "low" or "" (all folded). Kept while the shell runs. Without a battery
  // there is only the plan, which stays open.
  property string openSection: ""
  // The battery history can be pinned: then it stays open above the folded
  // sections. Saved with the bar entry, like the percentage.
  readonly property bool historyPinned: setting("historyPinned", false) === true
  readonly property bool historyOpen: historyPinned || openSection === "history"
  readonly property bool planOpen: !batteryPresent || openSection === "plan"
  // Battery saver folds when it holds something to change; a sentence alone
  // stays beside its title.
  readonly property bool saverFoldable: limitSwitchShown || chargeEditorShown
  readonly property bool saverOpen: !saverFoldable || openSection === "saver"
  readonly property bool lowOpen: openSection === "low"

  function saveSettings(changes) {
    root.settings = Object.assign({}, root.settings, changes)
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, root.settings)
  }

  function toggleSection(name) {
    root.openSection = root.openSection === name ? "" : name
    // Rows that folded away hand the cursor to their section's header.
    if (!root.planOpen) {
      if (root.editCell !== "") endEntry()
      if (root.focusRow.indexOf("plan:") === 0 || root.focusRow === "sleepConfig") {
        root.focusRow = "section:plan"
        root.focusCol = 0
      }
    }
    if (!root.saverOpen && (root.focusRow === "limit" || root.focusRow === "topup" || root.focusRow.indexOf("charge:") === 0)) {
      root.focusRow = "section:saver"
      root.focusCol = 0
    }
    if (!root.lowOpen && root.focusRow.indexOf("rule:") === 0) {
      root.focusRow = "section:low"
      root.focusCol = 0
    }
  }

  function setHistoryPinned(pinned) {
    saveSettings({ historyPinned: pinned })
    // Unpinned, the history goes back to its row open, so it is seen where it went.
    if (!pinned) root.openSection = "history"
    else if (root.openSection === "history") root.openSection = ""
    root.focusRow = "history"
    root.focusCol = 0
  }

  // What shows beside the bar icon: "icon" (nothing), "percentage", "power"
  // (the power draw) or "both". A right-click steps through them.
  readonly property string barLabel: PowerModel.barLabel(root.settings)
  readonly property real openPanelIndicatorWidth: button.labelText !== "" && !button.vertical ? button.paintedContentWidth : 0
  readonly property bool batteryPresent: {
    var device = UPower.displayDevice
    return !!(device && device.isPresent)
  }
  readonly property bool chargeLimitSupported: root.batteryInfo.limit_supported === "1"
  // The limit the battery really has, from the kernel (omapowerplan.py charge-limit).
  // Shown where Omarchy cannot show the percentage: its switch then only knows
  // on/off (UPower's "firmware" mode), or it does not see a limit at all.
  property var kernelLimit: ({})
  readonly property int firmwareLimitEnd: Number(root.kernelLimit.end) > 0 ? Number(root.kernelLimit.end) : 0
  // What the battery really holds, from the kernel, when UPower's target
  // disagrees with the driver (see PowerModel.effectiveChargeLimit).
  readonly property var displayBatteryInfo: PowerModel.effectiveChargeLimit(root.batteryInfo, root.kernelLimit)
  readonly property bool showFirmwareLimit: root.firmwareLimitEnd > 0 && root.batteryInfo.limit_mode !== "threshold"
  readonly property string firmwareLimitText: {
    if (!root.showFirmwareLimit) return ""
    var end = Commons.I18n.formatNumber(root.firmwareLimitEnd) + "%"
    var start = Number(root.kernelLimit.start) > 0 ? Commons.I18n.formatNumber(Number(root.kernelLimit.start)) + "%" : ""
    return start !== ""
      ? root.tr("omapowerplan.firmwareLimitRange").arg(end).arg(start)
      : root.tr("omapowerplan.firmwareLimit").arg(end)
  }
  readonly property real limitTickFraction: root.chargeLimitFraction > 0 && root.activeChargeLimit === "on"
    ? root.chargeLimitFraction
    : (root.showFirmwareLimit ? root.firmwareLimitEnd / 100 : 0)
  readonly property string helperPath: {
    var url = String(Qt.resolvedUrl("omapowerplan.py"))
    return decodeURIComponent(url.indexOf("file://") === 0 ? url.substring(7) : url)
  }
  readonly property bool chargeLimitEnabled: root.activeChargeLimit === "on" || root.activeChargeLimit === "once"

  // What the Battery saver switch really is on this laptop:
  // "threshold": Omarchy's switch is a percentage cap it can read;
  // "firmware":  it only turns a firmware charge mode on or off, and no
  //              percentage is visible (UPower's "firmware" mode);
  // "kernel":    the kernel shows a percentage limit Omarchy's switch does not
  //              control (ThinkPads with charge_stop_threshold): only that shows;
  // "":          no limit at all.
  readonly property string limitKind: {
    if (!root.batteryPresent) return ""
    if (root.chargeLimitSupported && root.batteryInfo.limit_mode === "threshold") return "threshold"
    if (root.showFirmwareLimit) return "kernel"
    return root.chargeLimitSupported ? "firmware" : ""
  }
  // In "kernel" the switch is hidden, unless its mode is on: then it stays,
  // so it can be turned off.
  readonly property bool limitSwitchShown: root.limitKind === "threshold" || root.limitKind === "firmware"
    || (root.limitKind === "kernel" && root.chargeLimitSupported && root.chargeLimitEnabled)
  readonly property bool limitIsMode: root.limitKind === "firmware" || root.limitKind === "kernel"
  readonly property string limitSwitchLabel: root.limitIsMode ? root.tr("omapowerplan.limit.mode") : root.chargeLimitLabel
  readonly property string limitDescription: {
    if (!root.limitSwitchShown) return ""
    var state = root.activeChargeLimit === "once" ? "once" : (root.activeChargeLimit === "on" ? "on" : "off")
    if (root.limitIsMode) return root.tr("omapowerplan.limit.mode." + state)
    var end = root.chargeLimitFraction > 0 ? Commons.I18n.formatNumber(Math.round(root.chargeLimitFraction * 100)) + "%" : ""
    if (state === "on" && end === "") return ""
    if (state !== "on") return root.tr("omapowerplan.limit.threshold." + state)
    var start = PowerModel.chargeLimitStart(root.displayBatteryInfo)
    return start > 0
      ? root.tr("omapowerplan.limit.threshold.onRange").arg(end).arg(Commons.I18n.formatNumber(start) + "%")
      : root.tr("omapowerplan.limit.threshold.on").arg(end)
  }
  readonly property real chargeLimitFraction: PowerModel.chargeLimitFraction(root.displayBatteryInfo)
  readonly property string chargeLimitLabel: PowerModel.chargeLimitLabel(root.displayBatteryInfo, root.tr, Commons.I18n.formatNumber)
  readonly property bool showTopUpButton: root.limitSwitchShown && root.chargeLimitSupported && root.chargeLimitEnabled
  readonly property bool toppingUpOnce: root.chargeLimitSupported && root.activeChargeLimit === "once"
  readonly property string sleepShort: PowerModel.formatSleepShort(root.batteryInfo, Commons.I18n.formatNumber)
  readonly property string sleepTooltip: PowerModel.formatSleepTooltip(root.batteryInfo, Commons.I18n.formatNumber)
  readonly property bool sleepLowS0ix: PowerModel.isLowS0ix(root.batteryInfo)

  // ---------- The charge limit in the firmware (ChargeLimit.js) ----------
  // Where the battery has a backend, the panel changes where charging stops
  // and starts again. Not where UPower owns the numbers ("threshold"):
  // Omarchy's switch has UPower write them there, and two writers would fight.
  readonly property var chargeInfo: service ? service.chargeLimitInfo : null
  readonly property bool chargeEditorShown: root.batteryPresent && root.limitKind !== "threshold"
    && ChargeLimit.editable(root.chargeInfo)
  readonly property bool chargeStartShown: ChargeLimit.startSupported(root.chargeInfo)
  readonly property var chargeActual: ChargeLimit.actual(root.chargeInfo)
  // What is picked here and not applied yet, or null: the lists show the
  // battery's own values otherwise.
  property var chargeDraft: null
  readonly property var chargeShown: root.chargeDraft || root.chargeActual
  readonly property bool chargePending: !!root.chargeDraft && !ChargeLimit.same(root.chargeDraft, root.chargeActual)
  // Where the hardware forgets: the limit last applied, when it holds another now.
  readonly property var chargeForgotten: ChargeLimit.forgotten(root.chargeInfo, root.config.chargeLimit)
  readonly property bool chargeApplying: !!service && service.applyingChargeLimit
  readonly property var chargeTarget: root.chargePending ? root.chargeDraft : root.chargeForgotten
  readonly property bool chargeApplyShown: root.chargeEditorShown && (root.chargeTarget !== null || root.chargeApplying)
  readonly property string chargeResult: service ? service.chargeLimitResult : ""
  readonly property string chargeNote: {
    if (!root.chargeEditorShown) return ""
    if (root.chargeApplying) return tr("omapowerplan.chargeLimit.applying")
    if (root.chargePending)
      return tr(ChargeLimit.persistent(root.chargeInfo) ? "omapowerplan.chargeLimit.pending.kept" : "omapowerplan.chargeLimit.pending.forgotten")
    if (root.chargeForgotten) return tr("omapowerplan.chargeLimit.reset").arg(chargeEndLabel(root.chargeForgotten.end))
    if (["applied", "different", "cancelled", "failed"].indexOf(root.chargeResult) >= 0)
      return tr("omapowerplan.chargeLimit." + root.chargeResult)
    return ""
  }
  // "urgent", "warning" or "" for a plain note.
  readonly property string chargeNoteTone: {
    if (root.chargeApplying || root.chargePending) return ""
    if (root.chargeForgotten) return "warning"
    if (root.chargeResult === "failed") return "urgent"
    return root.chargeResult === "different" || root.chargeResult === "cancelled" ? "warning" : ""
  }

  function chargeEndLabel(end) {
    return end === ChargeLimit.endOff ? tr("omapowerplan.chargeLimit.off") : Commons.I18n.formatNumber(end) + "%"
  }

  function chargeStartLabel(start) {
    return start === ChargeLimit.startNone ? tr("omapowerplan.chargeLimit.noStart") : Commons.I18n.formatNumber(start) + "%"
  }

  // part: "end" or "start".
  function chargeOptions(part) {
    var shown = root.chargeShown
    if (!shown) return []
    var values = part === "end" ? ChargeLimit.endChoices(root.chargeInfo, shown.end)
      : ChargeLimit.startChoices(root.chargeInfo, shown.end, shown.start)
    return values.map(function(value) {
      return { value: String(value), label: part === "end" ? chargeEndLabel(value) : chargeStartLabel(value) }
    })
  }

  function pickCharge(part, value) {
    if (root.chargeApplying || !root.chargeShown) return
    var next = ChargeLimit.withChoice(root.chargeInfo, root.chargeShown, part, value)
    root.chargeDraft = ChargeLimit.same(next, root.chargeActual) ? null : next
  }

  function applyCharge() {
    if (!service || !root.chargeTarget || root.chargeApplying) return
    service.setChargeLimit(root.chargeTarget.end, root.chargeTarget.start)
  }

  // After Apply…, applied or not, the lists show what the battery holds.
  Connections {
    target: root.service
    ignoreUnknownSignals: true
    function onApplyingChargeLimitChanged() {
      if (root.service.applyingChargeLimit) return
      root.chargeDraft = null
      if (root.focusRow === "charge:apply") root.focusRow = "charge:end"
      root.refreshBatteryInfo()
    }
  }

  // ---------- The plan, as the service reports it ----------
  readonly property var config: service ? service.configState : Model.parseConfig("{}")
  readonly property string powerSource: service ? service.powerSource : "ac"
  // A column per power source. Without a battery there is one source, so one
  // column (its header hidden), which edits the plan's defaults.
  readonly property var columns: batteryPresent ? ["battery", "ac"] : ["default"]
  readonly property var planRows: {
    var rows = ["profile", "screensaver", "display", "lock", "sleep"]
    // With the profile: a level for the source, not a timer.
    if (keyboardMax > 0) rows.splice(1, 0, "keyboard")
    rows.push("hibernate")
    if (service && service.lidPresent) rows.push("lid")
    return rows
  }
  readonly property var ruleKinds: batteryPresent ? ["low", "critical", "high"] : []

  // ---------- Hibernation ----------
  readonly property bool hibernateUsable: !!service && service.suspendThenHibernateAvailable
  // Shown in the Hibernate row instead of its dropdowns while it cannot be used.
  readonly property string hibernateNote: {
    if (!service || hibernateUsable) return ""
    if (service.hibernateSetupStarted) return tr("omapowerplan.hibernate.restart")
    var reason = service.hibernateReason
    if (reason === "unknown") return ""
    if (["not-set-up", "secure-boot", "unsupported", "sleep-disabled"].indexOf(reason) >= 0)
      return tr("omapowerplan.hibernate." + reason)
    return tr("omapowerplan.hibernate.unavailable")
  }
  readonly property bool hibernateCanSetUp: hibernateNote !== "" && service.hibernateSetupAvailable
    && !service.hibernateSetupStarted
  // systemd's sleep settings, when they do not match the plan.
  readonly property var sleepConfig: service ? service.sleepConfigStatus : null
  readonly property bool sleepConfigFixable: !!sleepConfig && sleepConfig.fixable === true
  readonly property string sleepConfigNote: {
    if (!hibernateUsable || !sleepConfig || !sleepConfig.known || sleepConfig.matches) return ""
    if (!sleepConfig.fixable) return tr("omapowerplan.sleepConfig.blocked").arg(String(sleepConfig.blockedBy || ""))
    if (sleepConfig.legacy) return tr("omapowerplan.sleepConfig.legacy")
    return tr("omapowerplan.sleepConfig.pending")
  }

  // ---------- What a sleep costs (the service's sleep log) ----------
  // Shown under the Hibernate row: what a night in light sleep costs here is
  // what its choices (Off, Low battery, a delay) are weighed against.
  readonly property var sleeps: service && service.sleepLog && Array.isArray(service.sleepLog.sleeps)
    ? service.sleepLog.sleeps : []
  readonly property var lastSleep: batteryPresent ? Model.lastSleep(sleeps) : null
  readonly property var lightSleepDrain: batteryPresent ? Model.lightSleepDrain(sleeps) : null

  function sleepPercent(value) { return Commons.I18n.formatNumber(Model.roundedPercent(value)) + "%" }

  readonly property string lastSleepText: {
    var sleep = lastSleep
    if (!sleep) return ""
    if (sleep.kind === "no-resume") return tr("omapowerplan.sleep.noResume")
    var length = usageDuration(Math.max(0, Number(sleep.end) - Number(sleep.start)))
    var text
    if (sleep.power === "ac") text = tr("omapowerplan.sleep.lastPluggedIn").arg(length)
    else if (["plugged-in", "unplugged", "mixed"].indexOf(sleep.power) >= 0) text = tr("omapowerplan.sleep.chargerChanged").arg(length)
    else if (typeof sleep.from !== "number" || typeof sleep.to !== "number") text = tr("omapowerplan.sleep.last").arg(length)
    else if (typeof sleep.rate === "number" && sleep.kind !== "both")
      text = tr("omapowerplan.sleep.lastRate").arg(length).arg(sleepPercent(sleep.from - sleep.to)).arg(sleepPercent(sleep.rate))
    else text = tr("omapowerplan.sleep.lastDrop").arg(length).arg(sleepPercent(sleep.from - sleep.to))
    // How it slept, when Hibernate could have made a difference.
    if (sleep.kind === "both" && typeof sleep.hibernatedAt === "number")
      text += " " + tr("omapowerplan.sleep.hibernatedAfter").arg(usageDuration(sleep.hibernatedAt - sleep.start))
    else if (sleep.kind === "hibernate") text += " " + tr("omapowerplan.sleep.hibernated")
    else if (sleep.kind === "unknown" && hibernateUsable) text += " " + tr("omapowerplan.sleep.kindUnknown")
    return text
  }
  readonly property string lightSleepText: lightSleepDrain
    ? tr("omapowerplan.sleep.typical").arg(sleepPercent(lightSleepDrain.perHour)).arg(Commons.I18n.formatNumber(lightSleepDrain.count))
    : ""

  // ---------- Testing hibernation ----------
  // Offered once hibernation is set up: some graphics drivers fail to resume,
  // and that is better learned on purpose than on a laptop left asleep.
  readonly property bool hibernateTestShown: hibernateUsable && service.hibernateAvailable
  property bool hibernateTestAsking: false
  readonly property var hibernateTest: service && service.sleepLog ? service.sleepLog.test : null
  readonly property bool hibernateTestRunning: !!service
    && (service.hibernateTesting || (!!hibernateTest && hibernateTest.state === "pending"))

  // Today's times alone; another day's with the date.
  function testTime(seconds) {
    var date = new Date(Number(seconds) * 1000)
    if (date.toDateString() === new Date().toDateString()) return usageTime(seconds)
    return Qt.locale(Commons.I18n.formatLocale).toString(date, "d MMM HH:mm")
  }

  // What the last test came to; the hint to run one until there is one.
  readonly property string hibernateTestText: {
    var test = hibernateTest
    if (hibernateTestRunning) return tr("omapowerplan.hibernate.testRunning")
    if (!test) return tr("omapowerplan.hibernate.testHint")
    if (test.state === "resumed")
      return tr(test.hibernated === true ? "omapowerplan.hibernate.testResumed" : "omapowerplan.hibernate.testUnconfirmed")
        .arg(testTime(test.resumedAt))
    if (test.state === "refused") return tr("omapowerplan.hibernate.testRefused").arg(String(test.reason || ""))
    if (test.state === "failed")
      return test.reason ? tr("omapowerplan.hibernate.testFailed").arg(String(test.reason))
        : tr("omapowerplan.hibernate.testFailedUnknown")
    if (test.state === "no-resume") return tr("omapowerplan.hibernate.testNoResume").arg(testTime(test.at))
    return tr("omapowerplan.hibernate.testLost").arg(testTime(test.at))
  }
  readonly property bool hibernateTestWarning: !hibernateTestRunning && !!hibernateTest
    && hibernateTest.state !== "resumed"

  function askHibernateTest() {
    if (!service || !hibernateTestShown || hibernateTestRunning) return
    root.hibernateTestAsking = true
  }

  function answerHibernateTest(go) {
    root.hibernateTestAsking = false
    if (go && service) service.testHibernate()
  }

  function upowerStates() {
    return {
      Charging: UPowerDeviceState.Charging,
      Discharging: UPowerDeviceState.Discharging,
      FullyCharged: UPowerDeviceState.FullyCharged,
      PendingCharge: UPowerDeviceState.PendingCharge
    }
  }

  function batteryIcon() {
    if (!batteryPresent) return "󰒲"
    return PowerModel.batteryIcon(UPower.displayDevice, root.discharging, upowerStates(), root.chargeRateFresh, root.activeChargeLimit)
  }

  function modeLabel() {
    return PowerModel.modeLabel(UPower.displayDevice, root.discharging, upowerStates(), root.tr, root.chargeRateFresh, root.activeChargeLimit)
  }

  // ---------- Labels ----------
  function durationLabel(seconds) {
    var value = Number(seconds)
    if (!isFinite(value) || value <= 0) return tr("omapowerplan.off")
    if (value < 60) return tr("omapowerplan.seconds").arg(Commons.I18n.formatNumber(Math.round(value)))
    var minutes = value / 60
    if (minutes < 60) {
      var shown = minutes === Math.round(minutes) ? minutes : Math.round(minutes * 10) / 10
      return strings.tn("omapowerplan.minutes", shown).arg(Commons.I18n.formatNumber(shown))
    }
    var hours = Math.round(minutes / 6) / 10
    return strings.tn("omapowerplan.hours", hours).arg(Commons.I18n.formatNumber(hours))
  }

  // "System" leaves the lid to Omarchy and logind: name what they do there.
  function lidLabel(action, column) {
    var normalized = Model.normalizedLidAction(action)
    if (normalized !== "system") return tr("omapowerplan.lid." + normalized)
    var policy = root.lidPolicy
    if (!policy) return tr("omapowerplan.lid.system")
    var logind = String(policy[column === "ac" ? "ac" : "battery"] || "")
    var names = { suspend: "sleep", sleep: "sleep", hibernate: "hibernate",
      "suspend-then-hibernate": "sleepThenHibernate", "hybrid-sleep": "hybridSleep",
      poweroff: "powerOff", lock: "lock", ignore: policy.locks ? "lock" : "screenOff" }
    var name = names[logind]
    return name ? tr("omapowerplan.lid.omarchy." + name) : tr("omapowerplan.lid.system")
  }

  function valueLabel(key, value, column) {
    if (key === "lid") return lidLabel(value, column)
    if (key === "profile") return PowerModel.profileLabel(value, root.tr)
    if (key === "hibernate" && value === Model.hibernateLowBattery) return tr("omapowerplan.hibernate.lowBattery")
    return durationLabel(value)
  }

  function rowLabel(key) { return tr("omapowerplan.row." + key) }

  function columnLabel(column) {
    if (column === "battery") return tr("power.onBattery")
    if (column === "ac") return tr("omapowerplan.pluggedIn")
    return tr("omapowerplan.default")
  }

  function columnIcon(column) {
    if (column === "battery") return "󰁹"
    if (column === "ac") return "󰚥"
    return "󰒓"
  }

  function batteryActionLabel(action) { return tr("omapowerplan.action." + action) }

  // ---------- Grid cells ----------
  // Each cell shows what applies on its source. The file keeps defaults plus
  // what differs; the helper folds a value both sources share into the default.
  function profileSource(column) { return column === "default" ? "ac" : column }

  function presetsFor(key, column) {
    if (key === "screensaver") return Model.screensaverPresets
    if (key === "display") return Model.displayPresets
    if (key === "lock") return Model.lockPresets
    if (key === "sleep") return Model.sleepPresets
    if (key === "hibernate") {
      // The delay is one system setting, chosen On battery: Plugged in can
      // only turn it off, or follow On battery.
      if (column === "ac") return [0]
      // Low battery: systemd hibernates a sleeping laptop once its battery runs low.
      var choices = batteryPresent ? [0, Model.hibernateLowBattery] : [0]
      return choices.concat(Model.hibernatePresets.filter(function(value) { return value > 0 }))
    }
    return []
  }

  // ---------- The keyboard light ----------
  // The keyboard backlight Omarchy's brightness keys drive, and its top step
  // (omapowerplan.py keyboard-light). Without one the row is hidden.
  property var keyboardLight: null
  readonly property int keyboardMax: keyboardLight ? Number(keyboardLight.max) || 0 : 0

  function keyboardLabel(value) {
    var name = Model.keyboardStepName(value, root.keyboardMax)
    if (name === "off") return tr("omapowerplan.off")
    if (name !== "") return tr("omapowerplan.keyboard." + name)
    return Commons.I18n.formatNumber(Number(value)) + "%"
  }

  // Unchanged, then the keyboard's own steps, or a few percentages.
  function keyboardOptions(column) {
    var values = [Model.keyboardUnchanged].concat(Model.keyboardChoices(root.keyboardMax).map(String))
    // A level set from the command line stays selectable.
    var current = cellValue("keyboard", column)
    if (values.indexOf(current) < 0) values.push(current)
    return values.map(function(value) { return { value: value, label: keyboardLabel(value) } })
  }

  // ---------- The lid, when left to the system ----------
  // logind's lid settings and Omarchy's lock on close (omapowerplan.py lid-policy).
  property var lidPolicy: null
  // What closing the lid does when docked with an external screen, which is
  // nearly always plugged in. The Plugged in choice applies docked too, as in
  // Windows: Omarchy's (logind ignores a docked lid), Nothing and Displays off
  // leave clamshell mode; Sleep and Hibernate still act, which is said in the
  // warning colour.
  readonly property string dockedLidAction: {
    if (planRows.indexOf("lid") < 0) return ""
    var action = Model.normalizedLidAction(Model.effectiveConfig(config, batteryPresent ? "ac" : "default").lid)
    if (action === "system") return lidPolicy && lidPolicy.docked === "ignore" ? "clamshell" : ""
    if (action === "nothing" || action === "display") return "clamshell"
    return action === "sleep" || action === "hibernate" ? action : ""
  }
  readonly property string dockedLidText: dockedLidAction === "clamshell" ? tr("omapowerplan.lid.docked")
    : (dockedLidAction === "sleep" ? tr("omapowerplan.lid.dockedSleep")
    : (dockedLidAction === "hibernate" ? tr("omapowerplan.lid.dockedHibernate") : ""))

  // ---------- Below the battery rules ----------
  // When UPower acts on its own (omapowerplan.py upower-policy), read on open.
  property var upowerPolicy: null

  readonly property bool lowRuleUsesSaver: {
    var action = Model.batteryRule(config.lowBattery, "low").action
    return action === "saver" || action === "saver-notify"
  }
  // The rules run only while the computer is awake. During a sleep Omapowerplan
  // starts, suspend-then-hibernate covers the battery when Hibernate is on
  // for the battery; a lid close left to the System is logind's plain suspend.
  readonly property bool sleepHibernates: hibernateUsable && Model.effectiveConfig(config, "battery").hibernate !== 0
  // Left to the system, closing the lid on battery is logind's action: a plain
  // suspend (the usual one, also assumed while unread) never hibernates.
  readonly property bool lidLeftToSystem: planRows.indexOf("lid") >= 0
    && Model.normalizedLidAction(Model.effectiveConfig(config, "battery").lid) === "system"
    && (!lidPolicy || ["suspend", "sleep"].indexOf(String(lidPolicy.battery)) >= 0)
  readonly property string sleepCoverText: {
    if (!hibernateUsable) return tr("omapowerplan.rules.sleep.noHibernate")
    if (!sleepHibernates) return tr(lidLeftToSystem ? "omapowerplan.rules.sleep.uncoveredLid" : "omapowerplan.rules.sleep.uncovered")
    return tr(lidLeftToSystem ? "omapowerplan.rules.sleep.coveredLid" : "omapowerplan.rules.sleep.covered")
  }
  readonly property string upowerText: {
    var policy = root.upowerPolicy
    if (!policy) return tr("omapowerplan.rules.upower.none")
    var when = policy.usePercentage
      ? tr("omapowerplan.rules.upower.atPercent").arg(Commons.I18n.formatNumber(Math.round(Number(policy.percentageAction) * 10) / 10) + "%")
      : tr("omapowerplan.rules.upower.withTimeLeft").arg(durationLabel(policy.timeAction))
    var actions = { poweroff: "powerOff", hibernate: "hibernate", hybridsleep: "hybridSleep",
      sleep: "sleep", suspend: "sleep", ignore: "ignore" }
    var name = actions[String(policy.action || "").toLowerCase()] || "unknown"
    return tr("omapowerplan.rules.upower." + name).arg(when)
  }
  // Battery saver already spares the battery: say so under the high rule. The
  // limit in force is the one the charge bar marks.
  readonly property string highRuleNote: PowerModel.highRuleNote(Math.round(root.limitTickFraction * 100),
    root.limitKind === "firmware" && root.activeChargeLimit === "on", root.tr, Commons.I18n.formatNumber)

  // ---------- The lock screen's own display-off ----------
  // How long after locking the lock screen turns the displays off (seconds),
  // or null when it keeps them on or could not be asked. Read on open.
  property var lockBlankSeconds: null

  // When the lock screen has turned the displays off on a source, or 0.
  function displayCap(column) {
    return Model.displayOffCap(Model.effectiveConfig(config, column).lock, lockBlankSeconds)
  }

  // "With the lock (6 min)": when the displays go off. A lock screen that
  // blanks within seconds (Omarchy's own, 5 s) is named by the lock time.
  function lockCapLabel(lockSeconds) {
    var lock = Number(lockSeconds)
    return durationLabel(lockBlankSeconds < 60 ? lock : lock + lockBlankSeconds)
  }

  // Plugged in follows On battery for hibernate unless it turns it off.
  function followsBattery(key, column) {
    return key === "hibernate" && column === "ac" && !Model.overrides(config, "ac", "hibernate")
  }

  function cellValue(key, column) {
    if (key === "profile") return service ? service.profileFor(profileSource(column)) : ""
    if (key === "keyboard") return Model.keyboardChoice(Model.effectiveConfig(config, column).keyboard, keyboardMax)
    if (followsBattery(key, column)) return "default"
    var value = Model.effectiveConfig(config, column)[key]
    // Displays off past the lock screen's own blank changes nothing: say so.
    if (key === "display" && Model.displayFollowsLock(value, displayCap(column))) return "lock"
    return String(value)
  }

  // The quick picker: the profiles power-profiles-daemon offers.
  readonly property var profileChoices: service ? service.availableProfiles : []

  // A temporary override: the plan (the grid's Power profile row) is not
  // changed, and its profile comes back at the next plug or unplug.
  function setActiveProfile(profile) {
    if (service && profile) service.overrideProfile(profile)
  }

  // A middle- or right-click on the icon changes something without opening
  // the panel, so Omarchy's on-screen display says what changed. Through its
  // command: the shell lets only Omarchy's own panels summon the OSD, and
  // turns a plugin's bar.shell.summon("omarchy.osd") down without a word.
  function showOsd(icon, message) {
    Quickshell.execDetached(["omarchy-osd", "-i", icon, "-m", message])
  }

  function cycleProfile() {
    var names = root.profileChoices
    if (!service || names.length === 0) return
    var next = names[(names.indexOf(service.activeProfile) + 1) % names.length]
    if (!service.overrideProfile(next)) return
    showOsd(PowerModel.profileIcon(next), PowerModel.profileOsdMessage(next, service.planProfile,
      batteryPresent ? powerSource : "default", root.tr))
  }

  function cellOptions(key, column) {
    var options = []
    if (key === "profile") {
      var names = service && service.availableProfiles.length > 0
        ? service.availableProfiles : ["power-saver", "balanced", "performance"]
      for (var p = 0; p < names.length; p++)
        options.push({ value: names[p], label: PowerModel.profileLabel(names[p], root.tr) })
      return options
    }
    if (key === "keyboard") return keyboardOptions(column)
    if (key === "hibernate" && column === "ac")
      options.push({ value: "default", label: tr("omapowerplan.likeOnBattery").arg(valueLabel(key, cellValue(key, "battery"))) })
    if (key === "lid") {
      for (var l = 0; l < Model.lidActions.length; l++) {
        var action = Model.lidActions[l]
        if (action === "hibernate" && service && !service.hibernateAvailable && cellValue(key, column) !== action) continue
        options.push({ value: action, label: lidLabel(action, column) })
      }
      return options
    }
    var presets = presetsFor(key, column)
    var current = cellValue(key, column)
    // Displays off offers only the times before the lock screen blanks them,
    // then the lock itself.
    var cap = key === "display" ? displayCap(column) : 0
    if (cap > 0) presets = presets.filter(function(value) { return value > 0 && value < cap })
    var seen = current === "lock"
    for (var i = 0; i < presets.length; i++) {
      options.push({ value: String(presets[i]), label: valueLabel(key, presets[i]) })
      if (String(presets[i]) === current) seen = true
    }
    // A time not in the list (set earlier, from the command line or Sandman)
    // stays selectable alongside the presets.
    if (!seen && current !== "default")
      options.push({ value: current, label: valueLabel(key, current === Model.hibernateLowBattery ? current : Number(current)) })
    if (cap > 0)
      options.push({ value: "lock", label: tr("omapowerplan.display.withLock").arg(lockCapLabel(Model.effectiveConfig(config, column).lock)) })
    if (key !== "hibernate" || column !== "ac" && service && service.suspendThenHibernateAvailable)
      options.push({ value: "custom", label: tr("omapowerplan.custom") })
    return options
  }

  // A typed time, in seconds, or -1 when it cannot be used in this cell:
  // unreadable, or a Displays off the lock screen would beat anyway.
  function entrySeconds(key, column, text) {
    var seconds = Model.parseTimeEntry(text)
    if (seconds < 0) return -1
    var cap = key === "display" ? displayCap(column) : 0
    return cap > 0 && seconds >= cap ? -1 : seconds
  }

  function applyEntry(key, column, text) {
    var seconds = entrySeconds(key, column, text)
    if (!service || seconds < 0) return false
    if (key === "hibernate") service.setHibernate(seconds, column)
    else service.setTimeout(key, seconds, column)
    endEntry()
    return true
  }

  function endEntry() {
    if (root.editCell === "") return
    root.editCell = ""
    if (root.opened && root.openPopups === 0 && panel.loadedContent) panel.loadedContent.forceActiveFocus()
  }

  function applyCell(key, column, value) {
    if (!service) return
    if (value === "custom") {
      // The cell turns into a text field (see the grid).
      root.editCell = key + ":" + column
      return
    }
    if (value === "lock") {
      // Leave it to the lock screen: Omapowerplan's own timer goes Off.
      if (cellValue(key, column) !== "lock") service.setTimeout(key, 0, column)
      return
    }
    if (key === "profile") service.setPowerProfile(profileSource(column), value)
    else if (key === "keyboard") service.setKeyboard(value, column)
    else if (value === "default") service.inherit(key, column)
    else if (key === "lid") service.setLid(value, column)
    else if (key === "hibernate") service.setHibernate(value, column)
    else service.setTimeout(key, Number(value), column)
  }


  function ruleOptions(kind, part) {
    var options = []
    if (part === "level") {
      var levels = Model.batteryLevelPresets[kind]
      var current = config[kind + "Battery"].level
      if (levels.indexOf(current) < 0) levels = levels.concat([current]).sort(function(a, b) { return a - b })
      for (var i = 0; i < levels.length; i++)
        options.push({ value: String(levels[i]), label: Commons.I18n.formatNumber(levels[i]) + "%" })
      return options
    }
    var actions = Model.batteryActions[kind]
    for (var a = 0; a < actions.length; a++) {
      if (actions[a] === "hibernate" && service && !service.hibernateAvailable && ruleValue(kind, part) !== "hibernate") continue
      options.push({ value: actions[a], label: batteryActionLabel(actions[a]) })
    }
    return options
  }

  function ruleValue(kind, part) {
    var rule = config[kind + "Battery"]
    return part === "level" ? String(rule.level) : rule.action
  }

  function applyRule(kind, part, value) {
    if (!service) return
    if (part === "level") service.setBatteryRule(kind, Number(value), "")
    else service.setBatteryRule(kind, -1, value)
  }

  // ---------- Folded sections: the line each shows under its title ----------
  readonly property string historySummary: tr("omapowerplan.history.summary")
    .arg(usageDuration(usage.screen))
    .arg(Commons.I18n.formatNumber(Math.round(usage.used)) + "%")
  // What applies right now, on the current power source.
  readonly property string planSummary: {
    if (!service) return ""
    var e = service.effective
    var parts = [
      PowerModel.profileLabel(service.activeProfile, root.tr),
      rowLabel("lock") + " " + durationLabel(e.lock),
      rowLabel("sleep") + " " + durationLabel(e.sleep)
    ]
    return tr("omapowerplan.plan.now." + (batteryPresent ? powerSource : "default")).arg(parts.join(" · "))
  }
  // A problem stays in sight on a folded section's header.
  readonly property string planError: service ? (service.lastError || service.profileError) : ""
  readonly property string planWarning: planError !== "" ? planError : sleepConfigNote
  // A high rule that does nothing is left out: "80%: Do nothing" beside the
  // low levels would read as one of them.
  readonly property string lowSummary: ruleKinds.filter(function(kind) {
    return kind !== "high" || ruleValue(kind, "action") !== "nothing"
  }).map(function(kind) {
    return tr("omapowerplan.rules.summaryItem")
      .arg(Commons.I18n.formatNumber(Number(ruleValue(kind, "level"))) + "%")
      .arg(batteryActionLabel(ruleValue(kind, "action")))
  }).join(" · ")
  readonly property string lowWarning: sleepHibernates ? "" : tr("omapowerplan.rules.unwatchedSleep")
  readonly property string saverSummary: {
    var end = 0, start = 0
    if (limitKind === "threshold") {
      end = Math.round(chargeLimitFraction * 100)
      start = PowerModel.chargeLimitStart(displayBatteryInfo)
    } else if (limitKind === "kernel") {
      end = firmwareLimitEnd
      start = Number(kernelLimit.start) || 0
    } else if (chargeActual) {
      end = Number(chargeActual.end) || 0
      start = Number(chargeActual.start) || 0
    }
    return PowerModel.saverSummary(limitKind, activeChargeLimit, end, start, root.tr, Commons.I18n.formatNumber)
  }
  // An unapplied pick, a limit the laptop forgot, or a failure stays in sight.
  readonly property string saverWarning: chargeLimitError !== "" ? chargeLimitError
    : (chargePending || chargeNoteTone !== "" ? chargeNote : "")
  readonly property bool saverUrgent: chargeLimitError !== "" || (!chargePending && chargeNoteTone === "urgent")

  // ---------- Keyboard cursor ----------
  function navRows() {
    var rows = []
    if (profileChoices.length > 0) rows.push({ id: "profile", count: profileChoices.length })
    // Folded: its header, then the pin. Pinned: the button that unpins it.
    if (batteryPresent) rows.push({ id: "history", count: historyPinned ? 1 : 2 })
    if (batteryPresent && saverFoldable) rows.push({ id: "section:saver", count: 1 })
    if (saverOpen && limitSwitchShown) rows.push({ id: "limit", count: 1 })
    if (saverOpen && batteryPresent && showTopUpButton) rows.push({ id: "topup", count: 1 })
    if (saverOpen && chargeEditorShown) {
      rows.push({ id: "charge:end", count: 1 })
      if (chargeStartShown) rows.push({ id: "charge:start", count: 1 })
      if (chargeApplyShown) rows.push({ id: "charge:apply", count: 1 })
    }
    if (batteryPresent) rows.push({ id: "section:plan", count: 1 })
    if (planOpen) {
      for (var i = 0; i < planRows.length; i++) {
        if (planRows[i] === "hibernate" && hibernateNote !== "") {
          if (hibernateCanSetUp) rows.push({ id: "plan:hibernate", count: 1 })
          continue
        }
        rows.push({ id: "plan:" + planRows[i], count: columns.length })
      }
      if (sleepConfigNote !== "" && sleepConfigFixable) rows.push({ id: "sleepConfig", count: 1 })
      if (hibernateTestShown) rows.push({ id: "plan:hibernateTest", count: 1 })
    }
    if (batteryPresent) rows.push({ id: "section:low", count: 1 })
    if (lowOpen) for (var k = 0; k < ruleKinds.length; k++) rows.push({ id: "rule:" + ruleKinds[k], count: 2 })
    return rows
  }

  function moveCursor(dx, dy) {
    var rows = navRows()
    if (rows.length === 0) return
    var index = -1
    for (var i = 0; i < rows.length; i++) if (rows[i].id === focusRow) index = i
    if (index < 0) {
      focusRow = rows[0].id
      // Land on the profile in use, as Omarchy's picker does.
      focusCol = focusRow === "profile" && service ? Math.max(0, profileChoices.indexOf(service.activeProfile)) : 0
      return
    }
    if (dy !== 0) index = Math.max(0, Math.min(rows.length - 1, index + (dy > 0 ? 1 : -1)))
    focusRow = rows[index].id
    focusCol = Math.max(0, Math.min(rows[index].count - 1, focusCol + dx))
  }

  function activateCursor() {
    if (focusRow === "profile") { setActiveProfile(profileChoices[focusCol]); return }
    if (focusRow === "limit") { toggleChargeLimit(); return }
    if (focusRow === "topup") { toggleTopUpOnce(); return }
    if (focusRow === "charge:apply") { applyCharge(); return }
    if (focusRow === "history") {
      if (historyPinned) setHistoryPinned(false)
      else if (focusCol === 1) setHistoryPinned(true)
      else toggleSection("history")
      return
    }
    if (focusRow === "section:saver") { toggleSection("saver"); return }
    if (focusRow === "section:plan") { toggleSection("plan"); return }
    if (focusRow === "section:low") { toggleSection("low"); return }
    if (focusRow === "plan:hibernate" && hibernateCanSetUp) { service.setUpHibernation(); return }
    if (focusRow === "sleepConfig") { service.applySleepConfig(); return }
    if (focusRow === "plan:hibernateTest") { askHibernateTest(); return }
    var dropdown = root.dropdowns[focusRow + ":" + focusCol]
    if (dropdown) dropdown.open()
  }

  function hasCursor(row, col) {
    return root.cursorActive && root.focusRow === row && root.focusCol === col
  }

  function registerDropdown(id, item) {
    var next = Object.assign({}, root.dropdowns)
    if (item) next[id] = item
    else delete next[id]
    root.dropdowns = next
  }

  function popupChanged(isOpen) {
    root.openPopups = Math.max(0, root.openPopups + (isOpen ? 1 : -1))
    // Another dropdown opening ends a typed time; a closing one hands the
    // keys back to the panel, unless "Custom…" just opened a text field.
    if (isOpen) endEntry()
    else if (root.editCell === "" && root.opened && panel.loadedContent) panel.loadedContent.forceActiveFocus()
  }

  // ---------- Battery state (from Omarchy's power panel) ----------
  readonly property bool fullyCharged: {
    var device = UPower.displayDevice
    return device && device.isPresent && device.state === UPowerDeviceState.FullyCharged && !root.chargeThresholdActive
  }
  // Omapowerplan's power source, which also catches a charger UPower missed.
  readonly property bool discharging: {
    var device = UPower.displayDevice
    if (!device || !device.isPresent) return false
    return service ? service.onBattery : UPower.onBattery
  }
  // False from the moment external power arrives until the battery has had
  // time to report a charge rate measured with it. Some batteries refresh
  // the rate only every half minute, and until then it reads 0 W.
  property bool chargeRateFresh: true
  onDischargingChanged: {
    chargeRateFresh = discharging
    if (discharging) chargeRateSettle.stop()
    else chargeRateSettle.restart()
    settleBarWatts()
  }
  Timer {
    id: chargeRateSettle
    interval: 90000
    onTriggered: root.chargeRateFresh = true
  }
  readonly property bool chargeThresholdActive: {
    var device = UPower.displayDevice
    return PowerModel.chargeThresholdActive(device, root.discharging, upowerStates(), root.chargeRateFresh, root.activeChargeLimit)
  }
  readonly property bool batteryFull: fullyCharged || (!root.discharging && batteryFraction >= 1)
  readonly property bool batteryFlowIdle: batteryFull || chargeThresholdActive
  readonly property real batteryFraction: PowerModel.batteryFraction(UPower.displayDevice)
  // Charging toward a limit only the kernel shows: Omarchy's time counts to
  // 100%, so count to the limit here, as Omarchy does for limits it can read.
  readonly property bool chargingToKernelLimit: root.limitKind === "kernel" && root.charging
    && root.batteryFraction * 100 < root.firmwareLimitEnd
  readonly property string timeToKernelLimit: {
    if (!root.chargingToKernelLimit) return ""
    var d = UPower.displayDevice
    var rate = Math.abs(Number(d.changeRate || 0))
    var left = Number(d.energyCapacity || 0) * root.firmwareLimitEnd / 100 - Number(d.energy || 0)
    if (!(rate > 0.2) || !(left > 0)) return ""
    var minutes = Math.max(1, Math.round(left / rate * 60))
    var hours = Math.floor(minutes / 60)
    if (hours === 0) return root.tr("power.durationMinutes").arg(Commons.I18n.formatNumber(minutes))
    if (minutes % 60 === 0) return root.tr("power.durationHours").arg(Commons.I18n.formatNumber(hours))
    return root.tr("power.durationHoursMinutes").arg(Commons.I18n.formatNumber(hours)).arg(Commons.I18n.formatNumber(minutes % 60))
  }
  readonly property bool charging: {
    var d = UPower.displayDevice
    return d && d.isPresent && !root.discharging && !root.batteryFlowIdle
  }
  readonly property color batteryFillColor: root.bar ? root.bar.foreground : Commons.Color.foreground

  // ---------- The power draw beside the bar icon ----------
  // On battery, the battery's discharge rate is what the whole computer
  // draws. Plugged in, its rate is the charge going in, not what the computer
  // uses, so the bar shows no watts then. The rate is UPower's, which it
  // updates as it reads the battery, so nothing has to run for it.
  readonly property real batteryRate: {
    var d = UPower.displayDevice
    return d && d.isPresent ? Math.abs(Number(d.changeRate || 0)) : 0
  }
  // The whole watts on the bar, 0 for none (PowerModel.steadyWatts).
  property real barWatts: 0
  // Just after unplugging, UPower's rate is still the charge going in, or
  // 0 W, until the battery measures the draw: even the reading UPower takes
  // as the charger goes can date from before. So the watts wait until the
  // rate moves after the first 5 seconds, or 90 seconds at most, as
  // chargeRateFresh waits after plugging in. When the wait began, or 0.
  property real unpluggedAt: 0

  function settleBarWatts() {
    root.unpluggedAt = root.discharging ? Date.now() : 0
    if (root.discharging) barWattsSettle.restart()
    else barWattsSettle.stop()
    updateBarWatts()
  }

  function updateBarWatts() {
    root.barWatts = root.discharging && root.unpluggedAt === 0 ? PowerModel.steadyWatts(root.barWatts, root.batteryRate) : 0
  }

  onBatteryRateChanged: {
    if (root.unpluggedAt > 0 && Date.now() - root.unpluggedAt >= 5000) {
      root.unpluggedAt = 0
      barWattsSettle.stop()
    }
    updateBarWatts()
  }
  Component.onCompleted: updateBarWatts()

  Timer {
    id: barWattsSettle
    interval: 90000
    onTriggered: {
      root.unpluggedAt = 0
      root.updateBarWatts()
    }
  }

  // Phrases shown in the hero status line, rotated while current flows.
  readonly property var chargingPhrases: [1, 2, 3, 4, 5, 6, 7, 8, 9].map(function(n) { return root.tr("power.chargingPhrase" + n) })
  readonly property var onBatteryPhrases: [1, 2, 3, 4, 5, 6, 7, 8, 9].map(function(n) { return root.tr("power.dischargingPhrase" + n) })
  property int phraseIndex: 0
  readonly property var activePhrases: {
    if (fullyCharged) return []
    if (charging) return chargingPhrases
    if (discharging) return onBatteryPhrases
    return []
  }
  readonly property bool rotatingPhrases: activePhrases.length > 0

  function reading(raw) {
    return PowerModel.localizeReading(raw, Commons.I18n.formatNumber)
  }

  readonly property string heroStatusText: {
    if (chargeThresholdActive && batteryInfo.threshold)
      return tr("power.holdingAt").arg(root.reading(batteryInfo.threshold))
    if (chargeThresholdActive && limitKind === "kernel")
      return tr("power.holdingAt").arg(Commons.I18n.formatNumber(firmwareLimitEnd) + "%")
    if (fullyCharged) return tr("power.fullyCharged")
    if (rotatingPhrases) return activePhrases[phraseIndex % activePhrases.length]
    return modeLabel()
  }

  // The battery history chart, from the hourly tallies Omarchy's battery
  // service saves. Third-party widgets cannot reach that service, so this
  // reads its file; the hour in progress shows once Omarchy saves it.
  property var usage: PowerModel.usageChart(null, 0)
  FileView {
    id: usageFile
    path: Quickshell.env("HOME") + "/.local/state/omarchy/battery/usage.json"
    printErrors: false
    onLoaded: root.updateUsage()
  }

  function updateUsage() {
    var tallies = null
    try { tallies = JSON.parse(usageFile.text() || "{}") } catch (error) { tallies = null }
    root.usage = PowerModel.usageChart(tallies, Math.floor(Date.now() / 1000))
  }

  function usageDuration(seconds) {
    var minutes = Math.round(seconds / 60)
    var h = Commons.I18n.formatNumber(Math.floor(minutes / 60))
    var m = Commons.I18n.formatNumber(minutes % 60)
    if (minutes < 60) return tr("power.durationMinutes").arg(m)
    if (minutes % 60 === 0) return tr("power.durationHours").arg(h)
    return tr("power.durationHoursMinutes").arg(h).arg(m)
  }

  function usageTime(seconds) {
    return Qt.locale(Commons.I18n.formatLocale).toString(new Date(seconds * 1000), "HH:mm")
  }

  property bool batteryRefreshPending: false

  function refreshBatteryInfo() {
    if (!batteryPresent) return
    if (batteryProc.running) {
      batteryRefreshPending = true
      return
    }
    batteryRefreshPending = false
    batteryProc.running = true
    if (!kernelLimitProc.running) kernelLimitProc.running = true
  }

  function refresh() {
    if (!batteryPresent) return
    refreshBatteryInfo()
    usageFile.reload()
  }

  function updateBatteryInfo(raw) {
    var next = PowerModel.parseKeyValue(raw)
    // Keep last known good data if a refresh briefly returns nothing — happens
    // around AC plug/unplug events. Avoids the section collapsing mid-transition.
    if (Object.keys(next).length === 0) return
    batteryInfo = next
    if (!limitProc.running && next.limit_state) activeChargeLimit = next.limit_state
  }

  function setChargeLimit(mode) {
    if (!mode || limitProc.running || !chargeLimitSupported) return
    chargeLimitError = ""
    activeChargeLimit = mode
    if (mode === "off" && focusRow === "topup") focusRow = "limit"
    limitProc.command = TimeLimit.limited("change", ["omarchy-battery-limit", mode])
    limitProc.running = true
  }

  function toggleChargeLimit() { setChargeLimit(chargeLimitEnabled ? "off" : "on") }
  function toggleTopUpOnce() { setChargeLimit(toppingUpOnce ? "on" : "once") }

  function cycleBarLabel() {
    var next = PowerModel.nextBarLabel(root.barLabel)
    saveSettings(PowerModel.barLabelSettings(next))
    showOsd(root.batteryIcon(), PowerModel.barLabelOsdMessage(next, root.discharging, root.tr))
  }

  onOpenedChanged: {
    if (!opened) {
      root.editCell = ""
      root.hibernateTestAsking = false
      return
    }
    chargeLimitError = ""
    chargeDraft = null
    refresh()
    if (!lockStatusProc.running) lockStatusProc.running = true
    if (batteryPresent && !upowerPolicyProc.running) upowerPolicyProc.running = true
    if (planRows.indexOf("lid") >= 0 && !lidPolicyProc.running) lidPolicyProc.running = true
    if (!keyboardLightProc.running) keyboardLightProc.running = true
    cursorActive = false
    focusRow = ""
    focusCol = 0
    if (service) service.refresh()
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  // The output of a one-off command is read once it has exited (the stream
  // ends first): a run stopped at its time limit leaves the last values as
  // they were, and whatever it printed is not read. The next refresh asks again.
  Process {
    id: kernelLimitProc
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "charge-limit"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("panel.kernelLimitProc", kernelLimitProc, exitCode, exitStatus)) return
      try { root.kernelLimit = JSON.parse(String(kernelLimitProc.stdout.text)) || {} } catch (error) { root.kernelLimit = {} }
    }
  }

  Process {
    id: lidPolicyProc
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "lid-policy"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("panel.lidPolicyProc", lidPolicyProc, exitCode, exitStatus)) return
      try { root.lidPolicy = JSON.parse(String(lidPolicyProc.stdout.text)) || null } catch (error) { root.lidPolicy = null }
    }
  }

  // Read at start too, so the row is there the first time the plan opens.
  Process {
    id: keyboardLightProc
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "keyboard-light"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("panel.keyboardLightProc", keyboardLightProc, exitCode, exitStatus)) return
      try { root.keyboardLight = JSON.parse(String(keyboardLightProc.stdout.text)) || null } catch (error) { root.keyboardLight = null }
    }
    Component.onCompleted: running = true
  }

  Process {
    id: upowerPolicyProc
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "upower-policy"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("panel.upowerPolicyProc", upowerPolicyProc, exitCode, exitStatus)) return
      try { root.upowerPolicy = JSON.parse(String(upowerPolicyProc.stdout.text)) || null } catch (error) { root.upowerPolicy = null }
    }
  }

  // The lock screen's own display-off delay (see displayCap).
  Process {
    id: lockStatusProc
    command: TimeLimit.limited("omarchy", ["omarchy-shell", "lock", "status"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("panel.lockStatusProc", lockStatusProc, exitCode, exitStatus)) return
      root.lockBlankSeconds = Model.lockBlankSeconds(lockStatusProc.stdout.text)
    }
  }

  Process {
    id: batteryProc
    command: TimeLimit.limited("omarchy", ["omarchy-battery-status", "--shell"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (!OmapowerplanBridge.Bridge.timedOut("panel.batteryProc", batteryProc, exitCode, exitStatus))
        root.updateBatteryInfo(batteryProc.stdout.text)
      if (root.batteryRefreshPending) Qt.callLater(root.refreshBatteryInfo)
    }
  }

  Process {
    id: limitProc
    onExited: function(exitCode, exitStatus) {
      OmapowerplanBridge.Bridge.timedOut("panel.limitProc", limitProc, exitCode, exitStatus)
      root.chargeLimitError = exitCode !== 0 ? root.tr("power.chargeLimitFailed") : ""
      root.refreshBatteryInfo()
    }
  }

  Timer { interval: 5000; running: root.opened && root.batteryPresent; repeat: true; onTriggered: root.refresh() }

  // Another power profile changes the draw at once, but the battery reports
  // it only every few seconds (about every 8 on a ThinkPad P14s). Read it
  // every second for a while, so time left and the rate follow as soon as
  // the battery has the new value, not up to 5 s later.
  property int quickReads: 0
  Connections {
    target: root.service
    ignoreUnknownSignals: true
    function onActiveProfileChanged() { root.quickReads = 20 }
  }
  Timer {
    interval: 1000
    running: root.opened && root.batteryPresent && root.quickReads > 0
    repeat: true
    onTriggered: {
      root.quickReads--
      root.refreshBatteryInfo()
    }
  }

  // Rotate the status phrase while the panel is open and current flows. The
  // text swap is wrapped in a fade so the changeover reads as one motion.
  Timer {
    interval: 2800
    running: root.opened && root.rotatingPhrases
    repeat: true
    onTriggered: phraseSwap.restart()
  }

  SequentialAnimation {
    id: phraseSwap
    PropertyAnimation {
      target: panel.loadedContent ? panel.loadedContent.heroStatus : null; property: "opacity"
      to: 0.0; duration: Style.duration(150); easing.type: Easing.OutCubic
    }
    ScriptAction {
      script: {
        var n = root.activePhrases.length
        if (n > 0) root.phraseIndex = (root.phraseIndex + 1) % n
      }
    }
    PropertyAnimation {
      target: panel.loadedContent ? panel.loadedContent.heroStatus : null; property: "opacity"
      to: 1.0; duration: Style.duration(200); easing.type: Easing.OutCubic
    }
  }

  onRotatingPhrasesChanged: {
    if (!root.rotatingPhrases) {
      phraseSwap.stop()
      if (panel.loadedContent) panel.loadedContent.heroStatus.opacity = 1.0
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.batteryIcon()
    labelText: root.batteryPresent && !vertical
      ? PowerModel.barLabelText(root.barLabel,
          Commons.I18n.formatNumber(Math.round(root.batteryFraction * 100)) + "%",
          PowerModel.powerDrawText(root.barWatts, Commons.I18n.formatNumber))
      : ""
    tooltipText: ""
    onPressed: function(b) {
      if (b === Qt.RightButton && root.batteryPresent) root.cycleBarLabel()
      else if (b === Qt.MiddleButton) root.cycleProfile()
      else root.toggle()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(root.batteryPresent ? 540 : 420))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias heroStatus: heroStatus
      anchors.fill: parent
      implicitHeight: column.implicitHeight
      blocked: root.openPopups > 0 || root.editCell !== "" || root.hibernateTestAsking
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; root.moveCursor(0, 0); return }
        root.moveCursor(dx, dy)
      }
      onActivateRequested: if (root.cursorActive) root.activateCursor()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      // Hibernating is the one thing in the panel that cannot wait: ask first.
      ConfirmDialog {
        anchors.fill: parent
        z: 20
        opened: root.hibernateTestAsking
        message: root.tr("omapowerplan.hibernate.testAsk")
        confirmText: root.tr("omapowerplan.hibernate.testGo")
        fontFamily: root.bar.fontFamily
        onOpenedChanged: {
          // Return confirms, as in Omarchy's other confirmations.
          selectedIndex = 1
          if (opened) forceActiveFocus()
          else if (root.opened && panel.loadedContent) panel.loadedContent.forceActiveFocus()
        }
        Keys.onPressed: function(event) {
          handleKey(event)
          event.accepted = true
        }
        onCanceled: root.answerHibernateTest(false)
        onConfirmed: root.answerHibernateTest(true)
      }

      Flickable {
        id: flick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: contentHeight > height
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height

        Column {
          id: column
          width: flick.width
          spacing: Style.space(14)

          // ---------- Hero: battery icon · title/status · percentage ----------
          Item {
            visible: root.batteryPresent
            width: parent.width
            implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, heroPercent.implicitHeight)

            Text {
              id: heroIcon
              textFormat: Text.PlainText
              text: root.batteryIcon()
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.display
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
            }

            Column {
              id: heroLabels
              anchors.left: heroIcon.right
              anchors.leftMargin: Style.heroTitleInset(heroIcon.width)
              anchors.right: heroPercent.left
              anchors.rightMargin: Style.space(10)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                text: root.tr("power.battery")
                textFormat: Text.PlainText
                color: root.bar.foreground
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.title
                font.bold: true
                elide: Text.ElideRight
                width: parent.width
              }

              Text {
                id: heroStatus
                textFormat: Text.PlainText
                text: root.heroStatusText.toUpperCase()
                color: Qt.darker(root.bar.foreground, 1.4)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                font.letterSpacing: 1.2
                elide: Text.ElideRight
                width: parent.width
              }
            }

            Text {
              id: heroPercent
              textFormat: Text.PlainText
              text: root.reading(root.batteryInfo.percentage)
                || (root.batteryPresent ? Commons.I18n.formatNumber(Math.round(root.batteryFraction * 100)) + "%" : "—")
              color: root.bar.foreground
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.displayLarge
              font.bold: true
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          // ---------- Battery progress bar (+ optional charge limit tick) ----------
          Item {
            visible: root.batteryPresent
            width: parent.width
            implicitHeight: Style.space(12)

            Rectangle {
              id: barTrack
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              height: Style.space(8)
              radius: height / 2
              color: Qt.rgba(root.bar.foreground.r, root.bar.foreground.g, root.bar.foreground.b, 0.12)
            }

            Rectangle {
              anchors.left: barTrack.left
              anchors.verticalCenter: barTrack.verticalCenter
              height: barTrack.height
              radius: barTrack.radius
              color: root.batteryFillColor
              width: Math.max(barTrack.height, barTrack.width * root.batteryFraction)

              Behavior on width { NumberAnimation { duration: Style.duration(320); easing.type: Easing.OutCubic } }

              // Subtle pulse while charging — energy flowing in.
              SequentialAnimation on opacity {
                running: root.charging && !root.fullyCharged && root.opened && !Style.reduceMotion
                loops: Animation.Infinite
                alwaysRunToEnd: true
                NumberAnimation { from: 1.0; to: 0.55; duration: Style.duration(950); easing.type: Easing.InOutSine }
                NumberAnimation { from: 0.55; to: 1.0; duration: Style.duration(950); easing.type: Easing.InOutSine }
              }
            }

            Rectangle {
              visible: opacity > 0
              width: Math.max(2, Style.space(2))
              height: barTrack.height + Style.space(4)
              radius: 1
              x: Math.round(barTrack.width * (LayoutMirroring.enabled ? 1 - root.limitTickFraction : root.limitTickFraction)) - width / 2
              anchors.verticalCenter: barTrack.verticalCenter
              color: root.bar.foreground
              opacity: root.limitTickFraction > 0 ? 0.65 : 0
            }
          }

          // ---------- Stats (+ optional shallow-sleep warning) ----------
          Column {
            visible: root.batteryPresent && root.batteryInfo.percentage !== undefined
            width: parent.width
            spacing: Style.space(8)

            Row {
              width: parent.width
              spacing: Style.space(20)

              Column {
                width: (parent.width - parent.spacing) / 2
                spacing: Style.spacing.labelGap
                InfoPair { label: root.tr("power.batterySize"); value: root.reading(root.batteryInfo.size) }
                InfoPair {
                  visible: !!root.batteryInfo.health
                  label: root.tr("power.batteryHealth")
                  value: root.reading(root.batteryInfo.health)
                }
                InfoPair {
                  // Only a real count: many batteries report 0, -1 or none.
                  readonly property int cycles: PowerModel.chargeCycles(root.batteryInfo)
                  visible: cycles > 0
                  label: root.tr("omapowerplan.chargeCycles")
                  value: Commons.I18n.formatNumber(cycles)
                }
              }

              Column {
                width: (parent.width - parent.spacing) / 2
                spacing: Style.spacing.labelGap
                InfoPair {
                  label: root.chargeThresholdActive ? root.tr("power.chargeLimit")
                    : (root.discharging ? root.tr("power.timeLeft")
                    : (root.chargingToKernelLimit ? root.tr("omapowerplan.timeTo").arg(Commons.I18n.formatNumber(root.firmwareLimitEnd) + "%") : root.tr("power.timeToFull")))
                  value: root.chargeThresholdActive ? (root.reading(root.batteryInfo.threshold) || (root.showFirmwareLimit ? Commons.I18n.formatNumber(root.firmwareLimitEnd) + "%" : "-"))
                    : (root.batteryFlowIdle ? "-" : (root.chargingToKernelLimit ? (root.timeToKernelLimit || "—") : (root.batteryInfo.time || "—")))
                }
                InfoPair {
                  label: root.chargeThresholdActive ? root.tr("power.batteryState") : (root.discharging ? root.tr("power.discharging") : root.tr("power.charging"))
                  value: root.chargeThresholdActive ? root.tr("power.holding") : (root.batteryFull ? "-" : root.reading(root.batteryInfo.rate))
                }
                Item {
                  visible: root.sleepShort !== ""
                  width: parent.width
                  implicitHeight: sleepPair.implicitHeight

                  InfoPair {
                    id: sleepPair
                    label: root.tr("power.lastSleep")
                    value: root.sleepShort
                    valueColor: root.sleepLowS0ix ? Commons.Color.warning : root.bar.foreground
                  }

                  MouseArea {
                    id: sleepMouse
                    anchors.fill: parent
                    hoverEnabled: true
                  }

                  PanelToolTip {
                    visible: root.sleepTooltip !== "" && sleepMouse.containsMouse
                    text: root.sleepTooltip
                    fontFamily: root.bar.fontFamily
                  }
                }
              }
            }

            Row {
              visible: root.sleepLowS0ix
              width: parent.width
              spacing: Style.space(6)

              Text {
                id: s0ixWarnIcon
                text: "󰀦"
                textFormat: Text.PlainText
                color: Commons.Color.warning
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                anchors.verticalCenter: parent.verticalCenter
              }

              Text {
                text: root.tr("power.shallowSleep").arg(root.reading(root.batteryInfo.sleep_s0ix))
                textFormat: Text.PlainText
                color: Commons.Color.warning
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
                width: parent.width - s0ixWarnIcon.implicitWidth - parent.spacing
                anchors.verticalCenter: parent.verticalCenter
              }
            }
          }

          // ---------- Power profile (Omarchy's picker, from its power panel) ----------
          // No heading: the three buttons say what they are.
          Column {
            visible: root.profileChoices.length > 0
            width: parent.width
            spacing: Style.space(10)

            Row {
              id: profileRow
              width: parent.width
              spacing: Style.space(6)

              readonly property real cellWidth: root.profileChoices.length > 0
                ? (width - spacing * (root.profileChoices.length - 1)) / root.profileChoices.length
                : 0

              Repeater {
                model: root.profileChoices
                Button {
                  required property var modelData
                  required property int index
                  width: profileRow.cellWidth
                  iconText: PowerModel.profileIcon(String(modelData))
                  iconSize: Style.font.title
                  text: PowerModel.profileLabel(modelData, root.tr)
                  fontSize: Style.font.bodySmall
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  horizontalPadding: Style.spacing.controlPaddingX
                  verticalPadding: Style.spacing.controlPaddingY + Style.space(2)
                  bordered: true
                  active: !!root.service && root.service.activeProfile === modelData
                  hasCursor: root.hasCursor("profile", index)
                  onClicked: root.setActiveProfile(modelData)
                  onHovered: function(h) {
                    if (h) {
                      root.cursorActive = true
                      root.focusRow = "profile"
                      root.focusCol = index
                    }
                  }
                }
              }
            }

            InfoLabel {
              visible: !!root.service && root.service.profileOverridden
              width: parent.width
              wrapMode: Text.WordWrap
              // Changed for now: say what the plan uses here, and when it is back.
              text: root.service
                ? root.tr("omapowerplan.profile.temporary." + (root.batteryPresent ? root.powerSource : "default"))
                  .arg(PowerModel.profileLabel(root.service.planProfile, root.tr))
                : ""
            }
          }

          // ---------- Last 24 hours: level, external power, screen-on time ----------
          PanelSeparator {
            visible: root.batteryPresent
            foreground: root.bar.foreground
          }

          Column {
            id: usageSection
            visible: root.batteryPresent
            width: parent.width
            spacing: Style.space(10)

            readonly property int hoveredIndex: chartMouse.containsMouse
              ? Math.max(0, Math.min(23, Math.floor(chartMouse.mouseX / usageChart.slot))) : -1
            readonly property var hovered: hoveredIndex >= 0 ? root.usage.columns[hoveredIndex] : null

            // Pinned: the title, and the button that puts it back with the others.
            Item {
              visible: root.historyPinned
              width: parent.width
              implicitHeight: Math.max(pinnedTitle.implicitHeight, unpinButton.implicitHeight)

              PanelSectionHeader {
                id: pinnedTitle
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: root.tr("power.batteryHistory")
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
              }

              Button {
                id: unpinButton
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\u{F0403}"
                iconSize: Style.font.bodySmall
                text: root.tr("omapowerplan.history.pinned")
                tooltipText: root.tr("omapowerplan.history.unpinHint")
                fontSize: Style.font.bodySmall
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                bordered: true
                active: true
                hasCursor: root.hasCursor("history", 0)
                onHovered: function(h) {
                  if (!h) return
                  root.cursorActive = true
                  root.focusRow = "history"
                  root.focusCol = 0
                }
                onClicked: root.setHistoryPinned(false)
              }
            }

            // Folded: a header that opens it (a small chart while closed), and the pin.
            Item {
              visible: !root.historyPinned
              width: parent.width
              implicitHeight: Math.max(historyFold.implicitHeight, pinButton.implicitHeight)

              FoldHeader {
                id: historyFold
                anchors.left: parent.left
                anchors.right: pinButton.left
                anchors.rightMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                title: root.tr("power.batteryHistory")
                summary: root.historySummary
                open: root.openSection === "history"
                hasCursor: root.hasCursor("history", 0)
                onToggled: root.toggleSection("history")
                onHovered: {
                  root.cursorActive = true
                  root.focusRow = "history"
                  root.focusCol = 0
                }

                Row {
                  visible: !historyFold.open
                  height: Style.space(16)
                  spacing: 1
                  anchors.verticalCenter: parent.verticalCenter

                  Repeater {
                    model: root.usage.columns

                    Rectangle {
                      required property var modelData
                      width: Style.space(3)
                      height: modelData.level >= 0 ? Math.max(1, Math.round(Style.space(16) * modelData.level / 100)) : 1
                      y: parent.height - height
                      radius: 1
                      color: root.bar.foreground
                      opacity: modelData.level < 0 ? 0.15 : (modelData.measured ? 0.9 : 0.3)
                    }
                  }
                }
              }

              Button {
                id: pinButton
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                iconText: "\u{F0931}"
                iconSize: Style.font.bodySmall
                text: root.tr("omapowerplan.history.pin")
                tooltipText: root.tr("omapowerplan.history.pinHint")
                fontSize: Style.font.bodySmall
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                bordered: true
                hasCursor: root.hasCursor("history", 1)
                onHovered: function(h) {
                  if (!h) return
                  root.cursorActive = true
                  root.focusRow = "history"
                  root.focusCol = 1
                }
                onClicked: root.setHistoryPinned(true)
              }
            }

            // One column per hour, oldest first in every language: the level as
            // a bar (dimmed where it is only the line between two readings) over
            // a strip for the part of the hour on external power.
            Item {
              id: usageChart
              visible: root.historyOpen
              width: parent.width
              implicitHeight: levelHeight + Style.space(3) + stripHeight

              readonly property real slot: width / 24
              readonly property int levelHeight: Style.space(36)
              readonly property int stripHeight: Style.space(3)

              Repeater {
                model: root.usage.columns

                Item {
                  id: hourColumn
                  required property var modelData
                  required property int index

                  x: Math.round(index * usageChart.slot)
                  width: Math.round((index + 1) * usageChart.slot) - x - 1
                  height: usageChart.implicitHeight

                  Rectangle {
                    visible: usageSection.hoveredIndex === hourColumn.index
                    x: -1
                    y: -Style.space(2)
                    width: parent.width + 2
                    height: parent.height + Style.space(4)
                    radius: Style.space(2)
                    color: Qt.rgba(root.bar.foreground.r, root.bar.foreground.g, root.bar.foreground.b, 0.14)
                  }

                  Rectangle {
                    visible: hourColumn.modelData.level >= 0
                    width: parent.width
                    height: Math.max(1, Math.round(usageChart.levelHeight * hourColumn.modelData.level / 100))
                    y: usageChart.levelHeight - height
                    radius: 1
                    color: root.bar.foreground
                    opacity: hourColumn.modelData.measured ? 0.9 : 0.3
                  }

                  Rectangle {
                    y: usageChart.implicitHeight - height
                    width: parent.width
                    height: usageChart.stripHeight
                    color: Qt.rgba(root.bar.foreground.r, root.bar.foreground.g, root.bar.foreground.b, 0.12)

                    Rectangle {
                      width: Math.round(parent.width * hourColumn.modelData.plugged / 3600)
                      height: parent.height
                      color: Style.selectedStateColor(root.bar.foreground, Commons.Color.accent)
                    }
                  }
                }
              }

              MouseArea {
                id: chartMouse
                anchors.fill: parent
                hoverEnabled: true
              }

              PanelToolTip {
                visible: usageSection.hovered !== null
                delay: 0
                fontFamily: root.bar.fontFamily
                x: Math.max(0, Math.min(usageChart.width - width, (usageSection.hoveredIndex + 0.5) * usageChart.slot - width / 2))
                y: -height - Style.space(6)
                text: {
                  var hour = usageSection.hovered
                  if (!hour) return ""
                  var from = root.usageTime(hour.start)
                  var to = root.usageTime(hour.start + 3600)
                  var change = Math.abs(hour.change) < 9.95 ? Math.round(hour.change * 10) / 10 : Math.round(hour.change)
                  if (hour.level < 0 || change === 0) return root.tr("power.usageHourEmpty").arg(from).arg(to)
                  return (change > 0 ? root.tr("power.usageHourGained") : root.tr("power.usageHourUsed"))
                    .arg(from).arg(to).arg(Commons.I18n.formatNumber(Math.abs(change), change % 1 === 0 ? 0 : 1) + "%")
                }
              }
            }

            // Folded or open in its row, its header already says these.
            Row {
              visible: root.historyPinned
              width: parent.width
              spacing: Style.space(20)

              InfoPair {
                width: (parent.width - parent.spacing) / 2
                label: root.tr("power.screenOn")
                value: root.usageDuration(root.usage.screen)
              }

              InfoPair {
                width: (parent.width - parent.spacing) / 2
                label: root.tr("power.batteryUsed")
                value: Commons.I18n.formatNumber(Math.round(root.usage.used)) + "%"
              }
            }
          }

          // ---------- Battery saver: charge limit toggle (+ one-time top-up) ----------
          PanelSeparator {
            visible: root.batteryPresent && (root.chargeLimitSupported || root.showFirmwareLimit || root.chargeEditorShown)
            foreground: root.bar.foreground
          }

          Column {
            visible: root.batteryPresent && (root.chargeLimitSupported || root.showFirmwareLimit || root.chargeEditorShown)
            width: parent.width
            spacing: Style.space(10)

            FoldHeader {
              visible: root.saverFoldable
              width: parent.width
              title: root.tr("power.batterySaver")
              summary: root.saverSummary
              warning: root.saverOpen ? "" : root.saverWarning
              warningColor: root.saverUrgent ? Commons.Color.urgent : Commons.Color.warning
              open: root.saverOpen
              hasCursor: root.hasCursor("section:saver", 0)
              onToggled: root.toggleSection("saver")
              onHovered: {
                root.cursorActive = true
                root.focusRow = "section:saver"
                root.focusCol = 0
              }
            }

            // With nothing to switch, its one sentence sits beside the title when it fits.
            Item {
              visible: !root.saverFoldable
              width: parent.width
              implicitHeight: Math.max(saverTitle.implicitHeight, saverInline.visible ? saverInline.implicitHeight : 0)

              PanelSectionHeader {
                id: saverTitle
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                text: root.tr("power.batterySaver")
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
              }

              InfoLabel {
                id: saverInline
                visible: !root.limitSwitchShown && root.limitDescription === "" && root.firmwareLimitText !== ""
                  && saverTitle.implicitWidth + Style.space(16) + implicitWidth <= parent.width
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: root.firmwareLimitText
              }
            }

            Column {
              visible: root.saverOpen && (root.limitSwitchShown || root.showTopUpButton || root.limitDescription !== ""
                || (root.firmwareLimitText !== "" && !saverInline.visible && !root.chargeEditorShown))
              width: parent.width
              spacing: Style.spacing.labelGap

              Item {
                visible: root.limitSwitchShown
                width: parent.width
                implicitHeight: limitLabel.implicitHeight

                InfoLabel {
                  id: limitLabel
                  text: root.limitSwitchLabel
                  elide: Text.ElideRight
                  anchors.left: parent.left
                  anchors.right: limitSwitch.left
                  anchors.rightMargin: Style.space(8)
                }

                ToggleSwitch {
                  id: limitSwitch
                  checked: root.chargeLimitEnabled
                  busy: limitProc.running
                  trackHeight: Math.round(limitLabel.font.pixelSize * 1.2)
                  cursorPad: Style.space(3)
                  hasCursor: root.hasCursor("limit", 0)
                  foreground: root.bar.foreground
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  onHovered: function(h) {
                    if (h) {
                      root.cursorActive = true
                      root.focusRow = "limit"
                      root.focusCol = 0
                    }
                  }
                  onToggled: root.toggleChargeLimit()
                }
              }

              Item {
                id: topUpClip
                width: parent.width
                clip: height < topUpRow.implicitHeight
                visible: height > 0
                height: root.showTopUpButton ? topUpRow.implicitHeight : 0
                opacity: root.showTopUpButton ? 1 : 0

                Behavior on height {
                  NumberAnimation { duration: Style.duration(140); easing.type: Easing.Bezier; easing.bezierCurve: Style.easeOut }
                }
                Behavior on opacity {
                  NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic }
                }

                Item {
                  id: topUpRow
                  width: parent.width
                  implicitHeight: topUpLabel.implicitHeight

                  InfoLabel {
                    id: topUpLabel
                    text: root.limitIsMode ? root.tr("omapowerplan.limit.mode.topUp") : root.tr("power.topUpOnce")
                    font.italic: true
                    elide: Text.ElideRight
                    anchors.left: parent.left
                    anchors.right: topUpSwitch.left
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  ToggleSwitch {
                    id: topUpSwitch
                    checked: root.toppingUpOnce
                    busy: limitProc.running
                    interactive: false
                    cursorRing: true
                    trackHeight: Math.round(limitLabel.font.pixelSize * 1.2)
                    cursorPad: Style.space(3)
                    hasCursor: root.hasCursor("topup", 0)
                    foreground: root.bar.foreground
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  MouseArea {
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onContainsMouseChanged: {
                      if (containsMouse) {
                        root.cursorActive = true
                        root.focusRow = "topup"
                        root.focusCol = 0
                      }
                    }
                    onClicked: root.toggleTopUpOnce()
                  }
                }
              }

              // What the switch does on this laptop, in its current state.
              InfoLabel {
                visible: root.limitDescription !== ""
                width: parent.width
                wrapMode: Text.WordWrap
                text: root.limitDescription
              }

              // With the editor, the header and its lists already say it.
              InfoLabel {
                visible: root.firmwareLimitText !== "" && !saverInline.visible && !root.chargeEditorShown
                width: parent.width
                wrapMode: Text.WordWrap
                text: root.firmwareLimitText
              }
            }

            // Where charging stops and starts again, in the firmware
            // (ChargeLimit.js): picked in the lists, written by Apply….
            Column {
              id: chargeEditor
              visible: root.saverOpen && root.chargeEditorShown
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: root.chargeStartShown ? ["end", "start"] : ["end"]

                Row {
                  id: chargeRow
                  required property string modelData
                  spacing: planSection.gap

                  InfoLabel {
                    width: planSection.labelWidth
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.tr("omapowerplan.chargeLimit." + chargeRow.modelData)
                    opacity: 0.85
                    elide: Text.ElideRight
                  }

                  Dropdown {
                    id: chargeDropdown
                    width: planSection.cellWidth
                    height: Style.space(26)
                    enabled: !root.chargeApplying
                    showLabel: false
                    rowHeight: Style.space(26)
                    popupRowHeight: Style.space(26)
                    options: root.chargeOptions(chargeRow.modelData)
                    foreground: root.bar.foreground
                    fontFamily: root.bar.fontFamily
                    hasCursor: root.hasCursor("charge:" + chargeRow.modelData, 0)
                    onHovered: function(h) {
                      if (!h) return
                      root.cursorActive = true
                      root.focusRow = "charge:" + chargeRow.modelData
                      root.focusCol = 0
                    }
                    onChanged: function(v) { root.pickCharge(chargeRow.modelData, v) }
                    onPopupOpenChanged: root.popupChanged(popupOpen)
                    Component.onCompleted: root.registerDropdown("charge:" + chargeRow.modelData + ":0", chargeDropdown)
                    Component.onDestruction: root.registerDropdown("charge:" + chargeRow.modelData + ":0", null)

                    Binding {
                      target: chargeDropdown
                      property: "value"
                      value: root.chargeShown ? String(root.chargeShown[chargeRow.modelData]) : ""
                    }
                  }
                }
              }

              // Not applied yet, or how the last Apply… went.
              Item {
                visible: root.chargeNote !== "" || root.chargeApplyShown
                width: parent.width
                implicitHeight: Math.max(chargeNoteText.implicitHeight, chargeApplyButton.visible ? chargeApplyButton.implicitHeight : 0)

                Text {
                  id: chargeNoteText
                  anchors.left: parent.left
                  anchors.right: chargeApplyButton.visible ? chargeApplyButton.left : parent.right
                  anchors.rightMargin: Style.space(8)
                  anchors.verticalCenter: parent.verticalCenter
                  wrapMode: Text.Wrap
                  textFormat: Text.PlainText
                  text: root.chargeNote
                  color: root.chargeNoteTone === "urgent" ? Commons.Color.urgent
                    : (root.chargeNoteTone === "warning" ? Commons.Color.warning : root.bar.foreground)
                  opacity: root.chargeNoteTone === "" ? 0.6 : 1
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                }

                Button {
                  id: chargeApplyButton
                  visible: root.chargeApplyShown
                  enabled: !root.chargeApplying
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  text: root.tr("omapowerplan.apply")
                  fontSize: Style.font.bodySmall
                  foreground: root.bar.foreground
                  fontFamily: root.bar.fontFamily
                  bordered: true
                  hasCursor: root.hasCursor("charge:apply", 0)
                  onHovered: function(h) {
                    if (!h) return
                    root.cursorActive = true
                    root.focusRow = "charge:apply"
                    root.focusCol = 0
                  }
                  onClicked: root.applyCharge()
                }
              }
            }

            // Folded, the header shows it instead.
            Text {
              visible: root.saverOpen && root.chargeLimitError !== ""
              text: root.chargeLimitError
              textFormat: Text.PlainText
              color: Commons.Color.urgent
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
              width: parent.width
            }
          }

          // ---------- Power plan: one column per power source ----------
          PanelSeparator {
            visible: root.batteryPresent
            foreground: root.bar.foreground
          }

          Column {
            id: planSection
            width: parent.width
            spacing: Style.space(8)

            // Wide enough for the longest row label (here and in the battery
            // rules below), up to a third of the panel.
            readonly property real labelWidth: {
              var texts = root.planRows.map(function(key) { return root.rowLabel(key) })
                .concat(root.ruleKinds.map(function(kind) { return root.tr("omapowerplan.rule." + kind) }))
                .concat(root.chargeEditorShown ? [root.tr("omapowerplan.chargeLimit.end"), root.tr("omapowerplan.chargeLimit.start")] : [])
              var widest = 0
              for (var i = 0; i < texts.length; i++) widest = Math.max(widest, labelMetrics.advanceWidth(texts[i]))
              return Math.min(width / 3, Math.max(Style.space(104), Math.ceil(widest) + Style.space(6)))
            }
            readonly property real gap: Style.space(6)
            readonly property real cellWidth: (width - labelWidth - gap * root.columns.length) / root.columns.length

            // Measures the row labels in the font they are drawn in.
            InfoLabel { id: labelProbe; visible: false }
            FontMetrics { id: labelMetrics; font: labelProbe.font }

            FoldHeader {
              width: parent.width
              title: root.tr("omapowerplan.powerPlan")
              summary: root.planSummary
              warning: root.planOpen ? "" : root.planWarning
              warningColor: root.planError !== "" ? Commons.Color.urgent : Commons.Color.warning
              foldable: root.batteryPresent
              open: root.planOpen
              hasCursor: root.hasCursor("section:plan", 0)
              onToggled: root.toggleSection("plan")
              onHovered: {
                root.cursorActive = true
                root.focusRow = "section:plan"
                root.focusCol = 0
              }
            }

            Row {
              visible: root.planOpen && root.columns.length > 1
              spacing: planSection.gap

              Item { width: planSection.labelWidth; height: 1 }

              Repeater {
                model: root.columns

                Column {
                  id: columnHead
                  required property string modelData
                  readonly property bool current: modelData === root.powerSource
                  width: planSection.cellWidth
                  spacing: Style.space(2)

                  Text {
                    anchors.horizontalCenter: parent.horizontalCenter
                    textFormat: Text.PlainText
                    text: root.columnIcon(columnHead.modelData)
                    color: columnHead.current ? Commons.Color.accent : root.bar.foreground
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.title
                  }

                  Text {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    textFormat: Text.PlainText
                    text: root.columnLabel(columnHead.modelData)
                    color: root.bar.foreground
                    font.family: root.bar.fontFamily
                    font.pixelSize: Style.font.bodySmall
                    font.bold: columnHead.current
                    elide: Text.ElideRight
                  }

                }
              }
            }

            Repeater {
              model: root.planRows

              Row {
                id: planRow
                required property string modelData
                readonly property string rowKey: modelData
                readonly property string note: rowKey === "hibernate" ? root.hibernateNote : ""
                visible: root.planOpen
                spacing: planSection.gap

                InfoLabel {
                  width: planSection.labelWidth
                  anchors.verticalCenter: parent.verticalCenter
                  text: root.rowLabel(planRow.rowKey)
                  opacity: 0.85
                  elide: Text.ElideRight
                }

                // Why the row cannot be used, and Omarchy's setup when it can help.
                Item {
                  visible: planRow.note !== ""
                  width: planSection.width - planSection.labelWidth - planSection.gap
                  height: Style.space(26)

                  InfoLabel {
                    anchors.left: parent.left
                    anchors.right: setUpButton.visible ? setUpButton.left : parent.right
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                    text: planRow.note
                    font.italic: true
                    elide: Text.ElideRight
                  }

                  Button {
                    id: setUpButton
                    visible: planRow.rowKey === "hibernate" && root.hibernateCanSetUp
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.tr("omapowerplan.setUp")
                    fontSize: Style.font.bodySmall
                    foreground: root.bar.foreground
                    fontFamily: root.bar.fontFamily
                    bordered: true
                    hasCursor: root.hasCursor("plan:hibernate", 0)
                    onHovered: function(h) {
                      if (!h) return
                      root.cursorActive = true
                      root.focusRow = "plan:hibernate"
                      root.focusCol = 0
                    }
                    onClicked: root.service.setUpHibernation()
                  }
                }

                Repeater {
                  model: planRow.note === "" ? root.columns : []

                  Item {
                    id: cell
                    required property string modelData
                    required property int index
                    readonly property string column: modelData
                    readonly property bool editing: root.editCell === planRow.rowKey + ":" + cell.column
                    width: planSection.cellWidth
                    height: Style.space(26)

                    // After "Custom…": type the time here. Enter sets it,
                    // Esc or clicking elsewhere leaves the cell as it was.
                    TextField {
                      id: entryField
                      visible: cell.editing
                      anchors.fill: parent
                      verticalPadding: 0
                      trailingPadding: enterSign.width + Style.space(6)
                      placeholderText: root.tr("omapowerplan.customHint")
                      foreground: text !== "" && root.entrySeconds(planRow.rowKey, cell.column, text) < 0
                        ? Commons.Color.warning : root.bar.foreground
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.bodySmall
                      // Focus arrives once the dropdown's popup has closed and
                      // handed focus back; only a loss after that ends the entry.
                      property bool armed: false
                      onVisibleChanged: {
                        armed = false
                        if (!visible) return
                        text = ""
                        Qt.callLater(forceActiveFocus)
                      }
                      onActiveFocusChanged: {
                        if (activeFocus) armed = true
                        else if (armed && cell.editing) root.endEntry()
                      }
                      onAccepted: root.applyEntry(planRow.rowKey, cell.column, text)
                      Keys.onEscapePressed: root.endEntry()
                    }

                    Timer {
                      interval: 80
                      running: cell.editing && !entryField.armed
                      onTriggered: entryField.forceActiveFocus()
                    }

                    // The Enter sign: lit once the text is a usable time,
                    // and a click sets it like Enter does.
                    Text {
                      id: enterSign
                      readonly property bool ready: entryField.text !== ""
                        && root.entrySeconds(planRow.rowKey, cell.column, entryField.text) >= 0
                      visible: cell.editing
                      anchors.right: parent.right
                      anchors.rightMargin: Style.space(8)
                      anchors.verticalCenter: parent.verticalCenter
                      textFormat: Text.PlainText
                      text: "\u{F0311}"
                      color: ready ? Commons.Color.accent : root.bar.foreground
                      opacity: ready ? 1 : 0.4
                      font.family: root.bar.fontFamily
                      font.pixelSize: Style.font.body

                      MouseArea {
                        anchors.fill: parent
                        anchors.margins: -Style.space(4)
                        cursorShape: enterSign.ready ? Qt.PointingHandCursor : Qt.ArrowCursor
                        onClicked: root.applyEntry(planRow.rowKey, cell.column, entryField.text)
                      }
                    }

                    Dropdown {
                      id: cellDropdown
                      visible: !cell.editing
                      anchors.fill: parent
                      showLabel: false
                      rowHeight: Style.space(26)
                      popupRowHeight: Style.space(26)
                      options: root.cellOptions(planRow.rowKey, cell.column)
                      foreground: root.bar.foreground
                      fontFamily: root.bar.fontFamily
                      hasCursor: root.hasCursor("plan:" + planRow.rowKey, cell.index)
                      onHovered: function(h) {
                        if (!h) return
                        root.cursorActive = true
                        root.focusRow = "plan:" + planRow.rowKey
                        root.focusCol = cell.index
                      }
                      onChanged: function(v) {
                        root.applyCell(planRow.rowKey, cell.column, v)
                        // "Custom…" is not a value: the cell keeps its own.
                        if (v === "custom") Qt.callLater(function() { cellDropdown.value = root.cellValue(planRow.rowKey, cell.column) })
                      }
                      onPopupOpenChanged: root.popupChanged(popupOpen)
                      Component.onCompleted: root.registerDropdown("plan:" + planRow.rowKey + ":" + cell.index, cellDropdown)
                      Component.onDestruction: root.registerDropdown("plan:" + planRow.rowKey + ":" + cell.index, null)

                      // Dropdown assigns `value` itself on a pick, which would
                      // break a plain binding.
                      Binding {
                        target: cellDropdown
                        property: "value"
                        value: root.cellValue(planRow.rowKey, cell.column)
                      }
                    }
                  }
                }
              }
            }

            // systemd's sleep settings do not match the plan yet.
            Item {
              visible: root.planOpen && root.sleepConfigNote !== ""
              width: parent.width
              implicitHeight: Math.max(sleepConfigText.implicitHeight, applyButton.visible ? applyButton.implicitHeight : 0)

              Text {
                id: sleepConfigText
                anchors.left: parent.left
                anchors.right: applyButton.visible ? applyButton.left : parent.right
                anchors.rightMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: "󰀦  " + root.sleepConfigNote
                color: Commons.Color.warning
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
              }

              Button {
                id: applyButton
                visible: root.sleepConfigFixable
                enabled: !root.service || !root.service.applyingSleepConfig
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: root.tr("omapowerplan.apply")
                fontSize: Style.font.bodySmall
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                bordered: true
                hasCursor: root.hasCursor("sleepConfig", 0)
                onHovered: function(h) {
                  if (!h) return
                  root.cursorActive = true
                  root.focusRow = "sleepConfig"
                  root.focusCol = 0
                }
                onClicked: root.service.applySleepConfig()
              }
            }

            // Test hibernation, and what the last test came to.
            Item {
              visible: root.planOpen && root.hibernateTestShown
              width: parent.width
              implicitHeight: Math.max(hibernateTestLabel.implicitHeight, testButton.implicitHeight)

              Text {
                id: hibernateTestLabel
                anchors.left: parent.left
                anchors.right: testButton.left
                anchors.rightMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: (root.hibernateTestWarning ? "󰀦  " : "") + root.hibernateTestText
                color: root.hibernateTestWarning ? Commons.Color.warning : root.bar.foreground
                opacity: root.hibernateTestWarning ? 1 : 0.6
                font.family: root.bar.fontFamily
                font.pixelSize: root.hibernateTestWarning ? Style.font.caption : Style.font.bodySmall
              }

              Button {
                id: testButton
                enabled: !root.hibernateTestRunning
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                text: root.tr("omapowerplan.hibernate.test")
                fontSize: Style.font.bodySmall
                foreground: root.bar.foreground
                fontFamily: root.bar.fontFamily
                bordered: true
                hasCursor: root.hasCursor("plan:hibernateTest", 0)
                onHovered: function(h) {
                  if (!h) return
                  root.cursorActive = true
                  root.focusRow = "plan:hibernateTest"
                  root.focusCol = 0
                }
                onClicked: root.askHibernateTest()
              }
            }

            // What the last sleep cost, and light sleep typically.
            Repeater {
              model: [
                { text: root.lastSleepText, warn: !!root.lastSleep && root.lastSleep.kind === "no-resume" },
                { text: root.lightSleepText, warn: false }
              ]

              InfoLabel {
                required property var modelData
                visible: root.planOpen && modelData.text !== ""
                width: planSection.width
                wrapMode: Text.WordWrap
                text: modelData.text
                color: modelData.warn ? Commons.Color.warning : root.bar.foreground
                opacity: modelData.warn ? 1 : 0.6
              }
            }

            // While a time is being typed into a cell.
            InfoLabel {
              visible: root.planOpen && root.dockedLidText !== "" && root.editCell === ""
              width: parent.width
              wrapMode: Text.WordWrap
              text: root.dockedLidText
              color: root.dockedLidAction === "clamshell" ? root.bar.foreground : Commons.Color.warning
              opacity: root.dockedLidAction === "clamshell" ? 0.6 : 1
            }

            InfoLabel {
              visible: root.editCell !== ""
              width: parent.width
              text: root.tr("omapowerplan.customKeys")
            }

            // Folded, the header shows it instead.
            Text {
              visible: root.planOpen && text !== ""
              width: parent.width
              wrapMode: Text.Wrap
              textFormat: Text.PlainText
              text: root.planError
              color: Commons.Color.urgent
              font.family: root.bar.fontFamily
              font.pixelSize: Style.font.caption
            }
          }

          // ---------- Battery rules: running low, and charged up ----------
          PanelSeparator {
            visible: root.batteryPresent
            foreground: root.bar.foreground
          }

          Column {
            id: rulesSection
            visible: root.batteryPresent
            width: parent.width
            spacing: Style.space(8)

            readonly property real labelWidth: planSection.labelWidth
            readonly property real gap: planSection.gap
            readonly property real levelWidth: planSection.cellWidth
            readonly property real actionWidth: width - labelWidth - levelWidth - gap * 2

            FoldHeader {
              width: parent.width
              title: root.tr("omapowerplan.lowBattery")
              summary: root.lowSummary
              warning: root.lowOpen ? "" : root.lowWarning
              open: root.lowOpen
              hasCursor: root.hasCursor("section:low", 0)
              onToggled: root.toggleSection("low")
              onHovered: {
                root.cursorActive = true
                root.focusRow = "section:low"
                root.focusCol = 0
              }
            }

            Repeater {
              model: root.ruleKinds

              Row {
                id: ruleRow
                required property string modelData
                readonly property string kind: modelData
                visible: root.lowOpen
                spacing: rulesSection.gap

                InfoLabel {
                  width: rulesSection.labelWidth
                  anchors.verticalCenter: parent.verticalCenter
                  text: root.tr("omapowerplan.rule." + ruleRow.kind)
                  opacity: 0.85
                  elide: Text.ElideRight
                }

                Repeater {
                  model: ["level", "action"]

                  Dropdown {
                    id: ruleDropdown
                    required property string modelData
                    required property int index
                    width: index === 0 ? rulesSection.levelWidth : rulesSection.actionWidth
                    height: Style.space(26)
                    showLabel: false
                    rowHeight: Style.space(26)
                    popupRowHeight: Style.space(26)
                    options: root.ruleOptions(ruleRow.kind, modelData)
                    foreground: root.bar.foreground
                    fontFamily: root.bar.fontFamily
                    hasCursor: root.hasCursor("rule:" + ruleRow.kind, index)
                    onHovered: function(h) {
                      if (!h) return
                      root.cursorActive = true
                      root.focusRow = "rule:" + ruleRow.kind
                      root.focusCol = ruleDropdown.index
                    }
                    onChanged: function(v) { root.applyRule(ruleRow.kind, ruleDropdown.modelData, v) }
                    onPopupOpenChanged: root.popupChanged(popupOpen)
                    Component.onCompleted: root.registerDropdown("rule:" + ruleRow.kind + ":" + index, ruleDropdown)
                    Component.onDestruction: root.registerDropdown("rule:" + ruleRow.kind + ":" + index, null)

                    Binding {
                      target: ruleDropdown
                      property: "value"
                      value: root.ruleValue(ruleRow.kind, ruleDropdown.modelData)
                    }
                  }
                }
              }
            }

            // What the rules cover, one line each; a sleep nothing
            // watches is in the warning colour.
            Repeater {
              model: [
                { text: root.tr("omapowerplan.rules.once"), warn: false },
                { text: root.highRuleNote, warn: false },
                { text: root.sleepCoverText, warn: !root.sleepHibernates },
                { text: root.lowRuleUsesSaver ? root.tr("omapowerplan.rules.saverEnds") : "", warn: false },
                { text: root.upowerText, warn: false }
              ]

              Text {
                required property var modelData
                visible: root.lowOpen && modelData.text !== ""
                width: rulesSection.width
                wrapMode: Text.Wrap
                textFormat: Text.PlainText
                text: modelData.text
                color: modelData.warn ? Commons.Color.warning : root.bar.foreground
                opacity: modelData.warn ? 1 : 0.6
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.caption
              }
            }
          }
        }
      }
    }
  }

  component InfoPair: Row {
    property string label: ""
    property string value: ""
    property color valueColor: root.bar.foreground

    width: parent.width
    spacing: Style.space(8)

    InfoLabel { text: label }
    Item { width: Math.max(0, parent.width - parent.children[0].implicitWidth - parent.children[2].implicitWidth - parent.spacing * 2); height: 1 }
    InfoValue { text: value; color: valueColor }
  }

  // A section's header that folds it: the title, one line on what it holds,
  // a problem kept in sight, and the chevron. Items given to it (a small
  // chart) sit before the chevron. Not foldable: the title alone.
  component FoldHeader: Item {
    id: fold
    property string title: ""
    property string summary: ""
    property string warning: ""
    property color warningColor: Commons.Color.warning
    property bool open: false
    property bool foldable: true
    property bool hasCursor: false
    default property alias trailing: foldTrailing.data
    signal toggled()
    signal hovered()

    implicitHeight: foldText.implicitHeight + (foldable ? Style.space(12) : 0)

    // The highlight reaches past the edges, so the title lines up with the
    // other sections' titles.
    CursorSurface {
      anchors.fill: parent
      anchors.leftMargin: -Style.space(6)
      anchors.rightMargin: -Style.space(6)
      visible: fold.foldable
      hasCursor: fold.hasCursor
      foreground: root.bar.foreground
    }

    Column {
      id: foldText
      anchors.left: parent.left
      anchors.right: foldTrailing.left
      anchors.rightMargin: foldTrailing.width > 0 ? Style.space(10) : 0
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(3)

      PanelSectionHeader {
        width: parent.width
        text: fold.title
        elide: Text.ElideRight
        foreground: root.bar.foreground
        fontFamily: root.bar.fontFamily
      }

      InfoLabel {
        visible: fold.foldable && fold.summary !== ""
        width: parent.width
        text: fold.summary
        elide: Text.ElideRight
      }

      Text {
        visible: fold.foldable && fold.warning !== ""
        width: parent.width
        textFormat: Text.PlainText
        text: "󰀦  " + fold.warning
        color: fold.warningColor
        font.family: root.bar.fontFamily
        font.pixelSize: Style.font.caption
        elide: Text.ElideRight
      }
    }

    Row {
      id: foldTrailing
      anchors.right: foldChevron.left
      anchors.rightMargin: width > 0 ? Style.space(10) : 0
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(6)
    }

    Text {
      id: foldChevron
      visible: fold.foldable
      width: visible ? implicitWidth : 0
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      textFormat: Text.PlainText
      text: fold.open ? "\u{F0143}" : "\u{F0140}"
      color: root.bar.foreground
      opacity: 0.7
      font.family: root.bar.fontFamily
      font.pixelSize: Style.font.body
    }

    MouseArea {
      anchors.fill: parent
      enabled: fold.foldable
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onContainsMouseChanged: if (containsMouse) fold.hovered()
      onClicked: fold.toggled()
    }
  }

  component InfoLabel: Text {
    textFormat: Text.PlainText
    color: root.bar.foreground
    opacity: 0.6
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.bodySmall
  }

  component InfoValue: Text {
    textFormat: Text.PlainText
    color: root.bar.foreground
    font.family: root.bar.fontFamily
    font.pixelSize: Style.font.bodySmall
  }
}
