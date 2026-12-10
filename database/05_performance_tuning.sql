/* =====================================================================
   05 - Performance tuning walkthrough
   How to use:
     1. In SSMS turn on "Include Actual Execution Plan" (Ctrl+M).
     2. Run ONE step at a time (select it, F5).
     3. Compare the Messages tab (logical reads, CPU time) and the plan.
     4. Write your numbers in the table in README.md.
   DBCC DROPCLEANBUFFERS clears the cache for a fair "cold" comparison.
   Use it only on your own development server.
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE BenefitsData;
GO
SET STATISTICS IO, TIME ON;
GO

/* =====================================================================
   SCENARIO 1 - Non-SARGable predicate + missing index
   "How many applications did Harford county receive in March 2026,
    by program and status?"
   ===================================================================== */

-- 1A. BEFORE: functions on the column. SQL Server must calculate
--     YEAR() and MONTH() for every row, so it scans all 100,000 rows.
CHECKPOINT; DBCC DROPCLEANBUFFERS;
SELECT a.ProgramId, a.Status, Applications = COUNT(*)
FROM dbo.Application AS a
WHERE a.CountyId = 8
  AND YEAR(a.SubmittedOn) = 2026
  AND MONTH(a.SubmittedOn) = 3
GROUP BY a.ProgramId, a.Status;
GO

-- 1B. Rewrite as a half-open date range (same result, now SARGable).
--     Still a scan, because no index exists on CountyId + SubmittedOn yet.
SELECT a.ProgramId, a.Status, Applications = COUNT(*)
FROM dbo.Application AS a
WHERE a.CountyId = 8
  AND a.SubmittedOn >= '2026-03-01'
  AND a.SubmittedOn <  '2026-04-01'
GROUP BY a.ProgramId, a.Status;
GO

-- 1C. Add a covering index.
--     Key order: equality column first (CountyId), then the range column (SubmittedOn).
--     INCLUDE the other columns the query reads, so no key lookups are needed.
CREATE INDEX IX_Application_County_Submitted
    ON dbo.Application (CountyId, SubmittedOn)
    INCLUDE (ProgramId, Status, DecisionOn, ApprovedMonthlyAmount);
GO

-- 1D. AFTER: run 1B again -> Index Seek, a fraction of the reads.
CHECKPOINT; DBCC DROPCLEANBUFFERS;
SELECT a.ProgramId, a.Status, Applications = COUNT(*)
FROM dbo.Application AS a
WHERE a.CountyId = 8
  AND a.SubmittedOn >= '2026-03-01'
  AND a.SubmittedOn <  '2026-04-01'
GROUP BY a.ProgramId, a.Status;
GO

-- 1E. Note: 1A is STILL slow even with the index - the function prevents a seek.
--     Check the plan: Index Scan, not Index Seek.
SELECT a.ProgramId, a.Status, Applications = COUNT(*)
FROM dbo.Application AS a
WHERE a.CountyId = 8
  AND YEAR(a.SubmittedOn) = 2026
  AND MONTH(a.SubmittedOn) = 3
GROUP BY a.ProgramId, a.Status;
GO

/* =====================================================================
   SCENARIO 2 - Key lookups
   "Monthly payment totals for 2026" - used by the Monthly Trend report.
   ===================================================================== */

-- 2A. BEFORE: no index leads with PaymentMonth -> clustered index scan of ~350k rows.
CHECKPOINT; DBCC DROPCLEANBUFFERS;
SELECT PaymentMonth, Recipients = COUNT(*), AmountPaid = SUM(Amount)
FROM dbo.Payment
WHERE PaymentMonth >= '2026-01-01' AND PaymentMonth <= '2026-11-01'
GROUP BY PaymentMonth
ORDER BY PaymentMonth;
GO

-- 2B. An index on PaymentMonth ONLY: SQL Server must look up Amount in the
--     clustered index for every row (Key Lookup). For a large range the
--     optimizer may decide a scan is cheaper and ignore the index entirely.
CREATE INDEX IX_Payment_Month_NotCovering ON dbo.Payment (PaymentMonth);
GO
SELECT PaymentMonth, Recipients = COUNT(*), AmountPaid = SUM(Amount)
FROM dbo.Payment WITH (INDEX (IX_Payment_Month_NotCovering))    -- forced, to show the lookups in the plan
WHERE PaymentMonth >= '2026-01-01' AND PaymentMonth <= '2026-11-01'
GROUP BY PaymentMonth
ORDER BY PaymentMonth;
GO

-- 2C. FIX: replace it with a covering index (INCLUDE Amount and ApplicationId).
DROP INDEX IX_Payment_Month_NotCovering ON dbo.Payment;
CREATE INDEX IX_Payment_Month
    ON dbo.Payment (PaymentMonth)
    INCLUDE (Amount, ApplicationId);
GO

-- 2D. AFTER: Index Seek, no lookups, rows already in PaymentMonth order (no Sort operator).
CHECKPOINT; DBCC DROPCLEANBUFFERS;
SELECT PaymentMonth, Recipients = COUNT(*), AmountPaid = SUM(Amount)
FROM dbo.Payment
WHERE PaymentMonth >= '2026-01-01' AND PaymentMonth <= '2026-11-01'
GROUP BY PaymentMonth
ORDER BY PaymentMonth;
GO

/* =====================================================================
   SCENARIO 3 - Implicit conversion
   ExternalRef is varchar. Comparing it with an nvarchar value (N'...',
   or a .NET string parameter sent as nvarchar) forces SQL Server to
   convert the column. With SQL_ collations this turns a seek into a scan
   and shows a yellow warning (!) on the SELECT operator in the plan.
   ===================================================================== */

-- Give some rows an ExternalRef so there is data to search.
UPDATE TOP (20000) dbo.Application
   SET SourceSystem = 'PartnerFile', ExternalRef = CONCAT('PRT-', 100000 + ApplicationId)
 WHERE ExternalRef IS NULL AND Status <> 'Submitted';
GO

-- 3A. BEFORE: nvarchar parameter against a varchar column.
DECLARE @RefN nvarchar(30) = N'PRT-105000';
SELECT ApplicationId, Status FROM dbo.Application
WHERE SourceSystem = 'PartnerFile' AND ExternalRef = @RefN;
GO

-- 3B. AFTER: parameter type matches the column -> clean Index Seek on UX_Application_ExternalRef.
--     In application code: SqlDbType.VarChar with a length, not AddWithValue().
DECLARE @Ref varchar(30) = 'PRT-105000';
SELECT ApplicationId, Status FROM dbo.Application
WHERE SourceSystem = 'PartnerFile' AND ExternalRef = @Ref;
GO

/* =====================================================================
   SCENARIO 4 - Parameter sniffing in a "catch-all" query
   One cached plan for "@CountyId IS NULL OR CountyId = @CountyId" is
   wrong for most calls. dbo.usp_SearchApplications avoids this with
   dynamic SQL (one plan per filter combination). The report procedures
   use OPTION (RECOMPILE) instead: they run rarely, so a fresh plan per
   call is cheap.
   ===================================================================== */

-- 4A. Catch-all with one shared plan (compare the plans of the two calls).
DECLARE @CountyId tinyint = 8;
SELECT COUNT(*) FROM dbo.Application
WHERE (@CountyId IS NULL OR CountyId = @CountyId)
  AND SubmittedOn >= '2026-03-01' AND SubmittedOn < '2026-04-01';
GO

-- 4B. Same query with RECOMPILE: the optimizer sees the actual value -> Index Seek.
DECLARE @CountyId tinyint = 8;
SELECT COUNT(*) FROM dbo.Application
WHERE (@CountyId IS NULL OR CountyId = @CountyId)
  AND SubmittedOn >= '2026-03-01' AND SubmittedOn < '2026-04-01'
OPTION (RECOMPILE);
GO

SET STATISTICS IO, TIME OFF;
GO

/* =====================================================================
   HEALTH CHECKS - what I would run when investigating a slow system
   ===================================================================== */

-- Top 10 queries by total CPU since the last restart
SELECT TOP (10)
       TotalCpuMs = qs.total_worker_time / 1000,
       AvgCpuMs   = qs.total_worker_time / qs.execution_count / 1000,
       AvgReads   = qs.total_logical_reads / qs.execution_count,
       qs.execution_count,
       QueryText  = SUBSTRING(st.text, qs.statement_start_offset / 2 + 1,
                    (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(st.text)
                          ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1)
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
ORDER BY qs.total_worker_time DESC;

-- Missing-index suggestions (review them - do not create blindly)
SELECT TOP (10)
       TableName   = OBJECT_NAME(d.object_id, d.database_id),
       d.equality_columns, d.inequality_columns, d.included_columns,
       s.user_seeks, s.avg_user_impact
FROM sys.dm_db_missing_index_details AS d
JOIN sys.dm_db_missing_index_groups AS g ON g.index_handle = d.index_handle
JOIN sys.dm_db_missing_index_group_stats AS s ON s.group_handle = g.index_group_handle
WHERE d.database_id = DB_ID()
ORDER BY s.user_seeks * s.avg_user_impact DESC;

-- Index usage: written to but never read = candidates to drop
SELECT TableName = OBJECT_NAME(i.object_id), IndexName = i.name,
       Reads  = ISNULL(us.user_seeks + us.user_scans + us.user_lookups, 0),
       Writes = ISNULL(us.user_updates, 0)
FROM sys.indexes AS i
LEFT JOIN sys.dm_db_index_usage_stats AS us
       ON us.object_id = i.object_id AND us.index_id = i.index_id AND us.database_id = DB_ID()
WHERE OBJECTPROPERTY(i.object_id, 'IsUserTable') = 1 AND i.index_id > 0
ORDER BY TableName, IndexName;

-- Query Store: keeps plan and runtime history so regressions can be found and fixed
ALTER DATABASE BenefitsData SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE);
GO
