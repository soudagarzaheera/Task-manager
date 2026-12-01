// 072 job visibility, 073 billing designee, 074 expense line review - role tests.
//   cd supabase/tests/072_074_access_and_expenses
//   npm install --no-save @electric-sql/pglite@0.2
//   node run.mjs
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";

const MIG = n => readFileSync(new URL(`../../migrations/${n}`, import.meta.url), "utf8");
const db = new PGlite();
await db.exec(readFileSync(new URL("./stub.sql", import.meta.url), "utf8"));
for (const f of ["072_job_visibility_by_task.sql", "073_billing_designee_any_employee.sql", "074_expense_line_review.sql"]) {
  await db.exec(MIG(f)); await db.exec(MIG(f));      // re-runnable
}

const ORG = "00000000-0000-0000-0000-000000000001", CO = "00000000-0000-0000-0000-0000000000c1";
const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
const U = { P1: id(101), M1: id(102), A1: id(103), SE: id(104), SA: id(105), AS: id(106), TR: id(107), AC: id(108) };
const people = [["P1", "partner", null], ["M1", "manager", null], ["A1", "assistant_manager", "M1"], ["SE", "senior_executive", "A1"],
  ["SA", "senior_associate", "A1"], ["AS", "associate", "A1"], ["TR", "trainee", "A1"], ["AC", "accounts", "A1"]];
await db.exec(`INSERT INTO organizations VALUES ('${ORG}','Firm'); INSERT INTO companies VALUES ('${CO}','${ORG}');` +
  people.map(([k, r, boss]) => `INSERT INTO profiles VALUES ('${U[k]}','${ORG}','${U[k]}','${r}',true,null,'${k}','${CO}',${boss ? `'${U[boss]}'` : "null"});`).join("") +
  [1, 2, 3, 4].map(n => `INSERT INTO jobs (id, organization_id, company_id, job_code) VALUES ('${id(n)}','${ORG}','${CO}','J${n}');`).join("") +
  `INSERT INTO jobs (id, organization_id, company_id, job_code, is_overhead) VALUES ('${id(9)}','${ORG}','${CO}','FIRM/ADMIN',true);` +
  // J1: tasks for SA and AS; J2: task for TR; J3: none; J4: SE booked time on it (history only)
  `INSERT INTO tasks (id, organization_id, job_id, assigned_to, assigned_by) VALUES
     ('${id(201)}','${ORG}','${id(1)}','${U.SA}','${U.A1}'), ('${id(202)}','${ORG}','${id(1)}','${U.AS}','${U.A1}'),
     ('${id(203)}','${ORG}','${id(2)}','${U.TR}','${U.A1}');
   INSERT INTO timesheet_entries (organization_id, job_id, profile_id) VALUES ('${ORG}','${id(4)}','${U.SE}');`);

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
  try { const r = await fn(); if (r === false) throw new Error("returned false"); pass++; console.log("  ok   " + name); }
  catch (e) { fail++; console.log("  FAIL " + name + " - " + e.message); }
}
async function denied(name, fn, re) {
  try { await fn(); fail++; console.log("  FAIL " + name + " - was allowed"); }
  catch (e) { if (re && !re.test(e.message)) { fail++; console.log("  FAIL " + name + " - wrong error: " + e.message); } else { pass++; console.log("  ok   " + name); } }
}
const codes = async who => (await as(who, "SELECT job_code FROM jobs ORDER BY job_code")).rows.map(r => r.job_code).join(",");
const rpc = (who, fn, args) => as(who, `SELECT ${fn}(${args.map((_, i) => "$" + (i + 1)).join(",")}) AS r`, args);

console.log("\n072 job code visibility");
await ok("Partner sees every job", async () => (await codes("P1")) === "FIRM/ADMIN,J1,J2,J3,J4");
await ok("Manager keeps company-wide visibility", async () => (await codes("M1")) === "FIRM/ADMIN,J1,J2,J3,J4");
await ok("Assistant Manager keeps company-wide visibility", async () => (await codes("A1")) === "FIRM/ADMIN,J1,J2,J3,J4");
await ok("Senior Associate: tasked job + overhead only", async () => (await codes("SA")) === "FIRM/ADMIN,J1");
await ok("Associate: tasked job + overhead only", async () => (await codes("AS")) === "FIRM/ADMIN,J1");
await ok("Trainee: tasked job + overhead only", async () => (await codes("TR")) === "FIRM/ADMIN,J2");
await ok("Senior Executive: own timesheet history + overhead, nothing else", async () => (await codes("SE")) === "FIRM/ADMIN,J4");
await ok("Accounts (below AM): overhead only", async () => (await codes("AC")) === "FIRM/ADMIN");
await ok("Viewing J1 does not expose a colleague's task on it", async () =>
  (await as("SA", "SELECT assigned_to FROM tasks")).rows.every(r => r.assigned_to === U.SA));
await ok("Assigning a task makes the job visible at once", async () => {
  await sys(`INSERT INTO tasks (organization_id, job_id, assigned_to, assigned_by) VALUES ('${ORG}','${id(3)}','${U.TR}','${U.A1}')`);
  return (await codes("TR")) === "FIRM/ADMIN,J2,J3";
});
await ok("Reassigning it away hides the job again, and pings the old assignee", async () => {
  await sys(`UPDATE tasks SET assigned_to='${U.AS}' WHERE job_id='${id(3)}'`);
  const ping = (await as("TR", "SELECT * FROM task_visibility_pings")).rows.length === 1;
  return (await codes("TR")) === "FIRM/ADMIN,J2" && ping && (await codes("AS")) === "FIRM/ADMIN,J1,J3";
});
await ok("A ping is readable only by its own employee", async () => (await as("AS", "SELECT * FROM task_visibility_pings")).rows.length === 0);
await ok("Deleting the task pings and hides too", async () => {
  await sys(`DELETE FROM tasks WHERE job_id='${id(3)}'`);
  return (await codes("AS")) === "FIRM/ADMIN,J1" && (await as("AS", "SELECT * FROM task_visibility_pings")).rows.length === 1;
});

console.log("\n073 designated billing employee");
await ok("Partner can designate an Associate", async () => { await rpc("P1", "set_job_closure_billing_am", [U.AS]); });
await ok("auth_is_billing_am is true for that Associate only", async () =>
  (await rpc("AS", "auth_is_billing_am", [])).rows[0].r === true && (await rpc("A1", "auth_is_billing_am", [])).rows[0].r === false);
await ok("Partner can designate a Manager", async () => { await rpc("P1", "set_job_closure_billing_am", [U.M1]); });
await denied("Non-partner cannot designate", () => rpc("M1", "set_job_closure_billing_am", [U.AS]), /Only a Partner/);
await ok("Inactive employee cannot be designated", async () => {
  await sys(`UPDATE profiles SET is_active=false WHERE id='${U.AC}'`);
  try { await rpc("P1", "set_job_closure_billing_am", [U.AC]); return false; }
  catch (e) { return /active employee/.test(e.message); }
  finally { await sys(`UPDATE profiles SET is_active=true WHERE id='${U.AC}'`); }
});

console.log("\n074 expense line review");
const claim = (await as("SA", `INSERT INTO expense_claims (organization_id, profile_id, claim_month) VALUES ('${ORG}','${U.SA}','2026-11') RETURNING id`)).rows[0].id;
const L = [];
for (const amt of [100, 200, 300, 400]) L.push((await as("SA", `INSERT INTO expense_claim_lines (claim_id, amount) VALUES ('${claim}', ${amt}) RETURNING id`)).rows[0].id);
const line = async i => (await sys("SELECT * FROM expense_claim_lines WHERE id=$1", [L[i]])).rows[0];
const claimRow = async () => (await sys("SELECT * FROM expense_claims WHERE id=$1", [claim])).rows[0];
await denied("Cannot insert a line as already approved", () =>
  as("SA", `INSERT INTO expense_claim_lines (claim_id, amount, review_status) VALUES ('${claim}', 5, 'approved')`), /starts as pending/);
await as("SA", `UPDATE expense_claims SET status='submitted', submitted_at=now() WHERE id='${claim}'`);
await ok("Submitted claim: every line pending", async () => (await claimRow()).review_state === "pending_review");
await denied("Employee cannot review own expense", () => rpc("SA", "expense_review_line", [L[0], "approve", null]), /cannot decide/);
await denied("Peer (Associate) cannot review", () => rpc("AS", "expense_review_line", [L[0], "approve", null]), /cannot decide/);
await denied("Manager not above the employee cannot review", () => rpc("M1", "expense_review_line", [L[0], "approve", null]), /cannot decide/);
await denied("Reviewer cannot set line status directly", () => as("A1", `UPDATE expense_claim_lines SET review_status='approved' WHERE id='${L[0]}'`)
  .then(r => { if (!r.affectedRows) throw new Error("0 rows"); }), /review actions|0 rows|permission/);
await denied("Owner cannot set own line status directly", () => as("SA", `UPDATE expense_claim_lines SET review_status='approved' WHERE id='${L[0]}'`)
  .then(r => { if (!r.affectedRows) throw new Error("0 rows"); }), /review actions|0 rows/);
await ok("AM approves line 1 only", async () => {
  await rpc("A1", "expense_review_line", [L[0], "approve", null]);
  return (await line(0)).review_status === "approved" && (await line(1)).review_status === "pending" && (await claimRow()).status === "submitted"
    && (await claimRow()).review_state === "partially_reviewed";
});
await denied("Query needs a remark", () => rpc("A1", "expense_review_line", [L[1], "query", ""]), /remark/);
await ok("AM queries line 2 - others untouched", async () => {
  await rpc("A1", "expense_review_line", [L[1], "query", "Which client was this for?"]);
  const l = await line(1);
  return l.review_status === "queried" && l.review_remark === "Which client was this for?" && (await line(2)).review_status === "pending"
    && (await claimRow()).review_state === "queried";
});
await ok("Partner rejects line 3 with a remark - others untouched", async () => {
  await rpc("P1", "expense_review_line", [L[2], "reject", "Personal expense"]);
  return (await line(2)).review_status === "rejected" && (await line(3)).review_status === "pending" && (await line(0)).review_status === "approved";
});
await denied("A decided line cannot be decided again", () => rpc("P1", "expense_review_line", [L[0], "reject", "changed mind"]), /already approved/);
await denied("Whole-claim approval refused while a line is queried", () => rpc("A1", "expense_review_claim", [claim, "approve", null]), /queried/);
await denied("Old-style direct header approval refused while a line is queried", () =>
  as("A1", `UPDATE expense_claims SET status='approved', approved_by='${U.A1}', approved_at=now() WHERE id='${claim}'`), /queried/);
await denied("Employee cannot edit a pending line of a submitted claim", () =>
  as("SA", `UPDATE expense_claim_lines SET amount=1 WHERE id='${L[3]}'`).then(r => { if (!r.affectedRows) throw new Error("0 rows"); }), /0 rows|corrected/);
await ok("Employee corrects the queried line and replies", async () => {
  await as("SA", `UPDATE expense_claim_lines SET amount=250, description='Client Acme visit' WHERE id='${L[1]}'`);
  await rpc("SA", "expense_respond_line", [L[1], "It was for Acme - corrected the amount"]);
  const l = await line(1);
  return l.review_status === "pending" && +l.amount === 250 && l.response.startsWith("It was for Acme");
});
await ok("Whole-claim approve takes the pending lines; the rejected one stays rejected", async () => {
  await rpc("A1", "expense_review_claim", [claim, "approve", null]);
  const c = await claimRow();
  return (await line(1)).review_status === "approved" && (await line(3)).review_status === "approved"
    && (await line(2)).review_status === "rejected" && c.status === "approved" && c.review_state === "partially_approved" && c.approved_by === U.A1;
});
await ok("Audit trail has every line action", async () => {
  const a = (await sys("SELECT action FROM expense_line_events WHERE claim_id=$1", [claim])).rows.map(r => r.action);
  return ["approved", "queried", "rejected", "corrected", "responded"].every(k => a.includes(k));
});
await ok("Employee sees the line events; an unrelated employee does not", async () =>
  (await as("SA", "SELECT * FROM expense_line_events")).rows.length > 0 && (await as("TR", "SELECT * FROM expense_line_events")).rows.length === 0);
await ok("Payroll reimburses approved lines only (100+250+400)", async () => {
  const r = (await rpc("P1", "finalize_payroll", [U.SA, "2026-11-01"])).rows[0].r;
  return +r.expense_reimbursement === 750;
});

// all lines rejected -> claim rejected; all approved one by one -> claim approved
const claim2 = (await as("AS", `INSERT INTO expense_claims (organization_id, profile_id, claim_month) VALUES ('${ORG}','${U.AS}','2026-11') RETURNING id`)).rows[0].id;
const L2 = [];
for (const amt of [10, 20]) L2.push((await as("AS", `INSERT INTO expense_claim_lines (claim_id, amount) VALUES ('${claim2}', ${amt}) RETURNING id`)).rows[0].id);
await as("AS", `UPDATE expense_claims SET status='submitted', submitted_at=now() WHERE id='${claim2}'`);
await ok("Rejecting every line one by one rejects the claim", async () => {
  await rpc("A1", "expense_review_line", [L2[0], "reject", "No receipt"]);
  await rpc("A1", "expense_review_line", [L2[1], "reject", "No receipt"]);
  const c = (await sys("SELECT * FROM expense_claims WHERE id=$1", [claim2])).rows[0];
  return c.status === "rejected" && c.review_state === "rejected";
});
const claim3 = (await as("TR", `INSERT INTO expense_claims (organization_id, profile_id, claim_month) VALUES ('${ORG}','${U.TR}','2026-11') RETURNING id`)).rows[0].id;
await as("TR", `INSERT INTO expense_claim_lines (claim_id, amount) VALUES ('${claim3}', 70), ('${claim3}', 30)`);
await as("TR", `UPDATE expense_claims SET status='submitted', submitted_at=now() WHERE id='${claim3}'`);
await ok("Old-style direct header approval still approves every pending line", async () => {
  await as("A1", `UPDATE expense_claims SET status='approved', approved_by='${U.A1}', approved_at=now() WHERE id='${claim3}'`);
  const s = (await sys("SELECT review_status FROM expense_claim_lines WHERE claim_id=$1", [claim3])).rows.map(r => r.review_status);
  const c = (await sys("SELECT * FROM expense_claims WHERE id=$1", [claim3])).rows[0];
  return s.every(x => x === "approved") && c.review_state === "fully_approved";
});

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
