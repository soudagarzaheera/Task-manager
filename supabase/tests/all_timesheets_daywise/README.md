# All timesheets, day by day - tests

`app_test.mjs` runs the app's own All timesheets code from index.html against a
stubbed client: submitted timesheets only for All employees, the day-wise view of
one employee (submitted, draft, attendance), filters, paging, no duplicate dates, and what is
shown while attendance is loading or has failed. No database change is involved.

    node supabase/tests/all_timesheets_daywise/app_test.mjs
