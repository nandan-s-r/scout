import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import Ajv2020 from "ajv/dist/2020.js";
import addFormats from "ajv-formats";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const BASE = "https://scout.247vc.internal/contracts/";
const ajv = new Ajv2020({ allErrors: true, strict: false });
addFormats(ajv);
for (const f of readdirSync(join(root, "schemas"))) ajv.addSchema(JSON.parse(readFileSync(join(root, "schemas", f), "utf8")));

const load = (kind) => readdirSync(join(root, "fixtures", kind)).map((f) => [f, JSON.parse(readFileSync(join(root, "fixtures", kind, f), "utf8"))]);

for (const [name, fx] of load("valid")) {
  test(`valid: ${name}`, () => {
    const v = ajv.getSchema(BASE + fx.schema);
    assert.ok(v, `schema ${fx.schema} not found`);
    assert.ok(v(fx.data), JSON.stringify(v.errors, null, 1));
  });
}
for (const [name, fx] of load("invalid")) {
  test(`invalid: ${name}`, () => {
    const v = ajv.getSchema(BASE + fx.schema);
    assert.ok(v, `schema ${fx.schema} not found`);
    assert.equal(v(fx.data), false, "expected rejection");
  });
}
