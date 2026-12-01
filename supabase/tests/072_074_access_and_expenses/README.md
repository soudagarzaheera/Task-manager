# 072 / 073 / 074 - job visibility, billing designee, expense line review

Runs the three migrations (twice each, to prove they are re-runnable) against an
in-process Postgres (PGlite) on a minimal stand-in schema (`stub.sql`), then
checks each role (Partner, Manager, Assistant Manager, Senior Executive,
Accounts, Senior Associate, Associate, Trainee) by switching to the
`authenticated` role with a simulated `auth.uid()`. Nothing touches the real
Supabase project.

    cd supabase/tests/072_074_access_and_expenses
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs
