import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";

const MIG = process.argv[2];
const db = new PGlite();
await db.exec(readFileSync(new URL("./stub.sql", import.meta.url), "utf8"));
await db.exec(readFileSync(MIG, "utf8"));
await db.exec(readFileSync(MIG, "utf8"));   // re-runnable

const ORG = "00000000-0000-0000-0000-000000000001", ORG2 = "00000000-0000-0000-0000-000000000002";
const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
const U = { P1: id(101), P2: id(102), A1: id(103), A2: id(104), M1: id(105), E1: id(106), X1: id(107) };
const people = [["P1", "partner"], ["P2", "partner"], ["A1", "assistant_manager"], ["A2", "assistant_manager"], ["M1", "manager"], ["E1", "associate"]];
await db.exec(`INSERT INTO organizations VALUES ('${ORG}','Firm'),('${ORG2}','Other');
  INSERT INTO clients VALUES ('${id(900)}','${ORG}','Acme Ltd');` +
  people.map(([k, r]) => `INSERT INTO profiles VALUES ('${U[k]}','${ORG}','${U[k]}','${r}',true,null,'${k} name');`).join("") +
  `INSERT INTO profiles VALUES ('${U.X1}','${ORG2}','${U.X1}','partner',true,null,'Other org partner');` +
  [1, 2, 3, 4, 5, 6].map(n => `INSERT INTO jobs (id, organization_id, client_id, job_code, title) VALUES ('${id(n)}','${ORG}','${id(900)}','J${n}','Job ${n}');`).join(""));
const J = n => id(n);

async function as(who, sql, params = []) {
  await db.exec("RESET ROLE");
  await db.query("SELECT set_config('test.uid', $1, false)", [U[who] || ""]);
  await db.exec("SET ROLE authenticated");
  try { return await db.query(sql, params); }
  finally { await db.exec("RESET ROLE"); }
}
const sys = (sql, p = []) => db.query(sql, p);
let pass = 0, fail = 0;
async function ok(name, fn) {
  try { const r = await fn(); if (r === false) throw new Error("assertion false"); pass++; console.log("PASS", name); }
  catch (e) { fail++; console.log("FAIL", name, "-", e.message); }
}
async function denied(name, fn, re) {
  try { await fn(); fail++; console.log("FAIL", name, "- expected an error, none raised"); }
  catch (e) {
    if (re && !re.test(e.message)) { fail++; console.log("FAIL", name, "- wrong error:", e.message); }
    else { pass++; console.log("PASS", name, "->", e.message.slice(0, 110)); }
  }
}
const reqOf = async n => (await sys("SELECT * FROM job_closure_requests WHERE job_id=$1 ORDER BY requested_at DESC LIMIT 1", [J(n)])).rows[0];
const jobOf = async n => (await sys("SELECT * FROM jobs WHERE id=$1", [J(n)])).rows[0];
const rpc = (who, fn, args) => as(who, `SELECT ${fn}(${args.map((_, i) => "$" + (i + 1)).join(",")}) AS r`, args);

// ---- setup: designated AM ----
await denied("Non-partner (AM) cannot set the designated AM", () => rpc("A2", "set_job_closure_billing_am", [U.A2]), /Only a Partner/);
await denied("A Manager cannot be designated (must be an AM)", () => rpc("P1", "set_job_closure_billing_am", [U.M1]), /active Assistant Manager/);
await ok("Partner designates A1", async () => { await rpc("P1", "set_job_closure_billing_am", [U.A1]); });
await denied("Settings table not writable directly", () => as("P1", `UPDATE job_closure_settings SET billing_am_profile_id='${U.A2}'`), /permission denied/);

// ---- 1 / 2: requests ----
await ok("1. AM (A2) requests closure of J1", async () => { await rpc("A2", "request_job_closure", [J(1), "All work filed"]); });
await ok("1. J1 stays active, request Awaiting Billing / Pending", async () => {
  const j = await jobOf(1), r = await reqOf(1);
  return j.status === "open" && j.closure_requested_by === U.A2 && r.status === "awaiting_billing" && r.billing_status === "pending";
});
await ok("1. Designated AM and Partners see the request", async () =>
  (await as("A1", "SELECT * FROM job_closure_requests")).rows.length === 1 && (await as("P2", "SELECT * FROM job_closure_requests")).rows.length === 1);
await ok("1. Designated AM was notified (billing needed)", async () =>
  (await sys("SELECT * FROM notif_log WHERE type='job_closure_billing_needed'")).rows.some(r => r.to_ids.includes(U.A1)));
await ok("2. Manager (M1) requests closure of J2", async () => { await rpc("M1", "request_job_closure", [J(2), "Engagement done"]); });
await denied("Duplicate open request refused", () => rpc("M1", "request_job_closure", [J(2), "again please"]), /already waiting/);
await denied("Partner cannot initiate closure", () => rpc("P1", "request_job_closure", [J(3), "close it now"]), /Assistant Manager or Manager/);
await denied("Employee cannot initiate closure", () => rpc("E1", "request_job_closure", [J(3), "close it now"]), /Assistant Manager or Manager/);
await denied("Closing note required", () => rpc("A2", "request_job_closure", [J(3), "x"]), /closing note/);
await sys(`INSERT INTO tasks (organization_id, job_id, status) VALUES ('${ORG}','${J(6)}','todo')`);
await denied("Open task blocks a request (existing rule)", () => rpc("A2", "request_job_closure", [J(6), "close it now"]), /task/);
await denied("AM cannot close a job directly (API update)", () => as("A2", `UPDATE jobs SET status='closed' WHERE id='${J(3)}'`), /Partner approving/);
await denied("Partner cannot close a job directly either", () => as("P1", `UPDATE jobs SET status='closed' WHERE id='${J(3)}'`), /Partner approving/);
await denied("Closure columns cannot be written directly", () => as("A2", `UPDATE jobs SET closure_approved_by='${U.A2}' WHERE id='${J(3)}'`), /closure request workflow/);
await denied("A job cannot be inserted as closed", () => as("A2", `INSERT INTO jobs (id, organization_id, job_code, title, status) VALUES ('${id(50)}','${ORG}','JX','x','closed')`), /raised as closed/);
await ok("Ordinary job edits still work for AM", async () => { await as("A2", `UPDATE jobs SET title='Job 3 renamed' WHERE id='${J(3)}'`); return (await jobOf(3)).title === "Job 3 renamed"; });

// ---- 3 / 14: pending blocks approval ----
const r1 = (await reqOf(1)).id, r2 = (await reqOf(2)).id;
await ok("3. Designated AM sets Pending (no change)", async () => (await rpc("A1", "set_job_closure_billing_status", [r1, "pending"])).rows[0].r === "awaiting_billing");
await denied("3/14. Partner approve while Pending -> backend rejects", () => rpc("P1", "decide_job_closure", [r1, true, null]), /still Pending/);
await ok("3. J1 still active", async () => (await jobOf(1)).status === "open");

// ---- 6 / 7 / 8 / 9 / 11: access denied ----
await ok("6/9. Other AM (A2) reads job_closure_requests directly -> no rows", async () => (await as("A2", "SELECT id, billing_status FROM job_closure_requests")).rows.length === 0);
await ok("6/9. Other AM cannot see billing via the requester's own row either", async () => (await as("A2", `SELECT billing_status FROM job_closure_requests WHERE requested_by='${U.A2}'`)).rows.length === 0);
await ok("8. Manager reads job_closure_requests -> no rows", async () => (await as("M1", "SELECT * FROM job_closure_requests")).rows.length === 0);
await ok("Employee reads job_closure_requests -> no rows", async () => (await as("E1", "SELECT * FROM job_closure_requests")).rows.length === 0);
await ok("Other organization's partner sees nothing", async () => (await as("X1", "SELECT * FROM job_closure_requests")).rows.length === 0);
await denied("7. Other AM updates billing via RPC -> denied", () => rpc("A2", "set_job_closure_billing_status", [r1, "billed"]), /designated billing/);
await denied("7/9. Other AM updates billing table directly -> denied", () => as("A2", `UPDATE job_closure_requests SET billing_status='billed'`), /permission denied/);
await denied("Designated AM cannot bypass RPC with a direct update", () => as("A1", `UPDATE job_closure_requests SET billing_status='billed'`), /permission denied/);
await denied("Nobody can insert requests directly", () => as("A2", `INSERT INTO job_closure_requests (organization_id, job_id, closing_note, job_code, job_title, requested_by_name) VALUES ('${ORG}','${J(3)}','note!','J3','x','y')`), /permission denied/);
await denied("Manager updates billing via RPC -> denied", () => rpc("M1", "set_job_closure_billing_status", [r1, "billed"]), /designated billing/);
await denied("11. Partner modifies billing status -> denied", () => rpc("P1", "set_job_closure_billing_status", [r1, "billed"]), /designated billing/);
await denied("Designated AM cannot approve", () => rpc("A1", "decide_job_closure", [r1, true, null]), /Only a Partner/);
await denied("Requesting AM cannot approve own request", () => rpc("A2", "decide_job_closure", [r1, true, null]), /Only a Partner/);
await denied("Invalid billing value refused", () => rpc("A1", "set_job_closure_billing_status", [r1, "paid"]), /Pending, Billed or N\/A/);

// ---- 10 ----
await ok("10. Partner sees all requests with billing status", async () => {
  const rows = (await as("P1", "SELECT billing_status FROM job_closure_requests")).rows;
  return rows.length === 2 && rows.every(r => r.billing_status === "pending");
});

// ---- 4 / 12 ----
await ok("4. Designated AM sets Billed -> Awaiting Partner Approval", async () => (await rpc("A1", "set_job_closure_billing_status", [r1, "billed"])).rows[0].r === "awaiting_partner");
await ok("4. Billing change recorded (who/when) + partners notified", async () => {
  const r = await reqOf(1), n = (await sys("SELECT * FROM notif_log WHERE type='job_closure_ready_for_approval'")).rows;
  return r.billing_status_updated_by === U.A1 && !!r.billing_status_updated_at && n.length === 1 && n[0].to_ids.includes(U.P1) && n[0].to_ids.includes(U.P2);
});
await ok("12. Partner approves Billed J1 -> job Closed", async () => {
  await rpc("P1", "decide_job_closure", [r1, true, null]);
  const j = await jobOf(1), r = await reqOf(1);
  return j.status === "closed" && j.closing_note === "All work filed" && j.closure_approved_by === U.P1 && !!j.closed_at
    && r.status === "approved" && r.decided_by === U.P1 && r.decided_by_name === "P1 name" && !!r.decided_at && j.closure_request_id === null;
});
// ---- 17 ----
await denied("17. Second Partner approving the same request -> refused, one approval recorded", () => rpc("P2", "decide_job_closure", [r1, true, null]), /already approved/);
await ok("17. Still exactly one approval in the audit trail", async () =>
  (await sys(`SELECT count(*)::int n FROM audit_logs WHERE action='job_closure_approved' AND entity_id='${r1}'`)).rows[0].n === 1);
await denied("Billing cannot change after decision", () => rpc("A1", "set_job_closure_billing_status", [r1, "pending"]), /already approved/);
await ok("Requester notified of approval without billing status", async () => {
  const n = (await sys("SELECT * FROM notif_log WHERE type='job_closure_approved'")).rows;
  return n.length === 1 && n[0].to_ids.includes(U.A2) && !JSON.stringify(n[0].data).includes("billing");
});

// ---- 5 / 13 ----
await ok("5. Designated AM sets N/A on J2", async () => (await rpc("A1", "set_job_closure_billing_status", [r2, "na"])).rows[0].r === "awaiting_partner");
await ok("13. Partner approves N/A J2 -> job Closed", async () => { await rpc("P2", "decide_job_closure", [r2, true, null]); return (await jobOf(2)).status === "closed"; });

// ---- 15 ----
await ok("15. A2 requests closure of J3", async () => { await rpc("A2", "request_job_closure", [J(3), "Wrapping up J3"]); });
const r3 = (await reqOf(3)).id;
await denied("15. Rejection without reason refused", () => rpc("P1", "decide_job_closure", [r3, false, ""]), /rejection reason/);
await ok("15. Partner rejects (even while billing Pending) -> job stays Active", async () => {
  await rpc("P1", "decide_job_closure", [r3, false, "Final invoice not raised"]);
  const j = await jobOf(3), r = await reqOf(3);
  return j.status === "open" && r.status === "rejected" && r.rejection_reason === "Final invoice not raised"
    && j.closure_rejected_by === U.P1 && j.closure_rejection_reason === "Final invoice not raised" && j.closure_request_id === null;
});
await ok("15. Requester sees the rejection on the job row (no billing info there)", async () => {
  const j = (await as("A2", `SELECT * FROM jobs WHERE id='${J(3)}'`)).rows[0];
  return j.closure_rejection_reason === "Final invoice not raised" && !Object.keys(j).some(k => k.includes("billing"));
});
await ok("15. Requester can submit a new request after rejection", async () => {
  await rpc("A2", "request_job_closure", [J(3), "Invoice raised now"]);
  const j = await jobOf(3); return !!j.closure_request_id && j.closure_rejected_at === null;
});

// ---- 16 ----
const r3b = (await reqOf(3)).id;
await ok("16. Partner changes designated AM to A2", async () => { await rpc("P2", "set_job_closure_billing_am", [U.A2]); });
await ok("16. Previous AM (A1) loses read access immediately", async () => (await as("A1", "SELECT * FROM job_closure_requests")).rows.length === 0);
await denied("16. Previous AM (A1) can no longer update billing", () => rpc("A1", "set_job_closure_billing_status", [r3b, "billed"]), /designated billing/);
await ok("16. New AM (A2) gets read + update access", async () =>
  (await as("A2", "SELECT * FROM job_closure_requests")).rows.length === 4 &&
  (await rpc("A2", "set_job_closure_billing_status", [r3b, "billed"])).rows[0].r === "awaiting_partner");
await ok("Deactivated designated AM loses access", async () => {
  await sys(`UPDATE profiles SET is_active=false WHERE id='${U.A2}'`);
  const n = (await as("A2", "SELECT * FROM job_closure_requests")).rows.length;
  await sys(`UPDATE profiles SET is_active=true WHERE id='${U.A2}'`);
  return n === 0;
});

// ---- 18: timesheets on a closed job ----
await denied("18. Employee books time on closed J1 -> blocked", () =>
  as("E1", `INSERT INTO timesheet_entries (organization_id, job_id, profile_id, hours, entry_date) VALUES ('${ORG}','${J(1)}','${U.E1}',2,'2026-11-30')`), /closed/);
await ok("18. Time on an open job still works", async () => {
  await as("E1", `INSERT INTO timesheet_entries (organization_id, job_id, profile_id, hours, entry_date) VALUES ('${ORG}','${J(4)}','${U.E1}',2,'2026-11-30')`); return true;
});
await sys(`INSERT INTO timesheet_entries (organization_id, job_id, profile_id, hours, entry_date, status) VALUES ('${ORG}','${J(2)}','${U.E1}',3,'2026-11-20','draft')`);
await denied("18. Submitting an old draft on a closed job -> blocked", () =>
  as("E1", `UPDATE timesheet_entries SET status='pending' WHERE job_id='${J(2)}'`), /closed/);
await ok("18. A draft can be moved off a closed job", async () => { await as("E1", `UPDATE timesheet_entries SET job_id='${J(4)}' WHERE job_id='${J(2)}'`); return true; });
await ok("Pending timesheet blocks a closure request (existing rule)", async () => {
  await as("E1", `UPDATE timesheet_entries SET status='pending' WHERE job_id='${J(4)}'`);
  try { await rpc("A2", "request_job_closure", [J(4), "close it now"]); return false; } catch (e) { return /waiting for approval/.test(e.message); }
});

// ---- history kept / reopen ----
await ok("Reopen a closed job still works (AM), and it can be requested again", async () => {
  await as("A2", `UPDATE jobs SET status='in_progress' WHERE id='${J(1)}'`);
  await rpc("M1", "request_job_closure", [J(1), "Closing again"]);
  return (await jobOf(1)).status === "in_progress" && (await sys(`SELECT count(*)::int n FROM job_closure_requests WHERE job_id='${J(1)}'`)).rows[0].n === 2;
});
await ok("Every status change is in the audit trail", async () => {
  const a = (await sys("SELECT action, count(*)::int n FROM audit_logs GROUP BY 1 ORDER BY 1")).rows;
  console.log("      audit:", a.map(x => x.action + "=" + x.n).join(", "));
  return ["job_closure_requested", "job_closure_billing_status_changed", "job_closure_approved", "job_closure_rejected", "job_closure_billing_am_changed"].every(k => a.some(x => x.action === k));
});

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
