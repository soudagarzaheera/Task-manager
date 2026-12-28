import { readFileSync } from "fs";
import vm from "vm";
const html = readFileSync(new URL("../../../index.html", import.meta.url), "utf8");
const cut = (a, b) => { const i = html.indexOf(a), j = html.indexOf(b, i); if (i < 0 || j < 0) throw new Error("missing " + a); return html.slice(i, j); };
let pass = 0, fail = 0;
const t = (n, ok, got) => { ok ? pass++ : fail++; console.log(ok ? "PASS" : "FAIL", n, ok ? "" : JSON.stringify(got)); };

const P = (id, x) => ({ id, name: id.toUpperCase(), label: "Staff", role: "staff", active: true, left: null, joined: "2020-01-01", reportsTo: "am", ...x });
const PEOPLE = [
  P("boss", { role: "partner", reportsTo: null, joined: "2026-12-30" }), P("am", { role: "assistant_manager", reportsTo: "boss", joined: "2026-12-30" }),
  P("a"), P("idle"), P("new", { joined: "2026-12-29" }), P("gone", { active: false, left: "2026-12-22" }), P("ghost", { active: false })];
const E = (who, date, status, x) => ({ id: who + date, who, date, job: "j", hours: 8, status, decidedBy: null, decidedAt: null, ...x });
const L = (who, date, part = "full", status = "approved") => ({ who, date, part, status, type: "CL" });
// 2026-12: 19/26 = Sat, 20/27 = Sun, 25 = Fri (holiday), 30 = Wed = today
const PUNCHED = [["a", "2026-12-21"], ["a", "2026-12-22"], ["a", "2026-12-24"], ["a", "2026-12-26"], ["a", "2026-12-29"], ["a", "2026-12-30"], ["a", "2026-12-18"]];
function app({ error = null, punched = PUNCHED, page } = {}) {
  const log = { renders: 0, queries: [] };
  const query = () => {
    const f = {}, q = { select: () => q, eq: (k, v) => (f[k] = v, q), gte: (_, v) => (f.from = v, q), lte: (_, v) => (f.to = v, q), order: () => q,
      range: async (x, y) => { log.queries.push({ ...f, x }); return error ? { error: { message: error } } : { data: punched.filter(r => r[1] >= f.from && r[1] <= f.to && r[0] === f.profile_id).slice(x, y + 1).map(([, punch_date]) => ({ punch_date })) }; } };
    return q;
  };
  const RANK = { partner: 90, assistant_manager: 60, staff: 20 };
  const ctx = { console: { warn() {} }, supabase: { from: query }, PEOPLE, RANK, MANAGER_RANK: 60, ORG_ID: "o", me: "boss", view: "timesheets", TODAY: "2026-12-30", LIVE: {}, liveUiBusy: () => false,
    render() { log.renders++; }, VIEWS: {}, OPTIONAL_DAYS_FROM: "2026-11-01", HOLIDAYS: [{ date: "2026-12-25", name: "Christmas" }],
    ENTRIES: [E("a", "2026-12-21", "approved", { decidedBy: "am", decidedAt: "2026-12-22T10:00:00Z" }), E("a", "2026-12-23", "pending"), E("a", "2026-12-24", "queried"), E("a", "2026-12-22", "draft"), E("a", "2026-12-21", "draft", { id: "x", hours: 2 }), E("a", "2026-12-28", "draft", { hours: 3 }), E("idle", "2026-12-21", "approved", { date: "2026-12-10" })],
    LEAVE: [L("a", "2026-12-28"), L("a", "2026-12-29", "half"), L("idle", "2026-12-27"), L("idle", "2026-12-24", "full", "pending"), L("idle", "2026-12-23"), L("idle", "2026-12-22", "half")],
    OV: { "idle|2026-12-21": "present", "idle|2026-12-26": "absent", "idle|2026-12-25": "absent", "a|2026-12-18": "absent" },
    overrideOn: (w, d) => ctx.OV[w + "|" + d] ? { status: ctx.OV[w + "|" + d] } : null,
    person: id => PEOPLE.find(p => p.id === id) || { name: "-" }, rank: id => RANK[PEOPLE.find(p => p.id === id).role], dateOf: x => x.date, sum: a => a.reduce((x, y) => x + y, 0),
    liveDayQuery: () => null, leaveTypeLabel: () => "Casual", desigName: () => "Staff", weekdayDate: d => d, fmtDateTime: d => d, hrs: String, job: () => ({ code: "JOB1" }), esc: s => String(s).replace(/</g, "&lt;") };
  vm.createContext(ctx);
  vm.runInContext(cut("    function addDays(d, n)", "    function weekdayIndex") + cut("    function isSaturdayHoliday(", "    /* Which Saturday") + cut("    function dayOfWeek(", "    const ATTENDANCE_DATE_DEBUG") +
    cut("    const entriesOnDate", "\n") + "\n" + cut("    function dayApprovalStatus(", "    /* ---- Line items") + cut("    function assignedApproverOf(", "    /* 066") + cut("    function datesBetween(", "    }\n\n") + "}\n" +
    cut("    const TSD_DEFAULT_FROM", "    VIEWS.firmtime") + "\nthis.set = (k, v) => setTSD(k, v); this.att = () => TSD_ATT;", ctx);
  const draw = () => ctx.VIEWS.timesheets.render();
  const settle = () => new Promise(r => setTimeout(r, 5));
  return { ctx, log, draw, settle, days: () => ctx.allTimesheetDays() };
}
const open = async (o, from = "2026-12-18", to = "2026-12-30") => { const a = app(o); a.ctx.set("from", from); a.ctx.set("to", to); a.first = a.draw(); await a.settle(); return a; };

const rowsOf = h => h.split("<tbody>")[1] ? h.split("<tbody>")[1].split("</tbody>")[0].split("<tr").slice(1) : [];
const pick = async (a, who) => { a.ctx.set("emp", who); const first = a.draw(); await a.settle(); return first; };

// ---- All employees (default) ----
let a = await open(), h = a.draw();
t("all employees: submitted timesheets only", a.days().map(x => x.date.slice(8) + x.st).sort().join() === "21approved,23pending,24queried", a.days());
t("all employees: no draft or attendance wording", rowsOf(h).length === 3 && !/Draft|draft"|Absent|On Leave|Weekly Off|Holiday|Not Submitted/.test(rowsOf(h).join()));
t("all employees: no attendance is read, no loading or error card", !a.log.queries.length && !/Loading attendance|Could not load/.test(h));
t("tabs: All / Pending / Approved / Rejected only", (h.match(/class="tab"/g) || []).length === 4);
for (const s of ["pending", "approved", "rejected"]) { a.ctx.set("status", s); t(s + " tab", rowsOf(a.draw()).length === 1 && />View</.test(a.draw())); }
a.ctx.set("status", "all"); a.ctx.set("am", "am"); t("AM filter, match", rowsOf(a.draw()).length === 3);
a.ctx.set("am", "none"); t("AM filter, no match", /No submitted timesheets match/.test(a.draw()));
a.ctx.set("am", "all"); a.ctx.set("from", "2026-12-22"); t("date filter", rowsOf(a.draw()).length === 2);

// ---- One employee ----
a = await open(); const first = await pick(a, "a");
t("one employee, loading: timesheets and drafts, nobody Absent", rowsOf(first).length === 5 && /Loading attendance/.test(first) && !/Absent/.test(first), rowsOf(first).length);
const at = (w, d) => a.days().filter(x => x.who === w && x.date === d);
const is = async (n, w, d, st, note) => { await pick(a, w); const r = at(w, d); t(n, r.length === 1 && r[0].st === st && (note === undefined || r[0].note === note), r.map(x => [x.st, x.note])); };
await is("approved, with time added in draft", "a", "2026-12-21", "approved", "+ 2h in draft");
t("draft hours are not counted as submitted", at("a", "2026-12-21")[0].hours === 8);
await is("pending timesheet, no punch: still pending", "a", "2026-12-23", "pending");
await is("queried timesheet", "a", "2026-12-24", "queried");
await is("draft on a present day", "a", "2026-12-22", "draft", "");
await is("draft on a leave day: once, leave noted", "a", "2026-12-28", "draft", "On Leave · Casual");
await is("half-day leave and present: not submitted", "a", "2026-12-29", "not_submitted");
await is("Absent override beats a punch", "a", "2026-12-18", "absent");
await is("holiday", "a", "2026-12-25", "holiday", "Christmas");
await is("Saturday worked: timesheet not demanded", "a", "2026-12-26", "weekly_off", "Saturday · worked");
await is("today, punched in", "a", "2026-12-30", "not_submitted");
t("every date exactly once", a.days().length === 13 && new Set(a.days().map(x => x.date)).size === 13);
h = a.draw();
t("Draft label with hours, not openable", rowsOf(h).some(r => />Draft</.test(r) && /3h/.test(r) && !/onclick/.test(r)));
t("View only on submitted timesheets", (h.match(/>View</g) || []).length === 3);
t("nothing undefined on screen", !/undefined|null|NaN/.test(h));
a.ctx.set("status", "pending"); t("Pending tab leaves drafts out", rowsOf(a.draw()).length === 1); a.ctx.set("status", "all");
await is("full-day leave", "idle", "2026-12-23", "on_leave", "Casual");
await is("half-day leave, no attendance: on leave", "idle", "2026-12-22", "on_leave", "Casual (half day)");
await is("leave not approved yet: absent", "idle", "2026-12-24", "absent");
await is("Present override without punch: not submitted", "idle", "2026-12-21", "not_submitted");
await is("Absent override on a holiday: still holiday", "idle", "2026-12-25", "holiday");
await is("Sunday inside a leave: weekly off", "idle", "2026-12-27", "weekly_off", "Sunday");
await is("Saturday", "idle", "2026-12-19", "weekly_off", "Saturday");
await is("Saturday marked Absent by a partner", "idle", "2026-12-26", "absent");
await is("today, no punch: not absent yet", "idle", "2026-12-30", "not_marked");
t("employee without any timesheet: all 13 dates", rowsOf(a.draw()).length === 13);
await pick(a, "new"); t("nothing before joining", a.days().map(x => x.date).sort()[0] === "2026-12-29");
await pick(a, "gone"); t("nothing after leaving", a.days().map(x => x.date).sort().pop() === "2026-12-22");
await pick(a, "ghost"); t("unknown exit date: no attendance lines", !a.days().length);
t("no timesheet records created", a.ctx.ENTRIES.length === 7);
await pick(a, "all"); t("back to All employees: submitted only", rowsOf(a.draw()).length === 3);

a = await open(); await pick(a, "a"); a.draw();
t("attendance query: that employee and range, once", a.log.queries.length === 1 && a.log.queries[0].profile_id === "a" && a.log.queries[0].punch_type === "in" && a.log.queries[0].from === "2026-12-18", a.log.queries);
a.ctx.set("am", "am"); t("AM filter, match", rowsOf(a.draw()).length === 13); a.ctx.set("am", "none"); t("AM filter, no match", /No records match/.test(a.draw())); a.ctx.set("am", "all");
a.ctx.set("from", "2026-12-29"); a.draw(); await a.settle(); t("changing the dates re-reads attendance", a.log.queries.length === 2 && a.days().length === 2);
a.ctx.set("to", "2027-01-10"); a.draw(); await a.settle(); t("no future dates", a.days().length === 2);
a.ctx.set("from", "2026-12-31"); a.ctx.set("to", "2026-12-20"); a.draw(); await a.settle(); t("From after To: empty, no error", /No records match/.test(a.draw()));

a = await open({ error: "offline" }); await pick(a, "a"); h = a.draw();
t("attendance failed: says so, nobody shown Absent, no retry loop", /Could not load attendance - offline/.test(h) && rowsOf(h).length === 5 && a.log.queries.length === 1, a.log);
await pick(a, "all"); t("that error is not shown for All employees", !/Could not load/.test(a.draw()));
a = await open({ punched: Array.from({ length: 1000 }, () => ["idle", "2026-12-18"]).concat([["idle", "2026-12-28"]]) }); await pick(a, "idle");
t("more than 1000 punches are read", a.log.queries.length === 2 && at("idle", "2026-12-28")[0].st === "not_submitted", a.log.queries);
a = await open(); a.ctx.set("emp", "a"); a.draw(); a.ctx.set("emp", "idle"); a.draw(); await a.settle();
t("late answer for the previous employee is ignored", a.ctx.att().ready && /\|idle\|/.test(a.ctx.att().key) && !a.ctx.att().days.length);
a = await open({}, "2025-01-01"); await pick(a, "idle"); h = a.draw(); const total = a.days().length;
t("500 lines, then Show more", rowsOf(h).length === 500 && /Show more/.test(h), rowsOf(h).length);
a.ctx.showMoreTSD(); t("Show more adds lines", rowsOf(a.draw()).length === Math.min(1000, total));
console.log(`${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);
