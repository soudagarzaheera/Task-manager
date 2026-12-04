import { readFileSync } from "fs";
const html = readFileSync(process.argv[2], "utf8");
function fnSrc(name) {
  const i = html.indexOf("function " + name + "(");
  if (i < 0) throw new Error("missing " + name);
  let j = html.indexOf("{", i), d = 0;
  for (let k = j; k < html.length; k++) { if (html[k] === "{") d++; else if (html[k] === "}" && --d === 0) return html.slice(i, k + 1); }
}
const constSrc = name => { const m = html.match(new RegExp("const " + name + " = [^\\n]*")); return m[0]; };
const code = [
  constSrc("OVR_STATUS_LABEL"), constSrc("OVR_STATUS_TAG"), constSrc("ovrStatusLabel"), constSrc("ovrStatusTag"),
  fnSrc("salaryCalculation"), fnSrc("attendanceCounts"), fnSrc("attendanceTotalsText"), fnSrc("attendanceDayStatusOf")
].join("\n");
// stubs: Nov 2026, today = 30th; Sundays off; Saturdays optional; no holidays
const TODAY = "2026-11-30", OVS = new Map(), LEAVE = [];
const env = {
  TODAY, HOLIDAYS: [], HOLIDAY_WORKED: [], LEAVE, LEAVE_TYPES: [{ code: "LWP", paid: false }, { code: "CL", paid: true }],
  ATT_DAY_TYPE_LABEL: {},
  datesBetween: (a, b) => { const o = []; for (let d = new Date(a + "T00:00:00Z"); d <= new Date(b + "T00:00:00Z"); d.setUTCDate(d.getUTCDate() + 1)) o.push(d.toISOString().slice(0, 10)); return o; },
  monthRange: ym => { const [y, m] = ym.split("-").map(Number); return [ym + "-01", new Date(Date.UTC(y, m, 0)).toISOString().slice(0, 10)]; },
  isSunday: d => new Date(d + "T00:00:00Z").getUTCDay() === 0,
  dayOfWeek: d => new Date(d + "T00:00:00Z").getUTCDay(),
  isSaturdayHoliday: () => false,
  isOptionalWorkDay: d => new Date(d + "T00:00:00Z").getUTCDay() === 6,
  holidayWorkedOn: () => false, holidayOn: () => null, publicHolidayOn: () => null, saturdayLabel: () => "Saturday",
  leaveTypeLabel: c => c, esc: s => s,
  overrideOn: (w, d) => OVS.get(w + "|" + d) || null,
  leaveOn: (w, d) => LEAVE.find(l => l.who === w && l.date === d && l.status === "approved"),
  salaryRecordAt: () => ({ ctc: 30000 }),
  leaveBalanceFor: () => [], SALARY_HISTORY: [],
};
env.activeOverrideOn = (w, d) => { const o = env.overrideOn(w, d); return o && !env.leaveOn(w, d) ? o : null; };
const f = new Function(...Object.keys(env), code + "\nreturn { salaryCalculation, attendanceCounts, attendanceTotalsText, attendanceDayStatusOf };");
const A = f(...Object.values(env));

const who = "E", prof = { id: who, joined: "2026-01-01" };
// punches on every working day (Mon-Fri) of Nov 2026
const punches = env.datesBetween("2026-11-01", "2026-11-30").filter(d => ![0, 6].includes(new Date(d + "T00:00:00Z").getUTCDay())).map(d => ({ who, date: d }));
let pass = 0, fail = 0;
const t = (n, c, x) => { if (c) { pass++; console.log("PASS", n); } else { fail++; console.log("FAIL", n, x ? JSON.stringify({ present: x.present, half: x.half, absent: x.absent, final: x.final }) : ""); } };

const base = A.salaryCalculation(prof, "2026-11", punches);
t("baseline: 21 present, 0 absent, full salary", base.present === 21 && base.absent === 0 && base.final === 30000);

// 1. Present (punched) -> Half Day on Mon 2 Nov
OVS.set(who + "|2026-11-02", { status: "half_day", exceptional: false });
let c = A.salaryCalculation(prof, "2026-11", punches);
t("1/4. Present -> Half Day: present 20.5, half 1, absent 0", c.present === 20.5 && c.half === 1 && c.absent === 0);
t("5. salary: one half-day deduction = 0.5 x 30000/30 = 500", c.halfDeduction === 500 && c.final === 29500);
t("3. monthly status label/tag", (s => s.label === "Half Day (override)" && s.tag === "warn ovr")(A.attendanceDayStatusOf(who, "2026-11-02", { time: "09:00" }, { time: "18:00" })));

// 2. Absent (no punches) -> Half Day on Tue 3 Nov
const p2 = punches.filter(p => p.date !== "2026-11-03");
let a = A.salaryCalculation(prof, "2026-11", p2);
t("absent day before override: absent 1, half 1 (from the 2nd)", a.absent === 1 && a.present === 19.5);
OVS.set(who + "|2026-11-03", { status: "half_day", exceptional: false });
a = A.salaryCalculation(prof, "2026-11", p2);
t("2/4. Absent -> Half Day: present 20, half 2, absent 0", a.present === 20 && a.half === 2 && a.absent === 0 && a.absenceDeduction === 0);
t("5. salary: 2 half days = 1000 deducted", a.final === 29000);

// 6. Half Day -> Present / Absent / cleared recalculates
OVS.set(who + "|2026-11-03", { status: "present", exceptional: false });
a = A.salaryCalculation(prof, "2026-11", p2);
t("6. Half Day -> Present: back to 20.5 present, 1 half", a.present === 20.5 && a.half === 1 && a.absent === 0);
OVS.set(who + "|2026-11-03", { status: "absent", exceptional: false });
a = A.salaryCalculation(prof, "2026-11", p2);
t("6. Half Day -> Absent: absent 1, deduction 1000 + 500", a.absent === 1 && a.final === 28500);
OVS.delete(who + "|2026-11-03");
a = A.salaryCalculation(prof, "2026-11", p2);
t("6. Half Day cleared: back to punch-based (absent)", a.absent === 1 && a.present === 19.5);

// approved leave still wins over an override
LEAVE.push({ who, date: "2026-11-02", status: "approved", type: "CL", part: "full" });
c = A.salaryCalculation(prof, "2026-11", punches);
t("approved leave wins over a Half Day override (as for Present/Absent)", c.half === 0 && c.paidLeave === 1);
LEAVE.length = 0;

// Saturday overrides are loss of pay like a working day (081 + app rule)
const beforeSat = A.salaryCalculation(prof, "2026-11", punches).final;   // same month without the Saturday override
OVS.set(who + "|2026-11-07", { status: "half_day", exceptional: true, dayType: "optional_saturday" });
c = A.salaryCalculation(prof, "2026-11", punches);
t("Half Day on a Saturday: +0.5 present, half-day loss of pay (500)", c.half === 2 && c.present === 21 && c.final === beforeSat - 500, c);
OVS.set(who + "|2026-11-07", { status: "absent", exceptional: true, dayType: "optional_saturday" });
c = A.salaryCalculation(prof, "2026-11", punches);
t("Absent on a Saturday: one day loss of pay (1000)", c.absent === 1 && c.present === 20.5 && c.final === beforeSat - 1000, c);
OVS.set(who + "|2026-11-07", { status: "present", exceptional: true, dayType: "optional_saturday" });
c = A.salaryCalculation(prof, "2026-11", punches);
t("Present on a Saturday: worked, no pay change", c.absent === 0 && c.present === 21.5 && c.final === beforeSat);
OVS.delete(who + "|2026-11-07");
c = A.salaryCalculation(prof, "2026-11", punches);
t("Saturday without override: optional, no loss of pay", c.absent === 0 && c.final === beforeSat);
c = A.salaryCalculation(prof, "2026-11", punches);

// totals text + unchanged Present/Absent labels
t("totals text", A.attendanceTotalsText(c).startsWith("Present 20.5 · Half days 1 · Absent 0"));
OVS.set(who + "|2026-11-04", { status: "present", exceptional: false });
OVS.set(who + "|2026-11-05", { status: "absent", exceptional: false });
t("Present/Absent override labels unchanged", A.attendanceDayStatusOf(who, "2026-11-04").label === "Present (override)" && A.attendanceDayStatusOf(who, "2026-11-05").tag === "bad ovr");
console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
