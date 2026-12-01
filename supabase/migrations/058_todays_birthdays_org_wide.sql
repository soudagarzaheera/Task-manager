-- ==============================================================================
-- 058: TODAY'S BIRTHDAYS - VISIBLE TO EVERYONE IN THE ORGANIZATION
-- ==============================================================================
-- Adds profiles.date_of_birth (DATE, nullable - existing employees keep NULL)
-- for the Date of Birth field on Add / Edit employee, and the function behind
-- the Today dashboard's "Today's birthdays" card. Reading profiles directly
-- would limit the card to the colleagues a user can already see
-- (profiles_select, 028: auth_profile_visible); birthdays should be seen by
-- the whole organization.
--
-- todays_birthdays(p_date) is SECURITY DEFINER so it can look past that
-- per-profile visibility, but it stays narrow:
--   * only the caller's own organization (auth_org_id())
--   * only active, not-deleted employees whose birthday falls on p_date
--     (month and day only - birth year ignored; 29 Feb is shown on 28 Feb
--     in years without a 29th)
--   * returns only id, name and designation - never the date of birth
--     itself, so nobody's birth year is exposed
-- p_date is the caller's local "today" (the app's TODAY), so the card turns
-- over at the user's midnight, not the server's.
--
-- profiles policies are unchanged: date_of_birth is still written only by a
-- partner (profiles_update, 003) and read in full only under profiles_select.
-- Safe to re-run.
-- ==============================================================================

ALTER TABLE profiles ADD COLUMN IF NOT EXISTS date_of_birth DATE;

CREATE OR REPLACE FUNCTION todays_birthdays(p_date DATE DEFAULT CURRENT_DATE)
RETURNS TABLE (profile_id UUID, full_name TEXT, designation TEXT)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p.id, p.full_name, COALESCE(d.name, p.role::text)
  FROM profiles p
  LEFT JOIN designations d ON d.id = p.designation_id AND d.organization_id = p.organization_id
  WHERE p.organization_id = auth_org_id()
    AND auth_org_id() IS NOT NULL
    AND p.is_active
    AND p.deleted_at IS NULL
    AND p.date_of_birth IS NOT NULL
    AND (
      to_char(p.date_of_birth, 'MM-DD') = to_char(p_date, 'MM-DD')
      OR (
        to_char(p.date_of_birth, 'MM-DD') = '02-29'
        AND to_char(p_date, 'MM-DD') = '02-28'
        AND EXTRACT(DAY FROM (date_trunc('year', p_date) + INTERVAL '2 months' - INTERVAL '1 day')) = 28
      )
    )
  ORDER BY p.full_name;
$$;

REVOKE ALL ON FUNCTION todays_birthdays(DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION todays_birthdays(DATE) TO authenticated;
