# 076 designated billing employee - closure e-mails, history, access

Runs 068, 071, 073 and then `076_closure_billing_employee_notifications.sql`
(twice, to prove it is re-runnable) against an in-process Postgres (PGlite) on
the 068 stand-in schema (`../068_job_closure/stub.sql`) with an e-mail queue that
behaves like `notif_enqueue()` (unique dedupe key, the person who acted is left
out). Checks: per job code designee; the submission e-mail goes to that job
code's billing employee only and carries every required field; who can see
requests and history; billing status limited to the job code's billing
employee; Partner remarks / additional information / answers; approval and
rejection e-mails; resubmission after rejection; no duplicate e-mails; designee
changes and deactivation; history backfill for earlier requests without
e-mails. Nothing touches the real Supabase project.

    cd supabase/tests/076_closure_billing_employee
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs
