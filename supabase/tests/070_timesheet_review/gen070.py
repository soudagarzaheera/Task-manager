"""Builds supabase/migrations/070_timesheet_line_item_review.sql.
Functions that already exist are copied from their latest migration and patched
with exact, asserted replacements, so untouched logic stays identical."""
import re, sys
ROOT = sys.argv[1]
M = ROOT + "/supabase/migrations/"
def rd(f): return open(M + f, encoding="utf-8").read()

def fn(src, name):
    a = src.index("CREATE OR REPLACE FUNCTION " + name + "(")
    b = src.index("$$;", a) + 3
    return src[a:b]

def patch(text, pairs):
    for old, new in pairs:
        assert text.count(old) == 1, (old[:90], text.count(old))
        text = text.replace(old, new)
    return text

s057, s055, s026 = rd("057_timesheet_day_queries.sql"), rd("055_timesheet_date_lock.sql"), rd("026_email_notifications.sql")

# ---- guard (057) -----------------------------------------------------------------
guard = patch(fn(s057, "guard_timesheet_entry"), [
  ("""    IF OLD.status NOT IN ('draft', 'queried') THEN
      RAISE EXCEPTION 'Submitted or approved time entries can no longer be changed.' USING ERRCODE = '42501';""",
   """    IF OLD.status NOT IN ('draft', 'queried', 'rejected') THEN
      RAISE EXCEPTION 'Submitted or approved time entries can no longer be changed.' USING ERRCODE = '42501';"""),
  ("""      RETURN NEW;                                   -- editing a draft / queried entry""",
   """      RETURN NEW;                                   -- editing a draft / queried / rejected entry"""),
  ("""      IF NEW.status = 'pending' AND OLD.status = 'queried' THEN
        RETURN NEW;                                 -- resubmitting a queried date (the query text stays on record)""",
   """      IF NEW.status = 'pending' AND OLD.status IN ('queried', 'rejected') THEN
        RETURN NEW;                                 -- resubmitting a queried / rejected entry (the reason stays on record)"""),
  # 070: approvers approve only PENDING entries. A queried or rejected entry is
  # never approved directly (resolve the query - timesheet_resolve_and_approve_day
  # - or wait for the resubmission). The date-level open-query block is replaced
  # by this line-level rule, so other entries of that date can still be decided.
  ("""  IF NEW.status = 'approved' AND NEW.decided_by = v_me
     AND (OLD.status = 'pending' OR OLD.status = 'queried') THEN
    IF v_open THEN
      RAISE EXCEPTION 'This day has an open query. Wait for the employee to resubmit it, or resolve the query first.'
        USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.status = 'pending' AND NEW.status = 'queried' AND NEW.decided_by = v_me
     AND btrim(COALESCE(NEW.query_reason, '')) <> '' THEN RETURN NEW; END IF;
  IF OLD.status IN ('pending', 'approved', 'queried') AND NEW.status = 'pending' AND NEW.decided_by IS NULL THEN""",
   """  IF NEW.status = 'approved' AND NEW.decided_by = v_me AND OLD.status = 'pending' THEN
    RETURN NEW;
  END IF;
  IF NEW.status = 'approved' AND OLD.status IN ('queried', 'rejected') THEN
    RAISE EXCEPTION 'A % entry cannot be approved directly. Wait for the employee to resubmit it, or resolve the query first.',
      OLD.status USING ERRCODE = '42501';
  END IF;
  IF OLD.status = 'pending' AND NEW.status IN ('queried', 'rejected') AND NEW.decided_by = v_me
     AND btrim(COALESCE(NEW.query_reason, '')) <> '' THEN RETURN NEW; END IF;
  IF OLD.status IN ('pending', 'approved', 'queried', 'rejected') AND NEW.status = 'pending' AND NEW.decided_by IS NULL THEN"""),
  ("""  v_open BOOLEAN;
""", ""),
  ("""  v_open := timesheet_day_query_open(OLD.organization_id, OLD.profile_id,
                                     COALESCE(OLD.entry_date, OLD.week_start_date + OLD.day_index));
""", ""),
])
# the stamp columns are system-written: excluded from "content" like the decision columns
guard = patch(guard, [
  ("""  v_content := (to_jsonb(NEW) - 'status' - 'query_reason' - 'decided_by' - 'decided_at' - 'updated_at')
               IS DISTINCT FROM
               (to_jsonb(OLD) - 'status' - 'query_reason' - 'decided_by' - 'decided_at' - 'updated_at');""",
   """  v_content := (to_jsonb(NEW) - 'status' - 'query_reason' - 'decided_by' - 'decided_at' - 'updated_at'
                 - 'submitted_at' - 'resubmitted_at')
               IS DISTINCT FROM
               (to_jsonb(OLD) - 'status' - 'query_reason' - 'decided_by' - 'decided_at' - 'updated_at'
                 - 'submitted_at' - 'resubmitted_at');"""),
])

# ---- date lock (055): a rejected entry opens its date again, like a queried one ----
datelock = patch(fn(s055, "guard_timesheet_date_locked"), [
  ("""         AND t.status = 'queried') THEN""", """         AND t.status IN ('queried', 'rejected')) THEN"""),
])

# ---- approval history (057) -----------------------------------------------------
events057 = patch(fn(s057, "approval_events_timesheets"), [
  ("""      WHEN 'queried'  THEN 'rejected'
""", """      WHEN 'queried'  THEN 'rejected'
      WHEN 'rejected' THEN 'rejected'
"""),
  ("""      CASE WHEN r.to_status = 'queried' THEN r.query_reason END,""",
   """      CASE WHEN r.to_status IN ('queried', 'rejected') THEN r.query_reason END,"""),
])

# ---- query rounds (057): line-level aware ------------------------------------------
rounds = patch(fn(s057, "timesheet_day_query_rounds"), [
  # resubmitted only once no entry of the date is still queried
  ("""    ELSIF r.to_status = 'pending' AND r.from_queried AND COALESCE(v_actor, r.profile_id) = r.profile_id THEN
      -- the employee resubmits the queried date
      UPDATE timesheet_day_queries""",
   """    ELSIF r.to_status = 'pending' AND r.from_queried AND COALESCE(v_actor, r.profile_id) = r.profile_id THEN
      -- the employee resubmits the queried date (070: once no entry of it is still queried)
      CONTINUE WHEN EXISTS (SELECT 1 FROM timesheet_entries t
                             WHERE t.organization_id = r.organization_id AND t.profile_id = r.profile_id
                               AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = r.work_date
                               AND t.status = 'queried');
      UPDATE timesheet_day_queries"""),
  # approved closes a resubmitted round only once nothing of the date waits; rejected closes it too
  ("""    ELSIF r.to_status = 'approved' THEN
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 'approved', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status = 'resubmitted';
    END IF;""",
   """    ELSIF r.to_status = 'approved' THEN
      CONTINUE WHEN EXISTS (SELECT 1 FROM timesheet_entries t
                             WHERE t.organization_id = r.organization_id AND t.profile_id = r.profile_id
                               AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = r.work_date
                               AND t.status IN ('pending', 'queried'));
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 'approved', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status = 'resubmitted';

    ELSIF r.to_status = 'rejected' THEN
      -- 070: a rejection ends the conversation on the date once nothing of it is still queried
      CONTINUE WHEN EXISTS (SELECT 1 FROM timesheet_entries t
                             WHERE t.organization_id = r.organization_id AND t.profile_id = r.profile_id
                               AND COALESCE(t.entry_date, t.week_start_date + t.day_index) = r.work_date
                               AND t.status = 'queried');
      UPDATE timesheet_day_queries SET status = 'closed', resolution = 'rejected', resolved_by = v_by, resolved_at = now()
       WHERE organization_id = r.organization_id AND profile_id = r.profile_id AND work_date = r.work_date
         AND status <> 'closed';
    END IF;"""),
])

# ---- e-mail (026) ---------------------------------------------------------------
notif = patch(fn(s026, "notif_timesheets_changed"), [
  ("""    WHERE o.status IN ('draft', 'queried') AND n.status = 'pending'""",
   """    WHERE o.status IN ('draft', 'queried', 'rejected') AND n.status = 'pending'"""),
  ("""    WHERE o.status = 'pending' AND n.status IN ('approved', 'queried')""",
   """    WHERE o.status = 'pending' AND n.status IN ('approved', 'queried', 'rejected')"""),
  ("""          'rejection_reason', r.query_reason
        ),""",
   """          'rejection_reason', r.query_reason,
          'decision', r.status
        ),"""),
])

body = open(sys.argv[2], encoding="utf-8").read()
for k, v in {"GUARD": guard, "DATELOCK": datelock, "EVENTS057": events057, "ROUNDS": rounds, "NOTIF": notif}.items():
    tag = "-- @@" + k + "@@"
    assert body.count(tag) == 1, tag
    body = body.replace(tag, v)
open(M + "070_timesheet_line_item_review.sql", "w", encoding="utf-8", newline="\n").write(body)
print("written", len(body.splitlines()), "lines")
