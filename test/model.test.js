const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const test = require("node:test");

const source = fs.readFileSync(new URL("../Model.js", `file://${__dirname}/`), "utf8")
  .replace(/^\.pragma library\s*/m, "");
const model = {};
vm.createContext(model);
vm.runInContext(source, model);

test("parseConfig normalizes persisted values", () => {
  assert.deepEqual(
    JSON.parse(JSON.stringify(model.parseConfig('{"screensaver":600,"display":120,"lock":900,"sleep":3600}'))),
    { screensaver: 600, display: 120, lock: 900, sleep: 3600, hibernate: 0, lid: "system", keyboard: "unchanged", ac: {}, battery: {}, lowBattery: { level: 20, action: "nothing" }, criticalBattery: { level: 5, action: "nothing" }, highBattery: { level: 80, action: "nothing" } }
  );
  assert.deepEqual(
    JSON.parse(JSON.stringify(model.parseConfig("broken"))),
    { screensaver: 150, display: 0, lock: 300, sleep: 0, hibernate: 0, lid: "system", keyboard: "unchanged", ac: {}, battery: {}, lowBattery: { level: 20, action: "nothing" }, criticalBattery: { level: 5, action: "nothing" }, highBattery: { level: 80, action: "nothing" } }
  );
});

test("lid actions are normalized and labelled", () => {
  assert.equal(model.normalizedLidAction("display"), "display");
  assert.equal(model.normalizedLidAction("invalid"), "system");
  assert.equal(model.lidActionLabel("nothing"), "Do nothing");
  assert.equal(model.lidActionLabel("system"), "System default");
  assert.equal(model.parseConfig('{"lid":"hibernate"}').lid, "hibernate");
});

test("formatDuration produces compact labels", () => {
  assert.equal(model.formatDuration(0), "Off");
  assert.equal(model.formatDuration(300), "5 min");
  assert.equal(model.formatDuration(3600), "1 hour");
  assert.equal(model.formatDuration(7200), "2 hours");
});

test("requestedSeconds rejects unusable values instead of coercing to Off", () => {
  assert.equal(model.requestedSeconds(-5), -1);
  assert.equal(model.requestedSeconds("nonsense"), -1);
  assert.equal(model.requestedSeconds(Infinity), -1);
  // 0 is only ever Off when the caller asks for it explicitly.
  assert.equal(model.requestedSeconds(0), 0);
  assert.equal(model.requestedSeconds(900), 900);
});

test("requestedSeconds rejects oversized values rather than clamping them", () => {
  // Clamping would turn an absurd setLock into a seven-day timeout, the same
  // silent weakening this guard exists to prevent. Reject, as the CLI does.
  assert.equal(model.requestedSeconds(2000000000), -1);
  assert.equal(model.requestedSeconds(model.maxTimeoutSeconds + 1), -1);
  assert.equal(model.requestedSeconds(model.maxTimeoutSeconds), model.maxTimeoutSeconds);
});

test("normalizedSeconds clamps persisted values below the 32-bit overflow", () => {
  // A config written before the bounds existed has no caller to reject to.
  assert.equal(model.normalizedSeconds(2000000000, 0, true), model.maxTimeoutSeconds);
  assert.ok(model.maxTimeoutSeconds * 1000 < 2147483647);
});

test("parseConfig bounds oversized persisted values", () => {
  const parsed = model.parseConfig('{"screensaver":150,"lock":300,"sleep":2000000000}');
  assert.equal(parsed.sleep, model.maxTimeoutSeconds);
  assert.ok(parsed.sleep * 1000 < 2147483647);
});

test("statusSummary includes all stages", () => {
  assert.equal(
    model.statusSummary(300, 120, 600, 1800, 7200),
    "Screen 5 min · Displays 2 min · Lock 10 min · Sleep 30 min · Hibernate +2 hours"
  );
});

test("parseConfig normalizes the hibernate-after-sleep delay", () => {
  assert.equal(model.parseConfig('{"hibernate":7200}').hibernate, 7200);
  assert.equal(model.parseConfig('{"hibernate":-1}').hibernate, 0);
});

test("shouldCancelCycle only treats a real user return as a cancel", () => {
  const running = {
    cycleRunning: true, idle: false, sessionLocked: false,
    screensaverWindows: 0, graceRunning: false
  };
  assert.equal(model.shouldCancelCycle(running), true);
  assert.equal(model.shouldCancelCycle({ ...running, sessionLocked: true }), false);
  assert.equal(model.shouldCancelCycle({ ...running, screensaverWindows: 1 }), false);
  assert.equal(model.shouldCancelCycle({ ...running, graceRunning: true }), false);
  assert.equal(model.shouldCancelCycle({ ...running, screensaverWindows: 0, graceRunning: true }), false);
  assert.equal(model.shouldCancelCycle({ ...running, sessionLocked: true, screensaverWindows: 0 }), false);
  assert.equal(model.shouldCancelCycle({ ...running, idle: true }), false);
  assert.equal(model.shouldCancelCycle({ ...running, cycleRunning: false }), false);
  assert.equal(model.shouldCancelCycle(undefined), false);
});

test("powerActionSupported reads logind's Can* answers", () => {
  assert.equal(model.powerActionSupported("yes"), true);
  // Supported, but a sleep lock was held when Sandman asked.
  assert.equal(model.powerActionSupported("inhibited"), true);
  assert.equal(model.powerActionSupported("na"), false);
  assert.equal(model.powerActionSupported("no"), false);
  assert.equal(model.powerActionSupported("challenge"), false);
  assert.equal(model.powerActionSupported("unknown"), false);
});

test("parseConfig keeps usable per-source overrides only", () => {
  const config = model.parseConfig(JSON.stringify({
    sleep: 0,
    battery: { sleep: 900, lock: "x", hibernate: 3600, lid: "nothing", display: -1 },
    ac: [1, 2]
  }));
  assert.deepEqual({ ...config.battery }, { sleep: 900, lid: "nothing" });
  assert.deepEqual({ ...config.ac }, {});
});

test("the keyboard light is unchanged unless a source sets a level", () => {
  const config = model.parseConfig(JSON.stringify({
    keyboard: 50,
    battery: { keyboard: 0 },
    ac: { keyboard: "unchanged" }
  }));
  assert.equal(model.effectiveConfig(config, "battery").keyboard, 0);
  assert.equal(model.effectiveConfig(config, "ac").keyboard, "unchanged");
  assert.equal(model.effectiveConfig(config, "default").keyboard, 50);
  // An old file, or a level that cannot be used, leaves the light alone.
  assert.equal(model.parseConfig("{}").keyboard, "unchanged");
  assert.equal(model.parseConfig('{"keyboard":101}').keyboard, "unchanged");
  assert.equal(model.parseConfig('{"keyboard":"bright"}').keyboard, "unchanged");
  assert.deepEqual({ ...model.parseConfig('{"battery":{"keyboard":12.5}}').battery }, {});
});

test("requestedKeyboard takes unchanged, off or a whole percent", () => {
  assert.equal(model.requestedKeyboard("unchanged"), "unchanged");
  assert.equal(model.requestedKeyboard("off"), 0);
  assert.equal(model.requestedKeyboard("0"), 0);
  assert.equal(model.requestedKeyboard(50), 50);
  assert.equal(model.requestedKeyboard("100"), 100);
  assert.equal(model.requestedKeyboard("101"), -1);
  assert.equal(model.requestedKeyboard("-5"), -1);
  assert.equal(model.requestedKeyboard("50%"), -1);
  assert.equal(model.requestedKeyboard(""), -1);
});

test("a keyboard with few steps offers them by name", () => {
  // tpacpi::kbd_backlight: 0, 1 and 2.
  assert.deepEqual([...model.keyboardChoices(2)], [0, 50, 100]);
  assert.deepEqual([...model.keyboardChoices(2)].map((p) => model.keyboardStepName(p, 2)), ["off", "low", "high"]);
  assert.deepEqual([...model.keyboardChoices(3)].map((p) => model.keyboardStepName(p, 3)), ["off", "low", "medium", "high"]);
  assert.deepEqual([...model.keyboardChoices(1)].map((p) => model.keyboardStepName(p, 1)), ["off", "on"]);
  assert.equal(model.keyboardStepName("unchanged", 2), "unchanged");
  // Each choice lands on its own step, and never a low level on off.
  assert.deepEqual([0, 33, 67, 100].map((p) => model.keyboardLevel(p, 3)), [0, 1, 2, 3]);
  assert.equal(model.keyboardLevel(1, 2), 1);
  assert.equal(model.keyboardLevel(25, 2), 1);
  // A level set elsewhere shows as the step it lands on.
  assert.equal(model.keyboardChoice(25, 2), "50");
  assert.equal(model.keyboardChoice(100, 2), "100");
  assert.equal(model.keyboardChoice("unchanged", 2), "unchanged");
});

test("a keyboard with many steps offers percentages", () => {
  assert.deepEqual([...model.keyboardChoices(255)], [0, 25, 50, 75, 100]);
  assert.equal(model.keyboardStepName(50, 255), "");
  assert.equal(model.keyboardStepName(0, 255), "off");
  assert.equal(model.keyboardChoice(30, 255), "30");
  assert.equal(model.keyboardLevel(50, 255), 128);
  assert.equal(model.keyboardLevel(100, 255), 255);
  assert.deepEqual([...model.keyboardChoices(0)], []);
});

test("effectiveConfig puts a source's own values over the defaults", () => {
  const config = model.parseConfig(JSON.stringify({ screensaver: 120, sleep: 0, battery: { sleep: 900, hibernate: 0 } }));
  const battery = model.effectiveConfig(config, "battery");
  assert.equal(battery.sleep, 900);
  assert.equal(battery.screensaver, 120);
  assert.equal(model.effectiveConfig(config, "ac").sleep, 0);
  assert.equal(model.overrides(config, "battery", "sleep"), true);
  assert.equal(model.overrides(config, "ac", "sleep"), false);
});

test("batteryRule falls back field by field", () => {
  assert.deepEqual({ ...model.batteryRule({ level: 99, action: "saver" }, "low") }, { level: 20, action: "saver" });
  assert.deepEqual({ ...model.batteryRule({ level: 2, action: "poweroff" }, "critical") }, { level: 5, action: "poweroff" });
  assert.deepEqual({ ...model.batteryRule("x", "critical") }, { level: 5, action: "nothing" });
  assert.deepEqual({ ...model.batteryRule({ level: 50, action: "saver" }, "high") }, { level: 80, action: "nothing" });
  assert.deepEqual({ ...model.batteryRule({ level: 100, action: "notify" }, "high") }, { level: 100, action: "notify" });
});

test("batteryStep fires the low action once per discharge", () => {
  const low = { level: 20, action: "saver" };
  const critical = { level: 5, action: "nothing" };
  let step = model.batteryStep({ onBattery: true, percentage: 25, previous: 26, low, critical });
  assert.equal(step.runLow, false);
  step = model.batteryStep({ onBattery: true, percentage: 20, previous: 21, low, critical, lowFired: step.lowFired });
  assert.equal(step.runLow, true);
  step = model.batteryStep({ onBattery: true, percentage: 19, previous: 20, low, critical, lowFired: step.lowFired });
  assert.equal(step.runLow, false);
  step = model.batteryStep({ onBattery: false, percentage: 19, previous: 19, low, critical, lowFired: step.lowFired });
  assert.equal(step.lowFired, false);
});

test("batteryStep acts on a critical battery only when the level is crossed", () => {
  const low = { level: 20, action: "nothing" };
  const critical = { level: 5, action: "hibernate" };
  let step = model.batteryStep({ onBattery: true, percentage: 4, previous: -1, low, critical });
  assert.equal(step.runCritical, false);
  assert.equal(step.criticalFired, true);
  step = model.batteryStep({ onBattery: true, percentage: 5, previous: 6, low, critical });
  assert.equal(step.runCritical, true);
});

test("batteryStep fires the high action once per charge, when the level is crossed going up", () => {
  const high = { level: 80, action: "notify" };
  let step = model.batteryStep({ onBattery: false, percentage: 79, previousPlugged: -1, high });
  assert.equal(step.runHigh, false);
  step = model.batteryStep({ onBattery: false, percentage: 80, previousPlugged: 79, high, highFired: step.highFired });
  assert.equal(step.runHigh, true);
  // Once per charge, even when the level wavers.
  step = model.batteryStep({ onBattery: false, percentage: 79, previousPlugged: 80, high, highFired: step.highFired });
  step = model.batteryStep({ onBattery: false, percentage: 81, previousPlugged: 79, high, highFired: step.highFired });
  assert.equal(step.runHigh, false);
  // Unplugging re-arms it.
  step = model.batteryStep({ onBattery: true, percentage: 81, previous: -1, high, highFired: step.highFired });
  assert.equal(step.highFired, false);
  step = model.batteryStep({ onBattery: false, percentage: 79, previousPlugged: -1, high, highFired: step.highFired });
  step = model.batteryStep({ onBattery: false, percentage: 80, previousPlugged: 79, high, highFired: step.highFired });
  assert.equal(step.runHigh, true);
});

test("batteryStep says nothing when plugged in already past the high level", () => {
  const high = { level: 80, action: "notify" };
  let step = model.batteryStep({ onBattery: false, percentage: 85, previousPlugged: -1, high });
  assert.deepEqual([step.runHigh, step.highFired], [false, true]);
  step = model.batteryStep({ onBattery: false, percentage: 86, previousPlugged: 85, high, highFired: step.highFired });
  assert.equal(step.runHigh, false);
  // Doing nothing, it never fires, and the low rules keep their state.
  step = model.batteryStep({ onBattery: false, percentage: 80, previousPlugged: 79, high: { level: 80, action: "nothing" } });
  assert.deepEqual([step.runHigh, step.highFired, step.lowFired], [false, false, false]);
  step = model.batteryStep({ onBattery: true, percentage: 20, previous: 21, low: { level: 20, action: "notify" }, high });
  assert.deepEqual([step.runLow, step.runHigh], [true, false]);
});

test("batteryStep does nothing without a battery reading", () => {
  const step = model.batteryStep({ onBattery: true, percentage: -1, previous: -1, low: { level: 20, action: "saver" } });
  assert.equal(step.runLow, false);
});

test("the low-battery hibernate choice survives parsing", () => {
  assert.equal(model.parseConfig('{"hibernate":"low-battery"}').hibernate, "low-battery");
  assert.equal(model.parseConfig('{"hibernate":"later"}').hibernate, 0);
  assert.equal(model.requestedHibernate("low-battery"), "low-battery");
  assert.equal(model.requestedHibernate("3600"), 3600);
  assert.equal(model.requestedHibernate("soon"), -1);
  assert.equal(model.timedHibernate("low-battery"), 0);
  assert.equal(model.timedHibernate(7200), 7200);
});

test("hibernateAfterSleep follows the battery while plugged in", () => {
  const plan = (json) => model.parseConfig(JSON.stringify(json));
  // Off everywhere: plain suspend.
  assert.equal(model.hibernateAfterSleep(plan({ hibernate: 0 }), "battery", true), false);
  assert.equal(model.hibernateAfterSleep(plan({ hibernate: 0 }), "ac", true), false);
  // A delay, Plugged in Off: still suspend-then-hibernate on AC, systemd waits for unplugging.
  const delayed = plan({ hibernate: 7200, ac: { hibernate: 0 } });
  assert.equal(model.hibernateAfterSleep(delayed, "ac", true), true);
  assert.equal(model.hibernateAfterSleep(delayed, "battery", true), true);
  // On battery Off: a plain suspend on battery.
  const batteryOff = plan({ hibernate: 7200, battery: { hibernate: 0 } });
  assert.equal(model.hibernateAfterSleep(batteryOff, "battery", true), false);
  assert.equal(model.hibernateAfterSleep(batteryOff, "ac", true), true);
  // Low battery: on either source.
  const low = plan({ hibernate: "low-battery" });
  assert.equal(model.hibernateAfterSleep(low, "ac", true), true);
  assert.equal(model.hibernateAfterSleep(low, "battery", true), true);
  // No battery: only a delay counts.
  assert.equal(model.hibernateAfterSleep(low, "ac", false), false);
  assert.equal(model.hibernateAfterSleep(plan({ hibernate: 3600 }), "ac", false), true);
});

test("lockBlankSeconds reads either lock screen", () => {
  // Lock Screen Explorer reports its delay, and whether it keeps the displays on.
  assert.equal(model.lockBlankSeconds('{"locked":false,"blankMs":60000,"keepDisplayOn":false,"displayBlankingSuppressed":false}'), 60);
  assert.equal(model.lockBlankSeconds('{"locked":false,"blankMs":60000,"keepDisplayOn":true}'), null);
  assert.equal(model.lockBlankSeconds('{"locked":false,"blankMs":60000,"displayBlankingSuppressed":true}'), null);
  // Omarchy's own lock reports no delay: it is a fixed 5 s.
  assert.equal(model.lockBlankSeconds('{"locked":false,"requested":false}'), 5);
  // No answer, or not the lock's: nothing is assumed.
  assert.equal(model.lockBlankSeconds(""), null);
  assert.equal(model.lockBlankSeconds("not json"), null);
  assert.equal(model.lockBlankSeconds('{"other":1}'), null);
});

test("Displays off past the lock screen's own blank follows the lock", () => {
  const cap = model.displayOffCap(300, 60);
  assert.equal(cap, 360);
  assert.equal(model.displayFollowsLock(600, cap), true);
  assert.equal(model.displayFollowsLock(360, cap), true);
  assert.equal(model.displayFollowsLock(0, cap), true);
  assert.equal(model.displayFollowsLock(300, cap), false);
  assert.equal(model.displayFollowsLock(120, cap), false);
  // No lock, or a lock screen that keeps the displays on: every time counts.
  assert.equal(model.displayOffCap(0, 60), 0);
  assert.equal(model.displayOffCap(300, null), 0);
  assert.equal(model.displayFollowsLock(600, 0), false);
  assert.equal(model.displayFollowsLock(0, 0), false);
});

test("parseTimeEntry reads the times people type", () => {
  assert.equal(model.parseTimeEntry("45"), 2700);
  assert.equal(model.parseTimeEntry(" 3 "), 180);
  assert.equal(model.parseTimeEntry("1:30"), 5400);
  assert.equal(model.parseTimeEntry("1h30"), 5400);
  assert.equal(model.parseTimeEntry("1h 30m"), 5400);
  assert.equal(model.parseTimeEntry("90m"), 5400);
  assert.equal(model.parseTimeEntry("90 min"), 5400);
  assert.equal(model.parseTimeEntry("2H"), 7200);
  assert.equal(model.parseTimeEntry("1,5h"), 5400);
  assert.equal(model.parseTimeEntry("30s"), 30);
  assert.equal(model.parseTimeEntry("1 hour"), 3600);
  // Unreadable, zero, or past a week.
  for (const bad of ["", "abc", "0", "0:00", "1:75", "10 x", "5 5", "-5", "1h-2", "200h"])
    assert.equal(model.parseTimeEntry(bad), -1, bad);
});

// The root step: pkexec runs Model.sleepConfigScript with the system's sh.
// Here it runs as the user against a scratch directory standing in for
// /etc/systemd/sleep.conf.d and the 0.1.0 helper's path.
const childProcess = require("node:child_process");
const os = require("node:os");
const path = require("node:path");

function sleepScratch() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "omapowerplan-sleep-"));
  const dir = path.join(root, "sleep.conf.d");
  const helper = path.join(root, "omapowerplan-configure-hibernate");
  const script = model.sleepConfigScript
    .split(model.sleepConfigDir).join(dir)
    .split(model.legacyHibernateHelper).join(helper);
  const run = (...args) => childProcess.spawnSync("/usr/bin/sh", ["-c", script, "omapowerplan", ...args], { encoding: "utf8" });
  const conf = path.join(dir, model.sleepConfigName);
  const legacy = path.join(dir, "90-sandman.conf");
  return { root, dir, helper, conf, legacy, run };
}

test("the root step is pkexec running the fixed script with the system's sh", () => {
  const command = [...model.sleepConfigCommand(7200, false)];
  assert.deepEqual(command.slice(0, 3), ["pkexec", "/usr/bin/sh", "-c"]);
  assert.equal(command[3], model.sleepConfigScript);
  assert.deepEqual(command.slice(4), ["omapowerplan", "7200", "no"]);
  assert.deepEqual([...model.sleepConfigCommand(0, true)].slice(4), ["omapowerplan", "0", "yes"]);
  // Nothing in it points into the plugin's folder.
  assert.ok(!/omapowerplan\.py|Qt\.resolvedUrl|\.config/.test(model.sleepConfigScript));
  assert.ok(model.sleepConfigScript.includes("dir=/etc/systemd/sleep.conf.d"));
});

test("the root step writes the drop-in, then removes Sandman's and the old helper", (t) => {
  const s = sleepScratch();
  t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
  fs.mkdirSync(s.dir);
  fs.writeFileSync(s.legacy, "[Sleep]\nHibernateDelaySec=60s\n");
  fs.writeFileSync(s.helper, "#!/bin/sh\n");
  const result = s.run("7200", "no");
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.readFileSync(s.conf, "utf8"), "[Sleep]\nHibernateDelaySec=7200s\nHibernateOnACPower=no\n");
  assert.equal(fs.statSync(s.conf).mode & 0o777, 0o644);
  assert.ok(!fs.existsSync(s.legacy));
  assert.ok(!fs.existsSync(s.helper));
  assert.deepEqual(fs.readdirSync(s.dir), [model.sleepConfigName]);
});

test("the root step creates the directory and replaces an older drop-in", (t) => {
  const s = sleepScratch();
  t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
  assert.equal(s.run("3600", "yes").status, 0);
  assert.equal(s.run("1800", "yes").status, 0);
  assert.equal(fs.readFileSync(s.conf, "utf8"), "[Sleep]\nHibernateDelaySec=1800s\nHibernateOnACPower=yes\n");
});

test("a delay of 0 removes the drop-in and Sandman's", (t) => {
  const s = sleepScratch();
  t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
  fs.mkdirSync(s.dir);
  fs.writeFileSync(s.conf, "[Sleep]\nHibernateDelaySec=60s\n");
  fs.writeFileSync(s.legacy, "[Sleep]\nHibernateDelaySec=60s\n");
  assert.equal(s.run("0", "yes").status, 0);
  assert.deepEqual(fs.readdirSync(s.dir), []);
});

test("a failed write leaves Sandman's setting in force and no temporary file", (t) => {
  const s = sleepScratch();
  t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
  fs.mkdirSync(s.dir);
  fs.writeFileSync(s.legacy, "[Sleep]\nHibernateDelaySec=60s\n");
  // A directory where the drop-in goes: the final rename fails.
  fs.mkdirSync(s.conf);
  fs.writeFileSync(path.join(s.conf, "keep"), "");
  const result = s.run("7200", "yes");
  assert.notEqual(result.status, 0);
  assert.ok(fs.existsSync(s.legacy));
  assert.deepEqual(fs.readdirSync(s.dir).sort(), ["90-omapowerplan.conf", "90-sandman.conf"]);
});

test("the root step refuses values it was not built for, and changes nothing", (t) => {
  const s = sleepScratch();
  t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
  fs.mkdirSync(s.dir);
  fs.writeFileSync(s.legacy, "x");
  const bad = [["later", "yes"], ["-1", "yes"], ["", "yes"], ["0123", "yes"], ["7200s", "yes"],
    [String(model.maxTimeoutSeconds + 1), "yes"], ["99999999", "yes"], ["7200", "maybe"],
    ["7200", ""], ["1;touch x", "yes"], ["7200", "yes;touch x"]];
  for (const [delay, onac] of bad) {
    const result = s.run(delay, onac);
    assert.equal(result.status, 2, `${delay} ${onac}: ${result.stderr}`);
  }
  assert.deepEqual(fs.readdirSync(s.dir), ["90-sandman.conf"]);
  assert.equal(s.run(String(model.maxTimeoutSeconds), "yes").status, 0);
});

const powerModelSource = fs.readFileSync(new URL("../PowerModel.js", `file://${__dirname}/`), "utf8");
const powerModel = {};
vm.createContext(powerModel);
vm.runInContext(powerModelSource, powerModel);
const english = JSON.parse(fs.readFileSync(new URL("../i18n/en.json", `file://${__dirname}/`), "utf8"));
const tr = (key) => english[key] ?? key;

test("the profile OSD names the profile, and while it is not the plan's, when the plan takes over", () => {
  assert.equal(powerModel.profileOsdMessage("performance", "performance", "ac", tr), "Performance");
  assert.equal(powerModel.profileOsdMessage("power-saver", "performance", "ac", tr), "Power-saver until you unplug");
  assert.equal(powerModel.profileOsdMessage("performance", "balanced", "battery", tr), "Performance until you plug in");
  // Without a battery the source never changes, so nothing takes over.
  assert.equal(powerModel.profileOsdMessage("balanced", "performance", "default", tr), "Balanced");
  assert.equal(powerModel.profileOsdMessage("balanced", "", "battery", tr), "Balanced");
});

test("a saved percentage setting keeps its meaning, and the power draw adds to it", () => {
  assert.equal(powerModel.barLabel({}), "icon");
  assert.equal(powerModel.barLabel(null), "icon");
  assert.equal(powerModel.barLabel({ showPercentage: false }), "icon");
  assert.equal(powerModel.barLabel({ showPercentage: true }), "percentage");
  assert.equal(powerModel.barLabel({ showPowerDraw: true }), "power");
  assert.equal(powerModel.barLabel({ showPercentage: false, showPowerDraw: true }), "power");
  assert.equal(powerModel.barLabel({ showPercentage: true, showPowerDraw: true }), "both");
  assert.equal(powerModel.barLabel({ showPercentage: "true" }), "icon");
});

test("a right-click steps icon, percentage, power draw, both, and saves both switches", () => {
  const seen = [];
  let settings = { showPercentage: true, historyPinned: true };
  for (let i = 0; i < 4; i++) {
    const next = powerModel.nextBarLabel(powerModel.barLabel(settings));
    settings = Object.assign({}, settings, powerModel.barLabelSettings(next));
    seen.push(next);
    assert.equal(powerModel.barLabel(settings), next);
  }
  assert.deepEqual(seen, ["power", "both", "icon", "percentage"]);
  assert.equal(settings.historyPinned, true);
  assert.deepEqual({ ...powerModel.barLabelSettings("icon") }, { showPercentage: false, showPowerDraw: false });
  assert.deepEqual({ ...powerModel.barLabelSettings("both") }, { showPercentage: true, showPowerDraw: true });
});

test("the OSD says what the bar shows now, and that plugged in the watts wait for the battery", () => {
  const say = (label, onBattery) => powerModel.barLabelOsdMessage(label, onBattery, tr);
  assert.equal(say("icon", true), "Battery icon only");
  assert.equal(say("percentage", false), "Battery percentage shown");
  assert.equal(say("power", true), "Power draw shown");
  assert.equal(say("power", false), "Power draw shown on battery");
  assert.equal(say("both", true), "Battery percentage and power draw shown");
  assert.equal(say("both", false), "Battery percentage shown, power draw on battery");
});

test("the bar's watts are whole, and move only once the rate is clearly off them", () => {
  assert.equal(powerModel.steadyWatts(0, 13.4), 13);
  assert.equal(powerModel.steadyWatts(0, -13.6), 14);
  // A rate hovering around 13.5 W keeps the number shown.
  assert.equal(powerModel.steadyWatts(13, 13.6), 13);
  assert.equal(powerModel.steadyWatts(13, 13.74), 13);
  assert.equal(powerModel.steadyWatts(14, 13.3), 14);
  assert.equal(powerModel.steadyWatts(13, 13.8), 14);
  assert.equal(powerModel.steadyWatts(14, 13.2), 13);
  assert.equal(powerModel.steadyWatts(13, 21.2), 21);
  // No reading is no number, never "0W".
  assert.equal(powerModel.steadyWatts(13, 0), 0);
  assert.equal(powerModel.steadyWatts(13, 0.2), 0);
  assert.equal(powerModel.steadyWatts(0, undefined), 0);
  assert.equal(powerModel.steadyWatts(0, 0.4), 1);
});

test("the bar's watts keep two digits' room, and the percentage stays next to the icon", () => {
  const fmt = (value) => String(value).replace(/[0-9]/g, (d) => String.fromCharCode(0x660 + Number(d)));
  assert.equal(powerModel.powerDrawText(14), "14W");
  assert.equal(powerModel.powerDrawText(9), "\u20079W");
  assert.equal(powerModel.powerDrawText(105), "105W");
  assert.equal(powerModel.powerDrawText(14, fmt), "١٤W");
  assert.equal(powerModel.powerDrawText(0), "");
  assert.equal(powerModel.barLabelText("icon", "80%", "14W"), "");
  assert.equal(powerModel.barLabelText("percentage", "80%", "14W"), "80%");
  assert.equal(powerModel.barLabelText("power", "80%", "14W"), "14W");
  assert.equal(powerModel.barLabelText("both", "80%", "14W"), "14W 80%");
  // Plugged in there are no watts: the percentage alone, or nothing.
  assert.equal(powerModel.barLabelText("both", "80%", ""), "80%");
  assert.equal(powerModel.barLabelText("power", "80%", ""), "");
});

test("charge cycles show only as a real count", () => {
  const cycles = (raw) => powerModel.chargeCycles(powerModel.parseKeyValue(raw));
  assert.equal(cycles("percentage\t80%\nhealth\t99%\ncycles\t80\nlimit_supported\t1\n"), 80);
  assert.equal(cycles("cycles\t1\n"), 1);
  // What laptops without a count report: 0, -1, an empty line or nothing.
  assert.equal(cycles("cycles\t0\n"), 0);
  assert.equal(cycles("cycles\t-1\n"), 0);
  assert.equal(cycles("cycles\t\n"), 0);
  assert.equal(cycles("percentage\t80%\n"), 0);
  assert.equal(cycles("cycles\tunknown\n"), 0);
  assert.equal(powerModel.chargeCycles(null), 0);
});

test("a percentage limit's start shows only when it is below the end", () => {
  assert.equal(powerModel.chargeLimitStart({ limit_mode: "threshold", limit_end: "80", limit_start: "75" }), 75);
  // UPower reports 0 when the hardware has no start threshold.
  assert.equal(powerModel.chargeLimitStart({ limit_mode: "threshold", limit_end: "80", limit_start: "0" }), 0);
  assert.equal(powerModel.chargeLimitStart({ limit_mode: "threshold", limit_end: "80" }), 0);
  assert.equal(powerModel.chargeLimitStart({ limit_mode: "threshold", limit_end: "80", limit_start: "80" }), 0);
  // A firmware mode has no percentages at all.
  assert.equal(powerModel.chargeLimitStart({ limit_mode: "firmware", limit_end: "80", limit_start: "75" }), 0);
});

test("the high rule says when Battery saver already spares the battery", () => {
  assert.equal(powerModel.highRuleNote(80, false, tr), "Battery saver already stops charging at 80%, so there's no need to unplug.");
  assert.equal(powerModel.highRuleNote(0, true, tr), "Battery saver's charge mode is on, so the firmware already spares the battery.");
  assert.equal(powerModel.highRuleNote(0, false, tr), "");
  assert.equal(powerModel.highRuleNote(100, false, tr), "");
});

test("folded, Battery saver says what the battery does now", () => {
  assert.equal(powerModel.saverSummary("threshold", "on", 80, 0, tr), "Charging stops at 80%");
  assert.equal(powerModel.saverSummary("threshold", "off", 80, 0, tr), "Off: charges to 100%");
  assert.equal(powerModel.saverSummary("threshold", "once", 80, 0, tr), "Charging to 100% this once");
  assert.equal(powerModel.saverSummary("kernel", "off", 75, 60, tr), "Charging stops at 75% and starts again below 60%");
  assert.equal(powerModel.saverSummary("kernel", "off", 80, 85, tr), "Charging stops at 80%");
  assert.equal(powerModel.saverSummary("", "off", 100, 0, tr), "Off: charges to 100%");
  assert.equal(powerModel.saverSummary("firmware", "on", 0, 0, tr), "Battery-saving charge mode on");
  assert.equal(powerModel.saverSummary("firmware", "off", 0, 0, tr), "Off: charges to 100%");
});

test("a hibernation test's outcome reads as a notification", () => {
  const clock = (seconds) => "t" + seconds;
  const works = model.hibernateTestMessage({ state: "resumed", hibernated: true, resumedAt: 100, at: 10 }, clock);
  assert.equal(works.headline, "Hibernation works");
  assert.equal(works.description, "The test hibernated and came back at t100.");
  assert.equal(works.urgency, "normal");
  assert.equal(model.hibernateTestMessage({ state: "resumed", hibernated: null, resumedAt: 100 }, clock).headline,
    "Hibernation test came back");
  const refused = model.hibernateTestMessage({ state: "refused", reason: "Sleep verb not supported" }, clock);
  assert.equal(refused.description, "systemctl said: Sleep verb not supported");
  assert.equal(refused.urgency, "critical");
  assert.equal(model.hibernateTestMessage({ state: "failed", reason: "Device or resource busy" }, clock).description,
    "The computer didn't hibernate: Device or resource busy.");
  assert.equal(model.hibernateTestMessage({ state: "failed" }, clock).description, "The computer didn't hibernate.");
  assert.equal(model.hibernateTestMessage({ state: "no-resume", at: 10 }, clock).description,
    "The test at t10 started the computer fresh. Don't rely on hibernation here yet.");
  assert.equal(model.hibernateTestMessage({ state: "lost" }, clock).headline, "Hibernation test left no trace");
  assert.equal(model.hibernateTestMessage({ state: "pending" }, clock), null);
  assert.equal(model.hibernateTestMessage(null, clock), null);
});

function sleep(hours, from, to, extra) {
  return Object.assign({ start: 1000, end: 1000 + hours * 3600, from: from, to: to,
    power: "battery", kind: "light", hibernatedAt: null, rate: (from - to) / hours, watts: null }, extra || {});
}

test("the last sleep is the newest one kept", () => {
  assert.equal(model.lastSleep([]), null);
  assert.equal(model.lastSleep(null), null);
  assert.equal(model.lastSleep([sleep(1, 80, 79), sleep(2, 70, 68)]).from, 70);
});

test("light sleep's typical cost shows once a few sleeps tell it", () => {
  assert.equal(model.lightSleepDrain([sleep(8, 80, 73.6), sleep(2, 70, 68.4)]), null);
  const drain = model.lightSleepDrain([sleep(8, 80, 73.6), sleep(2, 70, 68.4), sleep(6, 90, 85.2)]);
  assert.equal(drain.count, 3);
  // Taken together: 12.8% over 16 hours, so the long nights weigh most.
  assert.ok(Math.abs(drain.perHour - 0.8) < 1e-9);
});

test("only light sleeps on battery with a rate count toward the typical cost", () => {
  const counted = [sleep(8, 80, 72), sleep(8, 80, 72), sleep(8, 80, 72)];
  const others = [
    sleep(8, 80, 79, { kind: "both", hibernatedAt: 3000 }),
    sleep(8, 80, 79, { kind: "unknown" }),
    sleep(8, 80, 70, { power: "plugged-in", rate: null }),
    sleep(0.2, 80, 79.9, { rate: null }),
    sleep(8, 80, null, { kind: "no-resume", rate: null }),
  ];
  assert.equal(model.lightSleepDrain(counted.concat(others)).count, 3);
  assert.equal(model.lightSleepDrain(counted.concat(others)).perHour, 1);
  assert.equal(model.lightSleepDrain(others.concat(counted.slice(1))), null);
});

test("sleep percentages keep one decimal below 10", () => {
  assert.equal(model.roundedPercent(0.834), 0.8);
  assert.equal(model.roundedPercent(6), 6);
  assert.equal(model.roundedPercent(12.6), 13);
  assert.equal(model.roundedPercent(-0.04), 0);
});
