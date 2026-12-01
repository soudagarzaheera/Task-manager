-- ==============================================================================
-- 063: LIVE UPDATES FOR EVERY MODULE (Supabase Realtime)
-- ==============================================================================
-- Builds on 046 (holidays were the first table in the publication). The app
-- (index.html, LIVE SYNC) now keeps one postgres_changes channel per table and
-- re-reads only that table's data when anyone inserts, updates or deletes a
-- row - no restart, no navigating away.
--
--   * Adds the tables below to the supabase_realtime publication.
--   * Security: Realtime applies each table's SELECT policy (RLS) to every
--     subscriber, so an INSERT/UPDATE event only reaches people who may read
--     that row - the same organization / company / role / hierarchy rules as
--     the REST reads. DELETE events carry only the primary key. The app uses
--     events purely as a "re-read" signal; it never shows their payload.
--   * A table WITHOUT row level security enabled is NOT added (a NOTICE says
--     which): without RLS, Realtime would send its rows to every subscriber of
--     every organization. Enable RLS on it first, then re-run this file. The
--     app keeps such a table current without Realtime (after edits and when
--     the window regains focus).
--   * Tables not created yet (an earlier migration not applied) are skipped.
--   * REPLICA IDENTITY is left at DEFAULT (primary key) - the app needs only
--     the id of a deleted row.
--
-- No schema or data changes, no policy changes. Safe to re-run.
-- To undo for one table:  ALTER PUBLICATION supabase_realtime DROP TABLE public.<name>;
-- ==============================================================================

DO $$
DECLARE
  t TEXT;
  rls BOOLEAN;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    RAISE NOTICE 'supabase_realtime publication not found - nothing to do (not a Supabase database?)';
    RETURN;
  END IF;

  FOREACH t IN ARRAY ARRAY[
    -- people & organization
    'organizations', 'companies', 'profiles', 'designations',
    -- salary
    'employee_salary_history', 'employee_payslip_components',
    -- clients, sites, jobs, tasks
    'clients', 'locations', 'job_services', 'jobs', 'job_schedules', 'tasks', 'budget_requests',
    -- timesheets & approvals
    'timesheet_entries', 'nil_timesheets', 'timesheet_half_days', 'timesheet_day_queries',
    -- attendance
    'attendance_punches', 'attendance_overrides', 'earned_leave_transactions',
    -- leave
    'leaves', 'leave_types', 'employee_leave_balances', 'balanced_leave_balances', 'balanced_leave_transactions',
    -- expenses
    'expense_claims', 'expense_claim_lines',
    -- calendars
    'holidays', 'statutory_compliances', 'statutory_dates', 'statutory_categories', 'personal_events'
  ]
  LOOP
    SELECT c.relrowsecurity INTO rls
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname = 'public' AND c.relname = t AND c.relkind = 'r';

    IF NOT FOUND THEN
      RAISE NOTICE 'skipped %: table does not exist yet', t;
    ELSIF NOT rls THEN
      RAISE NOTICE 'skipped %: row level security is not enabled - enable it, then re-run 063', t;
    ELSIF EXISTS (SELECT 1 FROM pg_publication_tables
                   WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
      NULL;   -- already published (e.g. holidays, 046)
    ELSE
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END;
$$;

-- Check what is live:
--   SELECT tablename FROM pg_publication_tables WHERE pubname = 'supabase_realtime' ORDER BY 1;
