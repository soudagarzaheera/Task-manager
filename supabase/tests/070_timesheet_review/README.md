# 070 timesheet line-item / entire-timesheet review - tests

`ts_run.mjs` applies migration 070 to an in-process Postgres (PGlite) on a stand-in of the
tables it builds on (`ts_stub.sql`), attaches the existing triggers (`ts_triggers.sql`) and runs
the review scenarios as each role. `parity.mjs` checks the app's overall-status function
against `timesheet_week_status()` for every combination.

`gen070.py` + `tpl070.sql` regenerate the migration: functions that already existed
(guard, date lock, query rounds, approval history, e-mail) are copied from their latest
migration and patched with asserted replacements.

    cd supabase/tests/070_timesheet_review
    npm install --no-save @electric-sql/pglite@0.2
    node ts_run.mjs ../../migrations/070_timesheet_line_item_review.sql ../../migrations/057_timesheet_day_queries.sql
    node parity.mjs ../../../index.html ../../migrations/070_timesheet_line_item_review.sql
