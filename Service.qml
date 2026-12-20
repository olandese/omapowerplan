import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.UPower
import Quickshell.Wayland
import "Model.js" as Model
import "TimeLimit.js" as TimeLimit
import "ChargeLimit.js" as ChargeLimit
import "bridge" as OmapowerplanBridge

// Omapowerplan's engine. The idle cycle (screensaver grace, displays off, sleep,
// Stay Awake, the lock probe) is Sandman's by Pierre Berube (MIT, see
// THIRD_PARTY_NOTICES.md). Omapowerplan adds the per-power-source plan, a power
// profile per source and the battery rules.
Item {
  id: root

  property var shell: null
  property var configState: Model.parseConfig("{}")
  property bool configLoaded: false
  property bool saving: false
  property string lastError: ""
  property string hibernateDiagnostic: ""
  property bool suspendPending: false
  // Why hibernation is unavailable ("not-set-up", "secure-boot", "unsupported",
  // "sleep-disabled", "blocked"), and whether Omarchy can set it up here.
  property string hibernateReason: "unknown"
  property bool hibernateSetupAvailable: false
  property bool hibernateSetupStarted: false
  // systemd's sleep settings against the plan (omapowerplan.py hibernate-check).
  property var sleepConfigStatus: null
  property bool sleepCheckPending: false
  property bool applySleepConfigWanted: false
  property bool applyingSleepConfig: false
  property bool currentHelperCheck: false
  property bool displaysOff: false
  property bool idleCycleRunning: false
  property bool idleMonitorRearming: false
  property var screensaverWindows: ({})
  property int screensaverWindowCount: 0
  property bool stayAwake: false
  property bool stayAwakeStateLoaded: false
  property var helperQueue: []
  // One engine per shell. A bar can start a second copy of this service (Omacale
  // does when its widget asks before the shell's copy has loaded); a copy that
  // finds the engine taken stays idle: no idle cycle, lid inhibitor, battery
  // rules, writes or IPC, and takes over only if the engine goes away.
  readonly property bool engine: OmapowerplanBridge.Bridge.service === root
  property bool engineStarted: false

  readonly property string home: Quickshell.env("HOME")
  readonly property string configPath: home + "/.config/omarchy/omapowerplan.json"
  // Omarchy's Stay Awake toggle (and clones of its idle service) persist the
  // mode as this flag file; it is the shared contract between idle services.
  readonly property string stayAwakeStateDir: home + "/.local/state/omarchy/indicators"
  readonly property string stayAwakeStatePath: stayAwakeStateDir + "/stay-awake"
  readonly property string screensaverClass: "org.omarchy.screensaver"

  // ---------- Power source and the plan in effect ----------
  readonly property bool batteryPresent: {
    var device = UPower.displayDevice
    return !!(device && device.isPresent)
  }
  // UPower learns about a charger only from the kernel's change events, and
  // some firmware sends none: a laptop that wakes up after its charger was
  // pulled while asleep can stay "plugged in" until the next plug. So while
  // the battery discharges and UPower still says plugged in, the kernel's
  // power supplies are asked directly (omapowerplan.py line-power).
  readonly property bool upowerOnBattery: batteryPresent && UPower.onBattery
  readonly property bool batteryDischarging: batteryPresent
    && UPower.displayDevice.state === UPowerDeviceState.Discharging
  readonly property bool sourceInDoubt: batteryDischarging && !upowerOnBattery
  property bool chargerGone: false
  readonly property bool onBattery: upowerOnBattery || (sourceInDoubt && chargerGone)
  readonly property string powerSource: onBattery ? "battery" : "ac"
  readonly property var effective: Model.effectiveConfig(configState, powerSource)
  readonly property int screensaverSeconds: Model.normalizedSeconds(effective.screensaver, 150, true)
  readonly property int displaySeconds: Model.normalizedSeconds(effective.display, 0, true)
  readonly property int lockSeconds: Model.normalizedSeconds(effective.lock, 300, true)
  readonly property int sleepSeconds: Model.normalizedSeconds(effective.sleep, 0, true)
  readonly property string lidAction: Model.normalizedLidAction(effective.lid)

  // Omarchy lets a plugin look up only its own service, never the lock, so the
  // lock state comes from Omarchy's public CLI (lockProbe below): read fresh
  // whenever the cycle has to decide whether the user returned, and polled
  // while a cycle runs locked, so an unlock still ends it.
  property bool sessionLocked: false
  property bool cancelCheckPending: false
  readonly property bool lidPresent: lidService.present
  readonly property bool lidClosed: lidService.closed
  readonly property string internalDisplay: lidService.internalDisplay
  readonly property bool hibernateAvailable: lidService.hibernateAvailable
  readonly property bool suspendThenHibernateAvailable: lidService.suspendThenHibernateAvailable
  // Whether going to sleep now is suspend-then-hibernate (Model.hibernateAfterSleep).
  readonly property bool hibernateAfterSleep: suspendThenHibernateAvailable
    && Model.hibernateAfterSleep(configState, powerSource, batteryPresent)
  readonly property bool displayEnabled: displaySeconds > 0
  readonly property bool sleepEnabled: sleepSeconds > 0
  // The screensaver, display-off, and sleep stages are all self-observed here so
  // the cycle can survive the screensaver's brief activity blip (see below). The
  // shared monitor fires at the earliest of the enabled stage boundaries. Stay
  // Awake pauses the whole cycle, and nothing runs until its state is known.
  readonly property bool idleAllowed: stayAwakeStateLoaded && !stayAwake
  readonly property bool cycleEnabled: idleAllowed && (displayEnabled || sleepEnabled)
  readonly property int firstIdleSeconds: {
    if (!cycleEnabled) return 1
    var candidates = []
    if (screensaverSeconds > 0) candidates.push(screensaverSeconds)
    if (displayEnabled) candidates.push(displaySeconds)
    if (sleepEnabled) candidates.push(sleepSeconds)
    return Math.min.apply(Math, candidates)
  }
  readonly property int displayDelaySeconds: displayEnabled ? Math.max(0, displaySeconds - firstIdleSeconds) : 0
  readonly property int sleepDelaySeconds: sleepEnabled ? Math.max(0, sleepSeconds - firstIdleSeconds) : 0
  readonly property string helperPath: {
    var url = String(Qt.resolvedUrl("omapowerplan.py"))
    return decodeURIComponent(url.indexOf("file://") === 0 ? url.substring(7) : url)
  }
  // ---------- Power profiles ----------
  // Omarchy keeps the profile per power source in these files and applies the
  // right one when the source changes; Omapowerplan only reads and writes them.
  readonly property string profileStateDir: (Quickshell.env("XDG_STATE_HOME") || home + "/.local/state") + "/omarchy/powerprofiles"
  property var availableProfiles: []
  property string storedAcProfile: ""
  property string storedBatteryProfile: ""
  // The profile the plan gives the source in use; the panel's quick picker
  // can override it until the next plug or unplug.
  readonly property string planProfile: profileFor(powerSource)
  readonly property bool profileOverridden: availableProfiles.length > 0 && activeProfile !== planProfile
  readonly property string activeProfile: {
    switch (PowerProfiles.profile) {
    case PowerProfile.PowerSaver: return "power-saver"
    case PowerProfile.Performance: return "performance"
    default: return "balanced"
    }
  }
  property string profileError: ""

  // ---------- Battery rules: low, critical and high ----------
  readonly property int batteryPercent: batteryPresent ? Math.round(UPower.displayDevice.percentage * 100) : -1
  property int lastBatteryPercent: -1
  property bool lowFired: false
  property bool criticalFired: false
  // The reading before while plugged in, for the high rule (-1 on battery).
  property int lastPluggedPercent: -1
  property bool highFired: false

  // ---------- What a sleep costs ----------
  // Every sleep is noted, whoever starts it: logind announces each one
  // (PrepareForSleep), and the shell runs on through it, hibernation too.
  // The helper keeps the notes in the plugin's own state file
  // (omapowerplan.py sleep-log); this is its latest answer:
  // { pending, sleeps }, the last sleeps oldest first.
  property var sleepLog: null
  property var sleepLogQueue: []
  property string sleepLogStep: ""
  property bool sleepLogWaiting: false
  // From logind's announcement to the wake-up. A delay lock holds the sleep
  // back until the note going in is on disk (at most logind's
  // InhibitDelayMaxSec, 5 s by default), so it is written before the freeze.
  property bool sleeping: false
  property real sleepingSince: 0
  // The battery can report its old charge for a few seconds after waking:
  // it is read 10 s after, and again at 30 s and 60 s while it has not moved.
  property int wakeReads: 0
  readonly property var wakeReadDelays: [10000, 20000, 30000]
  // From the Test… button until the test has an outcome (sleepLog.test).
  property bool hibernateTesting: false

  function profileFor(source) {
    var stored = source === "battery" ? storedBatteryProfile : storedAcProfile
    if (stored && (availableProfiles.length === 0 || availableProfiles.indexOf(stored) >= 0)) return stored
    // omarchy-powerprofiles-set falls back the same way.
    if (source === "ac" && availableProfiles.indexOf("performance") >= 0) return "performance"
    return "balanced"
  }

  function setPowerProfile(source, profile) {
    if (Model.sources.indexOf(source) < 0 || ["power-saver", "balanced", "performance"].indexOf(profile) < 0) return false
    if (profileProcess.running) return false
    root.profileError = ""
    // omarchy-powerprofiles-set switches as it saves, so it is only right for
    // the source in use; the helper just saves the other one.
    profileProcess.command = source === root.powerSource
      ? TimeLimit.limited("change", ["omarchy-powerprofiles-set", source, profile])
      : TimeLimit.limited("helper", ["python3", root.helperPath, "set-power-profile", source, profile])
    profileProcess.running = true
    return true
  }

  // Switch now without saving it for the source (Omarchy saves a profile only
  // when omarchy-powerprofiles-set is given one): the plan's profile comes
  // back when the power source changes.
  function overrideProfile(profile) {
    if (root.availableProfiles.indexOf(profile) < 0 || profileProcess.running) return false
    root.profileError = ""
    profileProcess.command = TimeLimit.limited("change", ["busctl", "set-property", "net.hadess.PowerProfiles",
      "/net/hadess/PowerProfiles", "net.hadess.PowerProfiles", "ActiveProfile", "s", profile])
    profileProcess.running = true
    return true
  }

  function checkLinePower() {
    if (!linePowerProcess.running) linePowerProcess.running = true
  }

  function reloadProfiles() {
    acProfileFile.reload()
    batteryProfileFile.reload()
  }

  function checkBattery() {
    if (!root.engine || !root.configLoaded || !root.batteryPresent) return
    var step = Model.batteryStep({
      onBattery: root.onBattery,
      percentage: root.batteryPercent,
      previous: root.lastBatteryPercent,
      lowFired: root.lowFired,
      criticalFired: root.criticalFired,
      low: root.configState.lowBattery,
      critical: root.configState.criticalBattery,
      previousPlugged: root.lastPluggedPercent,
      highFired: root.highFired,
      high: root.configState.highBattery
    })
    root.lowFired = step.lowFired
    root.criticalFired = step.criticalFired
    root.highFired = step.highFired
    root.lastBatteryPercent = root.onBattery ? root.batteryPercent : -1
    root.lastPluggedPercent = root.onBattery ? -1 : root.batteryPercent
    if (step.runLow) runBatteryAction("low", root.configState.lowBattery.action)
    if (step.runCritical) runBatteryAction("critical", root.configState.criticalBattery.action)
    if (step.runHigh) runBatteryAction("high", root.configState.highBattery.action)
  }

  function runBatteryAction(kind, action) {
    var level = String(root.batteryPercent) + "%"
    var steps = []
    // A reminder to unplug is not urgent; the warnings are.
    var notify = function(headline, description, urgency, glyph) {
      steps.push(TimeLimit.limited("omarchy", ["omarchy-notification-send", "--app-name", "Omapowerplan", "-g", glyph || "󰂃",
        "-u", urgency || "critical", headline, description]))
    }
    if (kind === "low") {
      if (action === "saver" || action === "saver-notify") {
        steps.push(TimeLimit.limited("change", ["busctl", "set-property", "net.hadess.PowerProfiles",
          "/net/hadess/PowerProfiles", "net.hadess.PowerProfiles", "ActiveProfile", "s", "power-saver"]))
      }
      if (action === "notify") notify("Battery low", level + " left")
      if (action === "saver-notify") notify("Battery low", level + " left. Switched to Power saver.")
    } else if (kind === "high") {
      if (action === "notify") notify("Battery at " + level, "Unplug the charger to spare the battery.", "normal", "󰂅")
    } else {
      if (action === "notify") notify("Battery critical", level + " left. Plug in now.")
      // Going to sleep, hibernating and shutting down have no time limit:
      // the request must not be cut while the computer acts on it.
      if (action === "sleep") {
        notify("Battery critical", level + " left. Going to sleep.")
        steps.push(["python3", root.helperPath, "sleep"])
      }
      if (action === "hibernate") {
        notify("Battery critical", level + " left. Hibernating.")
        steps.push(root.hibernateAvailable ? ["systemctl", "hibernate"] : ["python3", root.helperPath, "sleep"])
      }
      if (action === "poweroff") {
        notify("Battery critical", level + " left. Shutting down.")
        steps.push(["systemctl", "poweroff"])
      }
    }
    console.info("omapowerplan: " + kind + " battery at " + level + ", action " + action)
    root.batteryActionQueue = root.batteryActionQueue.concat(steps)
    pumpBatteryActions()
  }

  property var batteryActionQueue: []
  function pumpBatteryActions() {
    if (batteryActionProcess.running || root.batteryActionQueue.length === 0) return
    batteryActionProcess.command = root.batteryActionQueue[0]
    root.batteryActionQueue = root.batteryActionQueue.slice(1)
    batteryActionProcess.running = true
  }

  // The sleep log's steps run one at a time: a wake-up can arrive while the
  // note going in is still being written.
  function runSleepLog(args, step) {
    root.sleepLogQueue = root.sleepLogQueue.concat([{ args: args, step: step || "" }])
    pumpSleepLog()
  }

  function pumpSleepLog() {
    if (sleepLogProcess.running || root.sleepLogQueue.length === 0) return
    var next = root.sleepLogQueue[0]
    root.sleepLogQueue = root.sleepLogQueue.slice(1)
    root.sleepLogStep = next.step
    var command = ["python3", root.helperPath].concat(next.args)
    // The test hibernates while it runs: a time limit counts the time asleep
    // too, and would cut the helper off as the computer comes back.
    sleepLogProcess.command = next.step === "test" ? command : TimeLimit.limited("helper", command)
    sleepLogProcess.running = true
  }

  function takeSleepLog(text) {
    var log = null
    try { log = JSON.parse(String(text)) } catch (error) { log = null }
    root.sleepLogWaiting = !!(log && log.waiting === true)
    if (log && Array.isArray(log.sleeps)) root.sleepLog = log
    if (log && log.test && log.test.told === false) tellHibernateTest(log.test)
  }

  // A test's outcome, as a notification: the computer comes back to the lock
  // screen, or starts fresh, and the panel's line is easy to miss. Told once
  // (sleep-log told); the helper marks an outcome untold when it learns it.
  function tellHibernateTest(test) {
    var message = Model.hibernateTestMessage(test, function(seconds) {
      return Qt.formatDateTime(new Date(Number(seconds) * 1000), "HH:mm")
    })
    if (!message) return
    root.batteryActionQueue = root.batteryActionQueue.concat([
      TimeLimit.limited("omarchy", ["omarchy-notification-send", "--app-name", "Omapowerplan", "-g", message.glyph,
        "-u", message.urgency, message.headline, message.description])
    ])
    pumpBatteryActions()
    // After the run that told it has finished its step.
    Qt.callLater(function() { root.runSleepLog(["sleep-log", "told"]) })
  }

  function finishSleepLogStep(step) {
    if (step === "begin") {
      // The note is on disk (or could not be written): let the sleep go on.
      if (sleepLock.running) sleepLock.running = false
    } else if (step === "read") {
      if (root.sleepLogWaiting && root.wakeReads < root.wakeReadDelays.length) readAfterWakeLater()
      else root.wakeReads = 0
    }
    // A test ends with systemctl's refusal, or once the computer is back.
    var test = root.sleepLog ? root.sleepLog.test : null
    if (step === "test") hibernateTestTimeout.restart()
    if (root.hibernateTesting && step !== "" && (step === "settle" || !(test && test.state === "pending"))) {
      root.hibernateTesting = false
      hibernateTestTimeout.stop()
    }
  }

  // Hibernate now, to see that this computer comes back from it: the same
  // request as the lid's and the critical battery's Hibernate, after the same
  // check. The helper notes the attempt first, so a computer that never
  // comes back is told at the next start (omapowerplan.py test-hibernate).
  function testHibernate() {
    if (!root.engine || !root.hibernateAvailable || root.hibernateTesting) return false
    root.hibernateTesting = true
    runSleepLog(["test-hibernate"], "test")
    return true
  }

  // The service's power source goes along for a computer whose kernel shows
  // no charger; the helper asks the kernel first.
  function sleepLogArguments(step) {
    return ["sleep-log", step, "--on-battery", root.onBattery ? "yes" : "no"]
  }

  function handlePrepareForSleep(starting) {
    if (!root.engine) return
    if (starting) {
      // Asleep again before the last wake-up was read: read it now.
      if (root.wakeReads > 0) {
        wakeReadTimer.stop()
        root.wakeReads = 0
        runSleepLog(sleepLogArguments("end").concat(["--final"]))
      }
      root.sleeping = true
      root.sleepingSince = Date.now()
      hibernateTestTimeout.stop()
      runSleepLog(sleepLogArguments("begin"), "begin")
      return
    }
    root.sleeping = false
    ensureSleepWatch()
    runSleepLog(sleepLogArguments("wake"))
    root.wakeReads = 0
    readAfterWakeLater()
  }

  function readAfterWakeLater() {
    wakeReadTimer.interval = root.wakeReadDelays[root.wakeReads]
    root.wakeReads += 1
    wakeReadTimer.restart()
  }

  function readAfterWake() {
    var last = root.wakeReads >= root.wakeReadDelays.length
    runSleepLog(sleepLogArguments("end").concat(last ? ["--final"] : []), "read")
  }

  // The monitor runs while this copy is the engine; the delay lock too, with
  // a battery to note, except during a sleep, once the note let it go.
  function ensureSleepWatch() {
    if (root.engine !== sleepMonitor.running) sleepMonitor.running = root.engine
    // A wake-up the monitor missed while it restarted: the wall clock, which
    // runs on through a sleep, tells. Seen twice, a wake-up does no harm.
    if (root.sleeping && Date.now() - root.sleepingSince > 60000) handlePrepareForSleep(false)
    if (root.sleeping) return
    var lock = root.engine && root.batteryPresent
    if (lock !== sleepLock.running) sleepLock.running = lock
  }

  function refreshLockState() {
    if (!lockProbe.running) lockProbe.running = true
  }

  function cycleState() {
    return {
      cycleRunning: root.idleCycleRunning,
      idle: idleMonitor.isIdle,
      sessionLocked: root.sessionLocked,
      screensaverWindows: root.screensaverWindowCount,
      graceRunning: screensaverGrace.running || screensaverCloseGrace.running
    }
  }

  // Decide on a fresh lock state: input at the lock screen must not end the cycle.
  function cancelIfUserReturned() {
    if (!root.idleCycleRunning) return
    root.cancelCheckPending = true
    refreshLockState()
  }

  function finishCancelCheck() {
    if (!root.cancelCheckPending) return
    root.cancelCheckPending = false
    if (Model.shouldCancelCycle(cycleState())) cancelIdleCycle()
  }

  // Helper runs are queued: a plug or unplug can arrive while a setting saves.
  // checkSleep: compare systemd's sleep settings with the plan once it is
  // saved, and apply them if they differ (one password prompt).
  function runHelper(arguments, checkSleep) {
    root.helperQueue = root.helperQueue.concat([{ args: arguments, checkSleep: !!checkSleep }])
    pumpHelper()
    return true
  }

  function pumpHelper() {
    if (settingsProcess.running || hibernateConfigProcess.running || root.helperQueue.length === 0) return
    var next = root.helperQueue[0]
    root.helperQueue = root.helperQueue.slice(1)
    root.saving = true
    root.lastError = ""
    root.currentHelperCheck = next.checkSleep
    settingsProcess.command = TimeLimit.limited("helper", ["python3", root.helperPath].concat(next.args))
    settingsProcess.running = true
  }

  // "default" (or anything else) changes the default; "ac" or "battery" only
  // what applies on that power source.
  function sourceArguments(source) {
    var current = ["--current", root.powerSource]
    return Model.sources.indexOf(source) >= 0 ? ["--source", source].concat(current) : current
  }

  function setTimeout(key, seconds, source) {
    if (Model.timeoutKeys.indexOf(key) < 0) return false
    var value = Model.requestedSeconds(seconds)
    if (value < 0) {
      root.lastError = "Ignored an invalid timeout"
      return false
    }
    return runHelper(["set-" + key, String(value)].concat(sourceArguments(source)))
  }

  function setScreensaver(seconds, source) { return setTimeout("screensaver", seconds, source) }
  function setDisplay(seconds, source) { return setTimeout("display", seconds, source) }
  function setLock(seconds, source) { return setTimeout("lock", seconds, source) }
  function setSleep(seconds, source) { return setTimeout("sleep", seconds, source) }

  // value: 0 (Off), seconds of sleep before hibernating, or "low-battery".
  function setHibernate(value, source) {
    var requested = Model.requestedHibernate(value)
    if (requested === -1) {
      root.lastError = "Ignored an invalid hibernate setting"
      return false
    }
    // The choice is one system setting, held by On battery (or the default);
    // Plugged in can only turn it off, or follow On battery (inherit).
    if (source === "ac" && requested !== 0) {
      root.lastError = "The hibernate delay is system-wide; Plugged in can only turn it off or follow On battery"
      return false
    }
    if (requested !== 0 && !root.suspendThenHibernateAvailable) {
      root.lastError = "Hibernation is not available on this computer"
      return false
    }
    if (requested === Model.hibernateLowBattery && !root.batteryPresent) {
      root.lastError = "Hibernating on low battery needs a battery"
      return false
    }
    var target = Model.sources.indexOf(source) >= 0 ? source : "default"
    return runHelper(["set-hibernate", String(requested)].concat(sourceArguments(target)), true)
  }

  function checkSleepConfig(applyIfNeeded) {
    if (applyIfNeeded) root.applySleepConfigWanted = true
    if (sleepCheckProcess.running) {
      root.sleepCheckPending = true
      return
    }
    sleepCheckProcess.command = TimeLimit.limited("helper", ["python3", root.helperPath, "hibernate-check",
      "--battery", root.batteryPresent ? "yes" : "no"])
    sleepCheckProcess.running = true
  }

  // Write systemd's sleep settings for the plan (and remove Sandman's), asking
  // for the administrator password. Model.sleepConfigScript is the whole of
  // what runs as root: the system's own tools, no file from this folder.
  function applySleepConfig() {
    var status = root.sleepConfigStatus
    if (!status || !status.known || hibernateConfigProcess.running) return false
    var desired = status.desired
    var delay = desired ? String(desired.delay) : "0"
    var onAc = !(desired && desired.onAC === false)
    root.lastError = ""
    root.applyingSleepConfig = true
    // No time limit: pkexec waits for the user to type the password.
    hibernateConfigProcess.command = Model.sleepConfigCommand(delay, onAc)
    hibernateConfigProcess.running = true
    return true
  }

  function diagnoseHibernation() {
    if (!hibernateDiagnosticProcess.running) hibernateDiagnosticProcess.running = true
  }

  // Omarchy's own setup, in a terminal: it asks for the password, shows how
  // much disk it will use, rebuilds the boot image and offers to restart.
  // Detached and waiting for the user, so it has no time limit.
  function setUpHibernation() {
    if (!root.hibernateSetupAvailable) return false
    Quickshell.execDetached(["env", "-u", "MALLOC_CONF", "bash", "-lc", 'exec "$@"', "bash",
      "omarchy-launch-floating-terminal-with-presentation", "omarchy-hibernation-setup"])
    root.hibernateSetupStarted = true
    return true
  }

  function setLid(action, source) {
    var value = String(action)
    if (Model.lidActions.indexOf(value) < 0) {
      root.lastError = "Ignored an invalid lid action"
      return false
    }
    return runHelper(["set-lid", value].concat(sourceArguments(source)))
  }

  // value: "unchanged", "off" or a percent. The helper sets the light when
  // the change is to the source in use, and on each plug or unplug ("apply").
  function setKeyboard(value, source) {
    var requested = Model.requestedKeyboard(value)
    if (requested === -1) {
      root.lastError = "Ignored an invalid keyboard light setting"
      return false
    }
    return runHelper(["set-keyboard", String(requested)].concat(sourceArguments(source)))
  }

  // Let a power source follow the default again.
  function inherit(key, source) {
    if (Model.sources.indexOf(source) < 0) return false
    if (Model.timeoutKeys.concat(["hibernate", "lid", "keyboard"]).indexOf(key) < 0) return false
    return runHelper(["inherit", key, "--source", source, "--current", root.powerSource], key === "hibernate")
  }

  function setBatteryRule(kind, level, action) {
    if (Object.keys(Model.batteryActions).indexOf(kind) < 0) return false
    var args = ["set-battery-rule", kind]
    if (level >= 0) args = args.concat(["--level", String(Math.round(level))])
    if (action) args = args.concat(["--action", String(action)])
    return runHelper(args)
  }

  // ---------- The battery's charge limit in the firmware ----------
  // The thresholds the battery holds and the backend that can change them
  // (omapowerplan.py charge-limit; ChargeLimit.js). Read at start, on each
  // refresh and after each Apply….
  property var chargeLimitInfo: null
  property bool chargeLimitReadPending: false
  property bool applyingChargeLimit: false
  // The limit being applied, and pkexec's exit code once it has ended.
  property var chargeLimitAsked: null
  property int chargeLimitExitCode: -1
  // How the last Apply… ended: "", "applied", "different", "cancelled" or
  // "failed" (ChargeLimit.outcome).
  property string chargeLimitResult: ""

  function readChargeLimit() {
    if (chargeLimitProcess.running) {
      root.chargeLimitReadPending = true
      return
    }
    chargeLimitProcess.running = true
  }

  // Ask for the password and set the limit in the firmware: end 100 is Off,
  // start 0 none. The backend's fixed script (ChargeLimit.js) is the whole of
  // what runs as root. Only ever on the user's request: nothing is applied
  // again at startup, even where the hardware forgets.
  function setChargeLimit(end, start) {
    if (chargeLimitApplyProcess.running) return false
    var info = root.chargeLimitInfo
    var command = ChargeLimit.command(info, end, start)
    if (!command) {
      console.warn("omapowerplan: ignored a charge limit this battery does not take: " + end + " " + start)
      return false
    }
    root.chargeLimitResult = ""
    root.chargeLimitAsked = ChargeLimit.request(info, end, start)
    root.chargeLimitExitCode = -1
    root.applyingChargeLimit = true
    // No time limit: pkexec waits for the user to type the password.
    chargeLimitApplyProcess.command = command
    chargeLimitApplyProcess.running = true
    return true
  }

  // Once the thresholds have been read again: say how it went, and save the
  // limit when the battery holds what was asked.
  function finishChargeLimit() {
    var info = root.chargeLimitInfo
    var asked = root.chargeLimitAsked
    var result = ChargeLimit.outcome(root.chargeLimitExitCode, asked, ChargeLimit.actual(info))
    if (result === "applied")
      runHelper(["set-charge-limit", String(asked.end), String(asked.start),
        "--backend", String(info.backend), "--battery", String(info.battery)])
    root.chargeLimitResult = result
    root.chargeLimitExitCode = -1
    root.applyingChargeLimit = false
  }

  function refresh() {
    configFile.reload()
    reloadProfiles()
    diagnoseHibernation()
    if (root.configLoaded) checkSleepConfig(false)
    if (!root.applyingChargeLimit) root.chargeLimitResult = ""
    readChargeLimit()
  }

  function rearmIdleMonitor() {
    cancelIdleCycle()
    if (!root.cycleEnabled) return
    root.idleMonitorRearming = true
    Qt.callLater(function() { root.idleMonitorRearming = false })
  }

  function resetScreensaverWindows() {
    root.screensaverWindows = ({})
    root.screensaverWindowCount = 0
  }

  function setScreensaverWindow(address, visible) {
    var key = String(address || "")
    if (!key) return
    var next = Object.assign({}, root.screensaverWindows)
    if (visible) next[key] = true
    else delete next[key]
    root.screensaverWindows = next
    root.screensaverWindowCount = Object.keys(next).length
  }

  function eventParts(event, count) {
    try {
      if (event && event.parse) return event.parse(count)
    } catch (error) {
    }
    return String(event && event.data ? event.data : "").split(",")
  }

  function handleHyprlandEvent(event) {
    var name = String(event && event.name ? event.name : "")
    var parts = eventParts(event, name === "openwindow" ? 4 : 1)
    if (name === "openwindow" && String(parts[2] || "") === root.screensaverClass) {
      setScreensaverWindow(parts[0], true)
      screensaverGrace.stop()
    } else if (name === "closewindow" && root.screensaverWindows[String(parts[0] || "")]) {
      setScreensaverWindow(parts[0], false)
      if (root.screensaverWindowCount === 0) screensaverCloseGrace.restart()
    }
  }

  function refreshStayAwakeState() {
    if (!stayAwakeProbe.running) stayAwakeProbe.running = true
  }

  function applyStayAwake(value) {
    root.stayAwake = !!value
    root.stayAwakeStateLoaded = true
  }

  function startIdleCycle() {
    if (!root.engine || !root.cycleEnabled || root.idleCycleRunning) return
    root.idleCycleRunning = true
    refreshLockState()
    resetScreensaverWindows()

    // Omarchy starts the screensaver at the screensaver boundary. It briefly
    // reports compositor activity while opening, so allow its window event to
    // arrive before deciding that the user really returned. Arm the grace now if
    // the screensaver is the first stage, otherwise schedule it for the later
    // screensaver boundary (e.g. Display=2m, Screensaver=5m) so launching it
    // then does not cancel the cycle and turn the displays back on.
    if (root.screensaverSeconds > 0) {
      if (root.firstIdleSeconds === root.screensaverSeconds) screensaverGrace.restart()
      else screensaverBoundaryTimer.restart()
    }

    if (root.displayEnabled) {
      if (root.displayDelaySeconds === 0) turnDisplaysOff()
      else displayTimer.restart()
    }

    if (root.sleepEnabled) {
      if (root.sleepDelaySeconds === 0) requestSuspend()
      else sleepTimer.restart()
    }
  }

  function cancelIdleCycle() {
    displayTimer.stop()
    sleepTimer.stop()
    screensaverGrace.stop()
    screensaverCloseGrace.stop()
    screensaverBoundaryTimer.stop()
    root.idleCycleRunning = false
    resetScreensaverWindows()
    if (root.displaysOff) turnDisplaysOn()
  }

  function handleIdleChanged() {
    if (idleMonitor.isIdle) startIdleCycle()
    else cancelIfUserReturned()
  }

  onSessionLockedChanged: if (!root.sessionLocked && root.idleCycleRunning) cancelIdleCycle()
  // Bring Omarchy's screensaver and lock, and the keyboard light, in line with
  // the source, and let the battery rules see the change (plugging in re-arms
  // them).
  onPowerSourceChanged: {
    if (root.configLoaded && root.engine) runHelper(["apply", "--current", root.powerSource])
    // Omarchy switches the profile on UPower's word; when UPower missed the
    // change, switch to the source's profile here.
    if (root.engine && root.onBattery !== root.upowerOnBattery && !profileProcess.running) {
      profileProcess.command = TimeLimit.limited("change", ["omarchy-powerprofiles-set", root.powerSource])
      profileProcess.running = true
    }
    checkBattery()
  }
  onSourceInDoubtChanged: {
    if (root.sourceInDoubt) checkLinePower()
    else root.chargerGone = false
  }
  onBatteryPercentChanged: checkBattery()
  // What systemd has to hold depends on whether there is a battery.
  onBatteryPresentChanged: if (root.configLoaded) checkSleepConfig(false)

  function claimEngine() {
    if (!OmapowerplanBridge.Bridge.service) OmapowerplanBridge.Bridge.service = root
  }

  function startEngine() {
    if (root.engineStarted) return
    root.engineStarted = true
    initializeProcess.running = true
    // A note left by a shell that stopped during or right after a sleep.
    runSleepLog(["sleep-log", "recover"])
    ensureSleepWatch()
  }

  onEngineChanged: if (root.engine) startEngine()

  Component.onCompleted: {
    OmapowerplanBridge.Bridge.copies += 1
    claimEngine()
    if (!root.engine) console.info("omapowerplan: another Omapowerplan service runs in this shell; this copy stays idle")
    refreshLockState()
    refreshStayAwakeState()
  }

  Connections {
    target: OmapowerplanBridge.Bridge
    function onServiceChanged() { root.claimEngine() }
  }

  Component.onDestruction: {
    OmapowerplanBridge.Bridge.copies -= 1
    if (OmapowerplanBridge.Bridge.service === root) OmapowerplanBridge.Bridge.service = null
  }

  function turnDisplaysOff() {
    if (!root.displayEnabled || !root.idleAllowed || displayOffProcess.running) return
    root.displaysOff = true
    root.lastError = ""
    displayOffProcess.running = true
  }

  function turnDisplaysOn() {
    root.displaysOff = false
    if (displayOnProcess.running) return
    displayOnProcess.running = true
  }

  function requestSuspend() {
    if (!root.sleepEnabled || !root.idleAllowed || suspendProcess.running) return
    root.suspendPending = true
    root.lastError = ""
    // --idle: back off while an application holds a sleep inhibitor. No time
    // limit: the request must not be cut while the computer goes to sleep.
    suspendProcess.command = ["python3", root.helperPath, "sleep", "--idle"]
      .concat(root.hibernateAfterSleep ? ["--hibernate-after"] : [])
    suspendProcess.running = true
  }

  // Quickshell's IdleMonitor does not re-register its idle notification when
  // only `timeout` changes. Toggle it off and back on so changed settings take
  // effect without requiring an omarchy-shell restart.
  onScreensaverSecondsChanged: rearmIdleMonitor()
  onDisplaySecondsChanged: rearmIdleMonitor()
  onSleepSecondsChanged: rearmIdleMonitor()
  // Toggling Stay Awake cancels any pending stage and starts a fresh idle period.
  onCycleEnabledChanged: rearmIdleMonitor()

  LidService {
    id: lidService
    // "system" leaves the lid to logind and holds no inhibitor.
    action: root.engine ? root.lidAction : "system"
    hibernateAfterSleep: root.hibernateAfterSleep
    helperPath: root.helperPath
    onErrorOccurred: function(message) { root.lastError = message }
  }

  // The output of a one-off command is read once it has exited (the stream
  // ends first): a run stopped at its time limit leaves the last values as
  // they were, and whatever it printed is not read.
  Process {
    id: hibernateDiagnosticProcess
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "diagnose-hibernate"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("hibernateDiagnosticProcess", hibernateDiagnosticProcess, exitCode, exitStatus)) return
      try {
        var result = JSON.parse(String(hibernateDiagnosticProcess.stdout.text))
        root.hibernateDiagnostic = String(result.summary || "")
        root.hibernateReason = String(result.reason || "unknown")
        root.hibernateSetupAvailable = result.setup === true
      } catch (error) {
        root.hibernateDiagnostic = ""
        root.hibernateReason = "unknown"
        root.hibernateSetupAvailable = false
      }
    }
    Component.onCompleted: running = true
  }

  Process {
    id: sleepCheckProcess
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      var timedOut = OmapowerplanBridge.Bridge.timedOut("sleepCheckProcess", sleepCheckProcess, exitCode, exitStatus)
      var status = root.sleepConfigStatus
      if (!timedOut) {
        try { status = JSON.parse(String(sleepCheckProcess.stdout.text)) } catch (error) { status = null }
        root.sleepConfigStatus = status
      }
      if (root.sleepCheckPending) {
        root.sleepCheckPending = false
        Qt.callLater(function() { root.checkSleepConfig(false) })
        return
      }
      var wanted = root.applySleepConfigWanted
      root.applySleepConfigWanted = false
      // A hibernate change waited on this check to be written to systemd.
      if (timedOut && wanted)
        root.lastError = "The hibernate setting may not be applied yet: checking it took too long"
      else if (wanted && status && status.known && !status.matches && status.fixable) root.applySleepConfig()
    }
  }

  Process {
    id: initializeProcess
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "init"])
    stdout: StdioCollector { waitForEnd: true }
    // Started by startEngine(), so an idle copy never writes the settings.
    onExited: function(exitCode, exitStatus) {
      if (!OmapowerplanBridge.Bridge.timedOut("initializeProcess", initializeProcess, exitCode, exitStatus))
        root.configState = Model.parseConfig(initializeProcess.stdout.text)
      if (exitCode !== 0) root.lastError = "Could not initialize Omapowerplan settings"
      root.configLoaded = true
      configFile.reload()
      root.runHelper(["apply", "--current", root.powerSource])
      root.checkBattery()
      root.checkSleepConfig(false)
    }
  }

  // No time limit (see applySleepConfig).
  Process {
    id: hibernateConfigProcess
    stderr: SplitParser { onRead: function(line) { console.info("omapowerplan: " + line) } }
    onExited: function(exitCode) {
      root.applyingSleepConfig = false
      // pkexec: 126 when the prompt was dismissed, 127 when it was refused.
      if (exitCode === 126 || exitCode === 127)
        root.lastError = "The hibernate setting is not applied yet: the password prompt was cancelled"
      else if (exitCode !== 0)
        root.lastError = "Could not change the system hibernate setting"
      root.checkSleepConfig(false)
      Qt.callLater(root.pumpHelper)
    }
  }

  Process {
    id: settingsProcess
    stdout: StdioCollector { waitForEnd: true }
    stderr: SplitParser { onRead: function(line) { console.info(line) } }
    onExited: function(exitCode, exitStatus) {
      var timedOut = OmapowerplanBridge.Bridge.timedOut("settingsProcess", settingsProcess, exitCode, exitStatus)
      var output = String(settingsProcess.stdout.text)
      if (!timedOut && output.trim() !== "") root.configState = Model.parseConfig(output)
      root.saving = false
      // The file is read again below, so the panel shows what was saved.
      if (timedOut) root.lastError = "Saving that setting took too long and was stopped"
      else if (exitCode !== 0) root.lastError = "Could not save that setting"
      else if (root.currentHelperCheck) root.checkSleepConfig(true)
      root.currentHelperCheck = false
      configFile.reload()
      // Deferred: the process still reports running while it signals exit.
      Qt.callLater(root.pumpHelper)
    }
  }

  FileView {
    id: configFile
    path: root.configPath
    watchChanges: true
    printErrors: false
    onLoaded: root.configState = Model.parseConfig(text())
    onFileChanged: reload()
  }

  Process {
    id: profileListProcess
    command: TimeLimit.limited("omarchy", ["omarchy-powerprofiles-list"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("profileListProcess", profileListProcess, exitCode, exitStatus)) return
      var names = String(profileListProcess.stdout.text).split("\n").map(function(line) { return line.trim() })
        .filter(function(line) { return line !== "" })
      if (names.length > 0) root.availableProfiles = names
    }
    Component.onCompleted: running = true
  }

  FileView {
    id: acProfileFile
    path: root.profileStateDir + "/ac"
    printErrors: false
    onLoaded: root.storedAcProfile = text().trim()
    onLoadFailed: root.storedAcProfile = ""
  }

  FileView {
    id: batteryProfileFile
    path: root.profileStateDir + "/battery"
    printErrors: false
    onLoaded: root.storedBatteryProfile = text().trim()
    onLoadFailed: root.storedBatteryProfile = ""
  }

  Process {
    id: linePowerProcess
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "line-power"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("linePowerProcess", linePowerProcess, exitCode, exitStatus)) return
      var result = null
      try { result = JSON.parse(String(linePowerProcess.stdout.text)) } catch (error) { result = null }
      var gone = !!(result && result.known && !result.online)
      if (gone && !root.chargerGone) console.info("omapowerplan: UPower says plugged in, but no charger is online; using the battery plan")
      root.chargerGone = root.sourceInDoubt && gone
    }
  }

  // Keep asking while in doubt: the firmware may notice a late unplug, and a
  // weak charger can be plugged in while the battery still discharges.
  Timer {
    interval: 30000
    repeat: true
    running: root.sourceInDoubt
    onTriggered: root.checkLinePower()
  }

  Process {
    id: chargeLimitProcess
    command: TimeLimit.limited("helper", ["python3", root.helperPath, "charge-limit"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      if (!OmapowerplanBridge.Bridge.timedOut("chargeLimitProcess", chargeLimitProcess, exitCode, exitStatus)) {
        try { root.chargeLimitInfo = JSON.parse(String(chargeLimitProcess.stdout.text)) || null } catch (error) { root.chargeLimitInfo = null }
      }
      // A read that began before the write ended may hold the old values.
      if (root.chargeLimitReadPending) {
        root.chargeLimitReadPending = false
        Qt.callLater(root.readChargeLimit)
        return
      }
      if (root.applyingChargeLimit && root.chargeLimitExitCode >= 0) root.finishChargeLimit()
    }
    Component.onCompleted: running = true
  }

  // No time limit (see setChargeLimit).
  Process {
    id: chargeLimitApplyProcess
    stderr: SplitParser { onRead: function(line) { console.info("omapowerplan: " + line) } }
    onExited: function(exitCode) {
      root.chargeLimitExitCode = exitCode
      // Then show what the battery holds, not what was asked.
      root.readChargeLimit()
    }
  }

  Process {
    id: profileProcess
    stderr: SplitParser { onRead: function(line) { console.info("omapowerplan: " + line) } }
    onExited: function(exitCode, exitStatus) {
      if (OmapowerplanBridge.Bridge.timedOut("profileProcess", profileProcess, exitCode, exitStatus))
        root.profileError = "Changing the power profile took too long and was stopped"
      else if (exitCode !== 0) root.profileError = "Could not change the power profile"
      root.reloadProfiles()
    }
  }

  // Another tool (Omarchy's menu, a keybinding) can save the profile for the
  // source in use; it does so while switching, so a switch is the cue.
  Connections {
    target: PowerProfiles
    function onProfileChanged() { root.reloadProfiles() }
  }

  Process {
    id: batteryActionProcess
    stderr: SplitParser { onRead: function(line) { console.info("omapowerplan: " + line) } }
    onExited: function(exitCode, exitStatus) {
      OmapowerplanBridge.Bridge.timedOut("batteryActionProcess", batteryActionProcess, exitCode, exitStatus)
      Qt.callLater(root.pumpBatteryActions)
    }
  }

  Process {
    id: stayAwakeProbe
    // Create the directory so the watcher below has something to watch.
    command: TimeLimit.limited("query", ["sh", "-c", "mkdir -p \"$1\" && test -e \"$2\"", "sh",
      root.stayAwakeStateDir, root.stayAwakeStatePath])
    onExited: function(exitCode, exitStatus) {
      // Stopped at its time limit, Stay Awake stays as it was (or unknown).
      if (!OmapowerplanBridge.Bridge.timedOut("stayAwakeProbe", stayAwakeProbe, exitCode, exitStatus))
        root.applyStayAwake(exitCode === 0)
      stayAwakeDirWatcher.reload()
    }
  }

  // Watch the directory: the flag file itself is created and deleted.
  FileView {
    id: stayAwakeDirWatcher
    path: root.stayAwakeStateDir
    watchChanges: true
    printErrors: false
    onFileChanged: root.refreshStayAwakeState()
  }

  // Fallback for missed watch events, e.g. if the directory is recreated.
  Timer {
    interval: 30000
    repeat: true
    running: true
    onTriggered: root.refreshStayAwakeState()
  }

  IdleMonitor {
    id: idleMonitor
    enabled: root.engine && root.cycleEnabled && !root.idleMonitorRearming
    timeout: root.firstIdleSeconds
    respectInhibitors: true
    onIsIdleChanged: root.handleIdleChanged()
  }

  Timer {
    id: displayTimer
    interval: root.displayDelaySeconds * 1000
    repeat: false
    onTriggered: root.turnDisplaysOff()
  }

  Timer {
    id: sleepTimer
    interval: root.sleepDelaySeconds * 1000
    repeat: false
    onTriggered: root.requestSuspend()
  }

  Timer {
    id: screensaverGrace
    interval: 3000
    repeat: false
    onTriggered: root.cancelIfUserReturned()
  }

  // Hyprland can announce the screensaver closing before Omarchy reports the lock.
  Timer {
    id: screensaverCloseGrace
    interval: 1500
    repeat: false
    onTriggered: root.cancelIfUserReturned()
  }

  // When the screensaver boundary comes after the first idle stage (e.g. displays
  // off before the screensaver), arm the grace as that boundary arrives so the
  // screensaver launch's brief activity does not cancel the cycle.
  Timer {
    id: screensaverBoundaryTimer
    interval: Math.max(0, root.screensaverSeconds - root.firstIdleSeconds) * 1000
    repeat: false
    onTriggered: if (root.idleCycleRunning) screensaverGrace.restart()
  }

  Process {
    id: lockProbe
    command: TimeLimit.limited("omarchy", ["omarchy-shell", "lock", "isLocked"])
    stdout: StdioCollector { waitForEnd: true }
    onExited: function(exitCode, exitStatus) {
      // Stopped at its time limit, the last known state decides.
      if (!OmapowerplanBridge.Bridge.timedOut("lockProbe", lockProbe, exitCode, exitStatus))
        root.sessionLocked = String(lockProbe.stdout.text).trim() === "true"
      root.finishCancelCheck()
    }
  }

  // Only an unlock needs watching: it ends the cycle (onSessionLockedChanged).
  Timer {
    interval: 5000
    repeat: true
    running: root.idleCycleRunning && root.sessionLocked
    onTriggered: root.refreshLockState()
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) { root.handleHyprlandEvent(event) }
  }

  // Hyprland's Lua config parses `hyprctl dispatch` args as Lua, so the classic
  // `dpms off` form is a syntax error there; use the `hl.dsp` shorthand and fall
  // back to the classic form for older Hyprland, mirroring omarchy-launch-screensaver.
  // The action MUST be passed as a table (`{ action = "off" }`); a bare string is
  // treated as the default *toggle*, so an explicit "on" after input already woke
  // the displays would toggle them back off.
  Process {
    id: displayOffProcess
    command: TimeLimit.limited("change", ["bash", "-lc", "hyprctl dispatch 'hl.dsp.dpms({ action = \"off\" })' || hyprctl dispatch dpms off"])
    onExited: function(exitCode, exitStatus) {
      OmapowerplanBridge.Bridge.timedOut("displayOffProcess", displayOffProcess, exitCode, exitStatus)
      if (exitCode !== 0) {
        root.displaysOff = false
        root.lastError = "Could not turn the displays off"
      }
    }
  }

  Process {
    id: displayOnProcess
    command: TimeLimit.limited("change", ["bash", "-lc", "hyprctl dispatch 'hl.dsp.dpms({ action = \"on\" })' || hyprctl dispatch dpms on"])
    onExited: function(exitCode, exitStatus) {
      OmapowerplanBridge.Bridge.timedOut("displayOnProcess", displayOnProcess, exitCode, exitStatus)
      lidService.reapplyAfterGlobalDisplayOn()
    }
  }

  // No time limit (see requestSuspend).
  Process {
    id: suspendProcess
    command: ["systemctl", "suspend"]
    // Say in the shell log why sleep did not happen, e.g. which inhibitor held it off.
    stderr: SplitParser { onRead: function(line) { console.info(line) } }
    onExited: function(exitCode) {
      root.suspendPending = false
      root.cancelIdleCycle()
      if (exitCode !== 0)
        root.lastError = root.hibernateAfterSleep
          ? "Suspend then hibernate was blocked or unavailable"
          : "Sleep was blocked by the system or an application"
    }
  }

  // logind's announcements of every sleep and wake-up: the plugin's own, a lid
  // left to Omarchy, Suspend from Omarchy's menu. Not LidService's monitor:
  // that one runs only while a lid action is set, inside a lock that changes
  // with it. It and the sleep lock below run as long as the shell does, so
  // neither has a time limit.
  Process {
    id: sleepMonitor
    command: ["gdbus", "monitor", "--system", "--dest", "org.freedesktop.login1", "--object-path", "/org/freedesktop/login1"]
    stdout: SplitParser {
      onRead: function(line) {
        var text = String(line)
        if (text.indexOf(".PrepareForSleep (") >= 0) root.handlePrepareForSleep(text.indexOf("(true") >= 0)
      }
    }
  }

  Process {
    id: sleepLock
    command: ["systemd-inhibit", "--what=sleep", "--mode=delay", "--who=Omapowerplan",
      "--why=Note the battery level before sleeping", "sleep", "infinity"]
  }

  // Starts the monitor and the lock, and again if either ends.
  Timer {
    interval: 5000
    repeat: true
    running: true
    onTriggered: root.ensureSleepWatch()
  }

  Process {
    id: sleepLogProcess
    stdout: StdioCollector { waitForEnd: true }
    stderr: SplitParser { onRead: function(line) { console.info(line) } }
    onExited: function(exitCode, exitStatus) {
      // The step first: taking the log can queue the next run.
      var step = root.sleepLogStep
      root.sleepLogStep = ""
      // A run cut off keeps the log as it was, but its step still finishes:
      // the sleep it holds back must go on.
      if (!OmapowerplanBridge.Bridge.timedOut("sleepLogProcess", sleepLogProcess, exitCode, exitStatus))
        root.takeSleepLog(sleepLogProcess.stdout.text)
      // Deferred: the process still reports running while it signals exit.
      Qt.callLater(function() {
        root.finishSleepLogStep(step)
        root.pumpSleepLog()
      })
    }
  }

  Timer {
    id: wakeReadTimer
    repeat: false
    onTriggered: root.readAfterWake()
  }

  // A test systemctl took but no sleep followed: the helper looks in the
  // journal, in case the monitor missed it, and else calls the test lost.
  Timer {
    id: hibernateTestTimeout
    interval: 150000
    repeat: false
    onTriggered: if (!root.sleeping) root.runSleepLog(["sleep-log", "recover"], "settle")
  }

  IpcHandler {
    target: "olandese.omapowerplan"
    enabled: root.engine

    function status(): string {
      return JSON.stringify({
        serviceCopies: OmapowerplanBridge.Bridge.copies,
        powerSource: root.powerSource,
        upowerOnBattery: root.upowerOnBattery,
        chargerGone: root.chargerGone,
        batteryPercent: root.batteryPercent,
        // The charge limit in the firmware: the backend, what it takes, what
        // the battery holds and what was last applied (ChargeLimit.status).
        chargeLimit: ChargeLimit.status(root.chargeLimitInfo, root.configState.chargeLimit,
          root.applyingChargeLimit, root.chargeLimitResult),
        config: root.configState,
        effective: root.effective,
        profiles: { available: root.availableProfiles, active: root.activeProfile,
          plan: root.planProfile, overridden: root.profileOverridden,
          ac: root.profileFor("ac"), battery: root.profileFor("battery") },
        lowFired: root.lowFired,
        criticalFired: root.criticalFired,
        highFired: root.highFired,
        lidPresent: root.lidPresent,
        lidClosed: root.lidClosed,
        internalDisplay: root.internalDisplay,
        hibernateAvailable: root.hibernateAvailable,
        suspendThenHibernateAvailable: root.suspendThenHibernateAvailable,
        // Why hibernation is unavailable: nothing once logind offers it.
        hibernateDiagnostic: root.hibernateAvailable ? "" : root.hibernateDiagnostic,
        hibernateReason: root.hibernateAvailable ? "" : root.hibernateReason,
        hibernateSetupAvailable: root.hibernateSetupAvailable,
        hibernateAfterSleep: root.hibernateAfterSleep,
        sleepConfig: root.sleepConfigStatus,
        // The last sleeps, oldest first, and what light sleep typically costs.
        sleeps: root.sleepLog ? root.sleepLog.sleeps : [],
        lightSleepDrain: Model.lightSleepDrain(root.sleepLog ? root.sleepLog.sleeps : []),
        // The last hibernation test: state "pending", "resumed", "refused",
        // "failed", "no-resume" or "lost".
        hibernateTest: root.sleepLog ? root.sleepLog.test : null,
        hibernateTesting: root.hibernateTesting,
        idle: idleMonitor.isIdle,
        sessionLocked: root.sessionLocked,
        stayAwake: root.stayAwake,
        stayAwakeStateLoaded: root.stayAwakeStateLoaded,
        idleMonitoringEnabled: root.cycleEnabled,
        idleCycleRunning: root.idleCycleRunning,
        displayDelay: root.displayDelaySeconds,
        displaysOff: root.displaysOff,
        sleepDelay: root.sleepDelaySeconds,
        screensaverWindows: root.screensaverWindowCount,
        saving: root.saving,
        suspendPending: root.suspendPending,
        // Commands stopped at their time limit: a count for each, and the last.
        timeLimitHits: OmapowerplanBridge.Bridge.timeLimitHits,
        error: root.lastError
      })
    }

    // source: "default", "ac" or "battery".
    function set(key: string, value: string, source: string): bool {
      if (key === "lid") return root.setLid(value, source)
      if (key === "hibernate") return root.setHibernate(value, source)
      if (key === "keyboard") return root.setKeyboard(value, source)
      return root.setTimeout(key, Number(value), source)
    }
    function inherit(key: string, source: string): bool { return root.inherit(key, source) }
    function setPowerProfile(source: string, profile: string): bool { return root.setPowerProfile(source, profile) }
    // Switch now without changing the plan (until the next plug or unplug).
    function overrideProfile(profile: string): bool { return root.overrideProfile(profile) }
    // kind: low, critical or high; level -1 or action "" keeps that part.
    function setBatteryRule(kind: string, level: int, action: string): bool { return root.setBatteryRule(kind, level, action) }
    // The battery's charge limit in the firmware: stop at end (100: Off),
    // start again below start (0: none). Asks for the password; saved once applied.
    function setChargeLimit(end: int, start: int): bool { return root.setChargeLimit(end, start) }
    // bool, not void: qmllint (Qt 6.12) exits 255 on any `: void` annotation.
    function refresh(): bool { root.refresh(); return true }
    // Write systemd's sleep settings for the plan (asks for the password).
    function applyHibernate(): bool { return root.applySleepConfig() }
    function setUpHibernation(): bool { return root.setUpHibernation() }
    // Hibernate now, to test it; status() then says how it went.
    function testHibernate(): bool { return root.testHibernate() }
  }
}
