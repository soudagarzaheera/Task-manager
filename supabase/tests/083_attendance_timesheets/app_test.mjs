import { readFileSync } from "fs";
import vm from "vm";
const html = readFileSync(new URL("../../../index.html", import.meta.url), "utf8");
const cut = (a, b) => { const i = html.indexOf(a); if (i < 0) throw new Error("missing " + a); return html.slice(i, html.indexOf(b, i)); };
let pass = 0, fail = 0;
const t = (n, ok, got) => { ok ? pass++ : fail++; console.log(ok ? "PASS" : "FAIL", n, ok ? "" : JSON.stringify(got)); };
function app({ date, due, dueError, updateError, entries = [], openDay = 0 }) {
  const log = { toasts: [], renders: 0, inserts: 0, updates: [], due: [] };
  const val = { "#qJob": "j", "#qDate": date, "#qHrs": "8", "#qNote": "work" };
  const ctx = { console: { warn() {} }, log, $: s => s in val ? { value: val[s] } : null, toast: m => log.toasts.push(m), render() { log.renders++; }, view: "mytime",
    me: "e", ORG_ID: "o", TODAY: "2026-12-30", WEEK: "2026-12-28", TIMESHEET_WEEK: "2026-12-28", TIMESHEET_DATE: date, ENTRIES: entries, NIL_FILED: [], TASKS: [],
    DAY_NAMES: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat"], MIN_FULL_DAY_HOURS: 8, MIN_HALF_DAY_HOURS: 4,
    job: () => ({ code: "J" }), canLogTimeTo: () => true, dateSubmitted: () => false, firstOpenDay: () => openDay, isSaturdayHoliday: () => false, isOptionalWorkDay: () => false,
    jobRemainingHours: () => 99, budgetBlocked() {}, hrs: String, esc: String, fmtShort: d => d.slice(8), weekdayDate: d => "Day " + d.slice(8), dateOf: r => r.date, validISODate: () => true,
    weekdayIndex: d => (new Date(d + "T00:00:00Z").getUTCDay() + 6) % 7, mondayOfISO: () => "2026-12-28", daysBelowMinimum: () => [], person: () => ({ name: "Boss" }),
    CAN: { selfCertify: () => false, exceedJobBudget: () => false }, entriesForWeek: () => entries, reloadLinkedTasks() {},
    supabase: { rpc: async (n, a) => { log.due.push(a.p_before); return dueError ? { error: { message: "no function" } } : { data: due.map(([work_date, has_time]) => ({ work_date, has_time })) }; },
      from: () => ({ insert: () => ({ select: () => ({ single: async () => { log.inserts++; return { data: { id: "n" } }; } }) }),
        update: () => ({ in: async (_, ids) => { log.updates.push(ids); return { error: updateError ? { message: updateError } : null }; } }) }) } };
  vm.createContext(ctx);
  vm.runInContext(cut('    const TS_ATTENDANCE_FROM', '    const bookedFor') + cut("    async function quickAdd()", "    function setTimesheetDate") + cut("    async function submitSheet(", "    /* Approving time can mark"), ctx);
  return { ctx, log };
}
let a = app({ date: "2026-12-29", due: [] }); await a.ctx.quickAdd();
t("absent Monday: Tuesday can be logged", a.log.inserts === 1, a.log);
a = app({ date: "2026-12-29", due: [["2026-12-28", false]] }); await a.ctx.quickAdd();
t("present Monday without time: log it first", a.log.inserts === 0 && /^Log 28 first/.test(a.log.toasts[0]), a.log);
a = app({ date: "2026-12-29", due: [["2026-12-28", true]] }); await a.ctx.quickAdd();
t("Monday drafted: Tuesday can be logged (weekly entry)", a.log.inserts === 1, a.log);
a = app({ date: "2026-12-29", due: [], dueError: true }); await a.ctx.quickAdd();
t("083 not installed: old order kept", a.log.inserts === 0 && /working days must be filled/.test(a.log.toasts[0]), a.log);
a = app({ date: "2026-12-22", due: [] }); await a.ctx.quickAdd();
t("before the effective date: old order, no lookup", a.log.inserts === 0 && !a.log.due.length, a.log);
const E = () => ["2026-12-28", "2026-12-29", "2026-12-30"].map((date, i) => ({ id: i, date, status: "draft", note: "x", hours: 8 }));
a = app({ date: "2026-12-29", due: [], entries: E() }); await a.ctx.submitSheet();
t("weekly button sends every open day in one update", a.log.updates.length === 1 && a.log.updates[0].length === 3, a.log);
a = app({ date: "2026-12-29", due: [], entries: E().slice(0, 2) }); await a.ctx.submitSheet();
t("two open days go together in one update", a.log.updates.length === 1 && a.log.updates[0].length === 2, a.log);
const M = "Please complete your timesheet for 28 December before submitting 29 December's timesheet.";
a = app({ date: "2026-12-29", due: [["2026-12-28", true]], entries: E(), updateError: M }); await a.ctx.submitSheet("2026-12-29");
t("blocked: message shown as is, entries stay draft", a.log.toasts.join() === M && a.ctx.ENTRIES.every(e => e.status === "draft"), a.log);
a = app({ date: "2026-12-29", due: [["2026-12-28", false]] }); await a.ctx.refreshTimesheetDue(); await a.ctx.refreshTimesheetDue();
t("due list redraws only when it changed", a.log.renders === 1 && /28.*no time logged/.test(a.ctx.timesheetDueHTML()), a.log);
console.log(`${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);
