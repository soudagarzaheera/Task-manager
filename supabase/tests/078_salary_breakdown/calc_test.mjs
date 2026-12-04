// Runs the real CTC breakdown / PT / payslip functions from index.html.
//   node calc_test.mjs ../../../index.html
import { readFileSync } from "fs";
const html = readFileSync(process.argv[2], "utf8");
function fnSrc(name) {
  const i = html.indexOf("function " + name + "(");
  if (i < 0) throw new Error("missing " + name);
  let d = 0;
  for (let k = html.indexOf("{", i); k < html.length; k++) { if (html[k] === "{") d++; else if (html[k] === "}" && --d === 0) return html.slice(i, k + 1); }
}
// a const up to the end of its statement (may span lines: ends at ";" + newline)
const constSrc = name => { const i = html.indexOf("const " + name + " = "); if (i < 0) throw new Error("missing " + name); return html.slice(i, html.slice(i).search(/;\r?\n/) + i + 1); };
const code = [
  constSrc("cents"), constSrc("num2"), constSrc("payslipEntered"), "let PAYSLIP_HAS_078 = true;", constSrc("PAYSLIP_EARNINGS"), constSrc("PAYSLIP_EARNINGS_OLD"), constSrc("payslipEarningsOf"), constSrc("PAYSLIP_DEDUCTIONS"),
  constSrc("STRUCT_EARNINGS"), constSrc("STRUCT_DEDUCTIONS"), constSrc("mapSalaryRow"),
  fnSrc("professionalTax"), fnSrc("ctcBreakdown"), fnSrc("salaryStructure"), fnSrc("salaryRowFigures"),
  fnSrc("payslipComponentsFromRow"), fnSrc("payslipTotals"), fnSrc("payslipData"),
].join("\n");

const TODAY = "2026-12-03";
const env = {
  TODAY, FIRM: { name: "Firm" }, ROLE_LABEL: {},
  monthRange: ym => { const [y, m] = ym.split("-").map(Number); return [ym + "-01", new Date(Date.UTC(y, m, 0)).toISOString().slice(0, 10)]; },
  monthLabel: ym => ym, companyFullName: () => "Co", desigName: () => "Associate", fmtDays: n => String(n),
  datesBetween: (a, b) => { const o = []; for (let d = new Date(a + "T00:00:00Z"); d <= new Date(b + "T00:00:00Z"); d.setUTCDate(d.getUTCDate() + 1)) o.push(d.toISOString().slice(0, 10)); return o; },
  payslipReimbursements: () => ({ total: 0, claims: [], finalized: false, pending: [] }),
};
const f = new Function(...Object.keys(env), code + "\nreturn { professionalTax, ctcBreakdown, salaryStructure, salaryRowFigures, payslipComponentsFromRow, payslipData, mapSalaryRow };");
const A = f(...Object.values(env));

let pass = 0, fail = 0;
const t = (n, c, extra) => { if (c) { pass++; console.log("PASS", n); } else { fail++; console.log("FAIL", n, extra === undefined ? "" : JSON.stringify(extra)); } };

// ---- PT slabs: every boundary, both genders, February and not ----
const pt = (g, c, ym) => A.professionalTax(g, c, ym);
[
  ["male", 7500, "2026-12", 0], ["male", 7500.01, "2026-12", 175], ["male", 9000, "2026-12", 175], ["male", 10000, "2026-12", 175],
  ["male", 10000.01, "2026-12", 200], ["male", 10001, "2026-12", 200], ["male", 20000, "2026-12", 200],
  ["male", 20000, "2027-02", 300], ["male", 10001, "2027-02", 300], ["male", 10000, "2027-02", 175], ["male", 7500, "2027-02", 0], ["male", 0, "2027-02", 0],
  ["female", 25000, "2026-12", 0], ["female", 25000.01, "2026-12", 200], ["female", 25001, "2026-12", 200], ["female", 30000, "2026-12", 200],
  ["female", 30000, "2027-02", 300], ["female", 25001, "2027-02", 300], ["female", 25000, "2027-02", 0], ["female", 9000, "2026-12", 0],
  ["male", 20000, "2027-03", 200], ["female", 30000, "2027-01", 200],
].forEach(([g, c, ym, want]) => t(`PT ${g} CTC ${c} in ${ym} = ${want}`, pt(g, c, ym) === want, pt(g, c, ym)));
t("PT without gender is null (not 0)", pt(null, 50000, "2026-12") === null && pt("", 50000, "2027-02") === null);

// ---- earnings: 50 / 25 / 12.5 / 12.5 and total = CTC ----
let b = A.ctcBreakdown(40000, "male", "2026-12", 1800, 2500);
t("CTC 40,000: Basic 20,000 / HRA 10,000 / SA 5,000 / OA 5,000", b.basic === 20000 && b.hra === 10000 && b.sa === 5000 && b.oa === 5000, b);
t("Total Earnings = 100% of CTC", b.totalEarnings === 40000);
t("Total Deductions = PF + TDS + PT = 1800 + 2500 + 200", b.totalDeductions === 4500);
t("Net Salary = Total Earnings - PF - TDS - PT = 35,500", b.net === 35500);
b = A.ctcBreakdown(40000, "male", "2027-02", 1800, 2500);
t("same employee in February: PT 300, net 35,400", b.pt === 300 && b.net === 35400, b);
b = A.ctcBreakdown(12345.67, "female", "2026-12", 0, 0);
t("odd paise: components add up to the CTC exactly", Math.round((b.basic + b.hra + b.sa + b.oa) * 100) === 1234567 && b.totalEarnings === 12345.67, b);
t("odd paise: basic 6172.84, hra 3086.42, sa 1543.21, oa 1543.20", b.basic === 6172.84 && b.hra === 3086.42 && b.sa === 1543.21 && b.oa === 1543.2, b);
for (let i = 0; i < 2000; i++) {   // random CTCs: always sums to the CTC, OA within a paisa of 12.5%
  const c = Math.round(Math.random() * 50000000) / 100, x = A.ctcBreakdown(c, "female", "2026-06", 0, 0);
  const sum = Math.round(x.basic * 100) + Math.round(x.hra * 100) + Math.round(x.sa * 100) + Math.round(x.oa * 100);
  if (sum !== Math.round(c * 100) || Math.abs(x.oa * 100 - c * 12.5) > 1.01) { t("random CTC " + c, false, x); break; }
  if (i === 1999) t("2,000 random CTCs: components always sum to CTC", true);
}
b = A.ctcBreakdown(9000, "male", "2026-12", 0, 0);
t("PF / TDS are never calculated: 0 when not entered", b.pf === 0 && b.tds === 0 && b.pt === 175 && b.net === 8825, b);
b = A.ctcBreakdown(50000, null, "2026-12", 1000, 0);
t("no gender: PT missing flagged, not counted", b.ptMissing && b.pt === null && b.totalDeductions === 1000);

// ---- the payroll month decides February, end to end through payslipData ----
const prof = { id: "E", name: "E", gender: "male", joined: "2026-01-01" };
const rec = A.mapSalaryRow({ id: "r", profile_id: "E", monthly_ctc: "20000", effective_from: "2026-01-01", company_id: "c", pf: "1800", tds: "0" });
const legacyRec = A.mapSalaryRow({ id: "l", profile_id: "E", monthly_ctc: "20000", effective_from: "2025-01-01", company_id: "c" });
t("salary record with PF / TDS is structured; one before 078 is not", rec.structured && !legacyRec.structured);
const calc = (ym, extra) => Object.assign({ who: "E", profile: prof, month: ym, record: rec, ctc: rec.ctc, hasCtc: true, absent: 0, half: 0, holidayPaidDays: 0,
  fullAbsence: false, present: 22, publicHolidays: 0, holidayWorked: 0, earnedLeaveBalance: 0, final: 20000, absenceDeduction: 0, halfDeduction: 0, holidayEarning: 0 }, extra || {});
let d = A.payslipData(calc("2027-02"), null);
t("payslip Feb: male CTC 20,000 -> PT 300", d.structured && d.deductions.find(x => x[0].startsWith("PT"))[1] === 300, d.deductions);
t("payslip Feb: net = 20000 - 1800 - 300 = 17,900", d.net === 17900 && d.netPay === 17900 && d.salaryPayable === 17900);
d = A.payslipData(calc("2027-03"), null);
t("payslip Mar: PT back to 200 (not a permanent 300)", d.deductions.find(x => x[0].startsWith("PT"))[1] === 200 && d.net === 18000);
t("payslip earnings lines in order", JSON.stringify(d.earnings.map(x => x[0])) === JSON.stringify(["Basic Earnings", "HRA", "Special Allowance", "Other Allowance"]));

// gender change shows on a month not yet finalised
prof.gender = "female";
d = A.payslipData(calc("2027-03"), null);
t("gender changed to female (CTC 20,000): PT 0 on an open month", d.deductions.find(x => x[0].startsWith("PT"))[1] === 0 && d.net === 18200);
prof.gender = "male";

// month-specific PF / TDS saved on the Salary screen
const monthRow = A.payslipComponentsFromRow({ id: "p", profile_id: "E", salary_month: "2027-03-01", structure: "ctc_breakdown", pf: "1500", tds: "700",
  basic: "10000", hra: "5000", sa: "2500", oa: "2500", pt: "200", monthly_ctc: "20000", gender: "male" });
d = A.payslipData(calc("2027-03"), monthRow);
t("month PF / TDS override the record's: net = 20000 - 1500 - 700 - 200", d.net === 17600, d);
t("a CTC-breakdown row is not 'partner-entered'", !monthRow.entered && monthRow.structured);

// finalised payroll keeps stored amounts even after CTC / gender change
const finRow = A.payslipComponentsFromRow({ id: "f", profile_id: "E", salary_month: "2027-02-01", structure: "ctc_breakdown", finalized_at: "2027-03-01T00:00:00Z",
  pf: "1800", tds: "0", basic: "10000", hra: "5000", sa: "2500", oa: "2500", pt: "300", monthly_ctc: "20000", gender: "male" });
const raised = A.mapSalaryRow({ id: "r2", profile_id: "E", monthly_ctc: "60000", effective_from: "2026-01-01", company_id: "c", pf: "5000", tds: "4000" });
prof.gender = "female";
d = A.payslipData(calc("2027-02", { record: raised, ctc: 60000 }), finRow);
t("finalised Feb payslip unchanged after CTC 60,000 + gender change", d.net === 17900 && d.gross === 20000 && d.deductions.find(x => x[0].startsWith("PT"))[1] === 300, d);
prof.gender = "male";

// existing (pre-078) payslips unchanged
const legacyCalc = calc("2026-10", { record: legacyRec, absent: 2, absenceDeduction: 1333.33, final: 18666.67 });
d = A.payslipData(legacyCalc, null);
t("pre-078 salary record: attendance-based payslip exactly as before", !d.structured && d.earnings[0][0] === "Basic Earnings" && d.earnings[0][1] === 20000 && d.net === 18666.67);
const enteredRow = A.payslipComponentsFromRow({ id: "x", profile_id: "E", salary_month: "2026-10-01", basic: "15000", hra: "3000", pf: "1000", pt: "200" });
d = A.payslipData(legacyCalc, enteredRow);
t("partner-typed amounts (052): shown as entered", !d.structured && d.gross === 18000 && d.net === 16800 && d.manual);
t("typed payslip earnings: Basic, HRA, Special, Other - no LA / CA", JSON.stringify(d.earnings.map(x => x[0])) === JSON.stringify(["Basic Earnings", "HRA", "Special Allowance", "Other Allowance"]), d.earnings);
const oaRow = A.payslipComponentsFromRow({ id: "y", profile_id: "E", salary_month: "2026-10-01", basic: "10000", hra: "5000", sa: "2500", oa: "2500", pf: "1000" });
d = A.payslipData(legacyCalc, oaRow);
t("typed Other Allowance counts: gross 20,000, net 19,000", d.gross === 20000 && d.net === 19000 && d.earnings[3][1] === 2500, d);
const oldRow = A.payslipComponentsFromRow({ id: "z", profile_id: "E", salary_month: "2026-09-01", basic: "10000", sa: "1000", la: "500", ca: "700" });
d = A.payslipData(legacyCalc, oldRow);
t("older payslip with LA / CA keeps them (and its total)", d.earnings.some(x => x[0] === "LA" && x[1] === 500) && d.earnings.some(x => x[0] === "CA" && x[1] === 700) && d.gross === 12200, d.earnings);

// attendance still applies, after Net Salary
d = A.payslipData(calc("2027-03", { absent: 3, half: 1 }), null);
t("loss of pay: 3.5 days x 20000/30 = 2333.33 after Net Salary", d.net === 18000 && d.salaryPayable === 15666.67 && d.adjustments.length === 1, d.adjustments);
d = A.payslipData(calc("2027-03", { absent: 22, present: 0, fullAbsence: true }), null);
t("absent all month: nothing payable", d.salaryPayable === 0 && d.netPay === 0);
const fig = A.salaryRowFigures(calc("2027-03", { absent: 1 }), null);
t("Salary screen final = payable (net 18000 - 666.67)", fig.final === 17333.33 && fig.s);

// report figures: Basic, Deductions = gross - payable, Net = payable
d = A.payslipData(calc("2027-03"), null);
t("report basic = 10,000; deductions 2,000; net 18,000", d.basicAmount === 10000 && Math.round((d.gross - d.salaryPayable) * 100) === 200000);

// ---- 082: Other Deductions (with remark) on the salary structure ----
t("no Other Deductions: no line and no remark on the payslip", !d.deductions.some(x => x[0] === "Other Deductions") && !d.showRemark);
const recOther = A.mapSalaryRow({ id: "r3", profile_id: "E", monthly_ctc: "20000", effective_from: "2026-01-01", company_id: "c", pf: "1800", tds: "0",
  other_deductions: "500", other_deduction_remark: "Laptop advance recovery" });
t("salary record reads Other Deductions and remark", recOther.other === 500 && recOther.remark === "Laptop advance recovery");
d = A.payslipData(calc("2027-03", { record: recOther }), null);
t("structure Other 500: line on payslip, net = 20000 - 1800 - 200 - 500", d.deductions.some(x => x[0] === "Other Deductions" && x[1] === 500) && d.net === 17500 && d.totalDeductions === 2500, d);
t("structure Other 500: remark shown on payslip", d.showRemark && d.otherRemark === "Laptop advance recovery");
const monthRowOld = A.payslipComponentsFromRow({ id: "p2", profile_id: "E", salary_month: "2027-03-01", structure: "ctc_breakdown", pf: "1500", tds: "700",
  basic: "10000", hra: "5000", sa: "2500", oa: "2500", pt: "200", monthly_ctc: "20000", gender: "male" });
d = A.payslipData(calc("2027-03", { record: recOther }), monthRowOld);
t("month PF / TDS saved without Other: the record's Other still applies", d.net === 17100 && d.otherRemark === "Laptop advance recovery", d);
const monthRowOther = A.payslipComponentsFromRow({ id: "p3", profile_id: "E", salary_month: "2027-03-01", structure: "ctc_breakdown", pf: "1500", tds: "700",
  other_deductions: "0", basic: "10000", hra: "5000", sa: "2500", oa: "2500", pt: "200", monthly_ctc: "20000", gender: "male" });
d = A.payslipData(calc("2027-03", { record: recOther }), monthRowOther);
t("month Other 0 overrides the record's 500: no line, no remark", d.net === 17600 && !d.showRemark && !d.deductions.some(x => x[0] === "Other Deductions"), d);
const finOther = A.payslipComponentsFromRow({ id: "f2", profile_id: "E", salary_month: "2027-02-01", structure: "ctc_breakdown", finalized_at: "2027-03-01T00:00:00Z",
  pf: "1800", tds: "0", other_deductions: "250", other_deduction_remark: "Canteen", basic: "10000", hra: "5000", sa: "2500", oa: "2500", pt: "300", monthly_ctc: "20000", gender: "male" });
d = A.payslipData(calc("2027-02", { record: recOther }), finOther);
t("finalised payslip keeps its stored Other 250 + remark (not the record's 500)", d.net === 17650 && d.otherRemark === "Canteen" && d.showRemark, d);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
