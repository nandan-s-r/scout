import assert from "node:assert/strict";
import test from "node:test";
import { projectSecret } from "../../../supabase/functions/_shared/project_secret.ts";

const from = (env: Record<string, string>) => projectSecret(name => env[name]);
test("Edge clients support modern-only and legacy-only projects and prefer the default modern key", () => {
  const modern = {SUPABASE_SECRET_KEYS: JSON.stringify({default: "modern", other: "other"})};
  const legacy = {SUPABASE_SERVICE_ROLE_KEY: "legacy"};
  assert.equal(from(modern), "modern");
  assert.equal(from(legacy), "legacy");
  assert.equal(from({...legacy,...modern}), "modern");
  assert.throws(() => from({SUPABASE_SECRET_KEYS: '{"unclosed": ' }), /^Error: Invalid SUPABASE_SECRET_KEYS configuration$/);
  assert.throws(() => from({SUPABASE_PUBLISHABLE_KEYS: '{"default":"public"}'}), /Configure the project's default secret/);
});
