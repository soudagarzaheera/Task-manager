// Migration 081: Half Day override allowed on Saturdays and holidays, refused on Sundays.
//   node half_day_saturday_run.mjs ../../migrations/081_half_day_override_on_saturdays.sql ../../migrations/069_attendance_half_day_override.sql ../../migrations/050_attendance_overrides.sql
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
const db = new PGlite();
const O = "00000000-0000-0000-0000-000000000001", P = "00000000-0000-0000-0000-000000000011", E = "00000000-0000-0000-0000-000000000012";
const m050 = readFileSync(process.argv[4], "utf8");
await db.exec(readFileSync(new URL("../069_half_day_override/ovr_stub.sql", import.meta.url), "utf8"));
await db.exec(m050.slice(m050.indexOf("CREATE TABLE IF NOT EXISTS attendance_overrides"), m050.indexOf("-- 2. Access")));
await db.exec(m050.slice(m050.indexOf("-- 2. Access"), m050.indexOf("-- 3. Day classification")));
await db.exec(`INSERT INTO organizations VALUES ('${O}');
 INSERT INTO profiles (id, organization_id, auth_user_id, role, full_name) VALUES ('${P}','${O}','${P}','partner','P'),('${E}','${O}','${E}','associate','E');
 INSERT INTO holidays VALUES ('${O}', '2026-11-10');`);
await db.exec(readFileSync(process.argv[3], "utf8"));
const mig = readFileSync(process.argv[2], "utf8");
await db.exec(mig); await db.exec(mig);   // re-runnable
let pass = 0, fail = 0;
const t = async (name, fn) => { try { if ((await fn()) === false) throw new Error("assertion false"); pass++; console.log("PASS", name); } catch (e) { fail++; console.log("FAIL", name, "-", e.message); } };
const as = async (u, sql, params = []) => { await db.query("SELECT set_config('test.uid',$1,false)", [u]); await db.exec("SET ROLE authenticated"); try { return await db.query(sql, params); } finally { await db.exec("RESET ROLE"); } };
const apply = (dates, action) => as(P, "SELECT apply_attendance_override($1::uuid[], $2::date[], $3, 'test', NULL, NULL, true, false) AS r", [[E], dates, action]).then(r => r.rows[0].r);
const row = async d => (await db.query(`SELECT status FROM attendance_overrides WHERE profile_id='${E}' AND override_date='${d}'`)).rows[0];
await t("Half Day on a Saturday is saved", async () => { const r = await apply(["2026-11-07"], "half_day"); return r.created === 1 && (await row("2026-11-07")).status === "half_day"; });
await t("Half Day on a holiday is saved", async () => (await apply(["2026-11-10"], "half_day")).created === 1);
await t("Half Day on a Sunday is still refused", async () => { const r = await apply(["2026-11-08"], "half_day"); return r.skipped === 1 && r.rows[0].skip_reason === "half_day_off_day" && !(await row("2026-11-08")); });
await t("Half Day on a working day unchanged", async () => (await apply(["2026-11-09"], "half_day")).created === 1);
await t("Saturday Half Day -> Present updates the same row", async () => { await apply(["2026-11-07"], "present"); return (await row("2026-11-07")).status === "present"; });
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
