# 078 Gender, CTC salary breakdown and Professional Tax - tests

`calc_test.mjs` runs the real breakdown / PT / payslip functions from index.html: every PT slab boundary
for both genders in February and other months, the 50 / 25 / 12.5 / 12.5 split (always summing to the CTC),
Net Salary, month PF / TDS, finalised payslips, pre-078 payslips and loss of pay.
`sql_run.mjs` runs migration 078 (with the real 064 payroll guard, on stubs of the older tables) in an
in-process Postgres (PGlite): the SQL PT / breakdown functions, the server-side recalculation trigger,
finalize_payroll and that existing rows are untouched.

    cd supabase/tests/078_salary_breakdown
    npm install --no-save --no-package-lock @electric-sql/pglite@0.2
    node calc_test.mjs ../../../index.html
    node sql_run.mjs ../../migrations/078_salary_breakdown_gender_pt.sql ../../migrations/064_expense_reimbursement_in_payroll.sql ../../migrations/079_payslip_other_allowance.sql ../../migrations/082_salary_structure_other_deductions.sql

`el_saturday_run.mjs` checks migration 080 (an overridden Saturday never earns Earned Leave) with the real
`sync_override_el_credit()` from 050:

    node el_saturday_run.mjs ../../migrations/080_no_earned_leave_for_overridden_saturdays.sql ../../migrations/050_attendance_overrides.sql

`half_day_saturday_run.mjs` checks migration 081 (Half Day override on Saturdays and holidays, never Sundays):

    node half_day_saturday_run.mjs ../../migrations/081_half_day_override_on_saturdays.sql ../../migrations/069_attendance_half_day_override.sql ../../migrations/050_attendance_overrides.sql
