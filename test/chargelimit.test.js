const assert = require("node:assert/strict");
const childProcess = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const vm = require("node:vm");
const test = require("node:test");

function load(name) {
  const context = {};
  vm.createContext(context);
  vm.runInContext(fs.readFileSync(path.join(__dirname, "..", name), "utf8").replace(/^\.pragma library\s*/m, ""), context);
  return context;
}

const chargeLimit = load("ChargeLimit.js");
const model = load("Model.js");
const plain = (value) => JSON.parse(JSON.stringify(value));

// One row per backend. A new backend adds a row: how to lay out its battery
// in a scratch power_supply directory, and what its script must take, refuse
// and write first. The script tests below run every row.
const backendCases = [
  {
    id: "thinkpad",
    module: "thinkpad_acpi",
    // Both spellings thinkpad_acpi uses; the older one is this P14s's.
    layouts: [
      { end: "charge_stop_threshold", start: "charge_start_threshold" },
      { end: "charge_control_end_threshold", start: "charge_control_start_threshold" }
    ],
    held: { end: 80, start: 0 },
    // [end, start], and which threshold must be written first from `held`.
    writes: [
      { ask: [60, 40], first: "start" },
      { ask: [90, 85], first: "end" },
      { ask: [100, 0], first: "start" },
      { ask: [85, 80], first: "end" },
      { ask: [1, 0], first: "start" }
    ],
    takes: [["100", "99"], ["80", "79"], ["100", "0"], ["1", "0"], ["80", "0"]],
    refuses: [["0", "0"], ["101", "0"], ["1000", "0"], ["080", "0"], ["80", "80"], ["80", "90"],
      ["80", "05"], ["80", "-1"], ["", "0"], ["80", ""], ["8x", "0"], ["80;touch x", "0"],
      ["80", "0 1"], ["80\n", "0"], [" 80", "0"]],
    // The panel's lists with the battery at 80%, no start.
    endChoices: [60, 70, 75, 80, 85, 90, 100],
    startChoicesBelow80: [0, 40, 50, 60, 70, 75]
  }
];

const info = (overrides) => Object.assign({
  battery: "BAT0", end: 80, start: null, actual: { end: 80, start: 0 },
  backend: "thinkpad", startSupported: true, upower: false
}, overrides);

test("every backend has a row in these tests, and the helper detects the same ones", () => {
  assert.deepEqual(plain(chargeLimit.backends.map((backend) => backend.id)), backendCases.map((row) => row.id));
  // The helper's half (omapowerplan.py CHARGE_LIMIT_BACKENDS): same driver, same attribute names.
  const helper = childProcess.spawnSync("python3", ["-c",
    "import json, sys; sys.path.insert(0, sys.argv[1]); import omapowerplan; "
      + "print(json.dumps(omapowerplan.CHARGE_LIMIT_BACKENDS))", path.join(__dirname, "..")],
    { encoding: "utf8", env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" } });
  assert.equal(helper.status, 0, helper.stderr);
  const detected = JSON.parse(helper.stdout);
  assert.deepEqual(detected.map((backend) => ({ id: backend.id, module: backend.module, end: backend.end, start: backend.start })),
    plain(chargeLimit.backends.map((backend) => ({ id: backend.id, module: backend.driver, end: backend.files.end,
      start: backend.start ? backend.files.start : [] }))));
});

test("the ThinkPad backend: its ranges, presets and rule", () => {
  const thinkpad = chargeLimit.backendFor("thinkpad");
  assert.deepEqual(plain(thinkpad.end), { min: 1, max: 100 });
  assert.deepEqual(plain(thinkpad.start), { min: 0, max: 99 });
  assert.equal(thinkpad.persistent, true);
  assert.equal(chargeLimit.backendFor("generic"), null);
  assert.ok(chargeLimit.valid(thinkpad, 80, 75, true));
  assert.ok(chargeLimit.valid(thinkpad, 100, 0, true));
  assert.ok(!chargeLimit.valid(thinkpad, 80, 80, true));
  assert.ok(!chargeLimit.valid(thinkpad, 80, 75, false), "no start threshold");
  assert.ok(!chargeLimit.valid(thinkpad, 0, 0, true));
  assert.ok(!chargeLimit.valid(thinkpad, 80.5, 0, true));
});

test("the lists offer the presets, the battery's own value and only starts below the end", () => {
  for (const row of backendCases) {
    const here = info({ backend: row.id });
    assert.deepEqual(plain(chargeLimit.endChoices(here, 80)), row.endChoices, row.id);
    assert.deepEqual(plain(chargeLimit.startChoices(here, 80, 0)), row.startChoicesBelow80, row.id);
  }
  const here = info();
  assert.deepEqual(plain(chargeLimit.endChoices(here, 77)), [60, 70, 75, 77, 80, 85, 90, 100]);
  assert.deepEqual(plain(chargeLimit.startChoices(here, 80, 72)), [0, 40, 50, 60, 70, 72, 75]);
  // Off: nothing to start again from.
  assert.deepEqual(plain(chargeLimit.startChoices(here, 100, 0)), [0]);
  assert.deepEqual(plain(chargeLimit.startChoices(info({ startSupported: false }), 80, 0)), [0]);
});

test("picking a part keeps the other when it still fits", () => {
  const here = info();
  assert.deepEqual(plain(chargeLimit.withChoice(here, { end: 80, start: 75 }, "end", "90")), { end: 90, start: 75 });
  assert.deepEqual(plain(chargeLimit.withChoice(here, { end: 80, start: 75 }, "end", "70")), { end: 70, start: 0 });
  assert.deepEqual(plain(chargeLimit.withChoice(here, { end: 80, start: 75 }, "end", "100")), { end: 100, start: 0 });
  assert.deepEqual(plain(chargeLimit.withChoice(here, { end: 80, start: 0 }, "start", "60")), { end: 80, start: 60 });
});

test("only a detected backend that UPower leaves alone is editable", () => {
  assert.ok(chargeLimit.editable(info()));
  assert.ok(!chargeLimit.editable(info({ upower: true })), "UPower owns the numbers");
  assert.ok(!chargeLimit.editable(info({ backend: null })));
  assert.ok(!chargeLimit.editable(info({ backend: "generic" })));
  assert.ok(!chargeLimit.editable(info({ actual: null })));
  assert.ok(!chargeLimit.editable(info({ battery: "macsmc-battery" })));
  assert.ok(!chargeLimit.editable(null));
  // Some firmware reports no limit as 0.
  assert.deepEqual(plain(chargeLimit.actual(info({ actual: { end: 0, start: 0 } }))), { end: 100, start: 0 });
});

test("the root step is pkexec running the backend's fixed script with the system's sh", () => {
  const thinkpad = chargeLimit.backendFor("thinkpad");
  const command = [...chargeLimit.command(info(), 75, 60)];
  assert.deepEqual(command.slice(0, 3), ["pkexec", "/usr/bin/sh", "-c"]);
  assert.equal(command[3], thinkpad.script);
  assert.deepEqual(command.slice(4), ["omapowerplan", "BAT0", "75", "60"]);
  assert.deepEqual([...chargeLimit.command(info(), 100, -1)].slice(5), ["BAT0", "100", "0"]);
  assert.equal(chargeLimit.command(info(), 80, 80), null);
  assert.equal(chargeLimit.command(info({ upower: true }), 80, 0), null);
  assert.equal(chargeLimit.command(info({ startSupported: false }), 80, 60), null);
  // Nothing in it points into the plugin's folder, or outside the battery's thresholds.
  for (const backend of chargeLimit.backends) {
    assert.ok(!/omapowerplan\.py|Qt\.resolvedUrl|\.config|charge_behaviour|charge_types/.test(backend.script), backend.id);
    assert.ok(backend.script.includes("dir=/sys/class/power_supply/$battery"), backend.id);
  }
});

test("an Apply… ends applied, different, cancelled or failed", () => {
  const asked = { end: 75, start: 60 };
  assert.equal(chargeLimit.outcome(0, asked, { end: 75, start: 60 }), "applied");
  assert.equal(chargeLimit.outcome(0, asked, { end: 80, start: 0 }), "different");
  assert.equal(chargeLimit.outcome(126, asked, { end: 80, start: 0 }), "cancelled");
  assert.equal(chargeLimit.outcome(127, asked, { end: 80, start: 0 }), "cancelled");
  assert.equal(chargeLimit.outcome(1, asked, { end: 80, start: 0 }), "failed");
  assert.equal(chargeLimit.outcome(0, asked, null), "failed");
});

test("a saved limit is offered again only where the hardware forgets it", (t) => {
  const saved = { backend: "thinkpad", battery: "BAT0", end: 75, start: 60 };
  // The ThinkPad keeps it: nothing to offer, whatever the battery holds now.
  assert.equal(chargeLimit.forgotten(info(), saved), null);
  // A backend that forgets (none ships yet): its battery came back at no limit.
  const forgetful = Object.assign({}, chargeLimit.backendFor("thinkpad"), { id: "forgetful", persistent: false });
  chargeLimit.backends.push(forgetful);
  t.after(() => chargeLimit.backends.pop());
  const here = info({ backend: "forgetful", actual: { end: 100, start: 0 } });
  assert.deepEqual(plain(chargeLimit.forgotten(here, Object.assign({}, saved, { backend: "forgetful" }))), { end: 75, start: 60 });
  assert.equal(chargeLimit.forgotten(info({ backend: "forgetful", actual: { end: 75, start: 60 } }),
    Object.assign({}, saved, { backend: "forgetful" })), null, "still held");
  assert.equal(chargeLimit.forgotten(here, saved), null, "saved for another backend");
  assert.equal(chargeLimit.forgotten(here, Object.assign({}, saved, { backend: "forgetful", battery: "BAT1" })), null);
  assert.equal(chargeLimit.forgotten(here, null), null);
});

test("status() says the backend, what it takes, what the battery holds and what was saved", () => {
  const saved = { backend: "thinkpad", battery: "BAT0", end: 80, start: 0 };
  assert.deepEqual(plain(chargeLimit.status(info(), saved, false, "applied")), {
    battery: "BAT0", backend: "thinkpad", editable: true, upower: false, persistent: true,
    end: { min: 1, max: 100 }, start: { min: 0, max: 99 },
    presets: { end: [60, 70, 75, 80, 85, 90, 100], start: [40, 50, 60, 70, 75, 80, 85] },
    actual: { end: 80, start: 0 }, stored: saved, applying: false, result: "applied"
  });
  assert.equal(chargeLimit.status(null, undefined, false, "").backend, null);
});

test("the settings keep a usable saved limit only", () => {
  const saved = { backend: "thinkpad", battery: "BAT0", end: 75, start: 60 };
  assert.deepEqual(plain(model.parseConfig(JSON.stringify({ chargeLimit: saved })).chargeLimit), saved);
  assert.ok(!("chargeLimit" in model.parseConfig("{}")));
  for (const bad of [{ ...saved, end: 0 }, { ...saved, end: 101 }, { ...saved, start: 75 }, { ...saved, start: 80 },
    { ...saved, battery: "../BAT0" }, { ...saved, backend: "Think Pad" }, { ...saved, end: "75" }, "75", null])
    assert.ok(!("chargeLimit" in model.parseConfig(JSON.stringify({ chargeLimit: bad }))), JSON.stringify(bad));
});

// The root step: pkexec runs the backend's script with the system's sh. Here
// it runs as the user against a scratch power_supply directory and a scratch
// /sys/module, standing in for the real ones.
function scratch(row, layout, held, options = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "omapowerplan-charge-"));
  const supplies = path.join(root, "power_supply");
  const modules = path.join(root, "module");
  const battery = path.join(supplies, "BAT0");
  fs.mkdirSync(battery, { recursive: true });
  fs.mkdirSync(path.join(supplies, "AC"));
  fs.writeFileSync(path.join(supplies, "AC", "type"), "Mains\n");
  fs.writeFileSync(path.join(battery, "type"), "Battery\n");
  fs.writeFileSync(path.join(battery, layout.end), `${held.end}\n`);
  if (layout.start) fs.writeFileSync(path.join(battery, layout.start), `${held.start}\n`);
  fs.writeFileSync(path.join(battery, "charge_behaviour"), "[auto] force-discharge\n");
  fs.mkdirSync(modules);
  if (options.loaded !== false) fs.mkdirSync(path.join(modules, row.module));
  const backend = chargeLimit.backendFor(row.id);
  const script = backend.script
    .split(chargeLimit.powerSupplyDir).join(supplies)
    .split(chargeLimit.moduleDir).join(modules);
  const run = (...args) => childProcess.spawnSync("/usr/bin/sh", ["-c", script, "omapowerplan", ...args], { encoding: "utf8" });
  const read = (name) => fs.readFileSync(path.join(battery, name), "utf8");
  const held_ = () => ({ end: Number(read(layout.end)), start: layout.start ? Number(read(layout.start)) : 0 });
  return { root, battery, supplies, run, read, held: held_, file: (part) => path.join(battery, layout[part]) };
}

const asRoot = process.getuid && process.getuid() === 0;

test("the root step writes the new limit under either spelling", (t) => {
  for (const row of backendCases) {
    for (const layout of row.layouts) {
      for (const write of row.writes) {
        const s = scratch(row, layout, row.held);
        t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
        const result = s.run("BAT0", String(write.ask[0]), String(write.ask[1]));
        assert.equal(result.status, 0, `${row.id} ${layout.end} ${write.ask}: ${result.stderr}`);
        assert.deepEqual(s.held(), { end: write.ask[0], start: write.ask[1] });
        // Nothing else in the battery's folder changes.
        assert.equal(s.read("charge_behaviour"), "[auto] force-discharge\n");
      }
    }
  }
});

// The kernel refuses a start at or above the end in force, and an end at or
// below the start in force. A plain file does not, so the order shows by
// making one threshold read-only: the first write lands, the second fails.
test("the root step writes in an order the driver accepts", { skip: asRoot && "root can write read-only files" }, (t) => {
  for (const row of backendCases) {
    for (const layout of row.layouts) {
      for (const write of row.writes) {
        const second = write.first === "start" ? "end" : "start";
        const s = scratch(row, layout, row.held);
        t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
        fs.chmodSync(s.file(second), 0o444);
        const result = s.run("BAT0", String(write.ask[0]), String(write.ask[1]));
        assert.equal(result.status, 1, `${row.id} ${write.ask}: a failed write must fail the script`);
        const expected = Object.assign({}, row.held, { [write.first]: write.ask[write.first === "end" ? 0 : 1] });
        assert.deepEqual(s.held(), expected, `${row.id} ${layout.end} ${write.ask}: ${write.first} first`);

        // The other way round: the first write fails, and nothing is written.
        const t2 = scratch(row, layout, row.held);
        t.after(() => fs.rmSync(t2.root, { recursive: true, force: true }));
        fs.chmodSync(t2.file(write.first), 0o444);
        assert.equal(t2.run("BAT0", String(write.ask[0]), String(write.ask[1])).status, 1);
        assert.deepEqual(t2.held(), row.held, `${row.id} ${write.ask}: stops at the failed write`);
      }
    }
  }
});

test("the root step refuses values it was not built for, and changes nothing", (t) => {
  for (const row of backendCases) {
    const layout = row.layouts[0];
    const s = scratch(row, layout, row.held);
    t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
    for (const [end, start] of row.refuses) {
      const result = s.run("BAT0", end, start);
      assert.equal(result.status, 2, `${row.id} ${JSON.stringify([end, start])}: ${result.stderr}`);
    }
    for (const battery of ["BAT", "bat0", "BAT0/../AC", "../BAT0", "AC", "BATx", "BAT0 ", "BAT-1", ""]) {
      const result = s.run(battery, "80", "0");
      assert.equal(result.status, 2, `${JSON.stringify(battery)}: ${result.stderr}`);
    }
    assert.equal(s.run("BAT0", "80").status, 2, "too few arguments");
    assert.equal(s.run("BAT0", "80", "0", "x").status, 2, "too many arguments");
    assert.deepEqual(s.held(), row.held);
    assert.ok(!fs.existsSync(path.join(s.supplies, "AC", layout.end)));
    for (const [end, start] of row.takes) assert.equal(s.run("BAT0", end, start).status, 0, `${end} ${start}`);
  }
});

test("the root step writes nothing without its driver, a battery or its thresholds", (t) => {
  for (const row of backendCases) {
    const layout = row.layouts[0];
    const unloaded = scratch(row, layout, row.held, { loaded: false });
    t.after(() => fs.rmSync(unloaded.root, { recursive: true, force: true }));
    assert.equal(unloaded.run("BAT0", "60", "0").status, 3);
    assert.deepEqual(unloaded.held(), row.held);

    const s = scratch(row, layout, row.held);
    t.after(() => fs.rmSync(s.root, { recursive: true, force: true }));
    // A battery that is not there, and a supply that is not a battery.
    assert.equal(s.run("BAT1", "60", "0").status, 3);
    fs.mkdirSync(path.join(s.supplies, "BAT2"));
    fs.writeFileSync(path.join(s.supplies, "BAT2", "type"), "Mains\n");
    fs.writeFileSync(path.join(s.supplies, "BAT2", layout.end), "80\n");
    assert.equal(s.run("BAT2", "60", "0").status, 3);
    assert.equal(fs.readFileSync(path.join(s.supplies, "BAT2", layout.end), "utf8"), "80\n");

    // An end threshold only: a start is refused, none is fine.
    const endOnly = scratch(row, { end: layout.end }, row.held);
    t.after(() => fs.rmSync(endOnly.root, { recursive: true, force: true }));
    assert.equal(endOnly.run("BAT0", "70", "60").status, 3);
    assert.deepEqual(endOnly.held(), row.held);
    assert.equal(endOnly.run("BAT0", "70", "0").status, 0);
    assert.equal(endOnly.held().end, 70);
  }
});
