# 069 Half Day attendance override - tests

`ovr_run.mjs`: runs migration 069 (on the 050 tables, with stubs for their dependencies) in an
in-process Postgres (PGlite) and checks the override write path. `calc_test.mjs`: runs the
real attendance / salary functions from index.html against stub data.

    cd supabase/tests/069_half_day_override
    npm install --no-save @electric-sql/pglite@0.2
    node ovr_run.mjs ../../migrations/069_attendance_half_day_override.sql ../../migrations/050_attendance_overrides.sql
    node calc_test.mjs ../../../index.html
