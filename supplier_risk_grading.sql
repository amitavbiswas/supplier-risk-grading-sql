/* =====================================================================================
   SUPPLIER CREDIT RISK GRADING  (RFM segmentation, A / B / C / D)        MySQL 8
   Author : Amitav Biswas, Senior Data & BI Analyst
   Context: Embedded lending. Retailer invoices are bank-funded; the SUPPLIER collects
            and returns the money, so the supplier is the obligor and gets the grade.

   One read-only query. No tables created. One row per supplier, 79 columns:
   grade, segment, suggested action, call priority, RFM scores, trend, behaviour
   pattern, watch flags, exposure / PAR, delay mix, and a plain-English explanation.

   R  (Recency)   : is money stuck right now? days the oldest unpaid invoice is overdue
   F  (Frequency) : how often late? share of invoices paid within a 3-day grace window
   M  (Monetary)  : how much money, how late? each taka weighted by its delay
                    (on time 1.00 | 1-3d 0.85 | 4-6d 0.60 | 7-9d 0.35 | 10-14d 0.15 | 15+d 0)

   rfm_score   = 100 x ((0.30 R + 0.30 F + 0.40 M) - 1) / 4
   final_score = rfm_score + trend points (+/-3), clamped 0..100
   grade       = A 85+ (and 15+ invoices) | B 60+ | C 40+ | D below 40 | NR < 10 invoices
   hard rules  = any money unpaid 15+ days caps the grade at C; 5%+ of due money -> D
   hold        = a grade drops at once but rises only when today, D-7 and D-14 all agree

   Every threshold lives in the single-row `rules` CTE. Table and column names are
   generalised for publication.
   ===================================================================================== */

with

-- STEP 1  All tunable rules in one row
rules (
    window_days, stale_days, par_days, outlook_days_1, outlook_days_2, compare_days, hold_days_1, hold_days_2,
    min_invoices, edge_1, edge_2, edge_3, edge_4, deduction_dpd, w_0, w_1,
    w_2, w_3, w_4, w_5, f_5, f_4, f_3, f_2,
    m_5, m_4, m_3, m_2, weight_r, weight_f, weight_m, cut_a,
    cut_b, cut_c, deduction_share, half_life_days, credibility_k, conf_high_invoices, conf_medium_invoices, recent_days,
    trend_gap, trend_min_invoices, trend_points, habit_late_percent, habit_last5, severe_unpaid_percent,
    minor_late_percent, reliable_late_percent,
    concentration_percent, growth_percent, split_percent, a_min_invoices
) as (
    select 90, 365, 7, 7, 15, 30, 7, 14, 10, 3, 6, 9, 14, 15, 1.00, 0.85, 0.60, 0.35, 0.15, 0.00, 97, 93, 85, 70, 90, 80,
        65, 50, 0.30, 0.30, 0.40, 85, 60, 40, 0.05, 30, 5, 30, 15, 30, 15, 3, 3, 60, 4, 20, 30, 20, 60, 100, 50, 15
),

-- STEP 2  Smooth-score anchors: the mid-point of each band earns that band's score,
--         scores move in straight lines between anchors (no cliff edges)
score_anchors (f_c1, f_c2, f_c3, f_c4, f_c5, m_c1, m_c2, m_c3, m_c4, m_c5, r_c4, r_c3, r_c2) as (
    select
        rules.f_2 / 2,
        (rules.f_2 + rules.f_3) / 2,
        (rules.f_3 + rules.f_4) / 2,
        (rules.f_4 + rules.f_5) / 2,
        (rules.f_5 + 100) / 2,
        rules.m_2 / 2,
        (rules.m_2 + rules.m_3) / 2,
        (rules.m_3 + rules.m_4) / 2,
        (rules.m_4 + rules.m_5) / 2,
        (rules.m_5 + 100) / 2,
        (1 + rules.edge_1) / 2,
        (rules.edge_1 + 1 + rules.edge_2) / 2,
        (rules.edge_2 + rules.deduction_dpd) / 2
    from rules
),

-- STEP 3  Fixed-date public holidays (Fridays are handled automatically)
holidays (holiday_date) as (
    select cast('2026-02-21' as date)
    union select cast('2026-03-26' as date)
    union select cast('2026-04-14' as date)
    union select cast('2026-05-01' as date)
    union select cast('2026-12-16' as date)
    union select cast('2026-12-25' as date)
),

-- STEP 4  Calendar without a table: 1,000 consecutive days built from digit CTEs,
--         then "next working day" for every date via a forward-looking window MIN
digit_ones (n) as (
    select 0 union all select 1 union all select 2 union all select 3 union all select 4
    union all select 5 union all select 6 union all select 7 union all select 8 union all select 9
),
digit_tens (n) as (
    select 0 union all select 10 union all select 20 union all select 30 union all select 40
    union all select 50 union all select 60 union all select 70 union all select 80 union all select 90
),
digit_hundreds (n) as (
    select 0 union all select 100 union all select 200 union all select 300 union all select 400
    union all select 500 union all select 600 union all select 700 union all select 800 union all select 900
),
calendar_days (calendar_day) as (
    select
        date_add(date_sub(curdate(), interval 400 day), interval digit_hundreds.n + digit_tens.n + digit_ones.n day)
    from digit_hundreds
    cross join digit_tens
    cross join digit_ones
),
working_days (calendar_day, working_day) as (
    select
        calendar_days.calendar_day,
        min(case when dayofweek(calendar_days.calendar_day) <> 6 and holidays.holiday_date is null
            then calendar_days.calendar_day end)
        over (order by calendar_days.calendar_day rows between current row and unbounded following)
    from calendar_days
    left join holidays on holidays.holiday_date = calendar_days.calendar_day
),

-- STEP 5  Four check days: NOW (yesterday), D7, D14 (for the hold rule), D30 (for change)
as_of_dates (snapshot_name, as_of_date) as (
    select 'NOW', date_sub(curdate(), interval 1 day)
    union all
    select 'D7', date_sub(curdate(), interval 1 + rules.hold_days_1 day) from rules
    union all
    select 'D14', date_sub(curdate(), interval 1 + rules.hold_days_2 day) from rules
    union all
    select 'D30', date_sub(curdate(), interval 1 + rules.compare_days day) from rules
),

-- STEP 6  Supplier of each invoice (disbursements reference the invoice NUMBER)
task_supplier (invoice_number, supplier_id) as (
    select
        disbursements.invoice_ref,
        min(disbursements.supplier_id)
    from disbursements
    where disbursements.deleted_at is null
    group by disbursements.invoice_ref
),

-- STEP 7  Due date = start (bank approval if bank-funded, else delivery) + credit days
invoice_due (invoice_id, supplier_id, retailer_id, due_amount, due_date, settle_date) as (
    select
        invoices.id,
        task_supplier.supplier_id,
        invoices.retailer_id,
        invoices.collectible_amount,
        date_add(
            case when invoices.funding_source = 'BANK_FUNDED'
                then date(invoices.bank_approved_at)
                else date(invoices.delivery_date) end,
            interval coalesce(invoices.credit_tenure_days, 0) day),
        date(invoices.last_payment_date)
    from invoices
    join task_supplier on task_supplier.invoice_number = invoices.invoice_number
    cross join rules
    where invoices.deleted_at is null
        and invoices.is_supplier_approved = 1
        and invoices.is_hq_approved = 1
        and invoices.collectible_amount > 0
        and case when invoices.funding_source = 'BANK_FUNDED'
            then date(invoices.bank_approved_at)
            else date(invoices.delivery_date) end is not null
        and date_add(
            case when invoices.funding_source = 'BANK_FUNDED'
                then date(invoices.bank_approved_at)
                else date(invoices.delivery_date) end,
            interval coalesce(invoices.credit_tenure_days, 0) day)
        >= date_sub(curdate(), interval rules.stale_days + rules.compare_days + 5 day)
),

-- STEP 7b Effective due date: rolled forward past Fridays and holidays.
--         `limit 100000000` forces MySQL to materialise the CTE once (never cuts rows)
invoice_base (invoice_id, supplier_id, retailer_id, due_amount, effective_due_date, settle_date) as (
    select
        invoice_due.invoice_id,
        invoice_due.supplier_id,
        invoice_due.retailer_id,
        invoice_due.due_amount,
        coalesce(working_days.working_day, invoice_due.due_date),
        invoice_due.settle_date
    from invoice_due
    left join working_days on working_days.calendar_day = invoice_due.due_date
    limit 100000000
),

-- STEP 8  Invoices already due on each check day (up to stale_days old)
invoice_snapshot (snapshot_name, as_of_date, supplier_id, retailer_id, invoice_id, due_amount, effective_due_date) as (
    select
        as_of_dates.snapshot_name,
        as_of_dates.as_of_date,
        invoice_base.supplier_id,
        invoice_base.retailer_id,
        invoice_base.invoice_id,
        invoice_base.due_amount,
        invoice_base.effective_due_date
    from invoice_base
    cross join as_of_dates
    cross join rules
    where invoice_base.effective_due_date < as_of_dates.as_of_date
        and datediff(as_of_dates.as_of_date, invoice_base.effective_due_date) <= rules.stale_days
    limit 100000000
),

-- STEP 9  Payments per invoice per day (pre-aggregated so the join stays fast even
--         without hash join), then days late of each payment
collection_day (invoice_id, actual_day, paid_amount) as (
    select
        collections.invoice_id,
        date(collections.collected_at),
        sum(coalesce(collections.collected_amount, 0) + coalesce(collections.discount_amount, 0))
    from collections
    join invoice_base on invoice_base.invoice_id = collections.invoice_id
    where collections.deleted_at is null
    group by collections.invoice_id, date(collections.collected_at)
),

payment_base (invoice_id, pay_day, actual_day, paid_amount, late_days) as (
    select
        invoice_base.invoice_id,
        coalesce(invoice_base.settle_date, collection_day.actual_day),
        collection_day.actual_day,
        collection_day.paid_amount,
        greatest(datediff(coalesce(invoice_base.settle_date, collection_day.actual_day), invoice_base.effective_due_date), 0)
    from invoice_base
    join collection_day on collection_day.invoice_id = invoice_base.invoice_id
),

payment_late (snapshot_name, invoice_id, pay_day, actual_day, paid_amount, late_days) as (
    select
        invoice_snapshot.snapshot_name,
        invoice_snapshot.invoice_id,
        payment_base.pay_day,
        payment_base.actual_day,
        payment_base.paid_amount,
        payment_base.late_days
    from invoice_snapshot
    join payment_base on payment_base.invoice_id = invoice_snapshot.invoice_id
    where payment_base.pay_day <= invoice_snapshot.as_of_date
    limit 100000000
),

-- STEP 10 Points per invoice: each paid taka x the weight of its delay bucket
invoice_paid (snapshot_name, invoice_id, paid_total, paid_points, on_time_amount, last_pay_day, pay_count) as (
    select
        payment_late.snapshot_name,
        payment_late.invoice_id,
        sum(payment_late.paid_amount),
        sum(payment_late.paid_amount *
            (case when payment_late.late_days = 0 then rules.w_0
                when payment_late.late_days <= rules.edge_1 then rules.w_1
                when payment_late.late_days <= rules.edge_2 then rules.w_2
                when payment_late.late_days <= rules.edge_3 then rules.w_3
                when payment_late.late_days <= rules.edge_4 then rules.w_4
                else rules.w_5 end)),
        sum(case when payment_late.late_days = 0 then payment_late.paid_amount else 0 end),
        max(payment_late.pay_day),
        count(distinct payment_late.actual_day)
    from payment_late
    cross join rules
    group by payment_late.snapshot_name, payment_late.invoice_id
),

-- STEP 11 Final state of each invoice on each check day: unpaid amount, delay (DPD),
--         points (paid + unpaid-by-age, overpayment scaled back), 15+ day exposure,
--         recency weight 0.5 ^ (age / half-life)
invoice_all (snapshot_name, supplier_id, retailer_id, invoice_id, due_amount, effective_due_date, age_days,
    on_time_amount, on_time_invoice, unpaid_amount, unpaid_days, delay_days, pay_count, last_pay_day, points,
    overdue_deduction, recency_weight) as (
        select
            invoice_snapshot.snapshot_name,
            invoice_snapshot.supplier_id,
            invoice_snapshot.retailer_id,
            invoice_snapshot.invoice_id,
            invoice_snapshot.due_amount,
            invoice_snapshot.effective_due_date,
            datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date),
            coalesce(invoice_paid.on_time_amount, 0) *
            (case
                when coalesce(invoice_paid.paid_total, 0) > invoice_snapshot.due_amount
                then invoice_snapshot.due_amount / invoice_paid.paid_total
                else 1
            end),
            case when coalesce(invoice_paid.on_time_amount, 0) >= invoice_snapshot.due_amount - 1 then 1 else 0 end,
            (case
                when invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0) >= 1
                then invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0)
                else 0
            end),
            case when invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0) >= 1
                then datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) end,
            case when invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0) >= 1
                then datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date)
                else greatest(coalesce(datediff(invoice_paid.last_pay_day, invoice_snapshot.effective_due_date), 0), 0) end,
            coalesce(invoice_paid.pay_count, 0),
            invoice_paid.last_pay_day,
            coalesce(invoice_paid.paid_points, 0) *
            (case
                when coalesce(invoice_paid.paid_total, 0) > invoice_snapshot.due_amount
                then invoice_snapshot.due_amount / invoice_paid.paid_total
                else 1
            end)
            + (case
                when invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0) >= 1
                then invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0)
                else 0
            end) *
            (case
                when datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) <= rules.edge_1
                then rules.w_1
                when datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) <= rules.edge_2
                then rules.w_2
                when datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) <= rules.edge_3
                then rules.w_3
                when datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) <= rules.edge_4
                then rules.w_4
                else rules.w_5 end),
            case when invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0) >= 1
                and datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) >= rules.deduction_dpd
                then invoice_snapshot.due_amount - coalesce(invoice_paid.paid_total, 0) else 0 end,
            power(0.5, datediff(invoice_snapshot.as_of_date, invoice_snapshot.effective_due_date) / rules.half_life_days)
        from invoice_snapshot
        left join invoice_paid
            on invoice_paid.snapshot_name = invoice_snapshot.snapshot_name
            and invoice_paid.invoice_id = invoice_snapshot.invoice_id
        cross join rules
        limit 100000000
    ),

-- STEP 11a Keep invoices due in the last 90 days, plus OLDER invoices that are still
--          unpaid (old debt must never drop out of the picture); rank by recency
invoice_result (snapshot_name, supplier_id, retailer_id, invoice_id, due_amount, effective_due_date, age_days,
    on_time_amount, on_time_invoice, unpaid_amount, unpaid_days, delay_days, pay_count, last_pay_day, points,
    overdue_deduction, recency_weight, recent_rank) as (
        select
            invoice_all.*,
            row_number() over (partition by invoice_all.snapshot_name, invoice_all.supplier_id
                order by invoice_all.effective_due_date desc, invoice_all.invoice_id desc)
        from invoice_all
        cross join rules
        where invoice_all.age_days <= rules.window_days
            or invoice_all.unpaid_amount > 0
    ),

-- STEP 12 Portfolio averages of the F and M inputs (for credibility blending)
portfolio_average (snapshot_name, port_within_grace_percent, port_repay_quality) as (
    select
        invoice_result.snapshot_name,
        round(100 * sum(invoice_result.recency_weight * (case
            when invoice_result.delay_days <= rules.edge_1 then 1
            else 0
        end))
            / sum(invoice_result.recency_weight),
            2),
        round(100 * sum(invoice_result.recency_weight * invoice_result.points)
            / sum(invoice_result.recency_weight * invoice_result.due_amount),
            2)
    from invoice_result
    cross join rules
    group by invoice_result.snapshot_name
),

-- STEP 13 Retailer concentration and how widely serious lateness (4+ days) is spread
retailer_due (snapshot_name, supplier_id, retailer_id, retailer_due_total, retailer_serious) as (
    select
        invoice_result.snapshot_name,
        invoice_result.supplier_id,
        invoice_result.retailer_id,
        sum(invoice_result.due_amount),
        max(case when invoice_result.delay_days > rules.edge_1 then 1 else 0 end)
    from invoice_result
    cross join rules
    group by invoice_result.snapshot_name, invoice_result.supplier_id, invoice_result.retailer_id
),

supplier_retailer (snapshot_name, supplier_id, top_retailer_percent, late_retailer_count, late_retailer_percent) as (
    select
        retailer_due.snapshot_name,
        retailer_due.supplier_id,
        round(100 * max(retailer_due.retailer_due_total) / sum(retailer_due.retailer_due_total), 1),
        sum(retailer_due.retailer_serious),
        round(100 * sum(retailer_due.retailer_serious) / count(*), 1)
    from retailer_due
    group by retailer_due.snapshot_name, retailer_due.supplier_id
),

-- STEP 13a Exposure not yet due (NOW only): outstanding, due in next 7 and 15 days
exposure_invoice (supplier_id, remaining_amount, days_to_due) as (
    select
        invoice_base.supplier_id,
        case when invoice_base.due_amount - coalesce(sum(collection_day.paid_amount), 0) >= 1
            then invoice_base.due_amount - coalesce(sum(collection_day.paid_amount), 0)
            else 0 end,
        datediff(invoice_base.effective_due_date, as_of_dates.as_of_date)
    from invoice_base
    cross join as_of_dates
    left join collection_day
        on collection_day.invoice_id = invoice_base.invoice_id
        and coalesce(invoice_base.settle_date, collection_day.actual_day) <= as_of_dates.as_of_date
    where as_of_dates.snapshot_name = 'NOW'
        and invoice_base.effective_due_date >= as_of_dates.as_of_date
    group by invoice_base.invoice_id, invoice_base.supplier_id, invoice_base.due_amount, invoice_base.effective_due_date,
        as_of_dates.as_of_date
),

supplier_exposure (supplier_id, not_due_outstanding, due_next_7_days, due_next_15_days) as (
    select
        exposure_invoice.supplier_id,
        sum(exposure_invoice.remaining_amount),
        sum(case
            when exposure_invoice.days_to_due <= rules.outlook_days_1 then exposure_invoice.remaining_amount
            else 0
        end),
        sum(case when exposure_invoice.days_to_due <= rules.outlook_days_2 then exposure_invoice.remaining_amount else 0 end)
    from exposure_invoice
    cross join rules
    group by exposure_invoice.supplier_id
),

-- STEP 14 One row per supplier per check day: counts, money, delay mix (DPD buckets),
--         last-5 lateness, recent vs older serious lateness, split payments, retailers,
--         recency-weighted F and M inputs, old unpaid debt, PAR 7, cure rate
supplier_measure (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent
) as (
    select
        invoice_result.snapshot_name,
        invoice_result.supplier_id,
        count(*),
        sum(invoice_result.due_amount),
        coalesce(max(invoice_result.unpaid_days), 0),
        round(100 * sum(invoice_result.on_time_invoice) / count(*), 2),
        round(100 * sum(invoice_result.points) / sum(invoice_result.due_amount), 2),
        round(100 * sum(invoice_result.on_time_amount) / sum(invoice_result.due_amount), 2),
        sum(invoice_result.unpaid_amount),
        sum(invoice_result.overdue_deduction),
        datediff(max(as_of_dates.as_of_date), max(invoice_result.last_pay_day)),
        round(100 * sum(case when invoice_result.delay_days > 0 then 1 else 0 end) / count(*), 1),
        round(avg(case when invoice_result.delay_days > 0 then invoice_result.delay_days end), 1),
        round(sum(invoice_result.due_amount * invoice_result.delay_days) / sum(invoice_result.due_amount), 1),
        max(invoice_result.delay_days),
        sum(case when invoice_result.delay_days = 0 then 1 else 0 end),
        sum(case when invoice_result.delay_days > 0 and invoice_result.delay_days <= rules.edge_1 then 1 else 0 end),
        sum(case
            when invoice_result.delay_days > rules.edge_1 and invoice_result.delay_days <= rules.edge_2 then 1
            else 0
        end),
        sum(case
            when invoice_result.delay_days > rules.edge_2 and invoice_result.delay_days <= rules.edge_3 then 1
            else 0
        end),
        sum(case
            when invoice_result.delay_days > rules.edge_3 and invoice_result.delay_days <= rules.edge_4 then 1
            else 0
        end),
        sum(case when invoice_result.delay_days > rules.edge_4 then 1 else 0 end),
        sum(case when invoice_result.recent_rank <= 5 then 1 else 0 end),
        sum(case when invoice_result.recent_rank <= 5 and invoice_result.delay_days > 0 then 1 else 0 end),
        sum(case when invoice_result.age_days <= rules.recent_days then 1 else 0 end),
        sum(case
            when invoice_result.age_days <= rules.recent_days and invoice_result.delay_days > rules.edge_1 then 1
            else 0
        end),
        sum(case when invoice_result.age_days > rules.recent_days then 1 else 0 end),
        sum(case
            when invoice_result.age_days > rules.recent_days and invoice_result.delay_days > rules.edge_1 then 1
            else 0
        end),
        round(100 * sum(case when invoice_result.pay_count > 1 then 1 else 0 end) / count(*), 1),
        count(distinct invoice_result.retailer_id),
        sum(case when invoice_result.age_days <= rules.recent_days then invoice_result.due_amount else 0 end),
        sum(case
            when invoice_result.age_days > rules.recent_days and invoice_result.age_days <= 2 * rules.recent_days
            then invoice_result.due_amount
            else 0
        end),
        round(100 * sum(invoice_result.recency_weight * (case
            when invoice_result.delay_days <= rules.edge_1 then 1
            else 0
        end))
            / sum(invoice_result.recency_weight),
            2),
        round(100 * sum(invoice_result.recency_weight * invoice_result.points)
            / sum(invoice_result.recency_weight * invoice_result.due_amount),
            2),
        sum(case when invoice_result.age_days > rules.window_days then invoice_result.unpaid_amount else 0 end),
        sum(case when invoice_result.age_days > rules.window_days and invoice_result.unpaid_amount > 0 then 1 else 0 end),
        sum(case when invoice_result.age_days >= rules.par_days then invoice_result.unpaid_amount else 0 end),
        sum(case when invoice_result.delay_days > 0 and invoice_result.unpaid_amount > 0 then 1 else 0 end),
        case when sum(case when invoice_result.delay_days > 0 then 1 else 0 end) > 0
            then round(100 * sum(case
                when invoice_result.delay_days > 0 and invoice_result.unpaid_amount <= 0 then 1
                else 0
            end)
                / sum(case when invoice_result.delay_days > 0 then 1 else 0 end), 1) end
    from invoice_result
    join as_of_dates on as_of_dates.snapshot_name = invoice_result.snapshot_name
    cross join rules
    group by invoice_result.snapshot_name, invoice_result.supplier_id
),

-- STEP 15 Credibility blend (Buhlmann style): (n x own + k x portfolio) / (n + k), k = 5.
--         A supplier with 3 invoices cannot look perfect or terrible on luck alone.
supplier_blend (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used
) as (
    select
        supplier_measure.*,
        portfolio_average.port_within_grace_percent,
        portfolio_average.port_repay_quality,
        round(100 * supplier_measure.invoice_count / (supplier_measure.invoice_count + rules.credibility_k), 1),
        case when supplier_measure.invoice_count < rules.min_invoices then 'NOT_RATED'
            when supplier_measure.invoice_count >= rules.conf_high_invoices then 'HIGH'
            when supplier_measure.invoice_count >= rules.conf_medium_invoices then 'MEDIUM'
            else 'LOW' end,
        round((supplier_measure.invoice_count * supplier_measure.within_grace_percent_weighted
            + rules.credibility_k * portfolio_average.port_within_grace_percent)
            / (supplier_measure.invoice_count + rules.credibility_k), 2),
        round((supplier_measure.invoice_count * supplier_measure.repay_quality_weighted
            + rules.credibility_k * portfolio_average.port_repay_quality)
            / (supplier_measure.invoice_count + rules.credibility_k), 2)
    from supplier_measure
    join portfolio_average on portfolio_average.snapshot_name = supplier_measure.snapshot_name
    cross join rules
    limit 100000000
),

-- STEP 16 R, F and M on a smooth 1..5 scale (straight lines between anchors) + trend label
supplier_scored (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend
) as (
    select
        supplier_blend.*,
        supplier_retailer.top_retailer_percent,
        supplier_retailer.late_retailer_count,
        supplier_retailer.late_retailer_percent,
        case when supplier_blend.previous_due > 0
            then round(100 * (supplier_blend.recent_due - supplier_blend.previous_due) / supplier_blend.previous_due, 1) end,
        case
            when supplier_blend.recent_count > 0
            then round(100 * supplier_blend.recent_serious / supplier_blend.recent_count, 1)
        end,
        case
            when supplier_blend.older_count > 0
            then round(100 * supplier_blend.older_serious / supplier_blend.older_count, 1)
        end,
        -- R: nothing unpaid = 5; the older the oldest unpaid invoice, the lower; 15+ days = 1
        round(case when supplier_blend.unpaid_total <= 0 then 5
            when supplier_blend.oldest_unpaid_days <= score_anchors.r_c4
            then 5 - supplier_blend.oldest_unpaid_days / score_anchors.r_c4
            when supplier_blend.oldest_unpaid_days <= score_anchors.r_c3
            then 4 - (supplier_blend.oldest_unpaid_days - score_anchors.r_c4) / (score_anchors.r_c3 - score_anchors.r_c4)
            when supplier_blend.oldest_unpaid_days <= score_anchors.r_c2
            then 3 - (supplier_blend.oldest_unpaid_days - score_anchors.r_c3) / (score_anchors.r_c2 - score_anchors.r_c3)
            when supplier_blend.oldest_unpaid_days < rules.deduction_dpd
            then 2 - (supplier_blend.oldest_unpaid_days - score_anchors.r_c2) / (rules.deduction_dpd - score_anchors.r_c2)
            else 1 end, 2),
        -- F: blended share of invoices paid within the 3-day grace window
        round(case when supplier_blend.within_grace_percent_used <= score_anchors.f_c1 then 1
            when supplier_blend.within_grace_percent_used >= score_anchors.f_c5 then 5
            when supplier_blend.within_grace_percent_used <= score_anchors.f_c2
            then 1
            + (supplier_blend.within_grace_percent_used - score_anchors.f_c1)
            / (score_anchors.f_c2 - score_anchors.f_c1)
            when supplier_blend.within_grace_percent_used <= score_anchors.f_c3
            then 2
            + (supplier_blend.within_grace_percent_used - score_anchors.f_c2)
            / (score_anchors.f_c3 - score_anchors.f_c2)
            when supplier_blend.within_grace_percent_used <= score_anchors.f_c4
            then 3
            + (supplier_blend.within_grace_percent_used - score_anchors.f_c3)
            / (score_anchors.f_c4 - score_anchors.f_c3)
            else 4
            + (supplier_blend.within_grace_percent_used - score_anchors.f_c4)
            / (score_anchors.f_c5 - score_anchors.f_c4)
        end,
            2),
        -- M: blended money x delay repayment quality (0..100)
        round(case when supplier_blend.repay_quality_used <= score_anchors.m_c1 then 1
            when supplier_blend.repay_quality_used >= score_anchors.m_c5 then 5
            when supplier_blend.repay_quality_used <= score_anchors.m_c2
            then 1 + (supplier_blend.repay_quality_used - score_anchors.m_c1) / (score_anchors.m_c2 - score_anchors.m_c1)
            when supplier_blend.repay_quality_used <= score_anchors.m_c3
            then 2 + (supplier_blend.repay_quality_used - score_anchors.m_c2) / (score_anchors.m_c3 - score_anchors.m_c2)
            when supplier_blend.repay_quality_used <= score_anchors.m_c4
            then 3 + (supplier_blend.repay_quality_used - score_anchors.m_c3) / (score_anchors.m_c4 - score_anchors.m_c3)
            else 4
            + (supplier_blend.repay_quality_used - score_anchors.m_c4)
            / (score_anchors.m_c5 - score_anchors.m_c4)
        end,
            2),
        -- Trend: share of 4+ day late invoices in the last 30 days vs before (gap 15 points)
        case
            when supplier_blend.recent_count < rules.trend_min_invoices
            or supplier_blend.older_count < rules.trend_min_invoices
            then 'NOT_ENOUGH_DATA'
            when 100 * supplier_blend.recent_serious / supplier_blend.recent_count
            - 100 * supplier_blend.older_serious / supplier_blend.older_count >= rules.trend_gap then 'WORSENING'
            when 100 * supplier_blend.older_serious / supplier_blend.older_count
            - 100 * supplier_blend.recent_serious / supplier_blend.recent_count >= rules.trend_gap then 'IMPROVING'
            else 'STABLE' end
    from supplier_blend
    join supplier_retailer
        on supplier_retailer.snapshot_name = supplier_blend.snapshot_name
        and supplier_retailer.supplier_id = supplier_blend.supplier_id
    cross join rules
    cross join score_anchors
    limit 100000000
),

-- STEP 17 Weighted RFM score on 0..100, and trend points (+/-3)
supplier_rfm_total (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend,
    rfm_score, trend_points
) as (
    select
        supplier_scored.*,
        round(100 * ((rules.weight_r * supplier_scored.r_score
            + rules.weight_f * supplier_scored.f_score
            + rules.weight_m * supplier_scored.m_score) - 1)
            / 4,
            2),
        case supplier_scored.trend
            when 'WORSENING' then 0 - rules.trend_points
            when 'IMPROVING' then rules.trend_points
            else 0
        end
    from supplier_scored
    cross join rules
    limit 100000000
),

-- STEP 18 Final score (clamped 0..100), behaviour pattern and watch flags
supplier_final (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend,
    rfm_score, trend_points, final_score, behavior_pattern, watch_flags
) as (
    select
        supplier_rfm_total.*,
        greatest(0, least(100, supplier_rfm_total.rfm_score + supplier_rfm_total.trend_points)),
        case when supplier_rfm_total.invoice_count < rules.min_invoices then 'NOT_ENOUGH_DATA'
            when 100 * supplier_rfm_total.unpaid_total / supplier_rfm_total.due_total >= rules.severe_unpaid_percent
            then 'SEVERE_NONPAYER'
            when supplier_rfm_total.late_invoice_percent >= rules.habit_late_percent
            and supplier_rfm_total.last5_late >= rules.habit_last5
            then 'CHRONIC_LATE'
            when supplier_rfm_total.late_invoice_percent < rules.minor_late_percent
            and supplier_rfm_total.max_delay_days > rules.edge_3
            then 'OCCASIONAL_SEVERE'
            when supplier_rfm_total.late_invoice_percent >= rules.minor_late_percent
            and supplier_rfm_total.avg_delay_when_late <= rules.edge_1
            then 'MINOR_LATE_HABIT'
            when supplier_rfm_total.late_invoice_percent < rules.reliable_late_percent
            and supplier_rfm_total.max_delay_days <= rules.edge_1
            then 'RELIABLE'
            else 'MIXED' end,
        nullif(concat_ws(' | ',
            case when supplier_rfm_total.old_unpaid_count > 0 then 'OLD_UNPAID' end,
            case when supplier_rfm_total.trend = 'WORSENING' then 'TREND_WORSENING' end,
            case when supplier_rfm_total.last5_count = 5 and supplier_rfm_total.last5_late = 5 then 'LAST_5_ALL_LATE' end,
            case
                when supplier_rfm_total.top_retailer_percent >= rules.concentration_percent then 'RETAILER_CONCENTRATION'
            end,
            case when supplier_rfm_total.volume_change_percent >= rules.growth_percent then 'FAST_GROWTH' end,
            case when supplier_rfm_total.split_payment_percent >= rules.split_percent then 'MANY_SPLIT_PAYMENTS' end,
            case when supplier_rfm_total.confidence = 'LOW' then 'LOW_CONFIDENCE' end), '')
    from supplier_rfm_total
    cross join rules
    limit 100000000
),

-- STEP 19 Raw grade = the worst of: score band, 15+ day hard rule, A-needs-15-invoices rule.
--         Rank 1 = A, 2 = B, 3 = C, 4 = D, 9 = NR (fewer than 10 invoices)
supplier_grade (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend,
    rfm_score, trend_points, final_score, behavior_pattern, watch_flags, score_rank,
    grade_rank, hard_rule
) as (
    select
        supplier_final.*,
        case when supplier_final.final_score >= rules.cut_a then 1
            when supplier_final.final_score >= rules.cut_b then 2
            when supplier_final.final_score >= rules.cut_c then 3
            else 4 end,
        case when supplier_final.invoice_count < rules.min_invoices then 9
            else greatest(
                case when supplier_final.final_score >= rules.cut_a then 1
                    when supplier_final.final_score >= rules.cut_b then 2
                    when supplier_final.final_score >= rules.cut_c then 3
                    else 4 end,
                case when supplier_final.deduction_total <= 0 then 0
                    when supplier_final.deduction_total / supplier_final.due_total >= rules.deduction_share then 4
                    else 3 end,
                case when supplier_final.invoice_count < rules.a_min_invoices then 2 else 0 end) end,
        case when supplier_final.deduction_total <= 0 then null
            when supplier_final.deduction_total / supplier_final.due_total >= rules.deduction_share
            then 'DEDUCTION_OVERDUE_5PCT_OR_MORE'
            else 'DEDUCTION_OVERDUE_SMALL' end
    from supplier_final
    cross join rules
    limit 100000000
),

-- STEP 20 Split the four check days apart
grade_now (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend,
    rfm_score, trend_points, final_score, behavior_pattern, watch_flags, score_rank,
    grade_rank, hard_rule
) as (
    select supplier_grade.* from supplier_grade where supplier_grade.snapshot_name = 'NOW'
    limit 100000000
),
grade_d7 (supplier_id, grade_rank) as (
    select supplier_grade.supplier_id,
        supplier_grade.grade_rank from supplier_grade where supplier_grade.snapshot_name = 'D7'
    limit 100000000
),
grade_d14 (supplier_id, grade_rank) as (
    select supplier_grade.supplier_id,
        supplier_grade.grade_rank from supplier_grade where supplier_grade.snapshot_name = 'D14'
    limit 100000000
),
grade_d30 (supplier_id, grade_rank, final_score) as (
    select supplier_grade.supplier_id, supplier_grade.grade_rank,
        supplier_grade.final_score from supplier_grade where supplier_grade.snapshot_name = 'D30'
    limit 100000000
),

-- STEP 21 Hold rule (hysteresis): official grade = worst of NOW, D7, D14.
--         Downgrades apply at once; an upgrade needs 14 clean days. Stops grade flicker.
grade_hold (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend,
    rfm_score, trend_points, final_score, behavior_pattern, watch_flags, score_rank,
    grade_rank, hard_rule, grade_d7_rank, grade_d14_rank, grade_d30_rank, final_score_d30,
    official_rank
) as (
    select
        grade_now.*,
        grade_d7.grade_rank,
        grade_d14.grade_rank,
        grade_d30.grade_rank,
        grade_d30.final_score,
        case when grade_now.grade_rank = 9 then 9
            else greatest(
                grade_now.grade_rank,
                coalesce(case when grade_d7.grade_rank = 9 then null else grade_d7.grade_rank end, grade_now.grade_rank),
                coalesce(case when grade_d14.grade_rank = 9 then null else grade_d14.grade_rank end,
                    grade_now.grade_rank))
        end
    from grade_now
    left join grade_d7 on grade_d7.supplier_id = grade_now.supplier_id
    left join grade_d14 on grade_d14.supplier_id = grade_now.supplier_id
    left join grade_d30 on grade_d30.supplier_id = grade_now.supplier_id
    limit 100000000
),

-- STEP 22 Action ladder: 5 stop and collect | 4 collect now | 3 reduce and watch |
--         2 hold limit | 1 eligible for higher limit | 0 not rated
grade_action (
    snapshot_name, supplier_id, invoice_count, due_total, oldest_unpaid_days, on_time_percent,
    repay_quality, on_time_amount_percent, unpaid_total, deduction_total, days_since_payment, late_invoice_percent,
    avg_delay_when_late, avg_delay_weighted, max_delay_days, dpd_0, dpd_1_3, dpd_4_6,
    dpd_7_9, dpd_10_14, dpd_15_plus, last5_count, last5_late, recent_count,
    recent_serious, older_count, older_serious, split_payment_percent, retailer_count, recent_due,
    previous_due, within_grace_percent_weighted, repay_quality_weighted, old_unpaid_total, old_unpaid_count, unpaid_7plus,
    late_open_count, late_cured_percent, port_within_grace_percent, port_repay_quality, credibility_percent, confidence,
    within_grace_percent_used, repay_quality_used, top_retailer_percent, late_retailer_count, late_retailer_percent,
    volume_change_percent,
    recent_serious_percent, older_serious_percent, r_score, f_score, m_score, trend,
    rfm_score, trend_points, final_score, behavior_pattern, watch_flags, score_rank,
    grade_rank, hard_rule, grade_d7_rank, grade_d14_rank, grade_d30_rank, final_score_d30,
    official_rank, not_due_outstanding, due_next_7_days, due_next_15_days, action_level
) as (
    select
        grade_hold.*,
        coalesce(supplier_exposure.not_due_outstanding, 0),
        coalesce(supplier_exposure.due_next_7_days, 0),
        coalesce(supplier_exposure.due_next_15_days, 0),
        case when grade_hold.official_rank = 4 then 5
            when grade_hold.deduction_total > 0 or grade_hold.oldest_unpaid_days >= rules.par_days then 4
            when grade_hold.official_rank = 9 then 0
            when grade_hold.official_rank = 3 or grade_hold.trend = 'WORSENING'
            or (grade_hold.last5_count = 5 and grade_hold.last5_late = 5) then 3
            when grade_hold.official_rank = 2
            or grade_hold.confidence <> 'HIGH'
            or grade_hold.late_invoice_percent >= rules.minor_late_percent
            then 2
            else 1 end
    from grade_hold
    left join supplier_exposure on supplier_exposure.supplier_id = grade_hold.supplier_id
    cross join rules
    limit 100000000
),

-- STEP 23 Business output: grade letter, segment, action + reason, call priority,
--         hold note, plain-English reason, grade history, PAR %, expected shortfall
grade_compare (
    supplier_id, grade, segment, suggested_action, action_reason, priority_rank,
    grade_note, raw_grade, final_score, score_change_30d, rfm_score, rfm_code,
    r_score, f_score, m_score, confidence, credibility_percent, trend,
    trend_points, behavior_pattern, watch_flags, reason, grade_7d_ago, grade_14d_ago,
    grade_30d_ago, final_score_30d_ago, grade_change, grade_rank, total_outstanding, unpaid_total,
    par_1_percent, par_7_percent, par_15_percent, deduction_total, old_unpaid_total, old_unpaid_count,
    not_due_outstanding, due_next_7_days, due_next_15_days, expected_shortfall_15d, portfolio_share_percent, due_total,
    invoice_count, dpd_0, dpd_1_3, dpd_4_6, dpd_7_9, dpd_10_14,
    dpd_15_plus, late_invoice_percent, avg_delay_when_late, avg_delay_weighted, max_delay_days, late_open_count,
    late_cured_percent, last5_late, recent_serious_percent, older_serious_percent, oldest_unpaid_days, on_time_percent,
    within_grace_percent_used, repay_quality, repay_quality_used, on_time_amount_percent, days_since_payment,
    split_payment_percent,
    retailer_count, top_retailer_percent, late_retailer_count, late_retailer_percent, volume_change_percent, hard_rule
) as (
    select
        grade_action.supplier_id,
        case grade_action.official_rank
            when 1 then 'A'
            when 2 then 'B'
            when 3 then 'C'
            when 4 then 'D'
            when 9 then 'NR'
            else null
        end,
        case grade_action.official_rank
            when 1 then 'CHAMPION'
            when 2 then 'STEADY'
            when 3 then 'WATCHLIST'
            when 4 then 'HIGH_RISK'
            else 'NOT_RATED'
        end,
        case grade_action.action_level
            when 5 then 'STOP_NEW_LIMIT_AND_COLLECT'
            when 4 then 'COLLECT_NOW'
            when 3 then 'REDUCE_LIMIT_AND_WATCH'
            when 2 then 'HOLD_LIMIT'
            when 1 then 'ELIGIBLE_FOR_HIGHER_LIMIT'
            else 'NOT_RATED' end,
        case grade_action.action_level
            when 5
            then concat('Grade D. ', round(grade_action.unpaid_total), ' taka unpaid, ',
                round(grade_action.deduction_total), ' taka past 15 days')
            when 4
            then concat(round(grade_action.deduction_total), ' taka past 15 days, oldest unpaid invoice is ',
                grade_action.oldest_unpaid_days, ' days overdue, ', round(grade_action.unpaid_total),
                ' taka unpaid in total')
            when 3 then concat_ws(', ',
                case when grade_action.official_rank = 3 then 'Grade C' end,
                case when grade_action.trend = 'WORSENING' then 'trend is worsening' end,
                case
                    when grade_action.last5_count = 5 and grade_action.last5_late = 5 then 'last 5 invoices were all late'
                end)
            when 2
            then case
                when grade_action.official_rank = 1 and grade_action.confidence <> 'HIGH'
                then concat('Grade A but confidence is ', grade_action.confidence,
                    ', keep the limit until more invoices')
                when grade_action.official_rank = 1
                then concat('Grade A but ', grade_action.late_invoice_percent,
                    ' percent of invoices were paid late (1 day or more), keep the limit')
                when grade_action.score_rank = 1 and grade_action.grade_rank = 2
                then concat('Score is A level but only ', grade_action.invoice_count,
                    ' invoices, keep the limit until ', rules.a_min_invoices, ' invoices')
                else 'Grade B, steady' end
            when 1 then 'Grade A, confidence HIGH, trend not worsening'
            else 'Not enough invoices to grade yet' end,
        -- priority_rank: who the collection team calls first
        row_number() over (order by grade_action.action_level desc, grade_action.deduction_total desc,
            grade_action.unpaid_total desc, grade_action.supplier_id),
        case when grade_action.official_rank <> grade_action.grade_rank
            then concat('Raw grade today is ',
                case grade_action.grade_rank
                    when 1 then 'A'
                    when 2 then 'B'
                    when 3 then 'C'
                    when 4 then 'D'
                    when 9 then 'NR'
                    else null
                end,
                ', but held at ',
                case grade_action.official_rank
                    when 1 then 'A'
                    when 2 then 'B'
                    when 3 then 'C'
                    when 4 then 'D'
                    when 9 then 'NR'
                    else null
                end,
                ' until it stays ',
                case grade_action.grade_rank
                    when 1 then 'A'
                    when 2 then 'B'
                    when 3 then 'C'
                    when 4 then 'D'
                    when 9 then 'NR'
                    else null
                end,
                ' or better for ', rules.hold_days_2, ' days')
        end,
        case grade_action.grade_rank
            when 1 then 'A'
            when 2 then 'B'
            when 3 then 'C'
            when 4 then 'D'
            when 9 then 'NR'
            else null
        end,
        grade_action.final_score,
        case
            when grade_action.final_score_d30 is not null
            then round(grade_action.final_score - grade_action.final_score_d30, 2)
        end,
        grade_action.rfm_score,
        concat(format(grade_action.r_score, 1), '-', format(grade_action.f_score, 1), '-', format(grade_action.m_score, 1)),
        grade_action.r_score,
        grade_action.f_score,
        grade_action.m_score,
        grade_action.confidence,
        grade_action.credibility_percent,
        grade_action.trend,
        grade_action.trend_points,
        grade_action.behavior_pattern,
        grade_action.watch_flags,
        case when grade_action.grade_rank = 9
            then concat('Only ', grade_action.invoice_count, ' invoices in the last 90 days, need at least 10 to grade')
            else concat_ws(' | ',
                case
                    when grade_action.r_score <= 2
                    then concat('R weak: oldest unpaid invoice is ', grade_action.oldest_unpaid_days, ' days overdue')
                end,
                case
                    when grade_action.f_score <= 2
                    then concat('F weak: only ', grade_action.within_grace_percent_used,
                        ' percent of invoices were paid within ', rules.edge_1,
                        ' days of the due date (recent invoices count more)')
                end,
                case
                    when grade_action.m_score <= 2
                    then concat('M weak: money-weighted repayment quality (recent invoices count more) is ',
                        grade_action.repay_quality_used, ' out of 100')
                end,
                case when grade_action.trend = 'WORSENING'
                    then concat('Trend worsening: ', grade_action.recent_serious_percent,
                        ' percent of last 30 days invoices were 4+ days late vs ', grade_action.older_serious_percent,
                        ' percent before (score ', grade_action.trend_points, ')')
                end,
                case when grade_action.trend = 'IMPROVING'
                    then concat('Trend improving: ', grade_action.recent_serious_percent,
                        ' percent of last 30 days invoices were 4+ days late vs ', grade_action.older_serious_percent,
                        ' percent before (score +', grade_action.trend_points, ')')
                end,
                case when grade_action.hard_rule is not null and grade_action.grade_rank > grade_action.score_rank
                    then concat('Hard rule: ', round(grade_action.deduction_total),
                        ' taka unpaid for 15 or more days, grade capped')
                end,
                case when grade_action.old_unpaid_count > 0
                    then concat(grade_action.old_unpaid_count, ' invoices older than 90 days are still unpaid (',
                        round(grade_action.old_unpaid_total), ' taka)')
                end,
                case
                    when grade_action.score_rank = 1
                    and grade_action.grade_rank = 2
                    and grade_action.invoice_count < rules.a_min_invoices
                    then concat('Score ', grade_action.final_score, ' is A level but only ',
                        grade_action.invoice_count, ' invoices, A needs at least ', rules.a_min_invoices,
                        ', so graded B')
                end,
                case when grade_action.confidence = 'LOW'
                    then 'Low confidence: few invoices, F and M are pulled toward the portfolio average' end,
                case
                    when grade_action.r_score > 2
                    and grade_action.f_score > 2
                    and grade_action.m_score > 2
                    and grade_action.trend <> 'WORSENING'
                    and (grade_action.hard_rule is null or grade_action.grade_rank = grade_action.score_rank)
                    then 'No weak area' end) end,
        case grade_action.grade_d7_rank
            when 1 then 'A'
            when 2 then 'B'
            when 3 then 'C'
            when 4 then 'D'
            when 9 then 'NR'
            else null
        end,
        case grade_action.grade_d14_rank
            when 1 then 'A'
            when 2 then 'B'
            when 3 then 'C'
            when 4 then 'D'
            when 9 then 'NR'
            else null
        end,
        case grade_action.grade_d30_rank
            when 1 then 'A'
            when 2 then 'B'
            when 3 then 'C'
            when 4 then 'D'
            when 9 then 'NR'
            else null
        end,
        grade_action.final_score_d30,
        case when grade_action.grade_d30_rank is null then 'NEW'
            when grade_action.official_rank = grade_action.grade_d30_rank then 'SAME'
            when grade_action.grade_d30_rank = 9 then 'RATED'
            when grade_action.official_rank = 9 then 'UNRATED'
            when grade_action.official_rank < grade_action.grade_d30_rank then 'UPGRADE'
            else 'DOWNGRADE' end,
        grade_action.official_rank,
        grade_action.unpaid_total + grade_action.not_due_outstanding,
        grade_action.unpaid_total,
        -- PAR 1 / 7 / 15: share of total outstanding that is 1+, 7+ and 15+ days past due
        case
            when grade_action.unpaid_total + grade_action.not_due_outstanding > 0
            then round(100 * grade_action.unpaid_total
                / (grade_action.unpaid_total + grade_action.not_due_outstanding),
                1)
        end,
        case
            when grade_action.unpaid_total + grade_action.not_due_outstanding > 0
            then round(100 * grade_action.unpaid_7plus
                / (grade_action.unpaid_total + grade_action.not_due_outstanding),
                1)
        end,
        case
            when grade_action.unpaid_total + grade_action.not_due_outstanding > 0
            then round(100 * grade_action.deduction_total
                / (grade_action.unpaid_total + grade_action.not_due_outstanding),
                1)
        end,
        grade_action.deduction_total,
        grade_action.old_unpaid_total,
        grade_action.old_unpaid_count,
        grade_action.not_due_outstanding,
        grade_action.due_next_7_days,
        grade_action.due_next_15_days,
        -- expected shortfall: money due in 15 days x (100 - repayment quality)
        round(grade_action.due_next_15_days * (100 - grade_action.repay_quality_used) / 100, 0),
        round(100 * grade_action.due_total / sum(grade_action.due_total) over (), 1),
        grade_action.due_total,
        grade_action.invoice_count,
        grade_action.dpd_0,
        grade_action.dpd_1_3,
        grade_action.dpd_4_6,
        grade_action.dpd_7_9,
        grade_action.dpd_10_14,
        grade_action.dpd_15_plus,
        grade_action.late_invoice_percent,
        grade_action.avg_delay_when_late,
        grade_action.avg_delay_weighted,
        grade_action.max_delay_days,
        grade_action.late_open_count,
        grade_action.late_cured_percent,
        grade_action.last5_late,
        grade_action.recent_serious_percent,
        grade_action.older_serious_percent,
        grade_action.oldest_unpaid_days,
        grade_action.on_time_percent,
        grade_action.within_grace_percent_used,
        grade_action.repay_quality,
        grade_action.repay_quality_used,
        grade_action.on_time_amount_percent,
        grade_action.days_since_payment,
        grade_action.split_payment_percent,
        grade_action.retailer_count,
        grade_action.top_retailer_percent,
        grade_action.late_retailer_count,
        grade_action.late_retailer_percent,
        grade_action.volume_change_percent,
        grade_action.hard_rule
    from grade_action
    cross join rules
),

-- STEP 24 New suppliers: exposure exists but no invoice has fallen due yet -> NR rows
graded_supplier (supplier_id, graded_count) as (
    select
        invoice_result.supplier_id,
        count(*) over ()
    from invoice_result
    where invoice_result.snapshot_name = 'NOW'
    group by invoice_result.supplier_id
),

-- STEP 25 Graded suppliers + new suppliers in one list (one collation for the union)
grade_compare_all (
    supplier_id, grade, segment, suggested_action, action_reason, priority_rank,
    grade_note, raw_grade, final_score, score_change_30d, rfm_score, rfm_code,
    r_score, f_score, m_score, confidence, credibility_percent, trend,
    trend_points, behavior_pattern, watch_flags, reason, grade_7d_ago, grade_14d_ago,
    grade_30d_ago, final_score_30d_ago, grade_change, grade_rank, total_outstanding, unpaid_total,
    par_1_percent, par_7_percent, par_15_percent, deduction_total, old_unpaid_total, old_unpaid_count,
    not_due_outstanding, due_next_7_days, due_next_15_days, expected_shortfall_15d, portfolio_share_percent, due_total,
    invoice_count, dpd_0, dpd_1_3, dpd_4_6, dpd_7_9, dpd_10_14,
    dpd_15_plus, late_invoice_percent, avg_delay_when_late, avg_delay_weighted, max_delay_days, late_open_count,
    late_cured_percent, last5_late, recent_serious_percent, older_serious_percent, oldest_unpaid_days, on_time_percent,
    within_grace_percent_used, repay_quality, repay_quality_used, on_time_amount_percent, days_since_payment,
    split_payment_percent,
    retailer_count, top_retailer_percent, late_retailer_count, late_retailer_percent, volume_change_percent, hard_rule
) as (
    select
        grade_compare.supplier_id,
        convert(grade_compare.grade using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.segment using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.suggested_action using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.action_reason using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.priority_rank,
        convert(grade_compare.grade_note using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.raw_grade using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.final_score,
        grade_compare.score_change_30d,
        grade_compare.rfm_score,
        convert(grade_compare.rfm_code using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.r_score,
        grade_compare.f_score,
        grade_compare.m_score,
        convert(grade_compare.confidence using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.credibility_percent,
        convert(grade_compare.trend using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.trend_points,
        convert(grade_compare.behavior_pattern using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.watch_flags using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.reason using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.grade_7d_ago using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.grade_14d_ago using utf8mb4) collate utf8mb4_unicode_ci,
        convert(grade_compare.grade_30d_ago using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.final_score_30d_ago,
        convert(grade_compare.grade_change using utf8mb4) collate utf8mb4_unicode_ci,
        grade_compare.grade_rank,
        grade_compare.total_outstanding,
        grade_compare.unpaid_total,
        grade_compare.par_1_percent,
        grade_compare.par_7_percent,
        grade_compare.par_15_percent,
        grade_compare.deduction_total,
        grade_compare.old_unpaid_total,
        grade_compare.old_unpaid_count,
        grade_compare.not_due_outstanding,
        grade_compare.due_next_7_days,
        grade_compare.due_next_15_days,
        grade_compare.expected_shortfall_15d,
        grade_compare.portfolio_share_percent,
        grade_compare.due_total,
        grade_compare.invoice_count,
        grade_compare.dpd_0,
        grade_compare.dpd_1_3,
        grade_compare.dpd_4_6,
        grade_compare.dpd_7_9,
        grade_compare.dpd_10_14,
        grade_compare.dpd_15_plus,
        grade_compare.late_invoice_percent,
        grade_compare.avg_delay_when_late,
        grade_compare.avg_delay_weighted,
        grade_compare.max_delay_days,
        grade_compare.late_open_count,
        grade_compare.late_cured_percent,
        grade_compare.last5_late,
        grade_compare.recent_serious_percent,
        grade_compare.older_serious_percent,
        grade_compare.oldest_unpaid_days,
        grade_compare.on_time_percent,
        grade_compare.within_grace_percent_used,
        grade_compare.repay_quality,
        grade_compare.repay_quality_used,
        grade_compare.on_time_amount_percent,
        grade_compare.days_since_payment,
        grade_compare.split_payment_percent,
        grade_compare.retailer_count,
        grade_compare.top_retailer_percent,
        grade_compare.late_retailer_count,
        grade_compare.late_retailer_percent,
        grade_compare.volume_change_percent,
        convert(grade_compare.hard_rule using utf8mb4) collate utf8mb4_unicode_ci
    from grade_compare
    union all
    select
        supplier_exposure.supplier_id,
        convert('NR' using utf8mb4) collate utf8mb4_unicode_ci,
        convert('NOT_RATED' using utf8mb4) collate utf8mb4_unicode_ci,
        convert('NOT_RATED' using utf8mb4) collate utf8mb4_unicode_ci,
        convert(concat('New supplier: no invoice has fallen due in the last 90 days yet, ',
            round(supplier_exposure.not_due_outstanding), ' taka not yet due') using utf8mb4) collate utf8mb4_unicode_ci,
        (select max(graded_supplier.graded_count) from graded_supplier)
        + row_number() over (order by supplier_exposure.not_due_outstanding desc, supplier_exposure.supplier_id),
        convert(null using utf8mb4) collate utf8mb4_unicode_ci,
        convert('NR' using utf8mb4) collate utf8mb4_unicode_ci,
        null,
        null,
        null,
        convert(null using utf8mb4) collate utf8mb4_unicode_ci,
        null,
        null,
        null,
        convert('NOT_RATED' using utf8mb4) collate utf8mb4_unicode_ci,
        null,
        convert('NOT_ENOUGH_DATA' using utf8mb4) collate utf8mb4_unicode_ci,
        0,
        convert('NOT_ENOUGH_DATA' using utf8mb4) collate utf8mb4_unicode_ci,
        convert('NEW_SUPPLIER_EXPOSURE_ONLY' using utf8mb4) collate utf8mb4_unicode_ci,
        convert('No invoice has fallen due in the last 90 days yet, so there is no repayment history to grade' using utf8mb4) collate utf8mb4_unicode_ci,
        convert(null using utf8mb4) collate utf8mb4_unicode_ci,
        convert(null using utf8mb4) collate utf8mb4_unicode_ci,
        convert(null using utf8mb4) collate utf8mb4_unicode_ci,
        null,
        convert('NEW' using utf8mb4) collate utf8mb4_unicode_ci,
        9,
        supplier_exposure.not_due_outstanding,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        supplier_exposure.not_due_outstanding,
        supplier_exposure.due_next_7_days,
        supplier_exposure.due_next_15_days,
        null,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        null,
        null,
        null,
        null,
        0,
        null,
        0,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        null,
        0,
        0,
        null,
        0,
        null,
        null,
        convert(null using utf8mb4) collate utf8mb4_unicode_ci
    from supplier_exposure
    where supplier_exposure.not_due_outstanding > 0
        and supplier_exposure.supplier_id not in (select graded_supplier.supplier_id from graded_supplier)
),

-- STEP 26 Written-off invoices (closed but not fully paid). Reported separately and
--         still counted as unpaid in the grade.
collection_total (invoice_id, paid_all) as (
    select
        collection_day.invoice_id,
        sum(collection_day.paid_amount)
    from collection_day
    group by collection_day.invoice_id
),
written_off_invoice (invoice_id) as (
    select
        invoices.id
    from invoices
    left join collection_total on collection_total.invoice_id = invoices.id
    where invoices.deleted_at is null
        and invoices.repayment_status = 'closed'
        and coalesce(invoices.collectible_amount, 0) - coalesce(collection_total.paid_all, 0) >= 1
),
supplier_writeoff (supplier_id, written_off_count, written_off_total, written_off_15plus_total) as (
    select
        invoice_result.supplier_id,
        count(*),
        sum(invoice_result.unpaid_amount),
        sum(case when invoice_result.unpaid_days >= rules.deduction_dpd then invoice_result.unpaid_amount else 0 end)
    from invoice_result
    join written_off_invoice on written_off_invoice.invoice_id = invoice_result.invoice_id
    cross join rules
    where invoice_result.snapshot_name = 'NOW'
        and invoice_result.unpaid_amount > 0
    group by invoice_result.supplier_id
)

-- STEP 27 Final output: 79 columns, sorted by grade (A first, NR last), then score
select
    grade_compare_all.supplier_id,
    grade_compare_all.grade,
    grade_compare_all.segment,
    grade_compare_all.suggested_action,
    grade_compare_all.action_reason,
    grade_compare_all.priority_rank,
    grade_compare_all.grade_note,
    grade_compare_all.raw_grade,
    grade_compare_all.final_score,
    grade_compare_all.score_change_30d,
    grade_compare_all.rfm_score,
    grade_compare_all.rfm_code,
    grade_compare_all.r_score,
    grade_compare_all.f_score,
    grade_compare_all.m_score,
    grade_compare_all.confidence,
    grade_compare_all.credibility_percent,
    grade_compare_all.trend,
    grade_compare_all.trend_points,
    grade_compare_all.behavior_pattern,
    grade_compare_all.watch_flags,
    grade_compare_all.reason,
    grade_compare_all.grade_7d_ago,
    grade_compare_all.grade_14d_ago,
    grade_compare_all.grade_30d_ago,
    grade_compare_all.final_score_30d_ago,
    grade_compare_all.grade_change,
    grade_compare_all.total_outstanding,
    grade_compare_all.unpaid_total,
    grade_compare_all.par_1_percent,
    grade_compare_all.par_7_percent,
    grade_compare_all.par_15_percent,
    grade_compare_all.deduction_total,
    grade_compare_all.old_unpaid_total,
    grade_compare_all.old_unpaid_count,
    grade_compare_all.not_due_outstanding,
    grade_compare_all.due_next_7_days,
    grade_compare_all.due_next_15_days,
    grade_compare_all.expected_shortfall_15d,
    grade_compare_all.portfolio_share_percent,
    grade_compare_all.due_total,
    grade_compare_all.invoice_count,
    grade_compare_all.dpd_0,
    grade_compare_all.dpd_1_3,
    grade_compare_all.dpd_4_6,
    grade_compare_all.dpd_7_9,
    grade_compare_all.dpd_10_14,
    grade_compare_all.dpd_15_plus,
    grade_compare_all.late_invoice_percent,
    grade_compare_all.avg_delay_when_late,
    grade_compare_all.avg_delay_weighted,
    grade_compare_all.max_delay_days,
    grade_compare_all.late_open_count,
    grade_compare_all.late_cured_percent,
    grade_compare_all.last5_late,
    grade_compare_all.recent_serious_percent,
    grade_compare_all.older_serious_percent,
    grade_compare_all.oldest_unpaid_days,
    grade_compare_all.on_time_percent,
    grade_compare_all.within_grace_percent_used,
    grade_compare_all.repay_quality,
    grade_compare_all.repay_quality_used,
    grade_compare_all.on_time_amount_percent,
    grade_compare_all.days_since_payment,
    grade_compare_all.split_payment_percent,
    grade_compare_all.retailer_count,
    grade_compare_all.top_retailer_percent,
    grade_compare_all.late_retailer_count,
    grade_compare_all.late_retailer_percent,
    grade_compare_all.volume_change_percent,
    grade_compare_all.hard_rule,
    (select as_of_dates.as_of_date from as_of_dates where as_of_dates.snapshot_name = 'NOW') as as_of_date,
    round(rules.weight_r * (grade_compare_all.r_score - 1) / 4 * 100, 1) as r_points,
    round(rules.weight_f * (grade_compare_all.f_score - 1) / 4 * 100, 1) as f_points,
    round(rules.weight_m * (grade_compare_all.m_score - 1) / 4 * 100, 1) as m_points,
    coalesce(supplier_writeoff.written_off_count, 0) as written_off_count,
    coalesce(supplier_writeoff.written_off_total, 0) as written_off_total,
    coalesce(supplier_writeoff.written_off_15plus_total, 0) as written_off_15plus_total,
    -- explanation_summary: a multi-line, plain-English report card for each supplier
    case when grade_compare_all.watch_flags = 'NEW_SUPPLIER_EXPOSURE_ONLY' then
        convert(concat_ws(char(10 using utf8mb4),
            concat('Supplier ', grade_compare_all.supplier_id, ' | Grade NR (new supplier) | no repayment history yet'),
            concat('No invoice has fallen due in the last ', rules.window_days, ' days, so there is no score.'),
            concat('Money: ', coalesce(format(grade_compare_all.not_due_outstanding, 0), 'n/a'),
                ' taka outstanding, not due yet. ', coalesce(format(grade_compare_all.due_next_7_days, 0), 'n/a'),
                ' taka falls due in ', rules.outlook_days_1, ' days, ',
                coalesce(format(grade_compare_all.due_next_15_days, 0), 'n/a'), ' taka in ', rules.outlook_days_2, ' days.'),
            'Action: NOT_RATED. Watch: NEW_SUPPLIER_EXPOSURE_ONLY.') using utf8mb4) collate utf8mb4_unicode_ci
        else
        convert(concat_ws(char(10 using utf8mb4),
            case when grade_compare_all.grade_rank = 9
                then concat('Supplier ', grade_compare_all.supplier_id, ' | Grade NR (not rated) | ',
                    grade_compare_all.invoice_count, ' invoices in the last ', rules.window_days, ' days')
                else concat('Supplier ', grade_compare_all.supplier_id, ' | Grade ', grade_compare_all.grade, ' (',
                    grade_compare_all.segment, ') | Score ', coalesce(format(grade_compare_all.final_score, 1), 'n/a'),
                    ' of 100 | Confidence ', grade_compare_all.confidence, ' (', grade_compare_all.invoice_count,
                    ' invoices)')
            end,
            case when grade_compare_all.grade_rank = 9 then
                concat('Not rated: only ', grade_compare_all.invoice_count, ' invoices in the last ', rules.window_days,
                    ' days, ', rules.min_invoices, ' are needed. No score is given.')
                else
                concat('Marks: R ',
                    coalesce(format(rules.weight_r * (grade_compare_all.r_score - 1) / 4 * 100, 1), 'n/a'), ' of ',
                    format(rules.weight_r * 100, 0),
                    ' + F ', coalesce(format(rules.weight_f * (grade_compare_all.f_score - 1) / 4 * 100, 1), 'n/a'),
                    ' of ', format(rules.weight_f * 100, 0),
                    ' + M ', coalesce(format(rules.weight_m * (grade_compare_all.m_score - 1) / 4 * 100, 1), 'n/a'),
                    ' of ', format(rules.weight_m * 100, 0),
                    ' + trend ',
                    case
                        when grade_compare_all.trend_points > 0 then concat('+', grade_compare_all.trend_points)
                        else grade_compare_all.trend_points
                    end,
                    ' = ', coalesce(format(grade_compare_all.final_score, 1), 'n/a')) end,
            case when grade_compare_all.grade_rank = 9 then null
                when grade_compare_all.unpaid_total <= 0
                then concat('R (money stuck now): nothing is unpaid past its due date, so full marks.')
                when grade_compare_all.oldest_unpaid_days >= rules.deduction_dpd
                then concat('R (money stuck now): the oldest unpaid invoice is ', grade_compare_all.oldest_unpaid_days,
                    ' days past due. ', rules.deduction_dpd, ' days or more gives zero marks.')
                else concat('R (money stuck now): the oldest unpaid invoice is ',
                    grade_compare_all.oldest_unpaid_days, ' days past due. Nothing unpaid is full marks, ',
                    rules.deduction_dpd, ' days is zero.')
            end,
            case when grade_compare_all.grade_rank = 9 then null
                else concat('F (how often on time): ',
                    coalesce(format(grade_compare_all.within_grace_percent_used, 1), 'n/a'),
                    ' percent of invoices were paid within ', rules.edge_1,
                    ' days of the due date. ', coalesce(format(score_anchors.f_c5, 1), 'n/a'),
                    ' percent or more is full marks, ', coalesce(format(score_anchors.f_c1, 0), 'n/a'),
                    ' percent or less is zero marks.',
                    case
                        when grade_compare_all.credibility_percent < 70
                        then concat(' Only ', grade_compare_all.invoice_count,
                            ' invoices, so the figure is blended with the portfolio average.')
                        else ''
                    end)
            end,
            case when grade_compare_all.grade_rank = 9 then null
                else concat('M (money x delay): repayment quality ',
                    coalesce(format(grade_compare_all.repay_quality_used, 1), 'n/a'),
                    ' of 100. Each taka counts 100 percent if on time and less the later it comes (',
                    'zero if ', rules.edge_4 + 1, '+ days). ', coalesce(format(score_anchors.m_c5, 0), 'n/a'),
                    ' or more is full marks, ', coalesce(format(score_anchors.m_c1, 0), 'n/a'),
                    ' or less is zero marks.')
            end,
            case when grade_compare_all.grade_rank = 9 then null
                else case grade_compare_all.trend
                    when 'WORSENING'
                    then concat('Trend: worsening. ',
                        coalesce(format(grade_compare_all.recent_serious_percent, 0), 'n/a'), ' percent of the last ',
                        rules.recent_days, ' days invoices were ', rules.edge_1 + 1, '+ days late, against ',
                        coalesce(format(grade_compare_all.older_serious_percent, 0), 'n/a'), ' percent before. ',
                        grade_compare_all.trend_points, ' points.')
                    when 'IMPROVING'
                    then concat('Trend: improving. ',
                        coalesce(format(grade_compare_all.recent_serious_percent, 0), 'n/a'), ' percent of the last ',
                        rules.recent_days, ' days invoices were ', rules.edge_1 + 1, '+ days late, against ',
                        coalesce(format(grade_compare_all.older_serious_percent, 0), 'n/a'), ' percent before. +',
                        grade_compare_all.trend_points, ' points.')
                    when 'STABLE' then 'Trend: stable. 0 points.'
                    else concat('Trend: not enough invoices to compare (needs ', rules.trend_min_invoices,
                        ' in the last ', rules.recent_days, ' days and ', rules.trend_min_invoices,
                        ' before). 0 points.')
                end
            end,
            case when grade_compare_all.grade_rank = 9 then null
                else concat_ws(' ',
                    concat('Grade: score ', coalesce(format(grade_compare_all.final_score, 1), 'n/a'), ' gives ',
                        case (case
                            when grade_compare_all.final_score >= rules.cut_a then 1
                            when grade_compare_all.final_score >= rules.cut_b then 2
                            when grade_compare_all.final_score >= rules.cut_c then 3
                            else 4
                        end)
                            when 1 then 'A'
                            when 2 then 'B'
                            when 3 then 'C'
                            else 'D'
                        end,
                        ' (A ', rules.cut_a, '+, B ', rules.cut_b, '+, C ', rules.cut_c, '+).'),
                    case
                        when grade_compare_all.invoice_count < rules.a_min_invoices
                        and (case
                            when grade_compare_all.final_score >= rules.cut_a then 1
                            when grade_compare_all.final_score >= rules.cut_b then 2
                            when grade_compare_all.final_score >= rules.cut_c then 3
                            else 4
                        end) = 1
                        then concat('A needs ', rules.a_min_invoices, ' invoices, has ',
                            grade_compare_all.invoice_count, ', so capped at B.')
                    end,
                    case when grade_compare_all.deduction_total > 0
                        then concat('Hard rule: ', coalesce(format(grade_compare_all.deduction_total, 0), 'n/a'),
                            ' taka unpaid ', rules.deduction_dpd, '+ days is ',
                            coalesce(format(100 * grade_compare_all.deduction_total
                                / grade_compare_all.due_total,
                                1),
                                'n/a'),
                            ' percent of due money, ',
                            case
                                when grade_compare_all.deduction_total / grade_compare_all.due_total >= rules.deduction_share
                                then concat('which is ', format(100 * rules.deduction_share, 0), ' percent or more, so D.')
                                else concat('under ', format(100 * rules.deduction_share, 0),
                                    ' percent, so at most C.')
                            end)
                    end,
                    case
                        when grade_compare_all.grade_note is not null
                        then concat('Held: ', grade_compare_all.grade_note, '.')
                    end)
            end,
            concat_ws(' ',
                concat('Action: ', grade_compare_all.suggested_action, '. ', grade_compare_all.action_reason, '.'),
                case
                    when grade_compare_all.watch_flags is not null then concat('Watch: ', grade_compare_all.watch_flags, '.')
                end),
            concat_ws(' ',
                concat('Money: unpaid past due ', coalesce(format(grade_compare_all.unpaid_total, 0), 'n/a'), ' taka (',
                    rules.deduction_dpd, '+ days: ', coalesce(format(grade_compare_all.deduction_total, 0), 'n/a'),
                    '), not due yet ', coalesce(format(grade_compare_all.not_due_outstanding, 0), 'n/a'),
                    ', total outstanding ', coalesce(format(grade_compare_all.total_outstanding, 0), 'n/a'), ' taka.'),
                case when supplier_writeoff.written_off_count > 0
                    then concat('Written off (closed but unpaid): ', supplier_writeoff.written_off_count,
                        ' invoice(s), ', coalesce(format(supplier_writeoff.written_off_total, 0), 'n/a'),
                        ' taka, still counted as unpaid here.')
                end)
        ) using utf8mb4) collate utf8mb4_unicode_ci
    end as explanation_summary
from grade_compare_all
cross join rules
left join supplier_writeoff on supplier_writeoff.supplier_id = grade_compare_all.supplier_id
cross join score_anchors
order by grade_compare_all.grade_rank asc, grade_compare_all.final_score desc, grade_compare_all.priority_rank asc;
