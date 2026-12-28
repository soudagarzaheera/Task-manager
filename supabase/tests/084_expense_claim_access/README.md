# 084 expense claim access - tests

`run.mjs` builds the 072/074 stand-in schema in an in-process Postgres (PGlite),
installs the real helpers and policies of 028, 030, 056, 064 and 074, shows the leak, then
applies `084_expense_claim_access.sql` (twice, re-runnable) and reads and writes
as each signed-in user, as a direct API request would: two AMs, a Manager, a
second Manager, nested AMs, Partner, accounts, employees, another company and
another organization; every claim status; lines, receipts, history and RPCs.
`app_test.mjs` checks that the app's own rule gives the same answers.

    cd supabase/tests/084_expense_claim_access
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs
    node app_test.mjs
