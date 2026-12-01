import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "fs";
const html = readFileSync(process.argv[2], "utf8"), mig = readFileSync(process.argv[3], "utf8");
const grab = n => { const i = html.indexOf("function " + n + "("); let d = 0; for (let k = html.indexOf("{", i); ; k++) { if (html[k] === "{") d++; else if (html[k] === "}" && !--d) return html.slice(i, k + 1); } };
let ROWS = [];
const f = new Function("entriesFor", grab("weekReviewCounts") + grab("weekReviewStatus") + "return weekReviewStatus;")(() => ROWS);
const db = new PGlite();
const a = mig.indexOf("CREATE OR REPLACE FUNCTION timesheet_week_status(");
await db.exec(mig.slice(a, mig.indexOf("$$;", a) + 3));
let n = 0, bad = 0;
for (let p = 0; p < 3; p++) for (let ap = 0; ap < 3; ap++) for (let q = 0; q < 3; q++) for (let r = 0; r < 3; r++) for (let d = 0; d < 2; d++) {
  ROWS = [...Array(p).fill("pending"), ...Array(ap).fill("approved"), ...Array(q).fill("queried"), ...Array(r).fill("rejected"), ...Array(d).fill("draft")].map(status => ({ status }));
  const js = f("x", "w"), sql = (await db.query("SELECT timesheet_week_status($1,$2,$3,$4) s", [p, ap, q, r])).rows[0].s;
  n++; if (js !== sql) { bad++; console.log("MISMATCH", { p, ap, q, r, d, js, sql }); }
}
console.log(n + " combinations, " + bad + " mismatches");
