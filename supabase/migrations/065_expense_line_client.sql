-- ==============================================================================
-- 065: EXPENSE LINES ARE ATTRIBUTED TO A CLIENT (JOB CODE OPTIONAL)
-- ==============================================================================
-- Until now every expense_claim_lines row needed a job code (job_id NOT NULL).
-- The Add expense form now asks for the CLIENT instead.
--
--   * client_id UUID -> clients(id) ON DELETE RESTRICT (new)
--   * job_id becomes optional; existing lines keep their job code
--   * every line needs a client or a job code (CHECK)
--   * existing lines are backfilled with their job's client, so nothing is lost
--
-- RLS is unchanged: lines are still written only by the claim owner while the
-- claim is a draft (036 / 062). Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/065_expense_line_client.sql
-- ==============================================================================

BEGIN;

ALTER TABLE expense_claim_lines
  ADD COLUMN IF NOT EXISTS client_id UUID REFERENCES clients(id) ON DELETE RESTRICT;

ALTER TABLE expense_claim_lines ALTER COLUMN job_id DROP NOT NULL;

UPDATE expense_claim_lines l
   SET client_id = j.client_id
  FROM jobs j
 WHERE l.job_id = j.id AND l.client_id IS NULL AND j.client_id IS NOT NULL;

ALTER TABLE expense_claim_lines DROP CONSTRAINT IF EXISTS chk_claim_lines_client_or_job;
ALTER TABLE expense_claim_lines ADD CONSTRAINT chk_claim_lines_client_or_job
  CHECK (client_id IS NOT NULL OR job_id IS NOT NULL);

CREATE INDEX IF NOT EXISTS idx_claim_lines_client ON expense_claim_lines (client_id);

COMMIT;
