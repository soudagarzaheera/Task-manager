// [key, role, reports to, company] - shared by run.mjs and app_test.mjs
export const people = [
  ["P1", "partner", null, 1], ["M1", "manager", "P1", 1], ["M2", "manager", "P1", 1],
  ["AM1", "assistant_manager", "M1", 1], ["AM2", "assistant_manager", "M2", 1],
  ["AM3", "assistant_manager", "AM1", 1],                       // an AM reporting to another AM
  ["E1", "associate", "AM1", 1], ["E1B", "trainee", "SE1", 1], ["SE1", "senior_executive", "AM1", 1],
  ["E2", "associate", "AM2", 1], ["E3", "associate", "AM3", 1], ["EP", "associate", "P1", 1],
  ["AC", "accounts", "P1", 1], ["AMX", "assistant_manager", "P1", 2], ["EX", "associate", "AMX", 2]];
// whose claims each person may read (own claims included)
export const sees = {
  P1: people.map(p => p[0]).join(), M1: "M1,AM1,AM3,E1,E1B,SE1,E3", M2: "M2,AM2,E2",
  AM1: "AM1,AM3,E1,E1B,SE1", AM2: "AM2,E2", AM3: "AM3,E3", AMX: "AMX,EX",
  E1: "E1", E1B: "E1B", SE1: "SE1", E2: "E2", E3: "E3", EP: "EP", AC: "AC", EX: "EX" };
export const set = s => String(s).split(",").filter(Boolean).sort().join();
