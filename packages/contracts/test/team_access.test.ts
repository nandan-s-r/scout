import test from "node:test";
import assert from "node:assert/strict";
import { handleTeamAccess } from "../../../supabase/functions/team-access/handler.ts";
import { authCallbackFragment, setupTokenFromLink } from "../../../apps/web/src/auth-links.ts";
import { teamSignupEmail } from "../../../apps/web/src/team-signup.ts";
const user = "11111111-1111-4111-8111-111111111111", workspace = "22222222-2222-4222-8222-222222222222";
const request = (body: unknown) => new Request("https://scout.test", { method: "POST", headers: { authorization: "Bearer valid-user", "x-workspace-id": workspace }, body: JSON.stringify(body) });
const input = { op: "invite", email: "colleague@example.com", role: "analyst", request_id: workspace };

test("email callbacks expose auth parameters before the SDK initializes", () => {
  for (const type of ["signup", "recovery"]) {
    const params = `access_token=test-access&refresh_token=test-refresh&type=${type}`;
    for (const route of ["desk", "set-password", "join"]) {
      const result = authCallbackFragment(`#/${route}#${params}`);
      const parsed = new URLSearchParams(result.slice(1));
      assert.equal(parsed.get("access_token"), "test-access");
      assert.equal(parsed.get("type"), type);
    }
    assert.equal(authCallbackFragment(`#${params}`), `#${params}`);
  }
  assert.equal(authCallbackFragment("#/join?token_hash=unchanged"), "#/join?token_hash=unchanged");
});

test("company signup accepts only exact 247VC work email addresses", () => {
  assert.equal(teamSignupEmail("  Analyst@247VC.IN "), "analyst@247vc.in");
  assert.equal(teamSignupEmail("analyst+research@247vc.in"), "analyst+research@247vc.in");
  for (const email of ["analyst@gmail.com", "analyst@247vc.in.attacker.test", "analyst@sub.247vc.in", "a@b@247vc.in", "@247vc.in", "a b@247vc.in", "a".repeat(250)+"@247vc.in"]) {
    assert.throws(() => teamSignupEmail(email), /work email/);
  }
});

test("team access authenticates before reading invite data", async () => {
  const response = await handleTeamAccess(request(input), { user: async () => null, rpc: async () => assert.fail(), invite: async () => assert.fail() });
  assert.equal(response.status, 401);
});
test("team access rejects admin role, identity overrides, unknown operations and oversized payloads", async () => {
  for (const body of [{ ...input, role: "admin" }, { ...input, user_id: user }, { ...input, op: "issued" }, { ...input, email: "not-an-email" }, { ...input, request_id: "invalid" }, { ...input, padding: "x".repeat(5000) }]) {
    const response = await handleTeamAccess(request(body), { user: async () => user, rpc: async () => assert.fail(), invite: async () => assert.fail() });
    assert.equal(response.status, 400);
  }
});
test("admin authorization is checked before creating an auth user or link", async () => {
  const response = await handleTeamAccess(request(input), { user: async () => user, rpc: async args => {
    assert.equal(args.p_user_id, user); assert.equal(args.p_workspace_id, workspace); assert.equal(args.p_op, "reserve"); throw Error("SCOUT:Workspace administrator access is required.");
  }, invite: async () => assert.fail("must not issue a credential") });
  assert.equal(response.status, 400);
});
test("new colleague receives an invite token only after the account is bound to the invitation", async () => {
  const ops: string[] = [], token = "a".repeat(64);
  const response = await handleTeamAccess(request(input), { user: async () => user, rpc: async args => {
    ops.push(args.p_op as string); return args.p_op === "reserve" ? { invitation_id: workspace, needs_setup: true } : { issued: true };
  }, invite: async email => { assert.equal(email, input.email); ops.push("generate-invite"); return { user_id: user, token_hash: token }; } });
  assert.equal(response.status, 200); assert.deepEqual(ops, ["reserve", "generate-invite", "issued"]);
  assert.equal((await response.json()).token_hash, token);
});
test("existing verified users get a join invitation without a recovery or login token", async () => {
  const response = await handleTeamAccess(request(input), { user: async () => user, rpc: async () => ({ invitation_id: workspace, needs_setup: false }), invite: async () => assert.fail("never generate an existing user's credential") });
  assert.deepEqual(await response.json(), { invitation_id: workspace, needs_setup: false });
});
test("an issuance failure returns no token or raw provider diagnostics", async () => {
  const ops: unknown[] = [];
  const response = await handleTeamAccess(request(input), { user: async () => user, rpc: async args => {
    ops.push(args.p_op); return { invitation_id: workspace, needs_setup: true };
  }, invite: async () => { throw Error("private provider diagnostic and token"); } });
  assert.deepEqual(ops, ["reserve", "failed"]); assert.equal(response.status, 400); assert.equal((await response.text()).includes("diagnostic"), false);
});
test("acceptance derives the identity from the session and needs no selected workspace", async () => {
  const response = await handleTeamAccess(request({ op: "accept" }), { user: async () => user, rpc: async args => {
    assert.equal(args.p_user_id, user); assert.equal(args.p_workspace_id, null); return { accepted: 1 };
  }, invite: async () => assert.fail() });
  assert.deepEqual(await response.json(), { accepted: 1 });
});
test("setup links parse only supported flows and bounded token hashes", () => {
  const token = "b".repeat(64);
  assert.deepEqual(setupTokenFromLink(`https://scout.test/#/join?token_hash=${token}&type=invite`), { token, type: "invite" });
  assert.deepEqual(setupTokenFromLink(`https://scout.test/#/set-password?token_hash=${token}&type=recovery`), { token, type: "recovery" });
  for (const value of [`https://scout.test/#/join?token_hash=${token}&type=magiclink`, "https://scout.test/#/join?token_hash=short", `https://scout.test/?token_hash=${token}`, `https://scout.test/#/desk?token_hash=${token}`]) assert.equal(setupTokenFromLink(value), null);
});
