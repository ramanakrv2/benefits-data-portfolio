# benefits-data-portfolio

A SQL Server and reporting portfolio built around a fictional **statewide benefits program**: applicants apply for food, energy, child care and medical assistance, case workers decide, and approved applicants receive monthly payments.

It demonstrates:
- **Complex T-SQL:** window functions, recursive CTEs, PIVOT/UNPIVOT, gaps and islands, ROLLUP, APPLY, dynamic SQL and MERGE.
- **Stored procedures:** transactions, error handling and safe dynamic SQL.
- **Performance tuning:** execution plans with before and after measurements.
- **SSRS reports:** parameters, drill-down, drill-through and conditional formatting.
- **SSIS:** an ETL package with validation, error logging and an idempotent load.

All data is synthetic. Target platform: **SQL Server 2017 or later**.

---

## What's in the repo

```
database/
  01_create_database_and_tables.sql   6 core tables + staging/ETL tables, constraints, indexes
  02_sample_data.sql                  ~40k applicants, ~100k applications, ~350k payments (repeatable)
  03_complex_queries.sql              11 business questions, each showing a technique (see below)
  04_stored_procedures.sql            Search, approve, SSIS load and 4 report procedures
  05_performance_tuning.sql           4 tuning scenarios with execution plans, plus health-check queries
ssrs/
  CountySummary.rdl                   Region → county drill-down, subtotals, statewide total
  MonthlyTrend.rdl                    Month-over-month change with ▲/▼ indicators, year-to-date totals
  PaymentGaps.rdl                     Gaps in payments grouped by county, drill-through to the next report
  ApplicationPayments.rdl             One application's month-by-month history, missed months highlighted
ssis/
  README.md                           How to build, run and test the import package
  sample-data/*.csv                   Partner files with good and deliberately bad rows
```

### Data model

```
County 1──* Applicant 1──* Application *──1 Program
                               │
                               ├──* StatusHistory   (audit trail of every status change)
                               └──* Payment         (one row per paid month)
```

## How to run

1. **Create the database.** Open `database/01` in SSMS and run it (F5).
2. **Add the sample data.** Run `database/02`. It takes about a minute.
3. **Create the procedures.** Run `database/04`.
4. **Try the queries.** Open `database/03` and run one section at a time.
5. **Tuning.** Open `database/05`, press **Ctrl+M** to include the actual execution plan, and run one step at a time. Record your numbers in the table below.
6. **SSRS.**
   1. In Visual Studio 2022, install the *Microsoft Reporting Services Projects* extension and create a **Report Server Project**.
   2. Right-click **Reports** → **Add** → **Existing Item**, and add the 4 `.rdl` files.
   3. If your server isn't `localhost`, open each report and change the data source (Report Data → Data Sources → BenefitsData).
   4. Click **Preview**.
7. **SSIS.** Follow `ssis/README.md`.

## Complex query index (`03_complex_queries.sql`)

| # | Technique | Business question |
|---|---|---|
| 1 | `LAG`, running `SUM() OVER`, moving average | Monthly applications per program: change from last month, year to date, 3-month average |
| 2a | `ROW_NUMBER` | Each applicant's most recent application |
| 2b | `DENSE_RANK` | Top 3 counties by approval rate in each region |
| 3 | Recursive CTE | Month calendar, so months with zero applications still appear |
| 4 / 4b | `PIVOT` and **dynamic PIVOT** | Status by month; program columns built from the Program table |
| 5 | `UNPIVOT` | Wide summary turned back into rows |
| 6 | **Gaps and islands** | Breaks in monthly payments and how long each lasted |
| 7 | `ROLLUP`, `GROUPING`, `GROUPING_ID` | County, region and statewide totals in one query |
| 8 | `OUTER APPLY` + `TOP` | 3 most recent payments for each applicant |
| 9 | `STRING_AGG` | Applicants receiving more than one benefit, with their programs listed |
| 10 | `NOT EXISTS` | Data quality checks: approved but never paid; amount mismatches |
| 11 | `PERCENTILE_CONT` | Median and 90th-percentile days to decide, and SLA breaches per county |

## Stored procedures (`04_stored_procedures.sql`)

| Procedure | What it shows |
|---|---|
| `dbo.usp_SearchApplications` | Dynamic SQL with `sp_executesql`. It only adds the filters supplied, sorts by a whitelisted column (never user text) and pages with `OFFSET`/`FETCH`. Safe from SQL injection. |
| `dbo.usp_ApproveApplication` | `XACT_ABORT`, `TRY/CATCH`, `THROW` with business error numbers, and `UPDLOCK, HOLDLOCK` so two users can't approve the same application at once. Writes an audit row. |
| `etl.usp_LoadApplications` | `TRY_CONVERT` validation with a reason for each reject, `MERGE` with `OUTPUT $action` to count inserts and updates, and an idempotent re-run |
| `rpt.usp_CountySummary` | Dataset for the County Summary report. `LEFT JOIN` so counties with no applications still appear. |
| `rpt.usp_MonthlyTrend` | Dataset for the Monthly Trend report: calendar CTE, `LAG`, year-to-date window total |
| `rpt.usp_PaymentGaps` | Dataset for the Payment Gaps report: gaps and islands, with the amount not paid |
| `rpt.usp_ApplicationPayments` | Dataset for the drill-through report: calendar joined to payments, each month marked Paid or Missed |

## Performance tuning results (`05_performance_tuning.sql`)

Fill this in from the Messages tab (`SET STATISTICS IO, TIME ON`) on your machine.

| Scenario | Before | After | Fix |
|---|---|---|---|
| 1. County/month counts | Clustered Index Scan, ___ reads | Index Seek, ___ reads | SARGable date range + covering index `(CountyId, SubmittedOn) INCLUDE (...)` |
| 2. Monthly payment totals | Scan / Key Lookups, ___ reads | Index Seek, ___ reads, no Sort | Covering index `(PaymentMonth) INCLUDE (Amount, ApplicationId)` |
| 3. Lookup by ExternalRef | Implicit-conversion warning, ___ reads | Index Seek, ___ reads | Parameter type matches the column (varchar, not nvarchar) |
| 4. Catch-all filter | Index Scan, ___ reads | Index Seek, ___ reads | `OPTION (RECOMPILE)`, or dynamic SQL as in `usp_SearchApplications` |

## SSRS reports

| Report | Features |
|---|---|
| **County Summary** | Date and program parameters (program list comes from a dataset), region groups with **drill-down** (+/−), subtotals, statewide total, weighted average days to decide |
| **Monthly Trend** | Program and county parameters; month-over-month change with **green ▲ / red ▼** conditional formatting; alternating row shading; year-to-date total |
| **Payment Gaps** | Groups by county with gap counts; months missed shown in bold when 2 or more; the application number is a **drill-through** link to the Application Payments report |
| **Application Payments** | Header built from dataset values; every month shown, with missed months highlighted |

**Optional:** add a chart to Monthly Trend (about 2 minutes in the designer).
1. Insert a **Line chart** above the table and set its dataset to `MonthlyTrend`.
2. Values: `Received` and `Approved`. Category groups: `MonthLabel`, sorted by `MonthStart`.
3. Move the table down to make room for the chart.

## SSIS package

`ssis/README.md` explains how to build and test the package. The sample file contains 21 rows: 12 load successfully, and 9 are rejected, each with a clear reason. Running the same file again loads nothing, so the load is safe to repeat. A corrections file shows the `MERGE` updating existing rows.
