// Migration 080: an overridden Saturday never earns Earned Leave. Runs 080 and
// the real sync_override_el_credit() from 050 on stub tables in PGlite.
//   node el_saturday_run.mjs ../../migrations/080_no_earned_leave_for_overridden_saturdays.sql ../../migrations/050_attendance_overrides.sql
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
const db = new PGlite();
const O = "00000000-0000-0000-0000-000000000001", E = "00000000-0000-0000-0000-000000000012";
// 2026-12: Sat 12th and 26th are the 2nd / 4th Saturdays (earn EL); Fri 25th is a holiday; Sat 19th made a holiday below.
await db.exec(`
  CREATE ROLE authenticated NOLOGIN; CREATE ROLE anon NOLOGIN;
  CREATE TABLE holidays (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, holiday_date date);
  CREATE TABLE attendance_overrides (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, profile_id uuid, override_date date, status text);
  CREATE TABLE attendance_punches (organization_id uuid, profile_id uuid, punch_date date, punch_type text, created_at timestamptz DEFAULT now());
  CREATE TABLE earned_leave_transactions (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid, profile_id uuid, worked_date date,
    holiday_id uuid, source_type text, source_id uuid, reason text, UNIQUE (organization_id, profile_id, worked_date));
  CREATE TABLE audit_logs (organization_id uuid, actor_profile_id uuid, action text, entity_type text, entity_id text, old_values jsonb, new_values jsonb);
  CREATE TABLE notification_settings (organization_id uuid, timezone text);
  CREATE FUNCTION optional_days_rule_from() RETURNS date LANGUAGE sql AS $$ SELECT DATE '2026-11-01' $$;
  CREATE FUNCTION org_today(p uuid) RETURNS date LANGUAGE sql AS $$ SELECT DATE '2026-12-31' $$;
  CREATE FUNCTION auth_profile_id() RETURNS uuid LANGUAGE sql AS $$ SELECT NULL::uuid $$;
  CREATE FUNCTION extra_work_day_reason(p_org uuid, p_date date) RETURNS text LANGUAGE sql AS $$
    SELECT CASE WHEN EXISTS (SELECT 1 FROM holidays h WHERE h.holiday_date = p_date) THEN 'holiday_worked'
                WHEN EXTRACT(ISODOW FROM p_date) = 6 AND (EXTRACT(DAY FROM p_date)::int - 1) / 7 + 1 IN (2, 4) THEN 'saturday_worked' END $$;
  CREATE FUNCTION attendance_punches_complete(p_org uuid, p_profile uuid, p_date date) RETURNS boolean LANGUAGE sql AS $$
    SELECT EXISTS (SELECT 1 FROM attendance_punches a WHERE a.profile_id = p_profile AND a.punch_date = p_date AND a.punch_type = 'in')
       AND EXISTS (SELECT 1 FROM attendance_punches a WHERE a.profile_id = p_profile AND a.punch_date = p_date AND a.punch_type = 'out') $$;
  INSERT INTO holidays (organization_id, holiday_date) VALUES ('${O}', '2026-12-25'), ('${O}', '2026-12-19');
  -- credits that existed before 080: 12th (override Present), 26th (punched, no override), 25th + 19th (holiday overrides)
  INSERT INTO attendance_overrides (organization_id, profile_id, override_date, status) VALUES
    ('${O}','${E}','2026-12-12','present'), ('${O}','${E}','2026-12-25','present'), ('${O}','${E}','2026-12-19','present');
  INSERT INTO attendance_punches (organization_id, profile_id, punch_date, punch_type) VALUES
    ('${O}','${E}','2026-12-26','in'), ('${O}','${E}','2026-12-26','out');
  INSERT INTO earned_leave_transactions (organization_id, profile_id, worked_date, source_type, reason) VALUES
    ('${O}','${E}','2026-12-12','override','saturday_worked'), ('${O}','${E}','2026-12-26','attendance','saturday_worked'),
    ('${O}','${E}','2026-12-25','override','holiday_worked'), ('${O}','${E}','2026-12-19','override','holiday_worked');`);
const m050 = readFileSync(process.argv[3], "utf8");
const a = m050.indexOf("CREATE OR REPLACE FUNCTION sync_override_el_credit"), b = m050.indexOf("$$;", m050.indexOf("BEGIN", a)) + 3;
await db.exec(m050.slice(a, b));
const mig = readFileSync(process.argv[2], "utf8");
await db.exec(mig); await db.exec(mig);   // re-runnable

let pass = 0, fail = 0;
const t = async (name, fn) => { try { if ((await fn()) === false) throw new Error("assertion false"); pass++; console.log("PASS", name); } catch (e) { fail++; console.log("FAIL", name, "-", e.message); } };
const credited = async d => (await db.query(`SELECT 1 FROM earned_leave_transactions WHERE profile_id='${E}' AND worked_date='${d}'`)).rows.length === 1;
const complete = async d => (await db.query(`SELECT attendance_day_complete('${O}','${E}','${d}') AS c`)).rows[0].c;

await t("correction: overridden 2nd Saturday credit removed", async () => !(await credited("2026-12-12")));
await t("correction: removal recorded in audit_logs", async () => (await db.query(`SELECT 1 FROM audit_logs WHERE action='earned_leave_removed'`)).rows.length === 1);
await t("punched 4th Saturday (no override) keeps its credit", () => credited("2026-12-26"));
await t("holiday override keeps its credit", () => credited("2026-12-25"));
await t("holiday on a Saturday with override keeps its credit", () => credited("2026-12-19"));
await t("overridden Saturday is not complete for EL", async () => (await complete("2026-12-12")) === false);
await t("override Present on a punched 4th Saturday: credit removed by the sync", async () => {
  await db.exec(`INSERT INTO attendance_overrides (organization_id, profile_id, override_date, status) VALUES ('${O}','${E}','2026-12-26','present');
                 SELECT sync_override_el_credit('${O}','${E}','2026-12-26');`);
  return !(await credited("2026-12-26"));
});
await t("new override Present on a 2nd Saturday never credits", async () => {
  await db.exec(`SELECT sync_override_el_credit('${O}','${E}','2026-12-12');`);
  return !(await credited("2026-12-12"));
});
await t("weekday / holiday override Present still complete", async () => {
  await db.exec(`INSERT INTO attendance_overrides (organization_id, profile_id, override_date, status) VALUES ('${O}','${E}','2026-12-24','present')`);
  return (await complete("2026-12-24")) === true && (await complete("2026-12-25")) === true;
});
await t("Saturday without override: punches decide as before", async () => (await complete("2026-12-05")) === false);
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
