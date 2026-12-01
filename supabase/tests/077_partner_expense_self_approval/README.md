# 077 Partner expense self-approval

Runs 074 and then `077_partner_expense_self_approval.sql` (twice, re-runnable)
against an in-process Postgres (PGlite) on the 072/074 stand-in schema
(`../072_074_access_and_expenses/stub.sql`) plus an approval-history trigger
like 064's. Claims are created and submitted the way the app does it (draft,
lines, then status -> submitted, as the employee). Checks: Partner with one and
with several expenses -> claim and every line Approved, source "System –
Partner Self-Approval", one approval record; AM, Manager and Associate claims
stay Submitted for their approvers (line query / approve still works); nobody
can set the approval source or self-approve through the API; a deactivated
Partner is not self-approved; a Partner claim stuck before 077 is approved by
the migration.

    cd supabase/tests/077_partner_expense_self_approval
    npm install --no-save @electric-sql/pglite@0.2
    node run.mjs
