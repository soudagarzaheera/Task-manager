import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
import { people, sees, set } from "./people.mjs";
const MIG = n => readFileSync(new URL(`../../migrations/${n}`, import.meta.url), "utf8").replace(/\r\n/g, "\n");
const part = (f, a, b) => { const s = MIG(f), i = s.indexOf(a), j = s.indexOf(b, i); if (i < 0 || j < 0) throw new Error(f + ": " + a); return s.slice(i, j); };
const db = new PGlite();
await db.exec(readFileSync(new URL("../072_074_access_and_expenses/stub.sql", import.meta.url), "utf8"));
await db.exec(`DROP POLICY claims_select ON expense_claims; DROP POLICY claims_update ON expense_claims;
  CREATE FUNCTION auth_role() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER AS $$ SELECT role FROM public.profiles WHERE auth_user_id = auth.uid() AND is_active $$;
  CREATE SCHEMA storage; GRANT USAGE ON SCHEMA storage TO authenticated;
  CREATE TABLE storage.objects (name text PRIMARY KEY, bucket_id text); ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
  GRANT SELECT, INSERT, DELETE ON storage.objects TO authenticated;
  CREATE FUNCTION storage.foldername(n text) RETURNS text[] LANGUAGE sql IMMUTABLE AS $$ SELECT (string_to_array(n, '/'))[1:array_length(string_to_array(n, '/'), 1) - 1] $$;
  CREATE TABLE approval_events (id serial PRIMARY KEY, organization_id uuid, request_type text, request_key text, employee_id uuid, actor_id uuid);`);
// the real thing, not the stub's simplifications
await db.exec(part("028_multi_company.sql", "CREATE OR REPLACE FUNCTION auth_profile_visible", "-- A job the caller may see"));
await db.exec(part("030_employee_designations.sql", "CREATE OR REPLACE FUNCTION profile_rank", "-- ---- 3."));
await db.exec(part("056_hierarchical_approvals.sql", "-- ---- 1. helpers", "-- ---- 2. timesheets").replace(/p_owner UUID/g, "p_owner uuid"));
await db.exec(part("056_hierarchical_approvals.sql", "ALTER TABLE approval_events ENABLE", "-- Display name for a profile"));
await db.exec(MIG("074_expense_line_review.sql"));
await db.exec(part("036_rbac_parity_and_hardening.sql", "DROP POLICY IF EXISTS expense_claims_update", "-- A3 sites"));
await db.exec(part("064_expense_reimbursement_in_payroll.sql", "DROP POLICY IF EXISTS expense_claims_select", "-- ---- 6."));
await db.exec(part("064_expense_reimbursement_in_payroll.sql", "DROP POLICY IF EXISTS expense_receipts_insert", "\nCOMMIT;"));

const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
const ORG = id(1), ORG2 = id(2), U = {}, STATUS = ["draft", "submitted", "approved", "rejected", "included_in_payroll", "paid"];
people.forEach(([k], i) => U[k] = id(100 + i)); U.PZ = id(190); U.EZ = id(191);
const name = Object.fromEntries(Object.entries(U).map(([k, v]) => [v, k]));
await db.exec(`INSERT INTO organizations VALUES ('${ORG}','Firm'),('${ORG2}','Other'); INSERT INTO companies VALUES ('${id(11)}','${ORG}'),('${id(12)}','${ORG}'),('${id(13)}','${ORG2}');` +
  people.map(([k, r, boss, co]) => `INSERT INTO profiles VALUES ('${U[k]}','${ORG}','${U[k]}','${r}',true,null,'${k}','${id(10 + co)}',${boss ? `'${U[boss]}'` : "null"});`).join("") +
  `INSERT INTO profiles VALUES ('${U.PZ}','${ORG2}','${U.PZ}','partner',true,null,'PZ','${id(13)}',null),('${U.EZ}','${ORG2}','${U.EZ}','associate',true,null,'EZ','${id(13)}','${U.PZ}');`);
const claim = {};
let n = 1000;
for (const k of Object.keys(U)) for (const st of STATUS) {
  const c = id(++n), l = id(n + 5000), org = k.endsWith("Z") ? ORG2 : ORG, file = `${org}/${U[k]}/${c}/r.pdf`;
  claim[k + st] = { c, l, file };
  // approved / rejected / paid by AM2: past involvement must not give access
  await db.exec(`INSERT INTO expense_claims (id, organization_id, profile_id, claim_month, status, approved_by, paid_by, payroll_month) VALUES
      ('${c}','${org}','${U[k]}','2026-1${STATUS.indexOf(st) % 2}','${st}',${/draft|submitted/.test(st) ? "null,null" : `'${U.AM2}','${U.AM2}'`},${st === "included_in_payroll" ? "'2026-11-01'" : "null"});
    INSERT INTO expense_claim_lines (id, claim_id, amount, receipt_path) VALUES ('${l}','${c}',100,'${file}'); INSERT INTO storage.objects VALUES ('${file}','expense-receipts');
    INSERT INTO approval_events (organization_id, request_type, request_key, employee_id, actor_id) VALUES ('${org}','expense_claim','${c}','${U[k]}','${U.AM2}');
    INSERT INTO expense_line_events (organization_id, line_id, claim_id, profile_id, action, to_status, actor_id, line_after) VALUES ('${org}','${l}','${c}','${U[k]}','approved','approved','${U.AM2}','{}');`);
}
await db.exec(`INSERT INTO approval_events (organization_id, request_type, request_key, employee_id, actor_id) VALUES ('${ORG}','leave','L1','${U.E1}','${U.AM2}');`);

async function as(who, sql, params = []) {
  await db.exec("RESET ROLE"); await db.query("SELECT set_config('test.uid', $1, false)", [U[who] || ""]); await db.exec("SET ROLE authenticated");
  try { return await db.query(sql, params); } finally { await db.exec("RESET ROLE"); }
}
let pass = 0, fail = 0;
const t = (nm, ok, got) => { ok ? pass++ : fail++; console.log((ok ? "  ok   " : "  FAIL ") + nm + (ok ? "" : " - " + JSON.stringify(got))); };
const err = async f => { try { await f(); return null; } catch (e) { return e.message; } };
const owners = async (who, sql) => set((await as(who, sql)).rows.map(r => name[r.o]));
const CLAIMS = st => `SELECT DISTINCT profile_id o FROM expense_claims WHERE status = '${st}'`;
const rpc = (who, fn, arg, act) => as(who, `SELECT ${fn}($1,$2,'remark') r`, [arg, act]);

console.log("before 084");
t("the leak: AM1 reads AM2's employee's approved claim", (await owners("AM1", CLAIMS("approved"))).includes("E2"));
await db.exec(MIG("084_expense_claim_access.sql")); await db.exec(MIG("084_expense_claim_access.sql"));

console.log("who sees whose claims");
for (const [k] of people) {
  const bad = [];
  for (const st of STATUS) { const got = await owners(k, CLAIMS(st)); if (got !== set(sees[k])) bad.push([st, got]); }
  t(`${k}: ${sees[k]} - in all ${STATUS.length} statuses`, !bad.length, bad);
  const via = { lines: "SELECT DISTINCT split_part(receipt_path,'/',2)::uuid o FROM expense_claim_lines", receipts: "SELECT DISTINCT split_part(name,'/',2)::uuid o FROM storage.objects",
    "line history": "SELECT DISTINCT profile_id o FROM expense_line_events", "approval history": "SELECT DISTINCT employee_id o FROM approval_events WHERE request_type = 'expense_claim'" };
  const wrong = [];
  for (const v in via) { const got = await owners(k, via[v]); if (got !== set(sees[k])) wrong.push([v, got]); }
  t(`${k}: same for lines, receipts and history`, !wrong.length, wrong);
}
t("another organization's Partner sees only their own organization", (await owners("PZ", CLAIMS("approved"))) === "EZ,PZ");
t("not signed in: nothing", (await as("nobody", "SELECT 1 FROM expense_claims")).rows.length === 0);

console.log("AM1 going after AM2's employee directly");
const e2 = claim.E2submitted, e2a = claim.E2approved;
t("by claim id", !(await as("AM1", "SELECT * FROM expense_claims WHERE id = $1", [e2a.c])).rows.length);
t("by employee id", !(await as("AM1", "SELECT * FROM expense_claims WHERE profile_id = $1", [U.E2])).rows.length);
t("by line id", !(await as("AM1", "SELECT * FROM expense_claim_lines WHERE id = $1", [e2a.l])).rows.length);
t("by receipt path", !(await as("AM1", "SELECT * FROM storage.objects WHERE name = $1", [e2a.file])).rows.length);
t("review a line", /cannot decide/.test(await err(() => rpc("AM1", "expense_review_line", e2.l, "approve"))));
t("review the claim", /cannot decide/.test(await err(() => rpc("AM1", "expense_review_claim", e2.c, "approve"))));
t("update changes nothing", (await as("AM1", "UPDATE expense_claims SET status = 'approved' WHERE id = $1 RETURNING id", [e2.c])).rows.length === 0);
t("review-state function is closed", /permission denied/.test(await err(() => as("AM1", "SELECT expense_claim_review_state($1)", [e2.c]))));
t("assigned-approver function is closed", /permission denied/.test(await err(() => as("AM1", "SELECT expense_assigned_approver($1)", [U.E2]))));
t("AM1 cannot decide for a nested AM's employee", /cannot decide/.test(await err(() => rpc("AM1", "expense_review_claim", claim.E3submitted.c, "approve"))));
t("an employee cannot decide a colleague's claim", /cannot decide/.test(await err(() => rpc("E1", "expense_review_claim", e2.c, "approve"))));

console.log("existing work still works");
const st = async c => (await db.query("SELECT status FROM expense_claims WHERE id = $1", [c])).rows[0].status;
await rpc("AM2", "expense_review_claim", e2.c, "approve"); t("AM2 approves their employee", await st(e2.c) === "approved");
await rpc("AM1", "expense_review_line", claim.E1submitted.l, "reject"); t("AM1 rejects their employee's expense", await st(claim.E1submitted.c) === "rejected");
await rpc("AM1", "expense_review_claim", claim.E1Bsubmitted.c, "approve"); t("AM1 approves through a senior executive", await st(claim.E1Bsubmitted.c) === "approved");
await rpc("M1", "expense_review_claim", claim.E3submitted.c, "approve"); t("Manager approves deep in their line", await st(claim.E3submitted.c) === "approved");
await rpc("P1", "expense_review_claim", claim.EXsubmitted.c, "approve"); t("Partner approves in another company", await st(claim.EXsubmitted.c) === "approved");
await as("EP", "UPDATE expense_claims SET status = 'submitted' WHERE id = $1", [claim.EPdraft.c]); t("employee submits a draft", await st(claim.EPdraft.c) === "submitted");
t("AM still cannot approve their own claim", /cannot decide/.test(await err(() => rpc("AM1", "expense_review_claim", claim.AM1submitted.c, "approve"))));
t("other approval history is unchanged (leave AM2 decided)", (await as("AM2", "SELECT 1 FROM approval_events WHERE request_type = 'leave'")).rows.length === 1);
t("a partner's receipt upload folder rule is unchanged", /row-level security/.test(await err(() => as("AM1", "INSERT INTO storage.objects VALUES ($1,'expense-receipts')", [`${ORG}/${U.E2}/x/y.pdf`]))));

console.log("reassignment");
await db.query("UPDATE profiles SET reports_to = $1 WHERE id = $2", [U.AM2, U.E1]);
t("E1 moved to AM2: AM2 sees all their claims, AM1 none", (await owners("AM2", CLAIMS("paid"))).includes("E1,") && !/\bE1\b/.test(await owners("AM1", CLAIMS("paid"))));
await db.query("UPDATE profiles SET is_active = false WHERE id = $1", [U.AM2]);
t("a deactivated AM sees no employee's claims", (await owners("AM2", CLAIMS("paid"))) === "AM2");
await db.query("UPDATE profiles SET reports_to = $1 WHERE id = $2", [U.E2, U.AM2]);
t("a loop in the reporting line does not hang", (await owners("E2", CLAIMS("paid"))) === "E2" && (await owners("P1", CLAIMS("paid"))).includes("E2"));
console.log(`${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);
