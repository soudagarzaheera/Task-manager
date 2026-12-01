-- ==============================================================================
-- 075: DUE-DATE REMINDERS - D-1, D-DAY AND D+1 ONLY
-- ==============================================================================
-- Inspected first:
--   * enqueue_scheduled_notifications() (026, last replaced in 042) runs from
--     pg_cron 'notifications-scheduled' every 15 minutes; after the
--     organization's reminder_time (local, notification_settings.timezone) it
--     queued, for every open task on an open job code:
--       task_due_soon   once, when the due date entered the due_soon_days
--                       window (default 2 -> it arrived at D-2, not D-1);
--       task_due_today  once, on the due date;
--       task_overdue    every overdue_repeat_days (default 3, 1 = daily) for up
--                       to overdue_max_reminders (default 10) - the repeated
--                       emails after the due date.
--   * email_notifications.dedupe_key is UNIQUE and notif_enqueue() inserts
--     ON CONFLICT DO NOTHING, so a key is queued at most once ever.
--   * The send-notifications Edge Function sends rows that are 'pending' /
--     'retry' (claim_email_notifications); 'skipped' rows are never sent.
--
-- Changes:
--   1. enqueue_scheduled_notifications(): task reminders go out on exactly
--      three days - D-1 (task_due_soon), D (task_due_today), D+1 (task_overdue,
--      once) - and never on D-2 or earlier, or D+2 or later. Templates,
--      recipients (assignee; overdue CCs the supervisor, assigner and
--      Responsible Partner), TTLs and the partner daily summary are unchanged.
--      due_soon_days still sets the daily summary's "due" window;
--      overdue_repeat_days / overdue_max_reminders are no longer used.
--   2. Duplicate-proof: the dedupe key is task + assignee + due date + stage,
--      so the cron running many times a day (or catching up) queues nothing
--      twice. The D+1 key equals the pre-075 first overdue key, so a reminder
--      already sent before this migration is not repeated.
--   3. Due date changed: reminders for the old due date still waiting in the
--      queue are marked 'skipped' (trg_tasks_due_date_reminders), and the new
--      due date gets its own D-1 / D / D+1 schedule.
--
-- No task, job code, status, due date or end date is changed.
-- Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/075_due_reminders_three_stages.sql
-- Tests: supabase/tests/075_due_reminders/
-- ==============================================================================

BEGIN;

-- ---- 1. three reminder stages (042 body; only the task reminder block changed) -----------
CREATE OR REPLACE FUNCTION public.enqueue_scheduled_notifications(p_now timestamp with time zone DEFAULT now(), p_org uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  o RECORD;
  t RECORD;
  p RECORD;
  v_local TIMESTAMP;
  v_today DATE;
  v_days INT;
  v_bucket INT;
  v_data JSONB;
  n_soon INT := 0;
  n_today INT := 0;
  n_overdue INT := 0;
  n_summary INT := 0;
BEGIN
  FOR o IN
    SELECT org.id,
           COALESCE(s.is_enabled, true) AS enabled,
           COALESCE(s.timezone, 'Asia/Kolkata') AS tz,
           COALESCE(s.reminder_time, '09:00'::time) AS reminder_time,
           COALESCE(s.daily_summary_time, '19:00'::time) AS summary_time,
           COALESCE(s.due_soon_days, 2) AS soon_days,
           COALESCE(s.overdue_repeat_days, 3) AS repeat_days,
           COALESCE(s.overdue_max_reminders, 10) AS max_reminders
    FROM organizations org
    LEFT JOIN notification_settings s ON s.organization_id = org.id
    WHERE p_org IS NULL OR org.id = p_org
  LOOP
    CONTINUE WHEN NOT o.enabled;
    v_local := p_now AT TIME ZONE o.tz;
    v_today := v_local::date;

    -- task reminders (075) -------------------------------------------------
    -- Exactly three emails per task and due date, each at most once:
    --   D-1  task_due_soon   (the day before the due date)
    --   D    task_due_today  (the due date)
    --   D+1  task_overdue    (the day after - the only overdue reminder)
    -- Nothing earlier than D-1 and nothing after D+1. "Today" is the
    -- organization's local date (notification_settings.timezone). The dedupe
    -- key holds the task, assignee, due date and stage, so repeated cron runs
    -- never queue a second copy, and a new due date starts a fresh schedule.
    IF v_local::time >= o.reminder_time THEN
      FOR t IN
        SELECT tk.id, tk.organization_id, tk.title, tk.status, tk.due_date, tk.estimated_hours,
               tk.assigned_to, tk.assigned_by, a.reports_to, a.full_name AS assignee_name,
               j.id AS job_id, j.job_code, j.title AS job_title, c.name AS client_name,
               j.responsible_partner_id
        FROM tasks tk
        JOIN jobs j ON j.organization_id = tk.organization_id AND j.id = tk.job_id AND j.status <> 'closed'
        JOIN profiles a ON a.organization_id = tk.organization_id AND a.id = tk.assigned_to AND a.is_active
        LEFT JOIN clients c ON c.organization_id = tk.organization_id AND c.id = j.client_id
        WHERE tk.organization_id = o.id
          AND tk.status <> 'completed'
          AND tk.due_date BETWEEN v_today - 1 AND v_today + 1
      LOOP
        BEGIN
          v_data := jsonb_build_object(
            'task_id', t.id, 'task_title', t.title, 'task_status', t.status,
            'job_id', t.job_id, 'job_code', t.job_code, 'job_title', t.job_title,
            'client_name', t.client_name, 'employee_id', t.assigned_to,
            'employee_name', t.assignee_name, 'due_date', t.due_date,
            'estimated_hours', t.estimated_hours, 'today', v_today
          );
          IF t.due_date = v_today + 1 THEN
            PERFORM notif_enqueue(
              o.id, t.assigned_to, 'task_due_soon', 'tasks', t.id,
              format('task_due_soon:%s:%s:%s', t.id, t.assigned_to, t.due_date),
              ARRAY[t.assigned_to], '{}'::uuid[],
              v_data || jsonb_build_object('days_until_due', 1),
              NULL, interval '20 hours'
            );
            n_soon := n_soon + 1;
          ELSIF t.due_date = v_today THEN
            PERFORM notif_enqueue(
              o.id, t.assigned_to, 'task_due_today', 'tasks', t.id,
              format('task_due_today:%s:%s:%s', t.id, t.assigned_to, t.due_date),
              ARRAY[t.assigned_to], '{}'::uuid[],
              v_data, NULL, interval '14 hours'
            );
            n_today := n_today + 1;
          ELSE
            -- D+1. Same key as the first overdue reminder before 075 (bucket 0),
            -- so one already sent is never repeated.
            PERFORM notif_enqueue(
              o.id, t.assigned_to, 'task_overdue', 'tasks', t.id,
              format('task_overdue:%s:%s:%s:%s', t.id, t.assigned_to, t.due_date, 0),
              ARRAY[t.assigned_to],
              ARRAY[t.reports_to, t.assigned_by, t.responsible_partner_id],
              v_data || jsonb_build_object('days_overdue', 1, 'reminder_number', 1,
                                           'responsible_partner_name', notif_name(t.responsible_partner_id)),
              NULL, interval '20 hours'
            );
            n_overdue := n_overdue + 1;
          END IF;
        EXCEPTION WHEN OTHERS THEN
          RAISE WARNING 'scheduled task reminder not queued for task %: %', t.id, SQLERRM;
        END;
      END LOOP;
    END IF;

    -- partner daily summary -----------------------------------------------
    -- Scope per partner (same responsibility rules as partner_task_assignments):
    -- tasks of their own company's people, their direct reports, tasks they
    -- assigned or hold, and tasks on jobs they opened. Other companies' tasks
    -- only appear through one of those explicit relationships. Jobs the partner
    -- is the Responsible Partner of are always in scope (042).
    IF v_local::time >= o.summary_time THEN
      FOR p IN
        SELECT pr.id, pr.company_id FROM profiles pr
        WHERE pr.organization_id = o.id AND pr.role = 'partner' AND pr.is_active
      LOOP
        BEGIN
          WITH scope AS (
            SELECT tk.id, tk.title, tk.status, tk.due_date, tk.completed_at,
                   j.job_code, j.status AS job_status, a.full_name AS assignee_name
            FROM tasks tk
            JOIN jobs j ON j.organization_id = tk.organization_id AND j.id = tk.job_id
            LEFT JOIN profiles a ON a.organization_id = tk.organization_id AND a.id = tk.assigned_to
            WHERE tk.organization_id = o.id
              AND (a.company_id = p.company_id OR a.reports_to = p.id OR tk.assigned_to = p.id
                   OR tk.assigned_by = p.id OR j.opened_by = p.id
                   OR j.responsible_partner_id = p.id)
          ),
          open_tasks AS (
            SELECT * FROM scope WHERE status <> 'completed' AND job_status <> 'closed'
          ),
          overdue AS (SELECT * FROM open_tasks WHERE due_date < v_today),
          due AS (SELECT * FROM open_tasks WHERE due_date BETWEEN v_today AND v_today + o.soon_days),
          other_pending AS (SELECT * FROM open_tasks WHERE due_date > v_today + o.soon_days),
          done_today AS (
            SELECT * FROM scope
            WHERE status = 'completed' AND (completed_at AT TIME ZONE o.tz)::date = v_today
          )
          SELECT jsonb_build_object(
            'partner_id', p.id,
            'partner_name', notif_name(p.id),
            'summary_date', v_today,
            'due_window_days', o.soon_days,
            'counts', jsonb_build_object(
              'pending', (SELECT count(*) FROM open_tasks),
              'completed_today', (SELECT count(*) FROM done_today),
              'due', (SELECT count(*) FROM due),
              'overdue', (SELECT count(*) FROM overdue)
            ),
            'overdue', COALESCE((SELECT jsonb_agg(x) FROM (
              SELECT title, job_code, assignee_name, due_date, v_today - due_date AS days_overdue, status
              FROM overdue ORDER BY due_date, job_code LIMIT 25) x), '[]'::jsonb),
            'due', COALESCE((SELECT jsonb_agg(x) FROM (
              SELECT title, job_code, assignee_name, due_date, status
              FROM due ORDER BY due_date, job_code LIMIT 25) x), '[]'::jsonb),
            'pending', COALESCE((SELECT jsonb_agg(x) FROM (
              SELECT title, job_code, assignee_name, due_date, status
              FROM other_pending ORDER BY due_date, job_code LIMIT 25) x), '[]'::jsonb),
            'completed_today', COALESCE((SELECT jsonb_agg(x) FROM (
              SELECT title, job_code, assignee_name, completed_at
              FROM done_today ORDER BY completed_at DESC LIMIT 25) x), '[]'::jsonb)
          ) INTO v_data;

          -- Nothing open and nothing finished today: no email.
          CONTINUE WHEN (v_data->'counts'->>'pending')::int = 0
                    AND (v_data->'counts'->>'completed_today')::int = 0;

          PERFORM notif_enqueue(
            o.id, p.id, 'partner_daily_summary', 'profiles', p.id,
            format('partner_daily_summary:%s:%s', p.id, v_today),
            ARRAY[p.id], '{}'::uuid[],
            v_data, NULL, interval '12 hours'
          );
          n_summary := n_summary + 1;
        EXCEPTION WHEN OTHERS THEN
          RAISE WARNING 'daily summary not queued for partner %: %', p.id, SQLERRM;
        END;
      END LOOP;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('due_soon', n_soon, 'due_today', n_today,
                            'overdue', n_overdue, 'daily_summary', n_summary);
END;
$function$;

REVOKE ALL ON FUNCTION enqueue_scheduled_notifications(timestamptz, uuid) FROM PUBLIC, anon, authenticated;

-- ---- 2. a changed due date cancels the old date's queued reminders ------------------------
CREATE OR REPLACE FUNCTION notif_cancel_stale_due_reminders()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE email_notifications
     SET status = 'skipped', locked_at = NULL,
         error_message = COALESCE(error_message || ' | ', '') || 'Due date changed before it was sent.'
   WHERE related_table = 'tasks' AND related_record_id = NEW.id
     AND event_type IN ('task_due_soon', 'task_due_today', 'task_overdue')
     AND status IN ('pending', 'retry')
     AND (template_data->>'due_date') IS DISTINCT FROM NEW.due_date::text;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION notif_cancel_stale_due_reminders() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_tasks_due_date_reminders ON tasks;
CREATE TRIGGER trg_tasks_due_date_reminders AFTER UPDATE OF due_date ON tasks
  FOR EACH ROW WHEN (NEW.due_date IS DISTINCT FROM OLD.due_date)
  EXECUTE FUNCTION notif_cancel_stale_due_reminders();

-- ---- 3. reminders the old rules queued and the new ones would not send -------------------
-- Repeated overdue reminders (D+2 or later) and early "due soon" ones (D-2 or
-- earlier) still waiting in the queue are not sent.
UPDATE email_notifications
   SET status = 'skipped', locked_at = NULL,
       error_message = COALESCE(error_message || ' | ', '') || 'Reminders are sent on D-1, D and D+1 only (075).'
 WHERE status IN ('pending', 'retry')
   AND ((event_type = 'task_overdue' AND COALESCE((template_data->>'days_overdue')::int, 1) > 1)
     OR (event_type = 'task_due_soon' AND COALESCE((template_data->>'days_until_due')::int, 1) > 1));

COMMIT;
