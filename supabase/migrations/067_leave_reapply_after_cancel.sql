-- ==============================================================================
-- 067: RE-APPLY FOR LEAVE ON A DATE WHOSE EARLIER REQUEST WAS CANCELLED / REJECTED
-- ==============================================================================
-- The bug: 001 created
--     CONSTRAINT uq_profile_leave_date UNIQUE (profile_id, leave_date)
-- on leaves. It counts EVERY row, whatever its status. leaves keeps one row per
-- day and a cancelled or rejected request is never deleted (history / audit), so
-- that old row kept the date "occupied" and any new request for it failed with
-- a duplicate-key error ("You already have a leave request covering ...").
--
-- Inspected, and NOT the cause (all already ignore cancelled / rejected rows):
--   * index.html submitLeaveForm() pre-check - skips cancelled / rejected;
--   * attendance_base_status, attendance overrides, Balanced Leave accrual /
--     guard (050), timesheet minimum hours (045) - filter status = 'approved'
--     or 'pending';
--   * balances - "used" counts approved rows, "pending" counts pending rows
--     (index.html leaveBalanceFor); Balanced Leave is a ledger kept equal to
--     what each row should cost (bl_sync_leave, 050): approved -> cancelled
--     posts exactly one 'leave_restore', and running it again posts nothing,
--     so a balance can never be restored twice.
--
-- The fix: the same rule, limited to ACTIVE requests. At most one pending or
-- approved leave row per employee per date (a second pending / approved request
-- for that date is still refused, as before); cancelled and rejected rows no
-- longer count and stay in the history. No row is changed or deleted.
--
-- Scenarios this allows / keeps refusing:
--   apply 5 Dec -> cancel -> apply 5 Dec                 allowed
--   apply -> AM approves -> cancel -> apply same date    allowed (balance restored once)
--   apply -> rejected -> apply same date                 allowed
--   apply (still pending) -> apply same date again       refused (unique index)
--
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/067_leave_reapply_after_cancel.sql
-- ==============================================================================

BEGIN;

ALTER TABLE leaves DROP CONSTRAINT IF EXISTS uq_profile_leave_date;

CREATE UNIQUE INDEX IF NOT EXISTS uq_leaves_active_profile_date
  ON leaves (profile_id, leave_date)
  WHERE status IN ('pending', 'approved');

-- Plain lookup index (001 already has one of this name; kept if present).
CREATE INDEX IF NOT EXISTS idx_leaves_profile_date ON leaves (profile_id, leave_date);

COMMIT;
