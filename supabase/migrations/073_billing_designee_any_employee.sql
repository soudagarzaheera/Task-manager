-- ==============================================================================
-- 073: DESIGNATED BILLING PERSON - ANY ACTIVE EMPLOYEE
-- ==============================================================================
-- 068 required the organization's designated billing person
-- (job_closure_settings.billing_am_profile_id) to be an active Assistant
-- Manager, both when a Partner chose them (set_job_closure_billing_am) and on
-- every call (auth_is_billing_am). Both now accept any active, not deleted
-- employee of the organization.
--
-- Unchanged: one designee per organization; only a Partner chooses them; the
-- designee only sets billing status (Pending / Billed / N/A) on closure
-- requests and reads those requests (RLS from 068 via auth_is_billing_am);
-- approval is still Partner-only; roles and the reporting hierarchy are not
-- touched. The column keeps its 068 name.
--
-- Depends on 068. Re-runnable. Apply with:
--   supabase db query --linked -f supabase/migrations/073_billing_designee_any_employee.sql
-- ==============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION auth_is_billing_am()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1
      FROM job_closure_settings s
      JOIN profiles p ON p.organization_id = s.organization_id AND p.id = s.billing_am_profile_id
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active
       AND p.deleted_at IS NULL
  );
$$;
REVOKE ALL ON FUNCTION auth_is_billing_am() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION auth_is_billing_am() TO authenticated;

CREATE OR REPLACE FUNCTION set_job_closure_billing_am(p_profile UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_me  UUID := auth_profile_id();
  v_org UUID := auth_org_id();
  v_old UUID;
BEGIN
  IF v_me IS NULL OR auth_rank() < 90 THEN
    RAISE EXCEPTION 'Only a Partner can choose the designated billing employee.' USING ERRCODE = '42501';
  END IF;
  IF p_profile IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM profiles WHERE organization_id = v_org AND id = p_profile
          AND is_active AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'The designated billing employee must be an active employee of this organization.'
      USING ERRCODE = '22023';
  END IF;
  SELECT billing_am_profile_id INTO v_old FROM job_closure_settings WHERE organization_id = v_org FOR UPDATE;
  INSERT INTO job_closure_settings (organization_id, billing_am_profile_id, updated_by, updated_at)
  VALUES (v_org, p_profile, v_me, now())
  ON CONFLICT (organization_id) DO UPDATE
    SET billing_am_profile_id = EXCLUDED.billing_am_profile_id, updated_by = EXCLUDED.updated_by, updated_at = now();
  INSERT INTO audit_logs (organization_id, actor_profile_id, action, entity_type, entity_id, old_values, new_values)
  VALUES (v_org, v_me, 'job_closure_billing_am_changed', 'job_closure_settings', v_org::text,
          jsonb_build_object('billing_am_profile_id', v_old), jsonb_build_object('billing_am_profile_id', p_profile));
END;
$$;
REVOKE ALL ON FUNCTION set_job_closure_billing_am(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION set_job_closure_billing_am(uuid) TO authenticated;

COMMIT;
