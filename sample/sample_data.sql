/* =====================================================================================
   SAMPLE DATA for supplier_risk_grading.sql                                    MySQL 8
   Everything here is made up. 17 suppliers each show one situation,
   and 8 ordinary good payers keep the portfolio average realistic.
   All dates are relative to today, so the results stay the same whenever you run it.

   Run this file first, then supplier_risk_grading.sql in the same database.
   ===================================================================================== */

create database if not exists supplier_risk_demo;
use supplier_risk_demo;

drop table if exists collections, disbursements, invoices, sample_plan, sample_working_day, sample_scenario;

-- the three tables the grading query reads -------------------------------------------

create table invoices (
    id                    int primary key,
    invoice_number        varchar(20) not null unique,
    retailer_id           int not null,
    funding_source        varchar(20) not null,      -- 'BANK_FUNDED' or 'OWN'
    bank_approved_at      datetime null,             -- credit clock starts here if bank funded
    delivery_date         datetime null,             -- credit clock starts here otherwise
    credit_tenure_days    int null,
    collectible_amount    decimal(14, 2) not null,
    last_payment_date     datetime null,
    repayment_status      varchar(20) not null,
    is_supplier_approved  tinyint not null,
    is_hq_approved        tinyint not null,
    deleted_at            datetime null
);

create table disbursements (
    id           int auto_increment primary key,
    invoice_ref  varchar(20) not null,               -- holds the invoice NUMBER, not the id
    supplier_id  int not null,
    deleted_at   datetime null,
    key (invoice_ref)
);

create table collections (
    id                int auto_increment primary key,
    invoice_id        int not null,                  -- holds invoices.id
    collected_at      datetime not null,
    collected_amount  decimal(14, 2) null,
    discount_amount   decimal(14, 2) null,
    deleted_at        datetime null,
    key (invoice_id)
);

-- the situations, with the result the query should give ------------------------------

create table sample_scenario (
    supplier_id      int primary key,
    situation        varchar(120) not null,
    expected_grade   varchar(2) null,                -- null = must not appear in the output
    expected_action  varchar(40) null
);

insert into sample_scenario values
    (1,  '30 invoices, all paid on the due date',                           'A',  'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (2,  'same perfect payer, only 14 invoices',                            'B',  'HOLD_LIMIT'),
    (3,  'same perfect payer, only 9 invoices',                             'NR', 'NOT_RATED'),
    (4,  '30 invoices, every one paid 1 day late',                          'A',  'REDUCE_LIMIT_AND_WATCH'),
    (5,  '30 invoices, every one paid 5 days late',                         'D',  'STOP_NEW_LIMIT_AND_COLLECT'),
    (6,  '29 perfect invoices and a small one unpaid for about 20 days',    'C',  'COLLECT_NOW'),
    (7,  '15 perfect invoices and 5 large ones unpaid for 17+ days',        'D',  'STOP_NEW_LIMIT_AND_COLLECT'),
    (8,  'used to pay 6 days late, perfect for the last 38 days',           'B',  'HOLD_LIMIT'),
    (9,  'used to be perfect, 6 days late for the last 30 days',            'C',  'REDUCE_LIMIT_AND_WATCH'),
    (10, 'perfect payer, every invoice from one retailer',                  'A',  'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (11, 'perfect payer, every invoice paid in two parts',                  'A',  'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (12, 'new supplier, nothing due yet',                                   'NR', 'NOT_RATED'),
    (13, '29 perfect invoices and one unpaid for about 120 days',           'C',  'COLLECT_NOW'),
    (14, '26 perfect invoices, each paid at 120 percent',                   'A',  'HOLD_LIMIT'),
    (15, 'paid 8 days late until 16 days ago, perfect since',               'D',  'STOP_NEW_LIMIT_AND_COLLECT'),
    (16, '29 perfect invoices and one closed with money still unpaid',      'C',  'COLLECT_NOW'),
    (17, '30 invoices never approved by head office',                       null, null),
    (18, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (19, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (20, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (21, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (22, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (23, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (24, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT'),
    (25, 'ordinary good payer', 'A', 'ELIGIBLE_FOR_HIGHER_LIMIT');

-- working days, newest first. rank 1 is the last working day before the check day -----

create table sample_working_day (
    day_rank  int primary key,
    due_day   date not null,
    age_days  int not null                           -- days between the due day and the check day
);

insert into sample_working_day
with recursive day_list (age_days) as (
    select 1
    union all
    select day_list.age_days + 1 from day_list where day_list.age_days < 150
),
open_day as (
    select
        day_list.age_days,
        date_sub(curdate(), interval day_list.age_days + 1 day) as due_day   -- check day = yesterday
    from day_list
)
select
    row_number() over (order by open_day.age_days),
    open_day.due_day,
    open_day.age_days
from open_day
where dayofweek(open_day.due_day) <> 6                                       -- Friday is closed
  and open_day.due_day not in ('2026-02-21', '2026-03-26', '2026-04-14',
                               '2026-05-01', '2026-12-16', '2026-12-25');    -- same list as the query

-- one line per invoice: when due, how much, how late -----------------------------------

create table sample_plan (
    plan_id       int auto_increment primary key,
    supplier_id   int not null,
    retailer_id   int not null,
    due_day       date not null,
    amount        decimal(14, 2) not null,
    late_days     int null,                          -- null = never paid
    paid_percent  int not null default 100,
    payment_parts int not null default 1,
    final_status  varchar(20) not null default 'open'
);

-- invoices fall due on every second working day, so 30 invoices cover about 70 days
insert into sample_plan (supplier_id, retailer_id, due_day, amount, late_days, paid_percent, payment_parts)
select
    sample_scenario.supplier_id,
    case when sample_scenario.supplier_id = 10 then 1000
         else sample_scenario.supplier_id * 100 + mod(sample_working_day.day_rank, 10) end,
    sample_working_day.due_day,
    10000,
    case sample_scenario.supplier_id
        when 4  then 1
        when 5  then 5
        when 8  then case when sample_working_day.age_days > 38 then 6 else 0 end
        when 9  then case when sample_working_day.age_days > 30 then 0 else 6 end
        when 15 then case when sample_working_day.age_days > 16 then 8 else 0 end
        else 0 end,
    case when sample_scenario.supplier_id = 14 then 120 else 100 end,
    case when sample_scenario.supplier_id = 11 then 2 else 1 end
from sample_scenario
join sample_working_day
    on mod(sample_working_day.day_rank, 2) = 1
   and (sample_working_day.day_rank + 1) / 2 <=
       case sample_scenario.supplier_id
           when 2 then 14 when 3 then 9 when 6 then 29 when 7 then 15
           when 12 then 0 when 13 then 29 when 14 then 26 when 16 then 29
           else 30 end;

-- the invoices that were never paid in full
insert into sample_plan (supplier_id, retailer_id, due_day, amount, late_days, final_status)
select 6, 699, min(sample_working_day.due_day), 500, null, 'open'
from sample_working_day where sample_working_day.age_days between 19 and 21
union all
select 7, 700 + sample_working_day.day_rank, sample_working_day.due_day, 40000, null, 'open'
from sample_working_day where sample_working_day.day_rank between 16 and 20
union all
select 13, 1399, min(sample_working_day.due_day), 500, null, 'open'
from sample_working_day where sample_working_day.age_days between 119 and 121
union all
select 16, 1699, min(sample_working_day.due_day), 500, null, 'closed'
from sample_working_day where sample_working_day.age_days between 39 and 41;

-- supplier 12: four invoices that fall due in the coming days
insert into sample_plan (supplier_id, retailer_id, due_day, amount, late_days)
select 12, 1200 + day_rank, date_add(curdate(), interval 3 * day_rank day), 10000, null
from sample_working_day where day_rank <= 4;

-- everyone else: three invoices that are not due yet (they count as exposure, not in the grade)
insert into sample_plan (supplier_id, retailer_id, due_day, amount, late_days)
select
    sample_scenario.supplier_id,
    case when sample_scenario.supplier_id = 10 then 1000
         else sample_scenario.supplier_id * 100 + sample_working_day.day_rank end,
    date_add(curdate(), interval 5 * sample_working_day.day_rank day),
    4000 + 1000 * mod(sample_scenario.supplier_id * sample_working_day.day_rank, 7),
    null
from sample_scenario
join sample_working_day on sample_working_day.day_rank <= 3
where sample_scenario.supplier_id <> 12;

-- turn the plan into invoices, disbursements and collections ---------------------------

insert into invoices
select
    sample_plan.plan_id,
    concat('INV-', lpad(sample_plan.plan_id, 5, '0')),
    sample_plan.retailer_id,
    case when mod(sample_plan.plan_id, 2) = 0 then 'BANK_FUNDED' else 'OWN' end,
    case when mod(sample_plan.plan_id, 2) = 0 then date_sub(sample_plan.due_day, interval 10 day) end,
    date_sub(sample_plan.due_day, interval 10 day),
    10,
    sample_plan.amount,
    case when date_add(sample_plan.due_day, interval sample_plan.late_days day) < curdate()
         then date_add(sample_plan.due_day, interval sample_plan.late_days day) end,
    case when date_add(sample_plan.due_day, interval sample_plan.late_days day) < curdate()
         then 'paid' else sample_plan.final_status end,
    1,
    case when sample_plan.supplier_id = 17 then 0 else 1 end,
    null
from sample_plan;

insert into disbursements (invoice_ref, supplier_id)
select invoices.invoice_number, sample_plan.supplier_id
from sample_plan
join invoices on invoices.id = sample_plan.plan_id;

insert into collections (invoice_id, collected_at, collected_amount, discount_amount)
select
    invoices.id,
    date_sub(invoices.last_payment_date, interval payment_part.part_number - 1 day),
    sample_plan.amount * sample_plan.paid_percent / 100 / sample_plan.payment_parts,
    0
from sample_plan
join invoices on invoices.id = sample_plan.plan_id
join (select 1 as part_number union all select 2) as payment_part
    on payment_part.part_number <= sample_plan.payment_parts
where invoices.last_payment_date is not null;

drop table sample_plan, sample_working_day;
