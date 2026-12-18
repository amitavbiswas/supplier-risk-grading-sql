<!-- house-style -->
<div align="center">

<a href="https://amitavbiswas.github.io/work/supplier-risk-grading.html"><img src="screenshots/output-1.png" alt="Live result: grade, segment, action and reason for every supplier" width="100%"></a>

# Supplier Credit Risk Grading (SQL)

<p><b>One read-only MySQL query that grades every supplier A to D, says what to do with the credit limit, and explains why.</b></p>

<p><img src="https://img.shields.io/badge/MySQL-8-ffb547?style=flat-square&labelColor=070b1a&logo=mysql&logoColor=white" alt="MySQL 8">
<img src="https://img.shields.io/badge/Method-RFM-ffb547?style=flat-square&labelColor=070b1a" alt="Method RFM">
<img src="https://img.shields.io/badge/SQL-CTEs%20%2B%20window%20functions-ffb547?style=flat-square&labelColor=070b1a" alt="SQL CTEs + window functions">
<img src="https://img.shields.io/badge/BI-Metabase-ffb547?style=flat-square&labelColor=070b1a&logo=metabase&logoColor=white" alt="BI Metabase"></p>

<p><a href="https://amitavbiswas.github.io/work/supplier-risk-grading.html">Case study</a> &nbsp;·&nbsp; <a href="#how-a-grade-is-made">How a grade is made</a> &nbsp;·&nbsp; <a href="#run-it-yourself">Run it yourself</a> &nbsp;·&nbsp; <a href="COLUMNS.md">Columns</a></p>

</div>

---

Built by **Amitav Biswas**, Senior Data & BI Analyst, for a bank-funded embedded lending product in Bangladesh.

| | |
|---|---|
| **Output** | One row per supplier, 79 columns |
| **Grades** | A, B, C, D, and NR (not rated: too little history) |
| **Algorithm** | 27 commented steps, calculated at four points in time |
| **Inputs** | Three tables: invoices, disbursements, collections |
| **Footprint** | Read-only. No stored procedure, no Python, no table created |

## The problem

The lender finances invoices for small retailers. A retailer buys stock, the supplier is paid, and when the invoice falls due the money comes back **through the supplier**. So the party that decides whether the lender is repaid on time is the supplier, not the retailer.

The collections team had invoices and payments, but no shared answer to four questions:

- Which supplier do we call first today?
- Whose credit limit should stop, shrink, hold or grow?
- Is this supplier getting worse, or did it have one bad week?
- If a supplier asks "why am I a C?", what do we say?

The grade had to be simple to explain, built only from repayment behaviour, and checkable by hand.

## RFM, rebuilt for credit risk

RFM is normally a marketing tool: how recently, how often and how much a customer buys. Here the same three letters measure repayment. Each is scored from 1 (bad) to 5 (good).

| | Question | Input | Weight |
|---|---|---|---|
| **R** Recency | Is money stuck right now, and for how long? | Age of the oldest unpaid invoice | 30% |
| **F** Frequency | How often does this supplier pay on time? | Share of invoices paid within a 3-day grace period | 30% |
| **M** Monetary | How much of the money arrived, and how late? | Money multiplied by a delay weight | 40% |

M carries the most weight because the real risk is money, not invoice count. Each unit of currency earns points by how late it arrived:

| Days late | 0 | 1 to 3 | 4 to 6 | 7 to 9 | 10 to 14 | 15+ |
|---|---|---|---|---|---|---|
| Weight | 1.00 | 0.85 | 0.60 | 0.35 | 0.15 | 0.00 |

Unpaid money is weighted by its current age, so a debt loses value every few days until somebody collects it.

## How a grade is made

```mermaid
flowchart TD
    A[Invoices, disbursements, collections] --> B[Effective due date<br/>credit days, Fridays and holidays]
    B --> C[Delay of every payment and every unpaid balance]
    C --> D[R, F and M inputs per supplier<br/>recency weighted, blended with portfolio]
    D --> E[Smooth scores from 1 to 5]
    E --> F[RFM score plus trend = final score 0 to 100]
    F --> G[Raw grade<br/>score band, history cap, hard rule]
    G --> H[Official grade<br/>worst of today, 7 and 14 days ago]
    H --> I[Action, call priority, flags, written explanation]
```

### 1. Smooth scores instead of buckets

With buckets, one day can move a supplier a whole point. Here each input sits on a line between anchor points.

| Score | R: oldest unpaid (days) | F: paid within grace (%) | M: repayment quality |
|---|---|---|---|
| 5 | nothing unpaid | 98.5 | 95 |
| 4 | 2 | 95 | 85 |
| 3 | 5 | 89 | 72.5 |
| 2 | 10.5 | 77.5 | 57.5 |
| 1 | 15 or more | 35 | 25 |

### 2. Recent behaviour counts more

Each invoice is weighted `0.5 ^ (age / 30)`. An invoice due today counts 1, one from 30 days ago counts 0.5, one from 60 days ago counts 0.25.

### 3. Small samples are pulled to the average

A supplier with ten invoices can look perfect by luck. F and M are blended with the portfolio average, as in credibility theory:

```
used = (n × own + 5 × portfolio average) / (n + 5)
```

Ten invoices give the supplier's own record a weight of 67%. Thirty give it 86%.

### 4. Score, then trend

```
rfm_score   = 100 × ((0.30 × R + 0.30 × F + 0.40 × M) − 1) / 4
final_score = rfm_score + trend points (−3, 0 or +3), kept between 0 and 100
```

The trend compares the share of invoices paid 4+ days late in the last 30 days with the invoices before that. A gap of 15 points or more counts as a change, and each side needs at least 3 invoices.

### 5. Score bands, with rules the score cannot override

| Grade | Final score | Segment |
|---|---|---|
| **A** | 85 or more | CHAMPION |
| **B** | 60 to 84.99 | STEADY |
| **C** | 40 to 59.99 | WATCHLIST |
| **D** | below 40 | HIGH_RISK |
| **NR** | fewer than 10 invoices | NOT_RATED |

- **An A has to be earned.** Fewer than 15 invoices caps the grade at B.
- **Stuck money beats a good average.** Any money unpaid for 15+ days caps the grade at C. If it is 5% or more of the money due, the grade is D.

### 6. Fast to downgrade, slow to upgrade

The query calculates the grade as it stood **today, 7 days ago and 14 days ago**, using only payments known on each date. The official grade is the worst of the three. Bad news takes effect at once. Good news has to last 14 days.

| 14 days ago | 7 days ago | Today | Official grade |
|---|---|---|---|
| C | B | B | **C**, not proven yet |
| B | B | D | **D**, immediately |
| B | B | B | **B** |

If a supplier was not rated on one of the earlier days, that day is ignored. A fourth snapshot, 30 days back, feeds the change columns. No history table is needed: the past is rebuilt from raw payments each time.

### 7. From grade to action

Rules are checked from the top and the first match wins.

| Action | When |
|---|---|
| `STOP_NEW_LIMIT_AND_COLLECT` | Grade D |
| `COLLECT_NOW` | Money unpaid 15+ days, or the oldest unpaid invoice is 7+ days late |
| `NOT_RATED` | Grade NR |
| `REDUCE_LIMIT_AND_WATCH` | Grade C, or trend worsening, or the last 5 invoices all late |
| `HOLD_LIMIT` | Grade B, or fewer than 30 invoices, or 30%+ of invoices late |
| `ELIGIBLE_FOR_HIGHER_LIMIT` | None of the above |

`priority_rank` then orders the call list by action level, money unpaid 15+ days, and total unpaid money. Rank 1 is the first call of the day.

### 8. Every grade explains itself

`explanation_summary` writes the full reasoning for each supplier: which rule fired, what the inputs were and how the score was added up. A collections officer can answer "why am I a C?" without an analyst.

## Worked example

Illustrative numbers, not a real supplier.

| Step | Calculation | Result |
|---|---|---|
| History | 20 invoices in the window | confidence MEDIUM |
| R | nothing unpaid | 5.00 |
| F input | (20 × 92.5 + 5 × 90) / 25 = 92.0 | |
| F | 3 + (92 − 89) / (95 − 89) | 3.50 |
| M input | (20 × 77.5 + 5 × 90) / 25 = 80.0 | |
| M | 3 + (80 − 72.5) / (85 − 72.5) | 3.60 |
| RFM score | 100 × ((0.30 × 5.00 + 0.30 × 3.50 + 0.40 × 3.60) − 1) / 4 | 74.75 |
| Trend | worsening | −3 |
| **Final score** | 74.75 − 3 | **71.75** |
| **Grade** | 60 to 84.99, no cap applies | **B** |
| **Action** | trend is worsening | `REDUCE_LIMIT_AND_WATCH` |

The score alone says "steady". The action says "look closer", because the direction matters as much as the level.

## Output

Live result in Metabase. Only the supplier IDs are masked.

<table>
<tr>
<td width="50%" valign="top"><a href="screenshots/output-1.png"><img src="screenshots/output-1.png" alt="View 1: grade, segment, action and reason"></a><br><sub>View 1: grade, segment, action and reason</sub></td>
<td width="50%" valign="top"><a href="screenshots/output-2.png"><img src="screenshots/output-2.png" alt="View 2: RFM scores, final score, confidence and trend"></a><br><sub>View 2: RFM scores, final score, confidence and trend</sub></td>
</tr>
<tr>
<td width="50%" valign="top"><a href="screenshots/output-3.png"><img src="screenshots/output-3.png" alt="View 3: behaviour, watch flags and grade history"></a><br><sub>View 3: behaviour, watch flags and grade history</sub></td>
<td width="50%" valign="top"><a href="screenshots/output-4.png"><img src="screenshots/output-4.png" alt="View 4: portfolio at risk and upcoming dues"></a><br><sub>View 4: portfolio at risk and upcoming dues</sub></td>
</tr>
<tr>
<td width="50%" valign="top"><a href="screenshots/output-5.png"><img src="screenshots/output-5.png" alt="View 5: delay mix"></a><br><sub>View 5: delay mix</sub></td>
<td width="50%" valign="top"><a href="screenshots/output-6.png"><img src="screenshots/output-6.png" alt="View 6: score breakdown, write-offs and explanation"></a><br><sub>View 6: score breakdown, write-offs and explanation</sub></td>
</tr>
</table>

Two things to look for:

- **A high score with a low grade.** In view 2, a supplier scores 70 and is still a C. It pays almost everything on time, but one very old invoice is unpaid, so the hard rule applies.
- **An upgrade being held.** In view 1, a supplier whose raw grade is B today is officially still D, and `grade_note` says why.

## Run it yourself

You need MySQL 8. The sample data is made up, and its dates are relative to today.

```
mysql -u root -p < sample/sample_data.sql
mysql -u root -p supplier_risk_demo < supplier_risk_grading.sql
```

Each sample supplier is built to show one situation. `sample_scenario` holds the expected result.

| Supplier | Situation | Raw | Official | Action |
|---|---|---|---|---|
| 1 | 30 invoices, all paid on the due date | A | **A** | `ELIGIBLE_FOR_HIGHER_LIMIT` |
| 2 | Same perfect payer, only 14 invoices | B | **B** | `HOLD_LIMIT` |
| 3 | Same perfect payer, only 9 invoices | NR | **NR** | `NOT_RATED` |
| 4 | Every invoice paid 1 day late | A | **A** | `REDUCE_LIMIT_AND_WATCH` |
| 5 | Every invoice paid 5 days late | D | **D** | `STOP_NEW_LIMIT_AND_COLLECT` |
| 6 | 29 perfect, one small invoice unpaid for about 20 days | C | **C** | `COLLECT_NOW` |
| 7 | 15 perfect, 5 large invoices unpaid for 17+ days | D | **D** | `STOP_NEW_LIMIT_AND_COLLECT` |
| 8 | Used to pay 6 days late, perfect recently | B | **B** | `HOLD_LIMIT` |
| 9 | Used to be perfect, 6 days late recently | C | **C** | `REDUCE_LIMIT_AND_WATCH` |
| 10 | Perfect, but every invoice from one retailer | A | **A** | `ELIGIBLE_FOR_HIGHER_LIMIT` + concentration flag |
| 11 | Perfect, every invoice paid in two parts | A | **A** | `ELIGIBLE_FOR_HIGHER_LIMIT` + split payment flag |
| 12 | New supplier, nothing due yet | NR | **NR** | `NOT_RATED` |
| 13 | 29 perfect, one unpaid for about 120 days | C | **C** | `COLLECT_NOW` |
| 14 | 26 perfect, each paid at 120% | A | **A** | `HOLD_LIMIT` (overpaying earns nothing extra) |
| 15 | Paid 8 days late until 16 days ago, perfect since | C | **D** | `STOP_NEW_LIMIT_AND_COLLECT` (upgrade held) |
| 16 | 29 perfect, one closed with money still unpaid | C | **C** | `COLLECT_NOW` (shown as written off) |
| 17 | Never approved by head office | | | not in the output |

Suppliers 18 to 25 are ordinary good payers. They keep the portfolio average realistic.

The expected grade and action matched for every supplier on 71 simulated run dates across 13 months, on MySQL 8.0.44. Each run also checked that the delay buckets add up to the invoice count, that R, F and M points add up to the RFM score, and that the call ranking has no gaps or ties.

<details>
<summary>What <code>explanation_summary</code> writes for sample supplier 9</summary>

```
Supplier 9 | Grade C (WATCHLIST) | Score 41.9 of 100 | Confidence HIGH (30 invoices)
Marks: R 17.5 of 30 + F 2.6 of 30 + M 24.8 of 40 + trend -3 = 41.9
R (money stuck now): the oldest unpaid invoice is 4 days past due. Nothing unpaid is full marks, 15 days is zero.
F (how often on time): 50.0 percent of invoices were paid within 3 days of the due date. 98.5 percent or more is full marks, 35 percent or less is zero marks.
M (money x delay): repayment quality 78.5 of 100. Each taka counts 100 percent if on time and less the later it comes (zero if 15+ days). 95 or more is full marks, 25 or less is zero marks.
Trend: worsening. 92 percent of the last 30 days invoices were 4+ days late, against 0 percent before. -3 points.
Grade: score 41.9 gives C (A 85+, B 60+, C 40+).
Action: REDUCE_LIMIT_AND_WATCH. Grade C, trend is worsening, last 5 invoices were all late. Watch: TREND_WORSENING | LAST_5_ALL_LATE.
Money: unpaid past due 20,000 taka (15+ days: 0), not due yet 24,000, total outstanding 44,000 taka.
```

</details>

## Engineering log

The query went through ten versions. These are the changes that mattered; timings were measured during development.

| Version | Change | Why |
|---|---|---|
| v3 | Smooth scores, recency half-life, credibility blending, 14-day hold on upgrades | Grades jumped on small changes and small suppliers looked perfect |
| v6 | F redefined as "paid within 3 days" | F and M measured nearly the same thing. Their correlation fell from 0.92 to 0.57 |
| v7 | `explanation_summary` | Users asked why, not only what |
| v7.2 | Join rewrite | 3.0 s to 1.8 s. Without hash joins, from over 100 s to 1.8 s |
| v8.1 | Removed a supplier × supplier join | 16.5 s to 9.7 s on ten times the data |
| v9 | Only invoices approved by both the supplier and head office count | Unapproved invoices are not yet real debt |
| v10 | Fewer internal temporary tables | 1,044 to 203 tables, about 1,010 MB to 86 MB |

## Limits

- **It describes, it does not predict.** The cut-offs and weights are expert judgement, not fitted to defaults. An early back-test had too few bad cases to prove the grade either way, so the actions are advice for a person, not an automatic decision.
- **One-day delays count as late in `last5_late`.** A grade A supplier that always pays one day late is still told to be watched.
- **Written-off invoices still count as unpaid.** They are reported in their own columns, but they also keep pulling the grade down.
- **Moon-based holidays must be added by hand.** The calendar knows Fridays and fixed public holidays only.

## Files

| File | What it is |
|---|---|
| [`supplier_risk_grading.sql`](supplier_risk_grading.sql) | The full query, with comments on every step |
| [`COLUMNS.md`](COLUMNS.md) | Data dictionary for all 79 output columns |
| [`sample/sample_data.sql`](sample/sample_data.sql) | Tables and made-up data to run the query |

## Note on data

Table and column names are generalised. This repository holds no raw production data. The screenshots come from the live report, with only the supplier IDs masked. The worked example and the sample data are made up.

---

<div align="center">

<b>Amitav Biswas</b> · Senior Data &amp; BI Analyst · Dhaka, Bangladesh

<a href="https://amitavbiswas.github.io">Portfolio</a> &nbsp;·&nbsp; <a href="https://amitavbiswas.github.io/work/supplier-risk-grading.html">Case study</a> &nbsp;·&nbsp; <a href="https://www.linkedin.com/in/amitavbiswas/">LinkedIn</a> &nbsp;·&nbsp; <a href="https://github.com/amitavbiswas">More projects</a>

</div>
