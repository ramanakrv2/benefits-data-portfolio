/* =====================================================================
   03 - Complex queries
   Each section answers one business question and shows one technique.
   Run the sections one at a time in SSMS (select the block, press F5).

    1. Window functions     - month-over-month change and running totals
    2. Ranking              - latest application per applicant; top counties
    3. Recursive CTE        - full month calendar, so empty months still show
    4. PIVOT                - applications by status (columns) per month (rows)
    5. UNPIVOT              - turning status columns back into rows
    6. Gaps and islands     - missed months in benefit payments
    7. GROUPING SETS/ROLLUP - county, region and statewide totals in one query
    8. CROSS/OUTER APPLY    - top 3 most recent payments per applicant
    9. STRING_AGG           - programs per applicant in one row
   10. EXISTS / NOT EXISTS  - approved applications that were never paid
   11. Processing time      - percentiles and SLA breaches per county
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE BenefitsData;
GO

/* =====================================================================
   1. WINDOW FUNCTIONS: LAG and running totals
   "How many applications did each program receive each month, how did
    that change from the previous month, and what is the year-to-date total?"
   ===================================================================== */
WITH Monthly AS
(
    SELECT p.ProgramName,
           MonthStart   = DATEFROMPARTS(YEAR(a.SubmittedOn), MONTH(a.SubmittedOn), 1),
           Applications = COUNT(*)
    FROM dbo.Application AS a
    JOIN dbo.Program     AS p ON p.ProgramId = a.ProgramId
    WHERE a.SubmittedOn >= '2026-01-01' AND a.SubmittedOn < '2026-12-01'
    GROUP BY p.ProgramName, DATEFROMPARTS(YEAR(a.SubmittedOn), MONTH(a.SubmittedOn), 1)
)
SELECT ProgramName,
       MonthStart,
       Applications,
       PreviousMonth = LAG(Applications) OVER (PARTITION BY ProgramName ORDER BY MonthStart),
       ChangePct     = CAST(100.0 * (Applications - LAG(Applications) OVER (PARTITION BY ProgramName ORDER BY MonthStart))
                            / NULLIF(LAG(Applications) OVER (PARTITION BY ProgramName ORDER BY MonthStart), 0)
                            AS decimal(6,1)),
       YearToDate    = SUM(Applications) OVER (PARTITION BY ProgramName ORDER BY MonthStart
                                               ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW),
       Rolling3MonthAvg = AVG(Applications * 1.0) OVER (PARTITION BY ProgramName ORDER BY MonthStart
                                                        ROWS BETWEEN 2 PRECEDING AND CURRENT ROW)
FROM Monthly
ORDER BY ProgramName, MonthStart;
GO

/* =====================================================================
   2a. RANKING: latest application per applicant (ROW_NUMBER)
   "For each applicant, what is their most recent application and status?"
   ===================================================================== */
WITH Ranked AS
(
    SELECT a.ApplicantId, a.ApplicationId, a.ProgramId, a.Status, a.SubmittedOn,
           rn = ROW_NUMBER() OVER (PARTITION BY a.ApplicantId ORDER BY a.SubmittedOn DESC, a.ApplicationId DESC)
    FROM dbo.Application AS a
)
SELECT TOP (20)
       r.ApplicantId,
       Applicant = CONCAT(ap.LastName, ', ', ap.FirstName),
       r.ApplicationId, p.ProgramName, r.Status, r.SubmittedOn
FROM Ranked AS r
JOIN dbo.Applicant AS ap ON ap.ApplicantId = r.ApplicantId
JOIN dbo.Program   AS p  ON p.ProgramId    = r.ProgramId
WHERE r.rn = 1
ORDER BY r.ApplicantId;
GO

/* =====================================================================
   2b. RANKING: top 3 counties by approval rate within each region
   (DENSE_RANK so ties share a rank)
   ===================================================================== */
WITH CountyRates AS
(
    SELECT c.Region, c.CountyName,
           Decided      = COUNT(*),
           ApprovalRate = AVG(CASE WHEN a.Status = 'Approved' THEN 100.0 ELSE 0 END)
    FROM dbo.Application AS a
    JOIN dbo.County      AS c ON c.CountyId = a.CountyId
    WHERE a.Status IN ('Approved','Denied')
    GROUP BY c.Region, c.CountyName
),
Ranked AS
(
    SELECT *, RegionRank = DENSE_RANK() OVER (PARTITION BY Region ORDER BY CAST(ApprovalRate AS decimal(5,1)) DESC)
    FROM CountyRates
)
SELECT Region, RegionRank, CountyName, Decided, ApprovalRate = CAST(ApprovalRate AS decimal(5,1))
FROM Ranked
WHERE RegionRank <= 3
ORDER BY Region, RegionRank, CountyName;
GO

/* =====================================================================
   3. RECURSIVE CTE: month calendar
   "Show applications per month for a county, including months with none."
   A plain GROUP BY skips empty months; joining to a generated calendar
   keeps every month so charts and trends are not misleading.
   ===================================================================== */
DECLARE @From date = '2025-01-01', @To date = '2026-11-01', @CountyId tinyint = 3;

WITH Calendar AS
(
    SELECT MonthStart = @From
    UNION ALL
    SELECT DATEADD(MONTH, 1, MonthStart) FROM Calendar WHERE MonthStart < @To
),
Counts AS
(
    SELECT MonthStart = DATEFROMPARTS(YEAR(SubmittedOn), MONTH(SubmittedOn), 1), Applications = COUNT(*)
    FROM dbo.Application
    WHERE CountyId = @CountyId
      AND ProgramId = 4                                    -- Medical: lower volume, so some months may be low
      AND SubmittedOn >= @From AND SubmittedOn < DATEADD(MONTH, 1, @To)
    GROUP BY DATEFROMPARTS(YEAR(SubmittedOn), MONTH(SubmittedOn), 1)
)
SELECT cal.MonthStart, Applications = COALESCE(cnt.Applications, 0)
FROM Calendar AS cal
LEFT JOIN Counts AS cnt ON cnt.MonthStart = cal.MonthStart
ORDER BY cal.MonthStart
OPTION (MAXRECURSION 400);   -- default limit is 100 levels
GO

/* =====================================================================
   4. PIVOT: applications by status per month
   "One row per month, one column per status" - the shape users expect in Excel.
   ===================================================================== */
SELECT MonthStart,
       Submitted   = ISNULL([Submitted], 0),
       UnderReview = ISNULL([UnderReview], 0),
       Approved    = ISNULL([Approved], 0),
       Denied      = ISNULL([Denied], 0),
       Withdrawn   = ISNULL([Withdrawn], 0)
FROM
(
    SELECT MonthStart = DATEFROMPARTS(YEAR(SubmittedOn), MONTH(SubmittedOn), 1), Status, ApplicationId
    FROM dbo.Application
    WHERE SubmittedOn >= '2026-01-01'
) AS src
PIVOT (COUNT(ApplicationId) FOR Status IN ([Submitted], [UnderReview], [Approved], [Denied], [Withdrawn])) AS pvt
ORDER BY MonthStart;
GO

/* 4b. Dynamic PIVOT: one column per PROGRAM, built from the Program table,
       so a new program appears in the report without changing the query. */
DECLARE @cols nvarchar(max), @sql nvarchar(max);

SELECT @cols = STRING_AGG(QUOTENAME(ProgramCode), ', ') WITHIN GROUP (ORDER BY ProgramCode)
FROM dbo.Program;

SET @sql = N'
SELECT CountyName, ' + @cols + N'
FROM
(
    SELECT c.CountyName, p.ProgramCode, a.ApplicationId
    FROM dbo.Application AS a
    JOIN dbo.County  AS c ON c.CountyId  = a.CountyId
    JOIN dbo.Program AS p ON p.ProgramId = a.ProgramId
    WHERE a.SubmittedOn >= @FromDate
) AS src
PIVOT (COUNT(ApplicationId) FOR ProgramCode IN (' + @cols + N')) AS pvt
ORDER BY CountyName;';

EXEC sys.sp_executesql @sql, N'@FromDate date', @FromDate = '2026-01-01';   -- parameterised, not concatenated
GO

/* =====================================================================
   5. UNPIVOT: columns back to rows
   Typical when a partner sends a wide monthly summary file and it has to
   be stored in a normalised table.
   ===================================================================== */
WITH WideSummary AS
(
    SELECT c.CountyName,
           Approved  = SUM(CASE WHEN a.Status = 'Approved'  THEN 1 ELSE 0 END),
           Denied    = SUM(CASE WHEN a.Status = 'Denied'    THEN 1 ELSE 0 END),
           Withdrawn = SUM(CASE WHEN a.Status = 'Withdrawn' THEN 1 ELSE 0 END)
    FROM dbo.Application AS a
    JOIN dbo.County AS c ON c.CountyId = a.CountyId
    WHERE a.SubmittedOn >= '2026-10-01' AND a.SubmittedOn < '2026-11-01'
    GROUP BY c.CountyName
)
SELECT CountyName, Outcome, Applications
FROM WideSummary
UNPIVOT (Applications FOR Outcome IN (Approved, Denied, Withdrawn)) AS u
ORDER BY CountyName, Outcome;
GO

/* =====================================================================
   6. GAPS AND ISLANDS: missed payment months
   "Which approved applications had a break in their monthly payments,
    and how long was each break?"
   Technique: subtract a row number (in months) from each payment month.
   Consecutive months give the same "group key" = one island.
   Gaps are the spaces between consecutive islands.
   ===================================================================== */
WITH Numbered AS
(
    SELECT ApplicationId, PaymentMonth,
           GroupKey = DATEADD(MONTH, -ROW_NUMBER() OVER (PARTITION BY ApplicationId ORDER BY PaymentMonth), PaymentMonth)
    FROM dbo.Payment
),
Islands AS
(
    SELECT ApplicationId,
           IslandStart = MIN(PaymentMonth),
           IslandEnd   = MAX(PaymentMonth),
           MonthsPaid  = COUNT(*)
    FROM Numbered
    GROUP BY ApplicationId, GroupKey
),
Gaps AS
(
    SELECT ApplicationId,
           GapStart = DATEADD(MONTH, 1, IslandEnd),
           GapEnd   = DATEADD(MONTH, -1, LEAD(IslandStart) OVER (PARTITION BY ApplicationId ORDER BY IslandStart))
    FROM Islands
)
SELECT TOP (50)
       g.ApplicationId,
       c.CountyName,
       p.ProgramName,
       g.GapStart,
       g.GapEnd,
       MonthsMissed = DATEDIFF(MONTH, g.GapStart, g.GapEnd) + 1
FROM Gaps AS g
JOIN dbo.Application AS a ON a.ApplicationId = g.ApplicationId
JOIN dbo.County      AS c ON c.CountyId      = a.CountyId
JOIN dbo.Program     AS p ON p.ProgramId     = a.ProgramId
WHERE g.GapEnd IS NOT NULL                          -- last island has no following island
ORDER BY MonthsMissed DESC, g.GapStart DESC;
GO

/* =====================================================================
   7. GROUPING SETS / ROLLUP: subtotals in one pass
   "Applications and approved amounts by county, with region subtotals
    and a statewide total" - one query instead of three UNIONs.
   GROUPING() tells a real NULL apart from a subtotal row.
   ===================================================================== */
SELECT Region       = CASE WHEN GROUPING(c.Region) = 1 THEN N'Statewide total' ELSE c.Region END,
       CountyName   = CASE WHEN GROUPING(c.Region) = 1 THEN N''
                           WHEN GROUPING(c.CountyName) = 1 THEN N'Region total'
                           ELSE c.CountyName END,
       Applications = COUNT(*),
       Approved     = SUM(CASE WHEN a.Status = 'Approved' THEN 1 ELSE 0 END),
       MonthlyCommitment = SUM(a.ApprovedMonthlyAmount),
       RowType      = GROUPING_ID(c.Region, c.CountyName)   -- 0 = county, 1 = region total, 3 = statewide
FROM dbo.Application AS a
JOIN dbo.County AS c ON c.CountyId = a.CountyId
WHERE a.SubmittedOn >= '2026-01-01'
GROUP BY ROLLUP (c.Region, c.CountyName)
ORDER BY GROUPING(c.Region), c.Region, GROUPING(c.CountyName), c.CountyName;
GO

/* =====================================================================
   8. CROSS APPLY / OUTER APPLY: "top N per group"
   "For each applicant in Adams county, show their 3 most recent payments."
   OUTER APPLY keeps applicants who have no payments (columns are NULL).
   ===================================================================== */
SELECT TOP (60)
       ap.ApplicantId,
       Applicant = CONCAT(ap.LastName, ', ', ap.FirstName),
       recent.PaymentMonth,
       recent.Amount,
       recent.ProgramName
FROM dbo.Applicant AS ap
OUTER APPLY
(
    SELECT TOP (3) pay.PaymentMonth, pay.Amount, p.ProgramName
    FROM dbo.Application AS a
    JOIN dbo.Payment     AS pay ON pay.ApplicationId = a.ApplicationId
    JOIN dbo.Program     AS p   ON p.ProgramId       = a.ProgramId
    WHERE a.ApplicantId = ap.ApplicantId
    ORDER BY pay.PaymentMonth DESC
) AS recent
WHERE ap.CountyId = 1
ORDER BY ap.ApplicantId, recent.PaymentMonth DESC;
GO

/* =====================================================================
   9. STRING_AGG: one row per applicant with their programs listed
   "Which applicants receive more than one benefit at the same time?"
   ===================================================================== */
WITH ActiveByProgram AS
(
    -- STRING_AGG has no DISTINCT, so reduce to one row per applicant and program first
    SELECT a.ApplicantId, p.ProgramName, Monthly = SUM(a.ApprovedMonthlyAmount)
    FROM dbo.Application AS a
    JOIN dbo.Program     AS p ON p.ProgramId = a.ProgramId
    WHERE a.Status = 'Approved'
      AND EXISTS (SELECT 1 FROM dbo.Payment AS pay            -- paid in the latest month = currently active
                  WHERE pay.ApplicationId = a.ApplicationId AND pay.PaymentMonth = '2026-11-01')
    GROUP BY a.ApplicantId, p.ProgramName
)
SELECT TOP (25)
       ap.ApplicantId,
       Applicant      = CONCAT(ap.LastName, ', ', ap.FirstName),
       ActivePrograms = COUNT(*),
       Programs       = STRING_AGG(abp.ProgramName, ', ') WITHIN GROUP (ORDER BY abp.ProgramName),
       TotalMonthly   = SUM(abp.Monthly)
FROM ActiveByProgram AS abp
JOIN dbo.Applicant   AS ap ON ap.ApplicantId = abp.ApplicantId
GROUP BY ap.ApplicantId, ap.LastName, ap.FirstName
HAVING COUNT(*) > 1
ORDER BY TotalMonthly DESC;
GO

/* =====================================================================
   10. EXISTS / NOT EXISTS: data quality checks
   10a. Approved applications with no payment at all (should be only very
        recent approvals - anything older is a problem to investigate).
   ===================================================================== */
SELECT DecisionMonth = DATEFROMPARTS(YEAR(a.DecisionOn), MONTH(a.DecisionOn), 1),
       ApprovedNotPaid = COUNT(*)
FROM dbo.Application AS a
WHERE a.Status = 'Approved'
  AND NOT EXISTS (SELECT 1 FROM dbo.Payment AS pay WHERE pay.ApplicationId = a.ApplicationId)
GROUP BY DATEFROMPARTS(YEAR(a.DecisionOn), MONTH(a.DecisionOn), 1)
ORDER BY DecisionMonth;

/* 10b. Payments that do not match the approved amount (should return 0 rows). */
SELECT pay.PaymentId, pay.ApplicationId, pay.Amount, a.ApprovedMonthlyAmount
FROM dbo.Payment AS pay
JOIN dbo.Application AS a ON a.ApplicationId = pay.ApplicationId
WHERE pay.Amount <> a.ApprovedMonthlyAmount;
GO

/* =====================================================================
   11. PROCESSING TIME: percentiles and SLA breaches
   "How long does each county take to decide, and how many decisions
    missed the 21-day target?" PERCENTILE_CONT is a window function,
    so it is computed per county, then reduced with DISTINCT.
   ===================================================================== */
WITH Decided AS
(
    SELECT c.CountyName,
           DaysToDecide = DATEDIFF(DAY, a.SubmittedOn, a.DecisionOn)
    FROM dbo.Application AS a
    JOIN dbo.County AS c ON c.CountyId = a.CountyId
    WHERE a.DecisionOn IS NOT NULL
      AND a.SubmittedOn >= '2026-01-01'
)
SELECT DISTINCT
       CountyName,
       MedianDays  = PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY DaysToDecide) OVER (PARTITION BY CountyName),
       P90Days     = PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY DaysToDecide) OVER (PARTITION BY CountyName),
       Decisions   = COUNT(*) OVER (PARTITION BY CountyName),
       Over21Days  = SUM(CASE WHEN DaysToDecide > 21 THEN 1 ELSE 0 END) OVER (PARTITION BY CountyName)
FROM Decided
ORDER BY P90Days DESC, CountyName;
GO
