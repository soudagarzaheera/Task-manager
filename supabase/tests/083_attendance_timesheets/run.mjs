import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
const rd = f => readFileSync(new URL("../../" + f, import.meta.url), "utf8");
const mig = n => rd("migrations/" + n);
const fn = (src, name) => { const a = src.indexOf("CREATE OR REPLACE FUNCTION " + name + "("); return src.slice(a, src.indexOf("$$;", a) + 3) + "\n"; };
const db = new PGlite();
await db.exec(rd("tests/070_timesheet_review/ts_stub.sql"));
await db.exec(mig("070_timesheet_line_item_review.sql"));
await db.exec(rd("tests/070_timesheet_review/ts_triggers.sql"));
await db.exec(`
 CREATE TABLE holidays (organization_id uuid, holiday_date date, id uuid DEFAULT gen_random_uuid());
 CREATE TABLE attendance_punches (organization_id uuid, profile_id uuid, punch_date date, punch_type text);
 CREATE TABLE attendance_overrides (organization_id uuid, profile_id uuid, override_date date, status text);
 CREATE TABLE leaves (organization_id uuid, profile_id uuid, leave_date date, status text, duration_part text);
 CREATE TABLE timesheet_half_days (organization_id uuid, profile_id uuid, work_date date);`);
const s045 = mig("045_optional_days_and_timesheet_minimum.sql");
await db.exec("CREATE FUNCTION optional_days_rule_from() RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT DATE '2026-11-01' $$;");
await db.exec(fn(s045, "enforce_timesheet_day_minimum") + `CREATE TRIGGER trg_timesheet_day_minimum
  AFTER UPDATE OF status ON timesheet_entries FOR EACH ROW EXECUTE FUNCTION enforce_timesheet_day_minimum();`);
await db.exec(fn(mig("050_attendance_overrides.sql"), "attendance_day_type"));
await db.exec(mig("083_attendance_based_timesheets.sql"));
await db.exec(mig("083_attendance_based_timesheets.sql"));

const id = n => "00000000-0000-0000-0000-" + String(n).padStart(12, "0");
const O = id(1), P = id(11), A = id(12), J = id(21);
await db.exec(`INSERT INTO organizations VALUES ('${O}'); INSERT INTO jobs VALUES ('${J}','${O}','J','open');
 INSERT INTO profiles (id, organization_id, auth_user_id, role, reports_to, full_name) VALUES
  ('${P}','${O}','${P}','partner',NULL,'P'), ('${A}','${O}','${A}','assistant_manager','${P}','A');
 INSERT INTO holidays VALUES ('${O}','2027-01-01');`);
let n = 100, pass = 0, fail = 0;
const emp = async () => { const e = id(n++); await db.query("INSERT INTO profiles (id,organization_id,auth_user_id,role,reports_to,full_name) VALUES ($1,$2,$1,'associate',$3,'E')", [e, O, A]); return e; };
const as = async (u, sql, p = []) => { await db.query("SELECT set_config('test.uid',$1,false)", [u]); await db.exec("SET ROLE authenticated"); try { return (await db.query(sql, p)).rows; } finally { await db.exec("RESET ROLE"); } };
const punch = (e, ...ds) => Promise.all(ds.map(d => db.query("INSERT INTO attendance_punches VALUES ($1,$2,$3,'in')", [O, e, d])));
const ovr = (e, d, s) => db.query("INSERT INTO attendance_overrides VALUES ($1,$2,$3,$4)", [O, e, d, s]);
const leave = (e, d, st, part) => db.query("INSERT INTO leaves VALUES ($1,$2,$3,$4,$5)", [O, e, d, st, part]);
const draft = async (e, ...ds) => { for (const d of ds) { const i = (new Date(d + "T00:00:00Z").getUTCDay() + 6) % 7;
  await as(e, "INSERT INTO timesheet_entries (organization_id,profile_id,job_id,week_start_date,entry_date,day_index,hours,narration) VALUES ($1,$2,$3,$4::date-$5::int,$4,$5,8,'x')", [O, e, J, d, i]); } };
const submit = (e, ds, st = "pending") => as(e, "UPDATE timesheet_entries SET status=$3 WHERE profile_id=$1 AND entry_date = ANY($2::date[]) AND status IN ('draft','queried','rejected') RETURNING id", [e, ds, st]);
const due = async (e, b = "2027-02-01") => (await as(e, "SELECT work_date::text d FROM my_timesheet_due_dates($1)", [b])).map(r => r.d).join();
const blocked = async (p, msg) => { try { await p; } catch (e) { if (e.message !== msg) throw new Error("wrong error: " + e.message); return; } throw new Error("was not blocked"); };
const eq = (a, b) => { if (a !== b) throw new Error(`got "${a}", expected "${b}"`); };
const MSG = (a, b) => `Please complete your timesheet for ${a} before submitting ${b}'s timesheet.`;
const t = async (name, f) => { try { await f(await emp()); pass++; console.log("PASS", name); } catch (e) { fail++; console.log("FAIL", name, "-", e.message); } };
const D28 = "2026-12-28", D29 = "2026-12-29", D30 = "2026-12-30", D31 = "2026-12-31";

await t("present 28, not submitted: 29 blocked with the exact message, nothing saved", async e => {
  await punch(e, D28, D29); await draft(e, D29); await blocked(submit(e, [D29]), MSG("28 December", "29 December"));
  eq((await as(e, "SELECT status FROM timesheet_entries WHERE profile_id=$1", [e]))[0].status, "draft"); });
await t("28 only a draft: still blocked; 28 then 29 works", async e => {
  await punch(e, D28, D29); await draft(e, D28, D29); await blocked(submit(e, [D29]), MSG("28 December", "29 December"));
  await submit(e, [D28]); await submit(e, [D29]); eq(await due(e), ""); });
await t("no punch-in on 28: 29 allowed", async e => { await punch(e, D29); await draft(e, D29); await submit(e, [D29]); });
await t("punched but Absent override on 28: 29 allowed", async e => { await punch(e, D28, D29); await ovr(e, D28, "absent"); await draft(e, D29); await submit(e, [D29]); });
await t("Present and Half Day overrides without a punch count as present", async e => {
  await ovr(e, D28, "present"); await ovr(e, D29, "half_day"); eq(await due(e), D28 + "," + D29);
  await draft(e, D30); await blocked(submit(e, [D30]), MSG("28 December", "30 December")); });
await t("approved full leave skipped; half-day or pending leave with a punch is not", async e => {
  await punch(e, D28, D29, D30); await leave(e, D28, "approved", "full"); await leave(e, D29, "approved", "half"); await leave(e, D30, "pending", "full");
  eq(await due(e), D29 + "," + D30); });
await t("worked Saturday, Sunday and holiday are never compulsory", async e => {
  await punch(e, "2027-01-01", "2027-01-02", "2027-01-03"); eq(await due(e), ""); await draft(e, "2027-01-04"); await submit(e, ["2027-01-04"]); });
await t("optional Saturday time still waits for an earlier present day", async e => {
  await punch(e, D31); await draft(e, "2027-01-02"); await blocked(submit(e, ["2027-01-02"]), MSG("31 December", "2 January")); });
await t("dates before 28 December: never compulsory, never block, submit in any order", async e => {
  await punch(e, "2026-12-21", "2026-12-22", "2026-12-24"); eq(await due(e), "");
  await draft(e, "2026-12-22", D28); await submit(e, ["2026-12-22"]); await submit(e, [D28]); });
await t("whole week in one submission", async e => { const w = [D28, D29, D30, D31]; await punch(e, ...w); await draft(e, ...w); eq((await submit(e, w)).length, 4); });
await t("pair in one submission; absent day between skipped", async e => { await punch(e, D28, D30); await draft(e, D28, D30); eq((await submit(e, [D28, D30])).length, 2); });
await t("week with a present day missing: all refused, first gap named", async e => {
  await punch(e, D28, D29, D30); await draft(e, D28, D30); await blocked(submit(e, [D28, D30]), MSG("29 December", "30 December")); await submit(e, [D28]); });
await t("gap in an earlier week blocks", async e => { await punch(e, D31, "2027-01-04"); await draft(e, "2027-01-04"); await blocked(submit(e, ["2027-01-04"]), MSG("31 December", "4 January")); });
await t("nil week does not stand in for a present day / punch by someone else ignored", async e => {
  await punch(await emp(), D28); await draft(e, D29); await submit(e, [D29]); });
await t("queried day: later day allowed, resubmission with added time allowed despite an earlier gap", async e => {
  await punch(e, D29); await draft(e, D29); await submit(e, [D29]);
  const x = (await as(e, "SELECT id FROM timesheet_entries WHERE profile_id=$1", [e]))[0].id;
  await as(A, "SELECT timesheet_review_entry($1,'query','Split please')", [x]);
  await punch(e, D30); await draft(e, D30); await submit(e, [D30]);
  await ovr(e, D28, "present");                       // attendance corrected later
  await draft(e, D29); eq((await submit(e, [D29])).length, 2); eq(await due(e), D28); });
await t("approver decisions unaffected by a gap", async e => {
  await punch(e, D29); await draft(e, D29); await submit(e, [D29]); await ovr(e, D28, "present");
  await as(A, "SELECT timesheet_review_week($1,$2,'approve',NULL,NULL)", [e, D28]); });
await t("day minimum (045) still enforced", async e => {
  await draft(e, D28); await as(e, "UPDATE timesheet_entries SET hours=3 WHERE profile_id=$1", [e]);
  try { await submit(e, [D28]); } catch (x) { if (/at least 8 hours/.test(x.message)) return; throw x; } throw new Error("accepted 3h"); });
await t("partner self-certifying follows the same order", async () => {
  await punch(P, D28, D29); await draft(P, D29); await blocked(submit(P, [D29], "approved"), MSG("28 December", "29 December"));
  await draft(P, D28); await submit(P, [D28, D29], "approved"); });
await t("internal function not callable through the API", async e => {
  try { await as(e, "SELECT * FROM timesheet_required_dates($1,$2,'2027-01-01')", [O, e]); } catch (x) { if (/permission denied/.test(x.message)) return; } throw new Error("callable"); });
console.log(`${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);
