-- ==============================================================================
-- 071: PARTNERS CAN REQUEST A JOB CODE CLOSURE TOO
-- ==============================================================================
-- 068 limited request_job_closure() to Assistant Managers and Managers (rank
-- 60 / 70), so Partners lost the close option on the Job Codes page. This
-- widens the requester check to include Partners (rank 90). Everything else is
-- unchanged: the request still goes through the designated billing AM
-- (Pending -> Billed / N/A) and a Partner approves it with decide_job_closure().
-- Direct UPDATE jobs SET status = 'closed' stays blocked for everyone (068).
--
-- The function body below is 068's, with only the rank check changed.
-- ==============================================================================

CREATE OR REPLACE FUNCTION request_job_closure(p_job UUID, p_note TEXT)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me    UUID := auth_profile_id();
  v_org   UUID := auth_org_id();
  v_rank  INT  := auth_rank();
  v_job   jobs%ROWTYPE;
  v_note  TEXT := btrim(COALESCE(p_note, ''));
  v_block TEXT;
  v_id    UUID;
  v_client TEXT;
  v_am    UUID;
BEGIN
  IF v_me IS NULL THEN RAISE EXCEPTION 'Not signed in.' USING ERRCODE = '42501'; END IF;
  IF v_rank NOT IN (60, 70, 90) THEN
    RAISE EXCEPTION 'Only an Assistant Manager, Manager or Partner can request a job code closure.' USING ERRCODE = '42501';
  END IF;
  IF NOT auth_job_visible(p_job) THEN
    RAISE EXCEPTION 'Job code not found.' USING ERRCODE = 'P0002';
  END IF;
  SELECT * INTO v_job FROM jobs WHERE organization_id = v_org AND id = p_job FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job code not found.' USING ERRCODE = 'P0002'; END IF;
  IF v_job.status = 'closed' THEN
    RAISE EXCEPTION 'Job % is already closed.', v_job.job_code USING ERRCODE = '22023';
  END IF;
  IF v_job.is_overhead THEN
    RAISE EXCEPTION 'Overhead codes are not closed.' USING ERRCODE = '22023';
  END IF;
  IF v_job.closure_request_id IS NOT NULL THEN
    RAISE EXCEPTION 'A closure request for % is already waiting for a decision.', v_job.job_code USING ERRCODE = '23505';
  END IF;
  IF length(v_note) < 5 THEN
    RAISE EXCEPTION 'A closing note is required (at least 5 characters).' USING ERRCODE = '22023';
  END IF;
  v_block := job_closure_blocker(v_org, p_job);
  IF v_block IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot request closure of % yet: %', v_job.job_code, v_block USING ERRCODE = '22023';
  END IF;

  SELECT name INTO v_client FROM clients WHERE organization_id = v_org AND id = v_job.client_id;

  INSERT INTO job_closure_requests (organization_id, job_id, closing_note, job_code, job_title,
                                    client_id, client_name, requested_by, requested_by_name)
  VALUES (v_org, p_job, v_note, v_job.job_code, v_job.title, v_job.client_id, v_client,
          v_me, COALESCE((SELECT full_name FROM profiles WHERE id = v_me), 'Unknown'))
  RETURNING id INTO v_id;

  UPDATE jobs SET closure_request_id = v_id, closure_requested_by = v_me, closure_requested_at = now(),
                  closure_rejected_by = NULL, closure_rejected_at = NULL, closure_rejection_reason = NULL,
                  updated_at = now()
   WHERE organization_id = v_org AND id = p_job;

  PERFORM job_closure_audit(v_org, v_me, 'job_closure_requested', v_id, NULL,
    jsonb_build_object('job_id', p_job, 'job_code', v_job.job_code, 'status', 'awaiting_billing',
                       'billing_status', 'pending', 'closing_note', v_note));

  -- Notify the designated billing AM (billing details are theirs to see).
  BEGIN
    SELECT s.billing_am_profile_id INTO v_am FROM job_closure_settings s WHERE s.organization_id = v_org;
    IF v_am IS NOT NULL THEN
      PERFORM notif_enqueue(v_org, v_am, 'job_closure_billing_needed', 'job_closure_requests', v_id,
        format('job_closure_billing_needed:%s:%s', v_id, v_am), ARRAY[v_am], '{}'::uuid[],
        jsonb_build_object('job_id', p_job, 'job_code', v_job.job_code, 'job_title', v_job.title,
          'client_name', v_client, 'requested_by_name', notif_name(v_me), 'requested_at', now(),
          'closing_note', v_note),
        v_me);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'email notification (job_closure_billing_needed) not queued for %: %', v_id, SQLERRM;
  END;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION request_job_closure(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION request_job_closure(uuid, text) TO authenticated;
