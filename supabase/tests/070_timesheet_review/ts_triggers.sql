-- The triggers the real database already has (036 / 055 / 056 / 057 / 026);
-- 070 only replaces the functions behind them.
CREATE TRIGGER trg_guard_timesheet_entry BEFORE INSERT OR UPDATE ON timesheet_entries
  FOR EACH ROW EXECUTE FUNCTION guard_timesheet_entry();
CREATE TRIGGER trg_timesheet_date_locked BEFORE INSERT OR UPDATE OF entry_date, week_start_date, day_index, profile_id ON timesheet_entries
  FOR EACH ROW EXECUTE FUNCTION guard_timesheet_date_locked();
CREATE TRIGGER trg_approval_events_timesheets AFTER UPDATE ON timesheet_entries
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION approval_events_timesheets();
CREATE TRIGGER trg_timesheet_day_query_rounds AFTER UPDATE ON timesheet_entries
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION timesheet_day_query_rounds();
CREATE TRIGGER trg_notif_timesheets_update AFTER UPDATE ON timesheet_entries
  REFERENCING OLD TABLE AS old_rows NEW TABLE AS new_rows FOR EACH STATEMENT EXECUTE FUNCTION notif_timesheets_changed();
