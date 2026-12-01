import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
// usage: node ts_run.mjs <070 migration> <057 migration>
const db = new PGlite();
const here = f => readFileSync(new URL("./" + f, import.meta.url), "utf8");
await db.exec(here("ts_stub.sql"));
// real databases already hold payroll history (064) - 070 must not trip over it
await db.exec(`INSERT INTO approval_events (organization_id, request_type, request_key, action, to_status)
  VALUES ('00000000-0000-0000-0000-000000000001', 'expense_claim', 'x', 'included_in_payroll', 'paid')`);
const mig = readFileSync(process.argv[2], "utf8");
await db.exec(mig);
await db.exec(here("ts_triggers.sql"));
await db.exec(mig);   // re-runnable
// 057's resolve RPC (unchanged by 070), to check it still works with line-level rules
const s057 = readFileSync(process.argv[3], "utf8");
const a = s057.indexOf("CREATE OR REPLACE FUNCTION timesheet_resolve_and_approve_day(");
await db.exec(s057.slice(a, s057.indexOf("$$;", a) + 3) + "\nGRANT EXECUTE ON FUNCTION timesheet_resolve_and_approve_day(uuid, date, text) TO authenticated;");

const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
const O = id(1), P = id(11), A = id(12), X = id(13), E = id(14), E2 = id(15), J1 = id(21), J2 = id(22);
const W = "2026-11-23";
await db.exec(`INSERT INTO organizations VALUES ('${O}');
 INSERT INTO profiles (id, organization_id, auth_user_id, role, reports_to, full_name) VALUES
  ('${P}','${O}','${P}','partner',NULL,'Partner P'), ('${A}','${O}','${A}','assistant_manager','${P}','AM A'),
  ('${X}','${O}','${X}','assistant_manager','${P}','AM X'), ('${E}','${O}','${E}','associate','${A}','Emp E'),
  ('${E2}','${O}','${E2}','associate','${A}','Emp E2');
 INSERT INTO jobs VALUES ('${J1}','${O}','ABC/AUD','open'), ('${J2}','${O}','XYZ/TAX','open');`);

let pass = 0, fail = 0;
const t = async (name, fn) => { try { const r = await fn(); if (r === false) throw new Error("assertion false"); pass++; console.log("PASS", name); } catch (e) { fail++; console.log("FAIL", name, "-", e.message); } };
const throws = async (fn, re) => { try { await fn(); return false; } catch (e) { if (re && !re.test(e.message)) throw new Error("wrong error: " + e.message); return true; } };
async function as(u, sql, params = []) {
  await db.query("SELECT set_config('test.uid',$1,false)", [u]); await db.exec("SET ROLE authenticated");
  try { return await db.query(sql, params); } finally { await db.exec("RESET ROLE"); }
}
const q = (sql, p = []) => db.query(sql, p).then(r => r.rows);
const entry = async eid => (await q("SELECT * FROM timesheet_entries WHERE id=$1", [eid]))[0];
const week = async who => (await q("SELECT * FROM timesheet_weeks WHERE profile_id=$1 AND week_start_date=$2", [who, W]))[0];
const line = (u, eid, action, reason = null) => as(u, "SELECT timesheet_review_entry($1,$2,$3) AS r", [eid, action, reason]).then(r => r.rows[0].r);
const whole = (u, who, action, reason = null, expected = null) => as(u, "SELECT timesheet_review_week($1,$2,$3,$4,$5) AS r", [who, W, action, reason, expected]).then(r => r.rows[0].r);
async function addDraft(who, date, job, hours, note) {
  const day = (new Date(date + "T00:00:00Z").getUTCDay() + 6) % 7;
  return (await as(who, `INSERT INTO timesheet_entries (organization_id, profile_id, job_id, week_start_date, entry_date, day_index, hours, narration)
    VALUES ($1,$2,$3,$4,$5,$6,$7,$8) RETURNING id`, [O, who, job, W, date, day, hours, note])).rows[0].id;
}
const submit = who => as(who, "UPDATE timesheet_entries SET status='pending' WHERE profile_id=$1 AND status IN ('draft','queried','rejected')", [who]);
const notifs = () => q("SELECT * FROM notif_log");
const submitDrafts = who => as(who, "UPDATE timesheet_entries SET status='pending' WHERE profile_id=$1 AND status = 'draft'", [who]);
const events = eid => q("SELECT * FROM timesheet_entry_events WHERE entry_id=$1 ORDER BY occurred_at, action", [eid]);

// ---- E: 4 entries Mon/Tue/Wed, submitted ----
const m1 = await addDraft(E, "2026-11-23", J1, 4, "Audit fieldwork");
const m2 = await addDraft(E, "2026-11-23", J2, 4, "Tax workings");
const t1 = await addDraft(E, "2026-11-24", J1, 8, "Audit fieldwork");
const w1 = await addDraft(E, "2026-11-25", J2, 8, "Return filing");
await t("drafts: week row status draft", async () => (await week(E)).status === "draft");
await submit(E);
await t("submission stamps submitted_at; week Pending Review", async () => !!(await entry(m1)).submitted_at && (await week(E)).status === "pending_review" && (await week(E)).pending_count === 4);
await t("employee cannot write submitted_at themselves", async () => { await as(E, "UPDATE timesheet_entries SET narration=narration WHERE id=$1", [m1]).catch(() => {}); const before = (await entry(m1)).submitted_at; await as(E, "UPDATE timesheet_entries SET submitted_at='2020-01-01' WHERE id=$1", [m1]).catch(() => {}); return +new Date((await entry(m1)).submitted_at) === +new Date(before); });

// ---- line items ----
await t("1. approve one line: only that entry, reviewer + time recorded", async () => {
  await line(A, m1, "approve"); const e = await entry(m1), o = await entry(m2);
  return e.status === "approved" && e.decided_by === A && !!e.decided_at && o.status === "pending";
});
await t("1. overall Partially Approved; audit event (line scope)", async () => {
  const ev = await events(m1); return (await week(E)).status === "partially_approved" && ev.some(x => x.action === "approved" && x.scope === "line" && x.actor_id === A);
});
await t("7. repeated approve click refused, no extra event or e-mail", async () => {
  const ev = (await events(m1)).length, n = (await notifs()).length;
  const r = await throws(() => line(A, m1, "approve"), /already approved/);
  return r && (await events(m1)).length === ev && (await notifs()).length === n;
});
await t("query needs a comment", () => throws(() => line(A, m2, "query", ""), /comment/));
await t("2. query one line: only that entry Queried, overall Queried, day round opened, employee e-mailed", async () => {
  await line(A, m2, "query", "Split hours by return please");
  const e = await entry(m2), rounds = await q("SELECT * FROM timesheet_day_queries WHERE profile_id=$1", [E]);
  const n = (await notifs()).filter(x => x.data.decision === "queried");
  return e.status === "queried" && e.query_reason === "Split hours by return please" && (await entry(t1)).status === "pending"
    && (await week(E)).status === "queried" && rounds.length === 1 && rounds[0].status === "open" && n.length === 1;
});
await t("reject needs a reason", () => throws(() => line(A, t1, "reject", "no"), /rejection/));
await t("3. reject one line: reason, reviewer, time; e-mailed; approval_events 'rejected'", async () => {
  await line(A, t1, "reject", "Wrong job code - this was tax work");
  const e = await entry(t1), ev = await q("SELECT * FROM approval_events WHERE to_status='rejected'");
  return e.status === "rejected" && e.decided_by === A && e.query_reason.startsWith("Wrong job") &&
    (await notifs()).some(x => x.data.decision === "rejected") && ev.length === 1 && ev[0].reason.startsWith("Wrong job");
});
await t("line-level: a pending entry on a date with an open query can still be decided", async () => {
  const x = await addDraft(E, "2026-11-23", J1, 1, "Review notes"); await submitDrafts(E);
  await line(A, x, "approve"); return (await entry(x)).status === "approved";
});
await t("8. Approve Entire Timesheet refused while entries are queried / rejected - and names them", async () => {
  let msg = ""; try { await whole(A, E, "approve"); } catch (e) { msg = e.message; }
  return /Resolve these entries first/.test(msg) && /XYZ\/TAX 4h \(queried\)/.test(msg) && /ABC\/AUD 8h \(rejected\)/.test(msg)
    && (await entry(w1)).status === "pending";
});
await t("permissions: another AM cannot decide", () => throws(() => line(X, w1, "approve"), /cannot decide/));
await t("permissions: employee cannot decide own entry (RPC or direct)", async () =>
  await throws(() => line(E, w1, "approve"), /cannot decide/) && await throws(() => as(E, "UPDATE timesheet_entries SET status='approved', decided_by=$2 WHERE id=$1", [w1, E])));
await t("permissions: another AM cannot reject the entire timesheet", () => throws(() => whole(X, E, "reject", "nope nope"), /cannot decide/));
await t("approved entry locked against employee edits", () => throws(() => as(E, "UPDATE timesheet_entries SET hours=2 WHERE id=$1", [m1]), /no longer be changed/));
await t("queried / rejected entry cannot be approved directly by the reviewer", async () =>
  await throws(() => as(A, "UPDATE timesheet_entries SET status='approved', decided_by=$2 WHERE id=$1", [m2, A]), /cannot be approved directly/)
  && await throws(() => line(A, t1, "approve"), /already rejected/));

// ---- employee corrects + resubmits ----
await t("employee corrects the queried entry (event 'corrected' keeps before/after)", async () => {
  await as(E, "UPDATE timesheet_entries SET hours=3, narration='Tax workings - GSTR-3B' WHERE id=$1", [m2]);
  const ev = (await events(m2)).find(x => x.action === "corrected");
  return !!ev && +ev.entry_before.hours === 4 && +ev.entry_after.hours === 3;
});
await t("employee may not raise a query on themselves", () => throws(() => as(E, "UPDATE timesheet_entries SET query_reason='x' WHERE id=$1", [w1]), /no longer be changed|approver/));
await t("resubmit only the queried entry -> pending + resubmitted_at; round resubmitted", async () => {
  await as(E, "UPDATE timesheet_entries SET status='pending' WHERE id=$1", [m2]);
  const e = await entry(m2), r = (await q("SELECT * FROM timesheet_day_queries WHERE profile_id=$1", [E]))[0];
  return e.status === "pending" && !!e.resubmitted_at && e.query_reason === "Split hours by return please" && r.status === "resubmitted"
    && (await entry(t1)).status === "rejected";
});
await t("rejected entry: date open for corrections (date lock) and resubmittable", async () => {
  await as(E, "UPDATE timesheet_entries SET job_id=$2 WHERE id=$1", [t1, J2]);
  const extra = await addDraft(E, "2026-11-24", J2, 1, "Extra"); await as(E, "DELETE FROM timesheet_entries WHERE id=$1", [extra]);
  await as(E, "UPDATE timesheet_entries SET status='pending' WHERE id=$1", [t1]);
  const e = await entry(t1); return e.status === "pending" && !!e.resubmitted_at;
});
await t("overall back to Partially Approved after resubmission", async () => (await week(E)).status === "partially_approved");
await t("resubmitted entries are the same rows - hours never doubled", async () =>
  (await q("SELECT count(*)::int n, sum(hours)::float h FROM timesheet_entries WHERE profile_id=$1", [E]))[0].n === 5);

// ---- entire approval ----
await t("entire approval refused when the confirmed count is stale", () => whole(A, E, "approve", null, 99).then(() => false, e => /changed since you opened it/.test(e.message)));
await t("9. Approve Entire Timesheet: remaining pending approved, Fully Approved, earlier approval kept", async () => {
  const before = (await entry(m1)).decided_at;
  const r = await whole(A, E, "approve", null, 3);
  const w = await week(E), all = await q("SELECT status FROM timesheet_entries WHERE profile_id=$1", [E]);
  return r.entries === 3 && w.status === "fully_approved" && w.decision === "approved_all" && w.decided_by === A
    && all.every(x => x.status === "approved") && +new Date((await entry(m1)).decided_at) === +new Date(before);
});
await t("query round closed as approved after everything on the date is approved", async () =>
  (await q("SELECT status, resolution FROM timesheet_day_queries WHERE profile_id=$1", [E]))[0].resolution === "approved");
await t("entire-approval events carry scope 'timesheet' and one batch", async () => {
  const ev = await q("SELECT DISTINCT batch_id FROM timesheet_entry_events WHERE profile_id=$1 AND scope='timesheet'", [E]); return ev.length === 1;
});
await t("7. second entire approval: refused, no duplicate e-mail", async () => {
  const n = (await notifs()).length; return await throws(() => whole(A, E, "approve"), /Nothing/) && (await notifs()).length === n;
});

// ---- entire rejection (E2) ----
const a1 = await addDraft(E2, "2026-11-23", J1, 8, "Fieldwork");
const a2 = await addDraft(E2, "2026-11-24", J1, 8, "Fieldwork");
const a3 = await addDraft(E2, "2026-11-25", J2, 8, "Tax");
await submit(E2);
await line(A, a3, "query", "Which return was this for?");
await t("Reject Entire Timesheet needs a reason", () => throws(() => whole(A, E2, "reject", ""), /reason/));
await t("10. Reject Entire Timesheet: pending + queried -> Rejected, reason/reviewer recorded, overall Rejected", async () => {
  const r = await whole(A, E2, "reject", "Timesheet does not match the engagement plan", 3);
  const w = await week(E2), rows = await q("SELECT status, query_reason FROM timesheet_entries WHERE profile_id=$1", [E2]);
  return r.entries === 3 && w.status === "rejected" && w.decision === "rejected_all" && w.decision_reason.startsWith("Timesheet does not")
    && rows.every(x => x.status === "rejected" && x.query_reason.startsWith("Timesheet does not"));
});
await t("entire rejection keeps the line items (no delete) and closes the open query round", async () =>
  (await q("SELECT count(*)::int n FROM timesheet_entries WHERE profile_id=$1", [E2]))[0].n === 3 &&
  (await q("SELECT resolution FROM timesheet_day_queries WHERE profile_id=$1", [E2]))[0].resolution === "rejected");
await t("entire rejection: one e-mail to the employee", async () => (await notifs()).filter(x => x.type === "timesheet_rejected" && x.data.decision === "rejected" && x.to_ids.includes(E2)).length === 1);
await t("employee resubmits the rejected timesheet; reviewer can review it again", async () => {
  await submit(E2); const w = await week(E2);
  await line(A, a1, "approve");
  return w.status === "pending_review" && (await entry(a1)).status === "approved";
});
await t("entire rejection keeps earlier approvals -> Partially Rejected", async () => {
  await whole(A, E2, "reject", "Days 2 and 3 need rework");
  const w = await week(E2); return w.status === "partially_rejected" && (await entry(a1)).status === "approved" && (await entry(a2)).status === "rejected";
});
await t("Partner (org-wide) can decide too - no extra partner stage", async () => {
  await submit(E2); await line(P, a2, "approve"); return (await entry(a2)).status === "approved";
});
await t("057 Resolve & approve still works for an open query", async () => {
  await line(A, a3, "query", "Which client please?");
  await as(A, "SELECT timesheet_resolve_and_approve_day($1,'2026-11-25','Confirmed by phone')", [E2]);
  return (await entry(a3)).status === "approved" && (await week(E2)).status === "fully_approved";
});
await t("undo still works (approved -> pending, logged as reopened)", async () => {
  await as(A, "UPDATE timesheet_entries SET status='pending', query_reason='', decided_by=NULL, decided_at=NULL WHERE id=$1", [a3]);
  return (await entry(a3)).status === "pending" && (await events(a3)).some(x => x.action === "reopened");
});

// ---- audit + visibility ----
await t("audit history of one entry: submitted, queried, corrected, resubmitted, approved", async () => {
  const acts = (await events(m2)).map(x => x.action);
  return ["submitted", "queried", "corrected", "resubmitted", "approved"].every(a => acts.includes(a));
});
await t("RLS: employee sees own history; unrelated AM sees nothing", async () =>
  (await as(E, "SELECT * FROM timesheet_entry_events")).rows.every(x => x.profile_id === E) && (await as(E, "SELECT * FROM timesheet_entry_events")).rows.length > 0
  && (await as(X, "SELECT * FROM timesheet_entry_events")).rows.length === 0 && (await as(X, "SELECT * FROM timesheet_weeks")).rows.length === 0);
await t("RLS: nobody writes events / weeks directly", async () =>
  await throws(() => as(A, "DELETE FROM timesheet_entry_events"), /permission denied/) && await throws(() => as(A, "UPDATE timesheet_weeks SET status='fully_approved'"), /permission denied/));
await t("existing rule kept: approver cannot change hours", () => throws(() => as(A, "UPDATE timesheet_entries SET hours=1 WHERE id=$1", [a3]), /cannot change the hours/));

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
