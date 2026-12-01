-- ==============================================================================
-- 072: JOB CODE VISIBILITY BELOW ASSISTANT MANAGER FOLLOWS TASK ASSIGNMENT
-- ==============================================================================
-- Inspected first:
--   * auth_job_visible() (028) was true for every job of the caller's company,
--     for every rank, and jobs_select (028) also allowed auth_company_ok(), so
--     a Trainee could read every job code of their company.
--   * Tasks are already restricted (051): below Assistant Manager you read your
--     OWN tasks only (auth_task_visible). That is unchanged here - seeing a job
--     code never exposes other people's tasks.
--   * App: canLogTimeTo() already lets a below-AM employee book time only to an
--     overhead code, or a job with one of their tasks.
--
-- Rules after this migration
--   Assistant Manager, Manager, Partner (rank >= 60): unchanged (028 rules).
--   Everyone below (Senior Executive, Accounts, Senior Associate, Associate,
--   Trainee): a job code is visible when
--     * at least one task on it is assigned to them (live - follows every
--       assignment / reassignment / deletion), or
--     * it is an overhead code of their company (non-chargeable time, as
--       before), or
--     * it is on their OWN history - a timesheet entry or an expense line of
--       theirs - so existing records keep their job code after a task moves
--       to someone else. The Job codes page lists only the task-assigned ones.
--   No other job of the company is visible to them any more.
--
-- Realtime: a task reassigned away from someone (or deleted) is no longer
-- readable by them, so Realtime never tells their app. task_visibility_pings
-- holds one row per employee, touched by a trigger whenever one of their
-- tasks leaves them; the app listens to it (own row only) and re-reads tasks
-- and job codes.
--
-- Depends on 028, 051. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/072_job_visibility_by_task.sql
-- Tests: supabase/tests/072_074_access_and_expenses/
-- ==============================================================================

BEGIN;

-- ---- 1. visibility ----------------------------------------------------------------
CREATE INDEX IF NOT EXISTS idx_tasks_job_assigned_to ON tasks (job_id, assigned_to);

CREATE OR REPLACE FUNCTION auth_job_visible(p_job UUID)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM jobs j
    WHERE j.id = p_job AND j.organization_id = auth_org_id()
      AND CASE WHEN COALESCE(auth_rank(), 0) >= 60 THEN (
        -- Assistant Manager and above: 028 rules, unchanged
        auth_all_companies()
        OR j.company_id = auth_company_id()
        OR j.opened_by = auth_profile_id()
        OR EXISTS (SELECT 1 FROM tasks t WHERE t.job_id = j.id AND t.assigned_to = auth_profile_id())
        OR EXISTS (SELECT 1 FROM timesheet_entries te WHERE te.job_id = j.id AND te.profile_id = auth_profile_id())
        OR EXISTS (SELECT 1 FROM job_assignments a WHERE a.job_id = j.id AND a.profile_id = auth_profile_id())
        OR EXISTS (SELECT 1 FROM tasks t JOIN profiles r ON r.id = t.assigned_to
                   WHERE t.job_id = j.id AND r.reports_to = auth_profile_id())
        OR EXISTS (SELECT 1 FROM timesheet_entries te JOIN profiles r ON r.id = te.profile_id
                   WHERE te.job_id = j.id AND r.reports_to = auth_profile_id())
      ) ELSE (
        -- below Assistant Manager: task-based (072)
        EXISTS (SELECT 1 FROM tasks t WHERE t.job_id = j.id AND t.assigned_to = auth_profile_id())
        OR (j.is_overhead AND j.company_id = auth_company_id())
        OR EXISTS (SELECT 1 FROM timesheet_entries te WHERE te.job_id = j.id AND te.profile_id = auth_profile_id())
        OR EXISTS (SELECT 1 FROM expense_claim_lines l JOIN expense_claims c ON c.id = l.claim_id
                   WHERE l.job_id = j.id AND c.profile_id = auth_profile_id())
      ) END
  );
$$;
REVOKE ALL ON FUNCTION auth_job_visible(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION auth_job_visible(uuid) TO authenticated;

-- jobs_select (028) let anyone read every job of their company; that shortcut
-- now applies from Assistant Manager up only.
DROP POLICY IF EXISTS jobs_select ON jobs;
CREATE POLICY jobs_select ON jobs FOR SELECT TO authenticated
  USING (organization_id = auth_org_id()
         AND ((auth_rank() >= 60 AND (auth_company_ok(company_id) OR opened_by = auth_profile_id()))
              OR auth_job_visible(id)));

-- ---- 2. realtime signal when a task leaves someone -----------------------------------
CREATE TABLE IF NOT EXISTS task_visibility_pings (
  profile_id      UUID PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE,
  organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  changed_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE task_visibility_pings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON task_visibility_pings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON task_visibility_pings TO authenticated;
DROP POLICY IF EXISTS task_visibility_pings_select ON task_visibility_pings;
CREATE POLICY task_visibility_pings_select ON task_visibility_pings FOR SELECT TO authenticated
  USING (organization_id = auth_org_id() AND profile_id = auth_profile_id());

CREATE OR REPLACE FUNCTION ping_task_visibility()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.assigned_to IS NOT NULL
     AND (TG_OP = 'DELETE' OR NEW.assigned_to IS DISTINCT FROM OLD.assigned_to OR NEW.job_id IS DISTINCT FROM OLD.job_id) THEN
    INSERT INTO task_visibility_pings (profile_id, organization_id, changed_at)
    SELECT p.id, p.organization_id, now() FROM profiles p WHERE p.id = OLD.assigned_to
    ON CONFLICT (profile_id) DO UPDATE SET changed_at = now();
  END IF;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION ping_task_visibility() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_tasks_visibility_ping ON tasks;
CREATE TRIGGER trg_tasks_visibility_ping AFTER UPDATE OR DELETE ON tasks
  FOR EACH ROW EXECUTE FUNCTION ping_task_visibility();

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime')
     AND NOT EXISTS (SELECT 1 FROM pg_publication_tables
                      WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'task_visibility_pings') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.task_visibility_pings;
  END IF;
END $$;

COMMIT;
