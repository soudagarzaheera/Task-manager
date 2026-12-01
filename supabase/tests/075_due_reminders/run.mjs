// 075 due-date reminders: D-1, D-Day and D+1 only - stage, duplicate and due-date-change tests.
//   cd supabase/tests/075_due_reminders
//   npm install --no-save @electric-sql/pglite@0.2
//   node run.mjs
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";

const db = new PGlite();
const ORG = "00000000-0000-0000-0000-000000000001";
const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
await db.exec(`
CREATE ROLE authenticated NOLOGIN; CREATE ROLE anon NOLOGIN;
CREATE TABLE organizations (id uuid PRIMARY KEY, name text);
CREATE TABLE notification_settings (organization_id uuid PRIMARY KEY, is_enabled boolean DEFAULT true,
  timezone text DEFAULT 'Asia/Kolkata', reminder_time time DEFAULT '09:00', daily_summary_time time DEFAULT '19:00',
  due_soon_days int DEFAULT 2, overdue_repeat_days int DEFAULT 1, overdue_max_reminders int DEFAULT 10);
CREATE TABLE profiles (id uuid PRIMARY KEY, organization_id uuid, role text, is_active boolean DEFAULT true,
  full_name text, reports_to uuid, company_id uuid);
CREATE TABLE clients (id uuid PRIMARY KEY, organization_id uuid, name text);
CREATE TABLE jobs (id uuid PRIMARY KEY, organization_id uuid, job_code text, title text, status text DEFAULT 'open',
  client_id uuid, responsible_partner_id uuid, opened_by uuid);
CREATE TABLE tasks (id uuid PRIMARY KEY, organization_id uuid, job_id uuid, title text, status text DEFAULT 'todo',
  due_date date, estimated_hours numeric, assigned_to uuid, assigned_by uuid, completed_at timestamptz);
CREATE TABLE email_notifications (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), organization_id uuid,
  event_type text, related_table text, related_record_id uuid, dedupe_key text UNIQUE, status text DEFAULT 'pending',
  template_data jsonb, error_message text, locked_at timestamptz, to_ids uuid[], cc_ids uuid[], created_at timestamptz DEFAULT now());
CREATE FUNCTION notif_name(p uuid) RETURNS text LANGUAGE sql AS $$ SELECT full_name FROM profiles WHERE id = p $$;
CREATE FUNCTION notif_enqueue(p_org uuid, p_subject uuid, p_type text, p_rel_table text, p_rel_id uuid, p_key text,
  p_to uuid[], p_cc uuid[], p_data jsonb, p_actor uuid DEFAULT NULL, p_ttl interval DEFAULT '3 days')
RETURNS void LANGUAGE sql AS $$
  INSERT INTO email_notifications (organization_id, event_type, related_table, related_record_id, dedupe_key, template_data, to_ids, cc_ids)
  VALUES (p_org, p_type, p_rel_table, p_rel_id, p_key, p_data, p_to, p_cc) ON CONFLICT (dedupe_key) DO NOTHING $$;

INSERT INTO organizations VALUES ('${ORG}', 'Firm');
INSERT INTO notification_settings (organization_id) VALUES ('${ORG}');   -- daily overdue under the old rules
INSERT INTO profiles VALUES ('${id(1)}','${ORG}','partner',true,'Partner',null,null),
                            ('${id(2)}','${ORG}','assistant_manager',true,'AM','${id(1)}',null),
                            ('${id(3)}','${ORG}','associate',true,'Asha','${id(2)}',null);
INSERT INTO clients VALUES ('${id(50)}','${ORG}','Acme');
INSERT INTO jobs VALUES ('${id(60)}','${ORG}','J1','Audit','open','${id(50)}','${id(1)}','${id(2)}'),
                        ('${id(61)}','${ORG}','J2','Closed job','closed','${id(50)}','${id(1)}','${id(2)}');
INSERT INTO tasks VALUES
  ('${id(100)}','${ORG}','${id(60)}','Main task','todo','2026-12-10',2,'${id(3)}','${id(2)}',null),
  ('${id(101)}','${ORG}','${id(60)}','Moved task','todo','2027-02-20',2,'${id(3)}','${id(2)}',null),
  ('${id(102)}','${ORG}','${id(60)}','Done task','completed','2026-12-10',2,'${id(3)}','${id(2)}',null),
  ('${id(103)}','${ORG}','${id(61)}','On closed job','todo','2026-12-10',2,'${id(3)}','${id(2)}',null);
-- queued under the old rules before 075: a 3rd-day overdue repeat and a D-2 "due soon"
INSERT INTO email_notifications (event_type, related_table, related_record_id, dedupe_key, template_data) VALUES
  ('task_overdue','tasks','${id(100)}','old-overdue','{"days_overdue":3,"due_date":"2026-11-01"}'),
  ('task_due_soon','tasks','${id(100)}','old-soon','{"days_until_due":2,"due_date":"2026-11-30"}'),
  ('task_overdue','tasks','${id(100)}','old-overdue-d1','{"days_overdue":1,"due_date":"2026-11-30"}');
`);
const MIG = readFileSync(new URL("../../migrations/075_due_reminders_three_stages.sql", import.meta.url), "utf8");
await db.exec(MIG); await db.exec(MIG);    // re-runnable

let pass = 0, fail = 0;
async function ok(name, fn) {
  try { const r = await fn(); if (r === false) throw new Error("returned false"); pass++; console.log("  ok   " + name); }
  catch (e) { fail++; console.log("  FAIL " + name + " - " + e.message); }
}
const q = async (sql, p = []) => (await db.query(sql, p)).rows;
// Run the scheduler at a local (IST) date and time, several times (cron every 15 minutes).
const runAt = async (date, time = "10:00", times = 4) => {
  for (let i = 0; i < times; i++) await db.query("SELECT enqueue_scheduled_notifications($1::timestamptz, $2)", [`${date} ${time}+05:30`, ORG]);
};
const forTask = async n => q(`SELECT event_type, template_data->>'due_date' AS due, status FROM email_notifications
  WHERE related_record_id = $1 AND dedupe_key NOT LIKE 'old-%' ORDER BY created_at, event_type`, [id(n)]);

console.log("\nqueued under the old rules");
await ok("D+3 repeat and D-2 'due soon' already queued are skipped; a queued D+1 stays", async () => {
  const r = Object.fromEntries((await q("SELECT dedupe_key, status FROM email_notifications WHERE dedupe_key LIKE 'old-%'")).map(x => [x.dedupe_key, x.status]));
  return r["old-overdue"] === "skipped" && r["old-soon"] === "skipped" && r["old-overdue-d1"] === "pending";
});

console.log("\nthree stages, each once (due 10 Dec)");
for (const d of ["2026-12-07", "2026-12-08"]) await runAt(d);
await ok("D-3 and D-2: nothing sent", async () => (await forTask(100)).length === 0);
await runAt("2026-12-09", "08:30");
await ok("D-1 before the reminder time: nothing yet", async () => (await forTask(100)).length === 0);
await runAt("2026-12-09");
await ok("D-1: one 'due soon' reminder (4 cron runs)", async () => {
  const r = await forTask(100); return r.length === 1 && r[0].event_type === "task_due_soon";
});
await runAt("2026-12-10");
await ok("D-Day: one 'due today' notification", async () => {
  const r = await forTask(100); return r.length === 2 && r.filter(x => x.event_type === "task_due_today").length === 1;
});
await runAt("2026-12-11");
await ok("D+1: one overdue reminder, CCs kept", async () => {
  const r = await forTask(100);
  const od = await q(`SELECT cc_ids, template_data FROM email_notifications WHERE related_record_id=$1 AND event_type='task_overdue' AND dedupe_key NOT LIKE 'old-%'`, [id(100)]);
  return r.length === 3 && od.length === 1 && od[0].cc_ids.length === 3 && od[0].template_data.days_overdue === 1;
});
for (const d of ["2026-12-12", "2026-12-13", "2026-12-14", "2026-12-20", "2027-01-15"]) await runAt(d);
await ok("D+2 onwards: nothing more, though the task is still open", async () => (await forTask(100)).length === 3);
await ok("Same day, many more runs: still no duplicates", async () => {
  await runAt("2026-12-11", "23:45", 10); return (await forTask(100)).length === 3;
});
await ok("Completed task and task on a closed job: no reminders", async () =>
  (await forTask(102)).length === 0 && (await forTask(103)).length === 0);

console.log("\ndue date changed (20 Feb -> 25 Feb)");
await runAt("2027-02-19");
await ok("D-1 of the old date queued", async () => (await forTask(101)).length === 1);
await db.query(`UPDATE tasks SET due_date = '2027-02-25' WHERE id = $1`, [id(101)]);
await ok("The old date's queued reminder is cancelled (skipped)", async () => (await forTask(101))[0].status === "skipped");
for (const d of ["2027-02-20", "2027-02-21", "2027-02-23"]) await runAt(d);
await ok("Nothing for the old date's D-Day / D+1", async () => (await forTask(101)).length === 1);
for (const d of ["2027-02-24", "2027-02-25", "2027-02-26", "2027-02-27", "2027-02-28"]) await runAt(d);
await ok("New date gets its own D-1, D-Day and D+1, once each", async () => {
  const r = (await forTask(101)).filter(x => x.due === "2027-02-25");
  return r.length === 3 && ["task_due_soon", "task_due_today", "task_overdue"].every(t => r.filter(x => x.event_type === t).length === 1)
    && r.every(x => x.status === "pending");
});

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
