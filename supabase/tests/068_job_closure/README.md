# 068 job code closure - role & permission tests

Runs `supabase/migrations/068_job_closure_approval.sql` against an in-process
Postgres (PGlite) on a minimal stand-in schema (`stub.sql`), then checks every
role scenario (designated AM, other AMs, Managers, Partners, employees) by
switching to the `authenticated` role with a simulated `auth.uid()`.
Nothing touches the real Supabase project.

    cd supabase/tests/068_job_closure
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs ../../migrations/068_job_closure_approval.sql
