-- ==============================================================================
-- 060: TASK FIELDS FOR EXCEL IMPORT (start date, priority, description,
--      import key)
-- ==============================================================================
-- Bulk task import (Work → Import tasks) needs fields the tasks table did not
-- have. All are new, nullable columns - existing tasks keep NULL and are not
-- changed in any way; the manual "Add a task" form is unchanged.
--
--   start_date   DATE  - when work on the task starts (optional).
--   priority     TEXT  - 'low' | 'medium' | 'high' (optional).
--   description  TEXT  - longer notes about the task (optional, <= 2000).
--   import_key   TEXT  - set only on imported rows: organization + job +
--                        assignee + due date + title. UNIQUE per
--                        organization, so importing the same file (or the
--                        same row) twice can never create the task twice:
--                        the second insert is skipped (ON CONFLICT DO
--                        NOTHING) and reported as a duplicate. NULL on every
--                        manually created task, and NULLs never clash.
--
-- No policy, trigger or relationship changes. Imported tasks are plain
-- INSERTs by the signed-in user, so everything that already guards task
-- creation still applies unchanged:
--   tasks_insert (051)                  - rank >= 60 on a job they can see
--   trg_tasks_assignment_rank (030)     - Assistant Manager and above only
--   trg_tasks_closed_job (025)          - no tasks on a closed job
--   trg_00_tasks_stamp_assigned_by (051)- assigned_by = the importer
--   trg_notif_task_assigned (026)       - the usual assignment email
-- Re-runnable. Apply with: supabase db query --linked -f <this file>
-- ==============================================================================

ALTER TABLE tasks ADD COLUMN IF NOT EXISTS start_date  DATE;
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS priority    TEXT;
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS description TEXT;
ALTER TABLE tasks ADD COLUMN IF NOT EXISTS import_key  TEXT;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_tasks_priority') THEN
    ALTER TABLE tasks ADD CONSTRAINT chk_tasks_priority
      CHECK (priority IS NULL OR priority IN ('low', 'medium', 'high'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_tasks_description_len') THEN
    ALTER TABLE tasks ADD CONSTRAINT chk_tasks_description_len
      CHECK (description IS NULL OR char_length(description) <= 2000);
  END IF;
END $$;

-- A full (not partial) unique index so PostgREST can use it as the
-- ON CONFLICT target; rows with import_key NULL never conflict.
CREATE UNIQUE INDEX IF NOT EXISTS uq_tasks_org_import_key ON tasks (organization_id, import_key);

COMMENT ON COLUMN tasks.start_date  IS 'Optional start date (060). Set by the Excel task import.';
COMMENT ON COLUMN tasks.priority    IS 'Optional priority: low / medium / high (060).';
COMMENT ON COLUMN tasks.description IS 'Optional task description, up to 2000 characters (060).';
COMMENT ON COLUMN tasks.import_key  IS 'Imported tasks only: org/job/assignee/due/title key that stops the same row being imported twice (060).';
