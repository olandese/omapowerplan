const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const test = require("node:test");

const source = fs.readFileSync(new URL("../PowerModel.js", `file://${__dirname}/`), "utf8");
const model = {};
vm.createContext(model);
vm.runInContext(source, model);

test("effectiveChargeLimit uses the kernel's end when UPower asks for more", () => {
  // UPower's hwdb default is CHARGE_LIMIT=75,80; thinkpad_acpi on some
  // ThinkPads holds only 75/75%.
  const info = {
    limit_mode: "threshold",
    limit_state: "on",
    limit_end: "80",
    limit_start: "75",
    threshold: "75%"
  };
  const corrected = model.effectiveChargeLimit(info, { end: 75, start: 75 });
  assert.equal(corrected.limit_end, "75");
  assert.equal(corrected.limit_start, "0");
  assert.equal(corrected.threshold, "75%");
  assert.equal(info.limit_end, "80"); // does not mutate its input
  assert.equal(model.chargeLimitFraction(corrected), 0.75);
  assert.equal(model.chargeLimitStart(corrected), 0);
  assert.equal(model.chargeLimitLabel(corrected, null, String), "Charge to only 75%");
});

test("effectiveChargeLimit keeps a start below the kernel's end", () => {
  const info = { limit_mode: "threshold", limit_end: "80", limit_start: "70" };
  const corrected = model.effectiveChargeLimit(info, { end: 75, start: 60 });
  assert.equal(corrected.limit_end, "75");
  assert.equal(corrected.limit_start, "60");
  assert.equal(model.chargeLimitStart(corrected), 60);
});

test("effectiveChargeLimit leaves matching or non-threshold data alone", () => {
  const matching = { limit_mode: "threshold", limit_end: "75", limit_start: "0" };
  assert.equal(model.effectiveChargeLimit(matching, { end: 75, start: 75 }), matching);
  const startAboveEnd = { limit_mode: "threshold", limit_end: "75", limit_start: "75" };
  assert.equal(model.effectiveChargeLimit(startAboveEnd, { end: 75, start: 75 }), startAboveEnd);
  const firmware = { limit_mode: "firmware", limit_end: "80" };
  assert.equal(model.effectiveChargeLimit(firmware, { end: 75, start: 75 }), firmware);
  const noLimit = { limit_mode: "threshold", limit_end: "80" };
  assert.equal(model.effectiveChargeLimit(noLimit, { end: 100, start: 0 }), noLimit);
  assert.equal(model.effectiveChargeLimit(noLimit, {}), noLimit);
  assert.equal(Object.keys(model.effectiveChargeLimit(null, null)).length, 0);
});
