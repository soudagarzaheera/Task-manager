// 077 Partner expense self-approval - the five scenarios plus history, duplicates and guards.
//   cd supabase/tests/077_partner_expense_self_approval
//   npm install --no-save @electric-sql/pglite@0.2
//   node run.mjs
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";

const MIG = n => readFileSync(new URL(`../../migrations/${n}`, import.meta.url), "utf8");
const db = new PGlite();
await db.exec(readFileSync(new URL("../072_074_access_and_expenses/stub.sql", import.meta.url), "utf8"));
// approval history as in 056 / 064: one row per header status change, reason from app.approval_reason
await db.exec(`
CREATE TABLE approval_events (id serial PRIMARY KEY, request_key text, owner uuid, action text, from_status text,
  to_status text, actor uuid, reason text);
CREATE FUNCTION approval_events_claims() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NULL; END IF;
  INSERT INTO approval_events (request_key, owner, action, from_status, to_status, actor, reason)
  VALUES (NEW.id::text, NEW.profile_id, NEW.status, OLD.status, NEW.status,
          COALESCE(auth_profile_id(), NEW.approved_by, NEW.profile_id), NULLIF(current_setting('app.approval_reason', true), ''));
  RETURN NULL;
END $$;
CREATE TRIGGER trg_approval_events_claims AFTER UPDATE OF status ON expense_claims FOR EACH ROW EXECUTE FUNCTION approval_events_claims();`);
await db.exec(MIG("074_expense_line_review.sql"));

const ORG = "00000000-0000-0000-0000-000000000001";
const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
const U = { P1: id(1), P2: id(2), M1: id(3), A1: id(4), E1: id(5), PX: id(6) };
await db.exec(`INSERT INTO organizations VALUES ('${ORG}','Firm');
  INSERT INTO profiles (id, organization_id, auth_user_id, role, full_name, reports_to) VALUES
    ('${U.P1}','${ORG}','${U.P1}','partner','Partner One',null),
    ('${U.P2}','${ORG}','${U.P2}','partner','Partner Two',null),
    ('${U.M1}','${ORG}','${U.M1}','manager','Manager',null),
    ('${U.A1}','${ORG}','${U.A1}','assistant_manager','AM','${U.M1}'),
    ('${U.E1}','${ORG}','${U.E1}','associate','Associate','${U.A1}'),
    ('${U.PX}','${ORG}','${U.PX}','partner','Partner Earlier',null);`);

async function as(who, sql, params = []) {
  await db.exec("RESET ROLE");
  await db.query("SELECT set_config('test.uid', $1, false)", [U[who] || ""]);
  await db.exec("SET ROLE authenticated");
  try { return await db.query(sql, params); } finally { await db.exec("RESET ROLE"); }
}
const sys = async (sql, p = []) => (await db.query(sql, p)).rows;
let pass = 0, fail = 0;
async function ok(name, fn) {
  try { const r = await fn(); if (r === false) throw new Error("assertion false"); pass++; console.log("  ok   " + name); }
  catch (e) { fail++; console.log("  FAIL " + name + " - " + e.message); }
}
async function denied(name, fn, re) {
  try { await fn(); fail++; console.log("  FAIL " + name + " - expected an error"); }
  catch (e) {
    if (re && !re.test(e.message)) { fail++; console.log("  FAIL " + name + " - wrong error: " + e.message); }
    else { pass++; console.log("  ok   " + name + "  -> " + e.message.slice(0, 90)); }
  }
}
// The app's path: insert a draft, add lines, then submit (UPDATE status) - all as the employee.
async function claimAndSubmit(who, amounts) {
  const c = (await as(who, `INSERT INTO expense_claims (organization_id, profile_id, claim_month) VALUES ($1,$2,'2026-11') RETURNING id`, [ORG, U[who]])).rows[0].id;
  for (const a of amounts) await as(who, `INSERT INTO expense_claim_lines (claim_id, amount) VALUES ($1,$2)`, [c, a]);
  await as(who, `UPDATE expense_claims SET status='submitted', submitted_at=now() WHERE id=$1`, [c]);
  return c;
}
const claim = async c => (await sys("SELECT * FROM expense_claims WHERE id=$1", [c]))[0];
const lines = async c => sys("SELECT * FROM expense_claim_lines WHERE claim_id=$1", [c]);
const history = async c => sys("SELECT action, reason, actor FROM approval_events WHERE request_key=$1 ORDER BY id", [c]);

// a Partner claim submitted before 077 (nobody could approve it)
const stuck = (await sys(`INSERT INTO expense_claims (organization_id, profile_id, claim_month) VALUES ('${ORG}','${U.PX}','2026-10') RETURNING id`))[0].id;
await sys(`INSERT INTO expense_claim_lines (claim_id, amount) VALUES ('${stuck}', 120), ('${stuck}', 80)`);
await sys(`UPDATE expense_claims SET status='submitted', submitted_at=now() WHERE id='${stuck}'`);
await db.exec(MIG("077_partner_expense_self_approval.sql"));
await db.exec(MIG("077_partner_expense_self_approval.sql"));   // re-runnable

console.log("\nPartner claims");
const p1 = await claimAndSubmit("P1", [450]);
await ok("1. Partner submits one expense -> claim and line Approved at once", async () => {
  const c = await claim(p1), l = await lines(p1);
  return c.status === "approved" && c.approved_by === U.P1 && !!c.approved_at && c.approval_source === "partner_self_approval" &&
    c.review_state === "fully_approved" && l.length === 1 && l[0].review_status === "approved" && l[0].reviewed_by === U.P1;
});
const p2 = await claimAndSubmit("P2", [100, 250.5, 75, 30]);
await ok("2. Partner submits four expenses -> every line Approved, none Pending", async () => {
  const c = await claim(p2), l = await lines(p2);
  return c.status === "approved" && c.review_state === "fully_approved" && l.length === 4 && l.every(x => x.review_status === "approved");
});
await ok("History: submitted then ONE approval, source 'System – Partner Self-Approval'", async () => {
  const h = await history(p2);
  return h.map(x => x.action).join() === "submitted,approved" && h[1].reason === "System – Partner Self-Approval" && h[1].actor === U.P2;
});
await ok("Line history: one 'approved' event per line, with the system remark", async () => {
  const ev = await sys("SELECT action, remark FROM expense_line_events WHERE claim_id=$1", [p2]);
  return ev.length === 4 && ev.every(e => e.action === "approved" && e.remark === "System – Partner Self-Approval");
});
await ok("Re-saving the approved claim adds no second approval", async () => {
  await sys(`UPDATE expense_claims SET status='approved' WHERE id='${p2}'`);
  const h = await history(p2), ev = await sys("SELECT count(*)::int n FROM expense_line_events WHERE claim_id=$1", [p2]);
  return h.filter(x => x.action === "approved").length === 1 && ev[0].n === 4;
});
await ok("Partner claim submitted before 077 is approved by the migration", async () => {
  const c = await claim(stuck), l = await lines(stuck), h = await history(stuck);
  return c.status === "approved" && c.approval_source === "partner_self_approval" && l.every(x => x.review_status === "approved") &&
    h.filter(x => x.action === "approved").length === 1;
});

console.log("\nother roles keep their approval workflow");
for (const [n, who, label] of [[3, "A1", "AM"], [4, "M1", "Manager"], [5, "E1", "Associate"]]) {
  const c = await claimAndSubmit(who, [60, 40]);
  await ok(`${n}. ${label} submits -> stays Submitted, lines Pending, no system approval`, async () => {
    const h = await claim(c), l = await lines(c);
    return h.status === "submitted" && h.approval_source === null && h.approved_by === null && l.every(x => x.review_status === "pending");
  });
  if (who === "E1") {
    await denied("   Associate cannot approve their own claim", () => as("E1", "SELECT expense_review_claim($1,'approve')", [c]), /cannot decide/);
    await ok("   Their AM queries one line and approves the other (line review unchanged)", async () => {
      const l = await lines(c);
      await as("A1", "SELECT expense_review_line($1,'query','Which client?')", [l[0].id]);
      await as("A1", "SELECT expense_review_line($1,'approve')", [l[1].id]);
      const h = await claim(c);
      return h.status === "submitted" && h.review_state === "queried" && h.approval_source === null;
    });
  }
  if (who === "A1") {
    await ok("   A Partner approves the AM's claim -> approver source, not system", async () => {
      await as("P1", "SELECT expense_review_claim($1,'approve')", [c]);
      const h = await claim(c);
      return h.status === "approved" && h.approved_by === U.P1 && h.approval_source === null &&
        (await history(c)).find(x => x.action === "approved").reason === null;
    });
  }
  if (who === "M1") {
    await denied("   A Manager cannot mark their own claim as system-approved", () =>
      as("M1", `UPDATE expense_claims SET approval_source='partner_self_approval' WHERE id=$1`, [c]), /set by the system|not allowed/);
    await denied("   Nor approve it directly", () =>
      as("M1", `UPDATE expense_claims SET status='approved', approved_by=$2, approved_at=now() WHERE id=$1`, [c, U.M1]), /not allowed/);
  }
}

console.log("\nrole comes from the database");
await ok("A Partner deactivated before submitting is not self-approved", async () => {
  const c = (await as("P1", `INSERT INTO expense_claims (organization_id, profile_id, claim_month) VALUES ($1,$2,'2026-12') RETURNING id`, [ORG, U.P1])).rows[0].id;
  await as("P1", `INSERT INTO expense_claim_lines (claim_id, amount) VALUES ($1, 10)`, [c]);
  await sys(`UPDATE profiles SET is_active=false WHERE id='${U.P1}'`);
  await sys(`UPDATE expense_claims SET status='submitted' WHERE id='${c}'`);
  await sys(`UPDATE profiles SET is_active=true WHERE id='${U.P1}'`);
  return (await claim(c)).status === "submitted";
});
await denied("Nobody inserts a claim with an approval source", () =>
  as("E1", `INSERT INTO expense_claims (organization_id, profile_id, claim_month, approval_source) VALUES ($1,$2,'2026-12','partner_self_approval')`, [ORG, U.E1]),
  /set by the system/);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
