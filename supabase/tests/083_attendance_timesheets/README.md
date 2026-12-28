# 083 attendance-based timesheets - tests

`run.mjs` applies 070 and then 083 (twice, re-runnable) to an in-process Postgres
(PGlite) on the 070 stand-in schema, with the real `attendance_day_type()` (050)
and day minimum (045), and submits time as the employee does.
`app_test.mjs` runs the app's own `quickAdd()` / `submitSheet()` from index.html
against a stubbed client.

    cd supabase/tests/083_attendance_timesheets
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs
    node app_test.mjs
