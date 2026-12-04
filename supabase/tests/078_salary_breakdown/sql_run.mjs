// Runs migration 078 (on stubs of the tables it builds on, plus the real 064
// payroll guard) in an in-process Postgres and checks the database side.
//   node sql_run.mjs ../../migrations/078_salary_breakdown_gender_pt.sql ../../migrations/064_expense_reimbursement_in_payroll.sql
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
const db = new PGlite();
const O = "00000000-0000-0000-0000-000000000001", P = "00000000-0000-0000-0000-000000000011";
const M = "00000000-0000-0000-0000-000000000021", F = "00000000-0000-0000-0000-000000000022", L = "00000000-0000-0000-0000-000000000023", N = "00000000-0000-0000-0000-000000000024";
await db.exec(readFileSync(new URL("./stub.sql", import.meta.url), "utf8"));
const m064 = readFileSync(process.argv[3], "utf8");
await db.exec(m064.slice(m064.indexOf("-- ---- 6. guard: payroll rows"), m064.indexOf("-- ---- 7. finalise")));
await db.exec(`INSERT INTO organizations VALUES ('${O}');
  INSERT INTO profiles (id, organization_id, auth_user_id, role, full_name) VALUES
   ('${P}','${O}','${P}','partner','Partner'), ('${M}','${O}','${M}','associate','Male'),
   ('${F}','${O}','${F}','associate','Female'), ('${L}','${O}','${L}','associate','Legacy'), ('${N}','${O}','${N}','associate','NoGender');
  INSERT INTO employee_salary_history (organization_id, profile_id, monthly_ctc, effective_from) VALUES ('${O}','${L}',20000,'2025-01-01');
  INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, basic, hra, pf)
    VALUES ('${O}','${L}','2025-06-01',15000,3000,1000);`);
const mig = readFileSync(process.argv[2], "utf8");
await db.exec(mig); await db.exec(mig);   // re-runnable
const mig079 = process.argv[4] ? readFileSync(process.argv[4], "utf8") : "";
if (mig079) { await db.exec(mig079); await db.exec(mig079); }

let pass = 0, fail = 0;
const t = async (name, fn) => { try { const r = await fn(); if (r === false) throw new Error("assertion false"); pass++; console.log("PASS", name); } catch (e) { fail++; console.log("FAIL", name, "-", e.message); } };
const as = async (u, sql, params = []) => { await db.query("SELECT set_config('test.uid',$1,false)", [u]); await db.exec("SET ROLE authenticated"); try { return await db.query(sql, params); } finally { await db.exec("RESET ROLE"); } };
const one = async (sql, p) => (await db.query(sql, p)).rows[0];
const throws = async (fn, re) => { try { await fn(); return false; } catch (e) { if (!re.test(e.message)) throw new Error("wrong error: " + e.message); return true; } };
const PT = (g, c, m) => one(`SELECT payroll_professional_tax($1, $2, $3::date)::float AS v`, [g, c, m]).then(r => r.v);

// ---- PT slabs in SQL (same table as calc_test.mjs) ----
for (const [g, c, m, want] of [
  ["male", 7500, "2026-12-01", 0], ["male", 9000, "2026-12-01", 175], ["male", 10000, "2026-12-01", 175], ["male", 10001, "2026-12-01", 200],
  ["male", 20000, "2027-02-01", 300], ["male", 10000, "2027-02-01", 175], ["male", 20000, "2027-03-01", 200], ["male", 7500.01, "2026-12-01", 175],
  ["female", 25000, "2026-12-01", 0], ["female", 25001, "2026-12-01", 200], ["female", 30000, "2027-02-01", 300], ["female", 25000, "2027-02-01", 0],
  ["female", 30000, "2027-01-01", 200]])
  await t(`SQL PT ${g} ${c} ${m.slice(0, 7)} = ${want}`, async () => (await PT(g, c, m)) === want);
await t("SQL PT without gender is NULL", async () => (await PT(null, 50000, "2026-12-01")) === null);
await t("SQL breakdown 12345.67: 50/25/12.5/12.5, sums to CTC", async () => {
  const b = (await one(`SELECT payroll_ctc_breakdown(12345.67,'female','2026-12-01',100,50) AS b`)).b;
  return +b.basic === 6172.84 && +b.hra === 3086.42 && +b.sa === 1543.21 && +b.oa === 1543.2 && +b.total_earnings === 12345.67
    && +b.total_deductions === 150 && +b.net === 12195.67;
});

// ---- existing data untouched ----
await t("existing salary record has no PF / TDS (stays pre-078)", async () => (await one(`SELECT pf, tds FROM employee_salary_history WHERE profile_id='${L}'`)).pf === null);
await t("existing typed payslip amounts unchanged", async () => { const r = await one(`SELECT basic, hra, pf, structure FROM employee_payslip_components WHERE profile_id='${L}'`); return +r.basic === 15000 && +r.hra === 3000 && r.structure === null; });
await t("existing profiles have gender NULL", async () => (await one(`SELECT count(*)::int n FROM profiles WHERE gender IS NOT NULL`)).n === 0);
await t("gender only male / female", () => throws(() => db.exec(`UPDATE profiles SET gender='other' WHERE id='${M}'`), /chk_profiles_gender/));
await t("PF and TDS go together", () => throws(() => db.exec(`INSERT INTO employee_salary_history (organization_id, profile_id, monthly_ctc, effective_from, pf) VALUES ('${O}','${M}',1,'2020-01-01',5)`), /chk_salary_pf_tds/));
await t("negative PF refused", () => throws(() => db.exec(`INSERT INTO employee_salary_history (organization_id, profile_id, monthly_ctc, effective_from, pf, tds) VALUES ('${O}','${M}',1,'2020-01-01',-5,0)`), /chk_salary_pf_tds/));

// ---- set up employees as the app does ----
await db.exec(`UPDATE profiles SET gender='male' WHERE id='${M}'; UPDATE profiles SET gender='female' WHERE id='${F}';
  INSERT INTO employee_salary_history (organization_id, profile_id, monthly_ctc, effective_from, pf, tds) VALUES
   ('${O}','${M}',20000,'2026-01-01',1800,500), ('${O}','${F}',30000,'2026-01-01',1800,0), ('${O}','${N}',40000,'2026-01-01',0,0);`);

// ---- the client can only choose PF / TDS; the server calculates the rest ----
await t("client insert with fake Basic: server recalculates everything", async () => {
  const r = (await as(P, `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure, basic, hra, pt, pf, tds)
     VALUES ('${O}','${M}','2026-03-01','ctc_breakdown', 99999, 1, 0, 1000, 0) RETURNING *`)).rows[0];
  return +r.basic === 10000 && +r.hra === 5000 && +r.sa === 2500 && +r.oa === 2500 && +r.pt === 200 && +r.pf === 1000 && +r.tds === 0
    && +r.monthly_ctc === 20000 && r.gender === "male";
});
await t("PF / TDS blank -> taken from the salary record", async () => {
  const r = (await as(P, `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure) VALUES ('${O}','${F}','2026-03-01','ctc_breakdown') RETURNING *`)).rows[0];
  return +r.pf === 1800 && +r.tds === 0 && +r.pt === 200 && +r.basic === 15000;
});
await t("February payroll month: PT 300 stored", async () => {
  const r = (await as(P, `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure) VALUES ('${O}','${M}','2026-02-01','ctc_breakdown') RETURNING pt`)).rows[0];
  return +r.pt === 300;
});
await t("typed amounts refused for a breakdown month", () => throws(() => as(P,
  `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, basic) VALUES ('${O}','${M}','2026-04-01',5000)`), /calculated from the Monthly CTC/));
await t("typed amounts still allowed for a pre-078 record's month", async () => (await as(P,
  `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, basic) VALUES ('${O}','${L}','2025-07-01',5000) RETURNING basic`)).rows.length === 1);
if (mig079) {
  await t("079: typed Other Allowance kept on a pre-078 month", async () => +(await as(P,
    `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, basic, oa) VALUES ('${O}','${L}','2025-09-01',5000,1200) RETURNING oa`)).rows[0].oa === 1200);
  await t("079: typed Other Allowance alone still refused on a breakdown month", () => throws(() => as(P,
    `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, oa) VALUES ('${O}','${M}','2026-05-01',100)`), /calculated from the Monthly CTC/));
}
await t("breakdown refused without gender", () => throws(() => as(P,
  `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure) VALUES ('${O}','${N}','2026-03-01','ctc_breakdown')`), /gender/));
await t("breakdown refused for a pre-078 salary record", () => throws(() => as(P,
  `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure) VALUES ('${O}','${L}','2025-08-01','ctc_breakdown')`), /PF and TDS/));

// ---- finalise stores the amounts; later changes never alter them ----
await t("finalize_payroll on a month with no row: stores the breakdown", async () => {
  await as(P, `SELECT finalize_payroll('${F}', '2026-02-01')`);
  const r = await one(`SELECT * FROM employee_payslip_components WHERE profile_id='${F}' AND salary_month='2026-02-01'`);
  return r.structure === "ctc_breakdown" && r.finalized_at && +r.pt === 300 && +r.basic === 15000 && +r.oa === 3750 && +r.pf === 1800;
});
await t("finalize_payroll refused without gender (nothing changed)", async () => {
  const ok = await throws(() => as(P, `SELECT finalize_payroll('${N}', '2026-02-01')`), /gender/);
  return ok && !(await one(`SELECT 1 x FROM employee_payslip_components WHERE profile_id='${N}' AND salary_month='2026-02-01'`));
});
await t("finalize_payroll keeps typed (052) amounts as they are", async () => {
  await as(P, `SELECT finalize_payroll('${L}', '2025-06-01')`);
  const r = await one(`SELECT basic, structure, finalized_at FROM employee_payslip_components WHERE profile_id='${L}' AND salary_month='2025-06-01'`);
  return +r.basic === 15000 && r.structure === null && r.finalized_at;
});
await t("after finalising: CTC raised, gender changed -> stored payroll unchanged", async () => {
  await db.exec(`UPDATE employee_salary_history SET monthly_ctc = 90000, pf = 5000 WHERE profile_id='${F}'; UPDATE profiles SET gender='male' WHERE id='${F}'`);
  await as(P, `UPDATE employee_payslip_components SET payment_date='2026-03-05' WHERE profile_id='${F}' AND salary_month='2026-02-01'`);
  const r = await one(`SELECT * FROM employee_payslip_components WHERE profile_id='${F}' AND salary_month='2026-02-01'`);
  return +r.basic === 15000 && +r.pt === 300 && r.gender === "female" && +r.monthly_ctc === 30000 && +r.pf === 1800 && r.payment_date;
});
await t("finalised PF cannot be changed by a client", () => throws(() => as(P,
  `UPDATE employee_payslip_components SET pf = 1 WHERE profile_id='${F}' AND salary_month='2026-02-01'`), /finalised/));
await t("an open month follows the new CTC on its next save", async () => {
  const r = (await as(P, `UPDATE employee_payslip_components SET tds = 100 WHERE profile_id='${F}' AND salary_month='2026-03-01' RETURNING *`)).rows[0];
  return +r.basic === 45000 && +r.monthly_ctc === 90000 && +r.tds === 100 && +r.pt === 200 && r.gender === "male";
});

// ---- 082: Other Deductions (with remark) on the salary structure ----
const mig082 = process.argv[5] ? readFileSync(process.argv[5], "utf8") : "";
if (mig082) {
  await db.exec(mig082); await db.exec(mig082);   // re-runnable
  await t("082: Other Deductions above 0 needs a remark", () => throws(() => db.exec(
    `UPDATE employee_salary_history SET other_deductions = 500 WHERE profile_id='${M}'`), /chk_salary_other_deductions/));
  await t("082: negative Other Deductions refused", () => throws(() => db.exec(
    `UPDATE employee_salary_history SET other_deductions = -1, other_deduction_remark = 'x' WHERE profile_id='${M}'`), /chk_salary_other_deductions/));
  await db.exec(`UPDATE employee_salary_history SET other_deductions = 500, other_deduction_remark = 'Laptop advance' WHERE profile_id='${M}'`);
  await t("082: blank month Other -> the salary record's amount and remark", async () => {
    const r = (await as(P, `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure) VALUES ('${O}','${M}','2026-06-01','ctc_breakdown') RETURNING *`)).rows[0];
    return +r.other_deductions === 500 && r.other_deduction_remark === "Laptop advance" && +r.basic === 10000;
  });
  await t("082: the month's own Other (and remark) is kept", async () => {
    const r = (await as(P, `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure, other_deductions, other_deduction_remark)
      VALUES ('${O}','${M}','2026-07-01','ctc_breakdown', 250, 'Canteen') RETURNING *`)).rows[0];
    return +r.other_deductions === 250 && r.other_deduction_remark === "Canteen";
  });
  await t("082: month Other 0 overrides the record and drops the remark", async () => {
    const r = (await as(P, `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, structure, other_deductions, other_deduction_remark)
      VALUES ('${O}','${M}','2026-08-01','ctc_breakdown', 0, 'ignored') RETURNING *`)).rows[0];
    return +r.other_deductions === 0 && r.other_deduction_remark === null;
  });
  await t("082: finalize_payroll stores the record's Other; later changes leave it", async () => {
    await as(P, `SELECT finalize_payroll('${M}', '2026-09-01')`);
    await db.exec(`UPDATE employee_salary_history SET other_deductions = 900, other_deduction_remark = 'Changed' WHERE profile_id='${M}'`);
    await as(P, `UPDATE employee_payslip_components SET payment_date='2026-10-05' WHERE profile_id='${M}' AND salary_month='2026-09-01'`);
    const r = await one(`SELECT * FROM employee_payslip_components WHERE profile_id='${M}' AND salary_month='2026-09-01'`);
    return r.finalized_at && +r.other_deductions === 500 && r.other_deduction_remark === "Laptop advance";
  });
  await t("082: typed Other alone still refused on a breakdown month (structure NULL)", () => throws(() => as(P,
    `INSERT INTO employee_payslip_components (organization_id, profile_id, salary_month, other_deductions, other_deduction_remark) VALUES ('${O}','${M}','2026-10-01',100,'x')`), /calculated from the Monthly CTC/));
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
