# 075 due-date reminders - D-1, D-Day, D+1 only

Runs `supabase/migrations/075_due_reminders_three_stages.sql` (twice, to prove it
is re-runnable) against an in-process Postgres (PGlite) on a minimal stand-in
schema, then drives `enqueue_scheduled_notifications()` day by day, several
runs per day, and checks: one reminder each on D-1, D and D+1; nothing on D-2
or earlier, or D+2 or later; no duplicates; completed tasks and closed job codes
skipped; a changed due date cancels the old date's queued reminders and gets its
own three; old-rule reminders already in the queue are skipped. Nothing touches
the real Supabase project.

    cd supabase/tests/075_due_reminders
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs
