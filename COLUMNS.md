# Output columns (data dictionary)

One row = one supplier. Amounts are in local currency.

- **Check day:** yesterday, because today's payments are not complete yet.
- **Window:** invoices that fell due in the last 90 days, plus older ones that are still unpaid (up to 365 days).
- **Effective due date:** start date + credit days, moved past Fridays and listed holidays.
- **Delay days:** for a paid invoice, how late the last payment came. For an unpaid one, its age since the effective due date.
- **Approved only:** invoices count once both the supplier and head office have approved them.
- **Paid:** collected amount + discount. Less than 1 unit of currency left counts as fully paid.

## Verdict and action

| Column | Meaning | How it is calculated |
|---|---|---|
| `supplier_id` | The supplier this row grades | From the disbursement linked to the invoice |
| `grade` | Official risk grade: A, B, C, D or NR | Worst raw grade of today, 7 and 14 days ago. NR if fewer than 10 invoices today |
| `segment` | The grade as a word | CHAMPION, STEADY, WATCHLIST, HIGH_RISK, NOT_RATED |
| `suggested_action` | What to do with the credit limit | First matching rule of the action ladder |
| `action_reason` | The rule that fired, with its key numbers | Text |
| `priority_rank` | Who to call first (1 = most urgent) | Ordered by action level, `deduction_total`, `unpaid_total`, `supplier_id` |
| `grade_note` | Why an upgrade is being held back | Blank unless `grade` and `raw_grade` differ |
| `raw_grade` | Grade from today's numbers only | Score band, then the history cap, then the hard rule |

## Scores

| Column | Meaning | How it is calculated |
|---|---|---|
| `final_score` | The 0 to 100 number behind the grade | `rfm_score` + `trend_points`, kept between 0 and 100 |
| `score_change_30d` | Score movement in 30 days (plus = better) | `final_score` − `final_score_30d_ago` |
| `rfm_score` | Score before the trend | 100 × ((0.30 R + 0.30 F + 0.40 M) − 1) / 4 |
| `rfm_code` | R, F and M at a glance, for example `5.0-3.5-3.6` | The three scores rounded to one decimal |
| `r_score` | Is money stuck now? (1 to 5) | From `oldest_unpaid_days`; 5 if nothing is unpaid |
| `f_score` | How often paid on time? (1 to 5) | From `within_grace_percent_used` |
| `m_score` | How much money came, how late? (1 to 5) | From `repay_quality_used` |
| `confidence` | How far to trust the grade | Invoices: 30+ HIGH, 15 to 29 MEDIUM, 10 to 14 LOW, fewer NOT_RATED |
| `credibility_percent` | Share of F and M that is the supplier's own record | 100 × n / (n + 5) |
| `trend` | WORSENING, IMPROVING, STABLE or NOT_ENOUGH_DATA | `recent_serious_percent` against `older_serious_percent`, gap of 15+ points |
| `trend_points` | Score effect of the trend | −3, 0 or +3 |

## Behaviour

| Column | Meaning | How it is calculated |
|---|---|---|
| `behavior_pattern` | Type of payer | First match: NOT_ENOUGH_DATA, SEVERE_NONPAYER, CHRONIC_LATE, OCCASIONAL_SEVERE, MINOR_LATE_HABIT, RELIABLE, MIXED |
| `watch_flags` | Warning signs, whatever the grade | OLD_UNPAID, TREND_WORSENING, LAST_5_ALL_LATE, RETAILER_CONCENTRATION, FAST_GROWTH, MANY_SPLIT_PAYMENTS, LOW_CONFIDENCE, NEW_SUPPLIER_EXPOSURE_ONLY |
| `reason` | Weak areas that pulled the score down | Text |

## History

| Column | Meaning | How it is calculated |
|---|---|---|
| `grade_7d_ago` | Raw grade 7 days ago | Rebuilt from payments known on that day |
| `grade_14d_ago` | Raw grade 14 days ago | Same |
| `grade_30d_ago` | Raw grade 30 days ago | Same |
| `final_score_30d_ago` | Final score 30 days ago | Same |
| `grade_change` | Movement in 30 days | NEW, RATED, UNRATED, UPGRADE, DOWNGRADE or SAME |

## Money position

| Column | Meaning | How it is calculated |
|---|---|---|
| `total_outstanding` | Everything the supplier still owes | `unpaid_total` + `not_due_outstanding` |
| `unpaid_total` | Past due and not fully paid | Due amount − paid |
| `par_1_percent` | Portfolio at risk, 1+ days | `unpaid_total` / `total_outstanding` |
| `par_7_percent` | Portfolio at risk, 7+ days | Unpaid for 7+ days / `total_outstanding` |
| `par_15_percent` | Portfolio at risk, 15+ days | `deduction_total` / `total_outstanding` |
| `deduction_total` | Unpaid for 15+ days, when the bank deducts the money | Triggers the hard rule |
| `old_unpaid_total` | Unpaid for more than 90 days | Sum, up to 365 days old |
| `old_unpaid_count` | Invoices in `old_unpaid_total` | Count |
| `not_due_outstanding` | Owed but not due yet | Not part of the grade |
| `due_next_7_days` | Falls due within 7 days | Part of `not_due_outstanding` |
| `due_next_15_days` | Falls due within 15 days | Part of `not_due_outstanding` |
| `expected_shortfall_15d` | Rough estimate of late or missing money in the next 15 days | `due_next_15_days` × (100 − `repay_quality_used`) / 100 |
| `portfolio_share_percent` | Supplier's share of the whole book | `due_total` / `due_total` of all suppliers |
| `due_total` | Amount of all counted invoices | Sum |

## Delay profile

| Column | Meaning | How it is calculated |
|---|---|---|
| `invoice_count` | Invoices counted in the window | Drives NR, the A cap and confidence |
| `dpd_0` | Invoices on time | The six `dpd` buckets add up to `invoice_count` |
| `dpd_1_3` | 1 to 3 days late | Count |
| `dpd_4_6` | 4 to 6 days late | Count |
| `dpd_7_9` | 7 to 9 days late | Count |
| `dpd_10_14` | 10 to 14 days late | Count |
| `dpd_15_plus` | 15+ days late | Count |
| `late_invoice_percent` | Share of invoices late by 1+ day | Late invoices / `invoice_count` |
| `avg_delay_when_late` | Average delay of late invoices only | Blank if never late |
| `avg_delay_weighted` | Average delay where bigger invoices count more | Σ(amount × delay) / Σ amount |
| `max_delay_days` | Worst delay | Maximum |
| `late_open_count` | Late invoices still unpaid | Count |
| `late_cured_percent` | Late invoices that were later paid in full | Share of late invoices |
| `last5_late` | Late invoices among the latest 5 | 0 to 5 |
| `recent_serious_percent` | 4+ days late, due in the last 30 days | Share of those invoices |
| `older_serious_percent` | 4+ days late, due more than 30 days ago | Share of those invoices |
| `oldest_unpaid_days` | Age of the oldest unpaid invoice | 0 if nothing is unpaid; feeds R |
| `on_time_percent` | Fully paid with 0 days' delay | Information only |

## Quality inputs

| Column | Meaning | How it is calculated |
|---|---|---|
| `within_grace_percent_used` | Paid within 3 days; feeds F | Recency weighted, blended with the portfolio average |
| `repay_quality` | Money-weighted repayment quality | Σ points / Σ due amount; information only |
| `repay_quality_used` | Repayment quality that feeds M | Recency weighted, blended with the portfolio average |
| `on_time_amount_percent` | Share of money that arrived on time | On-time money / `due_total` |
| `days_since_payment` | Days since the last payment | Blank if none yet |
| `split_payment_percent` | Invoices paid on more than one day | Share of `invoice_count` |

## Retailers behind the supplier

| Column | Meaning | How it is calculated |
|---|---|---|
| `retailer_count` | Number of retailers | Distinct count |
| `top_retailer_percent` | Share of the biggest retailer | Largest retailer's due amount / `due_total` |
| `late_retailer_count` | Retailers with an invoice 4+ days late | Count |
| `late_retailer_percent` | The same as a share | `late_retailer_count` / `retailer_count` |
| `volume_change_percent` | Growth in invoice value | Last 30 days against the 30 days before |

## Rules, breakdown and explanation

| Column | Meaning | How it is calculated |
|---|---|---|
| `hard_rule` | Whether the 15-day rule applied | Blank, DEDUCTION_OVERDUE_SMALL, or DEDUCTION_OVERDUE_5PCT_OR_MORE |
| `as_of_date` | The check day the row describes | Yesterday |
| `r_points` | What R adds to `rfm_score` (0 to 30) | 30 × (R − 1) / 4 |
| `f_points` | What F adds to `rfm_score` (0 to 30) | 30 × (F − 1) / 4 |
| `m_points` | What M adds to `rfm_score` (0 to 40) | 40 × (M − 1) / 4 |
| `written_off_count` | Invoices closed with money still unpaid | Count; they still count as unpaid in the grade |
| `written_off_total` | Unpaid money on those invoices | Sum |
| `written_off_15plus_total` | The part that is 15+ days past due | Sum |
| `explanation_summary` | The full reasoning in plain English | Marks, R, F, M, trend, grade, action, money and write-offs |
