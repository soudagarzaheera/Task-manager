import { readFileSync } from "fs";
import vm from "vm";
import { people, sees, set } from "./people.mjs";
const html = readFileSync(new URL("../../../index.html", import.meta.url), "utf8");
const cut = (a, b) => { const i = html.indexOf(a), j = html.indexOf(b, i); if (i < 0 || j < 0) throw new Error("missing " + a); return html.slice(i, j); };
const RANK = { partner: 90, manager: 70, assistant_manager: 60, senior_executive: 50, accounts: 40, associate: 20, trainee: 10 };
const P = people.map(([id, role, reportsTo]) => ({ id, role, reportsTo }));
const person = id => P.find(p => p.id === id) || {};
const ctx = { RANK, MANAGER_RANK: 60, person, rank: id => RANK[person(id).role] || 0 };
vm.createContext(ctx);
vm.runInContext(cut("    function isAssignedUnder(", "    function canApproveLeaveRequest(") + cut("    function assignedApproverOf(", "    /* 066"), ctx);
let fail = 0;
for (const [id] of people) {
  const got = set(P.filter(p => ctx.canViewClaimsOf(id, p.id)).map(p => p.id)), ok = got === set(sees[id]);
  if (!ok) fail++; console.log(ok ? "  ok  " : "  FAIL", id, "sees", got);
}
console.log(`${people.length - fail} passed, ${fail} failed`); process.exit(fail ? 1 : 0);
