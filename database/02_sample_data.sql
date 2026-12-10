/* =====================================================================
   02 - Sample data (synthetic)
   ~40,000 applicants, ~100,000 applications (Jan 2024 - Nov 2026),
   status history and ~350,000 monthly payments with some deliberate
   gaps (used by the "gaps and islands" query and the Payment Gaps report).

   Values are derived from row numbers (no RAND/NEWID), so every run
   produces exactly the same data and the same query results.
   Runs in about 1 minute.
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE BenefitsData;
GO
SET NOCOUNT ON;

/* Clear existing data so the script can be re-run */
DELETE dbo.Payment;
DELETE dbo.StatusHistory;
DELETE dbo.Application;
DELETE dbo.Applicant;
DELETE dbo.Program;
DELETE dbo.County;
/* Restart identity numbering at 1. Only reseed tables that have had rows before:
   on a brand-new table, RESEED 0 would make the first value 0 instead of 1. */
IF (SELECT last_value FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'dbo.Payment'))       IS NOT NULL DBCC CHECKIDENT ('dbo.Payment',       RESEED, 0) WITH NO_INFOMSGS;
IF (SELECT last_value FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'dbo.StatusHistory')) IS NOT NULL DBCC CHECKIDENT ('dbo.StatusHistory', RESEED, 0) WITH NO_INFOMSGS;
IF (SELECT last_value FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'dbo.Application'))   IS NOT NULL DBCC CHECKIDENT ('dbo.Application',   RESEED, 0) WITH NO_INFOMSGS;
IF (SELECT last_value FROM sys.identity_columns WHERE object_id = OBJECT_ID(N'dbo.Applicant'))     IS NOT NULL DBCC CHECKIDENT ('dbo.Applicant',     RESEED, 0) WITH NO_INFOMSGS;
GO

/* ---------- Reference data ---------- */
INSERT dbo.County (CountyId, CountyName, Region) VALUES
 (1,N'Adams',N'North'),   (2,N'Baker',N'North'),    (3,N'Carroll',N'North'),  (4,N'Dorset',N'North'),   (5,N'Essex',N'North'),
 (6,N'Franklin',N'Central'),(7,N'Garrett',N'Central'),(8,N'Harford',N'Central'),(9,N'Irving',N'Central'),(10,N'Jefferson',N'Central'),
 (11,N'Kent',N'East'),    (12,N'Lincoln',N'East'),  (13,N'Madison',N'East'),  (14,N'Newton',N'East'),   (15,N'Orange',N'East'),
 (16,N'Pike',N'West'),    (17,N'Quincy',N'West'),   (18,N'Rowan',N'West'),    (19,N'Somerset',N'West'), (20,N'Talbot',N'West');

INSERT dbo.Program (ProgramId, ProgramCode, ProgramName, MaxMonthlyBenefit) VALUES
 (1,'FOOD',  N'Food Assistance',        900.00),
 (2,'ENERGY',N'Home Energy Assistance', 400.00),
 (3,'CHILD', N'Child Care Subsidy',    1200.00),
 (4,'MED',   N'Medical Assistance',     750.00);
GO

/* ---------- Numbers helper (1 .. 100,000) ---------- */
DROP TABLE IF EXISTS #Numbers;
SELECT TOP (100000) n = CAST(ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS int)
INTO #Numbers
FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
CREATE UNIQUE CLUSTERED INDEX CX_Numbers ON #Numbers (n);

/* ---------- Applicants (40,000) ---------- */
INSERT dbo.Applicant (FirstName, LastName, DateOfBirth, CountyId, HouseholdSize, MonthlyIncome, CreatedOn)
SELECT f.Name,
       l.Name,
       DATEADD(DAY, -(6600 + (n.n * 37) % 21000), CAST('2026-01-01' AS date)),    -- ages ~18 to ~75
       CAST(1 + (n.n * 7) % 20 AS tinyint),                                      -- spread across 20 counties
       CAST(1 + (n.n % 7) AS tinyint),
       CAST(300 + (n.n * 131) % 5200 AS decimal(10,2)),
       DATEADD(DAY, (n.n * 3) % 1000, CAST('2024-01-01' AS datetime2(0)))
FROM #Numbers AS n
JOIN (VALUES (0,N'Alex'),(1,N'Jordan'),(2,N'Taylor'),(3,N'Morgan'),(4,N'Casey'),(5,N'Riley'),
             (6,N'Jamie'),(7,N'Avery'),(8,N'Quinn'),(9,N'Drew'),(10,N'Sam'),(11,N'Robin')) AS f(i, Name)
  ON f.i = n.n % 12
JOIN (VALUES (0,N'Smith'),(1,N'Johnson'),(2,N'Lee'),(3,N'Brown'),(4,N'Garcia'),(5,N'Miller'),(6,N'Davis'),
             (7,N'Wilson'),(8,N'Moore'),(9,N'Clark'),(10,N'Hall'),(11,N'Young'),(12,N'King')) AS l(i, Name)
  ON l.i = n.n % 13
WHERE n.n <= 40000
ORDER BY n.n;

/* ---------- Applications (100,000), Jan 2024 - Nov 2026 ----------
   Applications in the last 30 days are still open (Submitted / UnderReview).
   Older ones are ~60% Approved, ~30% Denied, ~10% Withdrawn.
   Volume grows over time, so the trend report has a visible pattern. */
INSERT dbo.Application (ApplicantId, ProgramId, CountyId, Status, SubmittedOn, DecisionOn, ApprovedMonthlyAmount)
SELECT a.ApplicantId,
       s.ProgramId,
       ap.CountyId,
       s.Status,
       s.SubmittedOn,
       CASE WHEN s.Status IN ('Approved','Denied')
            THEN DATEADD(DAY, 3 + n.n % 25, s.SubmittedOn) END,                  -- decided within 28 days
       CASE WHEN s.Status = 'Approved'
            THEN CAST(p.MaxMonthlyBenefit * (40 + n.n % 61) / 100.0 AS decimal(10,2)) END   -- 40-100% of max
FROM #Numbers AS n
CROSS APPLY (SELECT ApplicantId = 1 + (n.n * 17) % 40000) AS a
JOIN dbo.Applicant AS ap ON ap.ApplicantId = a.ApplicantId
CROSS APPLY
(
    /* Three independent, repeatable "random" numbers per row from an MD5 hash
       (plain modulo arithmetic on n would make program, status and date correlated). */
    SELECT rDate   = ABS(CAST(CAST(HASHBYTES('MD5', CONCAT('date',   n.n)) AS binary(4)) AS int) % 1000),
           rProg   = ABS(CAST(CAST(HASHBYTES('MD5', CONCAT('prog',   n.n)) AS binary(4)) AS int) % 10),
           rStatus = ABS(CAST(CAST(HASHBYTES('MD5', CONCAT('status', n.n)) AS binary(4)) AS int) % 10)
) AS r
CROSS APPLY
(
    SELECT DaysAgo = CAST(1065 * POWER(r.rDate / 1000.0, 1.4) AS int)             -- more applications in recent months
) AS d
CROSS APPLY
(
    SELECT SubmittedOn = DATEADD(MINUTE, 480 + (n.n * 13) % 540,                  -- 8am-5pm
                         CAST(DATEADD(DAY, -d.DaysAgo, CAST('2026-11-30' AS date)) AS datetime2(0))),
           ProgramId   = CAST(CASE
                              WHEN r.rProg < 4 THEN 1                            -- Food 40%
                              WHEN r.rProg < 6 THEN 2                            -- Energy 20%
                              WHEN r.rProg < 8 THEN 3                            -- Child care 20%
                              ELSE 4                                             -- Medical 20%
                          END AS tinyint),
           Status      = CASE
                              WHEN d.DaysAgo < 30 THEN CASE WHEN n.n % 2 = 0 THEN 'Submitted' ELSE 'UnderReview' END
                              WHEN r.rStatus < 6  THEN 'Approved'
                              WHEN r.rStatus < 9  THEN 'Denied'
                              ELSE 'Withdrawn'
                          END
) AS s
JOIN dbo.Program AS p ON p.ProgramId = s.ProgramId
ORDER BY s.SubmittedOn;     -- ApplicationId increases with SubmittedOn, like a real system

/* ---------- Status history ---------- */
INSERT dbo.StatusHistory (ApplicationId, FromStatus, ToStatus, ChangedOn, ChangedBy)
SELECT ApplicationId, NULL, 'Submitted', SubmittedOn, N'system'
FROM dbo.Application;

INSERT dbo.StatusHistory (ApplicationId, FromStatus, ToStatus, ChangedOn, ChangedBy)
SELECT ApplicationId, 'Submitted', 'UnderReview', DATEADD(DAY, 1, SubmittedOn),
       CONCAT(N'caseworker', 1 + ApplicationId % 40)
FROM dbo.Application
WHERE Status <> 'Submitted';

INSERT dbo.StatusHistory (ApplicationId, FromStatus, ToStatus, ChangedOn, ChangedBy)
SELECT ApplicationId, 'UnderReview', Status, COALESCE(DecisionOn, DATEADD(DAY, 5, SubmittedOn)),
       CONCAT(N'caseworker', 1 + ApplicationId % 40)
FROM dbo.Application
WHERE Status IN ('Approved','Denied','Withdrawn');

/* ---------- Payments ----------
   Approved applications are paid monthly, starting the month after the
   decision, for 6-14 months, and never beyond Nov 2026.
   Deliberate gaps (missed months) for some applications:
     - ApplicationId divisible by 7  : month 3 missed          (1-month gap)
     - ApplicationId divisible by 13 : months 5 and 6 missed   (2-month gap)  */
INSERT dbo.Payment (ApplicationId, PaymentMonth, Amount, PaidOn)
SELECT a.ApplicationId,
       pm.PaymentMonth,
       a.ApprovedMonthlyAmount,
       DATEADD(DAY, 2, pm.PaymentMonth)                                          -- paid on the 3rd
FROM dbo.Application AS a
CROSS JOIN (VALUES (1),(2),(3),(4),(5),(6),(7),(8),(9),(10),(11),(12),(13),(14)) AS m(MonthNo)
CROSS APPLY (SELECT PaymentMonth = DATEADD(MONTH, m.MonthNo,
                    DATEFROMPARTS(YEAR(a.DecisionOn), MONTH(a.DecisionOn), 1))) AS pm
WHERE a.Status = 'Approved'
  AND m.MonthNo <= 6 + a.ApplicationId % 9                                      -- 6 to 14 months
  AND pm.PaymentMonth <= '2026-11-01'
  AND NOT (a.ApplicationId % 7  = 0 AND m.MonthNo = 3)
  AND NOT (a.ApplicationId % 13 = 0 AND m.MonthNo IN (5, 6))
ORDER BY a.ApplicationId, pm.PaymentMonth;

DROP TABLE #Numbers;

UPDATE STATISTICS dbo.Application WITH FULLSCAN;
UPDATE STATISTICS dbo.Payment     WITH FULLSCAN;

/* Row counts */
SELECT TableName = 'Applicant',     Row_Count = COUNT(*) FROM dbo.Applicant
UNION ALL SELECT 'Application',     COUNT(*) FROM dbo.Application
UNION ALL SELECT 'StatusHistory',   COUNT(*) FROM dbo.StatusHistory
UNION ALL SELECT 'Payment',         COUNT(*) FROM dbo.Payment;
GO
