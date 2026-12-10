/* =====================================================================
   04 - Stored procedures
   dbo.usp_SearchApplications    dynamic SQL with optional filters, safe sorting and paging
   dbo.usp_ApproveApplication    transaction, validation, audit history, error handling
   etl.usp_LoadApplications      SSIS load: validate staging rows, MERGE, log rejects
   rpt.usp_CountySummary         SSRS report 1 - County Summary
   rpt.usp_MonthlyTrend          SSRS report 2 - Monthly Trend
   rpt.usp_PaymentGaps           SSRS report 3 - Payment Gaps
   rpt.usp_ApplicationPayments   SSRS report 4 - drill-through: one application's payment history
   rpt.usp_ProgramList / rpt.usp_CountyList   report parameter drop-downs
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
USE BenefitsData;
GO

/* =====================================================================
   SEARCH with dynamic SQL
   Only the filters actually supplied are added to the WHERE clause, so
   each combination gets its own efficient, cached plan. Values are passed
   as parameters to sp_executesql (no SQL injection). The sort column comes
   from a fixed list, never from user text.
   ===================================================================== */
CREATE OR ALTER PROCEDURE dbo.usp_SearchApplications
    @CountyId   tinyint      = NULL,
    @ProgramId  tinyint      = NULL,
    @Status     varchar(15)  = NULL,
    @LastName   nvarchar(50) = NULL,     -- "starts with" search
    @FromDate   date         = NULL,
    @ToDate     date         = NULL,
    @SortBy     varchar(20)  = 'SubmittedOn',   -- SubmittedOn | LastName | Status
    @SortDesc   bit          = 1,
    @PageNumber int          = 1,
    @PageSize   int          = 25
AS
BEGIN
    SET NOCOUNT ON;

    IF @PageNumber < 1 SET @PageNumber = 1;
    IF @PageSize NOT BETWEEN 1 AND 200 SET @PageSize = 25;

    DECLARE @OrderBy nvarchar(100) =
        CASE @SortBy
            WHEN 'LastName' THEN N'ap.LastName, ap.FirstName'
            WHEN 'Status'   THEN N'a.Status'
            ELSE                 N'a.SubmittedOn'
        END + CASE WHEN @SortDesc = 1 THEN N' DESC' ELSE N' ASC' END + N', a.ApplicationId';

    DECLARE @sql nvarchar(max) = N'
SELECT a.ApplicationId,
       Applicant   = CONCAT(ap.LastName, N'', '', ap.FirstName),
       c.CountyName,
       p.ProgramName,
       a.Status,
       a.SubmittedOn,
       a.DecisionOn,
       a.ApprovedMonthlyAmount,
       TotalRows   = COUNT(*) OVER ()
FROM dbo.Application AS a
JOIN dbo.Applicant   AS ap ON ap.ApplicantId = a.ApplicantId
JOIN dbo.County      AS c  ON c.CountyId     = a.CountyId
JOIN dbo.Program     AS p  ON p.ProgramId    = a.ProgramId
WHERE 1 = 1';

    IF @CountyId  IS NOT NULL SET @sql += N' AND a.CountyId = @CountyId';
    IF @ProgramId IS NOT NULL SET @sql += N' AND a.ProgramId = @ProgramId';
    IF @Status    IS NOT NULL SET @sql += N' AND a.Status = @Status';
    IF @LastName  IS NOT NULL SET @sql += N' AND ap.LastName LIKE @LastName + N''%''';
    IF @FromDate  IS NOT NULL SET @sql += N' AND a.SubmittedOn >= @FromDate';
    IF @ToDate    IS NOT NULL SET @sql += N' AND a.SubmittedOn < DATEADD(DAY, 1, CAST(@ToDate AS datetime2(0)))';

    SET @sql += N'
ORDER BY ' + @OrderBy + N'
OFFSET (@PageNumber - 1) * @PageSize ROWS FETCH NEXT @PageSize ROWS ONLY;';

    EXEC sys.sp_executesql @sql,
        N'@CountyId tinyint, @ProgramId tinyint, @Status varchar(15), @LastName nvarchar(50),
          @FromDate date, @ToDate date, @PageNumber int, @PageSize int',
        @CountyId, @ProgramId, @Status, @LastName, @FromDate, @ToDate, @PageNumber, @PageSize;
END;
GO

/* =====================================================================
   APPROVE an application
   All-or-nothing: status change + audit row commit together.
   Business rules raise clear errors (50001-50004) with THROW.
   ===================================================================== */
CREATE OR ALTER PROCEDURE dbo.usp_ApproveApplication
    @ApplicationId int,
    @MonthlyAmount decimal(10,2),
    @ApprovedBy    nvarchar(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;     -- any error rolls back the whole transaction

    DECLARE @Status varchar(15), @MaxBenefit decimal(10,2);

    BEGIN TRY
        BEGIN TRANSACTION;

        /* UPDLOCK + HOLDLOCK: lock the row so two case workers cannot approve it at the same time */
        SELECT @Status = a.Status, @MaxBenefit = p.MaxMonthlyBenefit
        FROM dbo.Application AS a WITH (UPDLOCK, HOLDLOCK)
        JOIN dbo.Program     AS p ON p.ProgramId = a.ProgramId
        WHERE a.ApplicationId = @ApplicationId;

        IF @Status IS NULL
            THROW 50001, N'Application not found.', 1;
        IF @Status NOT IN ('Submitted', 'UnderReview')
            THROW 50002, N'Only open applications (Submitted or UnderReview) can be approved.', 1;
        IF @MonthlyAmount IS NULL OR @MonthlyAmount <= 0
            THROW 50003, N'Monthly amount must be greater than zero.', 1;
        IF @MonthlyAmount > @MaxBenefit
        BEGIN
            DECLARE @msg nvarchar(200) = CONCAT(N'Monthly amount exceeds the program maximum of ', @MaxBenefit, N'.');
            THROW 50004, @msg, 1;
        END;

        UPDATE dbo.Application
           SET Status = 'Approved',
               DecisionOn = SYSDATETIME(),
               ApprovedMonthlyAmount = @MonthlyAmount
         WHERE ApplicationId = @ApplicationId;

        INSERT dbo.StatusHistory (ApplicationId, FromStatus, ToStatus, ChangedBy)
        VALUES (@ApplicationId, @Status, 'Approved', COALESCE(@ApprovedBy, SUSER_SNAME()));

        COMMIT TRANSACTION;

        SELECT ApplicationId, Status, DecisionOn, ApprovedMonthlyAmount
        FROM dbo.Application WHERE ApplicationId = @ApplicationId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;     -- re-raise the original error to the caller
    END CATCH
END;
GO

/* =====================================================================
   SSIS LOAD: validate staged rows, then upsert with MERGE
   - Every row is type-checked with TRY_CONVERT; bad rows go to
     etl.ImportError with a reason (nothing is silently dropped).
   - Applicants are matched on name + date of birth; new ones are inserted.
   - Applications are matched on ExternalRef: new ones inserted, changed
     ones updated, unchanged ones left alone. Re-running the same file
     is safe (idempotent).
   ===================================================================== */
CREATE OR ALTER PROCEDURE etl.usp_LoadApplications
    @BatchId    uniqueidentifier,
    @SourceFile nvarchar(260) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Started datetime2(0) = SYSDATETIME();

    BEGIN TRY
        /* ---- 1. Convert and validate ---- */
        DROP TABLE IF EXISTS #Rows;

        SELECT s.StagingId,
               ExternalRef   = NULLIF(TRIM(s.ExternalRef), ''),
               FirstName     = NULLIF(TRIM(s.FirstName), N''),
               LastName      = NULLIF(TRIM(s.LastName), N''),
               DateOfBirth   = TRY_CONVERT(date, s.DateOfBirth, 23),           -- yyyy-mm-dd
               c.CountyId,
               HouseholdSize = TRY_CONVERT(tinyint, s.HouseholdSize),
               MonthlyIncome = TRY_CONVERT(decimal(10,2), s.MonthlyIncome),
               p.ProgramId,
               SubmittedOn   = TRY_CONVERT(datetime2(0), s.SubmittedOn, 126),  -- ISO 8601
               DupNo         = ROW_NUMBER() OVER (PARTITION BY NULLIF(TRIM(s.ExternalRef), '') ORDER BY s.StagingId),
               s.CountyName, s.ProgramCode,
               RawDob = s.DateOfBirth, RawHousehold = s.HouseholdSize, RawIncome = s.MonthlyIncome, RawSubmitted = s.SubmittedOn,
               ErrorReason = CAST(NULL AS nvarchar(400))                     -- filled in by the next statement
        INTO #Rows
        FROM staging.ApplicationImport AS s
        LEFT JOIN dbo.County  AS c ON c.CountyName  = TRIM(s.CountyName)
        LEFT JOIN dbo.Program AS p ON p.ProgramCode = UPPER(TRIM(s.ProgramCode))
        WHERE s.BatchId = @BatchId;

        UPDATE #Rows
           SET ErrorReason = CASE
                WHEN ExternalRef IS NULL                         THEN N'Missing ExternalRef'
                WHEN DupNo > 1                                   THEN N'Duplicate ExternalRef in the same file'
                WHEN FirstName IS NULL OR LastName IS NULL       THEN N'Missing first or last name'
                WHEN DateOfBirth IS NULL                         THEN CONCAT(N'Invalid DateOfBirth "', RawDob, N'" (expected yyyy-mm-dd)')
                WHEN DateOfBirth > DATEADD(YEAR, -18, SYSDATETIME()) THEN N'Applicant is under 18'
                WHEN CountyId IS NULL                            THEN CONCAT(N'Unknown county "', CountyName, N'"')
                WHEN HouseholdSize IS NULL OR HouseholdSize NOT BETWEEN 1 AND 20
                                                                 THEN CONCAT(N'Household size "', RawHousehold, N'" must be 1-20')
                WHEN MonthlyIncome IS NULL OR MonthlyIncome < 0  THEN CONCAT(N'Invalid monthly income "', RawIncome, N'"')
                WHEN ProgramId IS NULL                           THEN CONCAT(N'Unknown program code "', ProgramCode, N'"')
                WHEN SubmittedOn IS NULL                         THEN CONCAT(N'Invalid SubmittedOn "', RawSubmitted, N'"')
                WHEN SubmittedOn > SYSDATETIME()                 THEN N'SubmittedOn is in the future'
               END;

        BEGIN TRANSACTION;

        /* ---- 2. Log rejected rows ---- */
        INSERT etl.ImportError (BatchId, StagingId, ExternalRef, ErrorReason)
        SELECT @BatchId, StagingId, ExternalRef, ErrorReason
        FROM #Rows WHERE ErrorReason IS NOT NULL;

        /* ---- 3. Insert applicants we have not seen before ---- */
        INSERT dbo.Applicant (FirstName, LastName, DateOfBirth, CountyId, HouseholdSize, MonthlyIncome)
        SELECT DISTINCT r.FirstName, r.LastName, r.DateOfBirth, r.CountyId, r.HouseholdSize, r.MonthlyIncome
        FROM #Rows AS r
        WHERE r.ErrorReason IS NULL
          AND NOT EXISTS (SELECT 1 FROM dbo.Applicant AS ap
                          WHERE ap.FirstName = r.FirstName AND ap.LastName = r.LastName
                            AND ap.DateOfBirth = r.DateOfBirth);

        /* ---- 4. Upsert applications with MERGE ---- */
        DECLARE @Actions TABLE (MergeAction nvarchar(10));

        MERGE dbo.Application WITH (HOLDLOCK) AS tgt
        USING
        (
            SELECT r.ExternalRef, ap.ApplicantId, r.ProgramId, r.CountyId, r.SubmittedOn
            FROM #Rows AS r
            CROSS APPLY (SELECT TOP (1) ApplicantId FROM dbo.Applicant AS x
                         WHERE x.FirstName = r.FirstName AND x.LastName = r.LastName
                           AND x.DateOfBirth = r.DateOfBirth
                         ORDER BY x.ApplicantId) AS ap
            WHERE r.ErrorReason IS NULL
        ) AS src
        ON  tgt.SourceSystem = 'PartnerFile'
        AND tgt.ExternalRef  = src.ExternalRef
        WHEN MATCHED AND tgt.Status IN ('Submitted','UnderReview')       -- only open applications can be corrected
                     AND (tgt.ProgramId <> src.ProgramId OR tgt.CountyId <> src.CountyId) THEN
            UPDATE SET ProgramId = src.ProgramId, CountyId = src.CountyId
        WHEN NOT MATCHED BY TARGET THEN
            INSERT (ApplicantId, ProgramId, CountyId, Status, SubmittedOn, SourceSystem, ExternalRef)
            VALUES (src.ApplicantId, src.ProgramId, src.CountyId, 'Submitted', src.SubmittedOn, 'PartnerFile', src.ExternalRef)
        OUTPUT $action INTO @Actions (MergeAction);

        /* Audit row for each new application */
        INSERT dbo.StatusHistory (ApplicationId, FromStatus, ToStatus, ChangedOn, ChangedBy)
        SELECT a.ApplicationId, NULL, 'Submitted', a.SubmittedOn, N'ssis-import'
        FROM dbo.Application AS a
        WHERE a.SourceSystem = 'PartnerFile'
          AND NOT EXISTS (SELECT 1 FROM dbo.StatusHistory AS h WHERE h.ApplicationId = a.ApplicationId);

        /* ---- 5. Log the batch and clear staging ---- */
        INSERT etl.ImportLog (BatchId, SourceFile, StartedOn, FinishedOn, RowsInFile, RowsInserted, RowsUpdated, RowsRejected, Outcome)
        SELECT @BatchId, @SourceFile, @Started, SYSDATETIME(),
               (SELECT COUNT(*) FROM #Rows),
               (SELECT COUNT(*) FROM @Actions WHERE MergeAction = 'INSERT'),
               (SELECT COUNT(*) FROM @Actions WHERE MergeAction = 'UPDATE'),
               (SELECT COUNT(*) FROM #Rows WHERE ErrorReason IS NOT NULL),
               'Succeeded';

        DELETE staging.ApplicationImport WHERE BatchId = @BatchId;

        COMMIT TRANSACTION;

        SELECT BatchId, RowsInFile, RowsInserted, RowsUpdated, RowsRejected
        FROM etl.ImportLog WHERE BatchId = @BatchId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

        IF NOT EXISTS (SELECT 1 FROM etl.ImportLog WHERE BatchId = @BatchId)
            INSERT etl.ImportLog (BatchId, SourceFile, StartedOn, FinishedOn, Outcome)
            VALUES (@BatchId, @SourceFile, @Started, SYSDATETIME(), 'Failed');

        THROW;
    END CATCH
END;
GO

/* =====================================================================
   REPORT PROCEDURES (SSRS datasets)
   Parameter value 0 means "All" for drop-down parameters.
   ===================================================================== */

CREATE OR ALTER PROCEDURE rpt.usp_ProgramList
AS
BEGIN
    SET NOCOUNT ON;
    SELECT ProgramId = CAST(0 AS int), ProgramName = N'All programs', SortOrder = 0
    UNION ALL
    SELECT ProgramId, ProgramName, 1 FROM dbo.Program
    ORDER BY SortOrder, ProgramName;
END;
GO

CREATE OR ALTER PROCEDURE rpt.usp_CountyList
AS
BEGIN
    SET NOCOUNT ON;
    SELECT CountyId = CAST(0 AS int), CountyName = N'All counties', SortOrder = 0
    UNION ALL
    SELECT CountyId, CountyName, 1 FROM dbo.County
    ORDER BY SortOrder, CountyName;
END;
GO

/* ---------------------------------------------------------------------
   Report 1 - County Summary
   One row per county; the report groups by Region with drill-down and
   subtotals. Approval rate is calculated from decided applications only.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_CountySummary
    @FromDate  date,
    @ToDate    date,
    @ProgramId int = 0
AS
BEGIN
    SET NOCOUNT ON;

    IF @FromDate > @ToDate
        THROW 50100, N'From date must be on or before To date.', 1;

    SELECT c.Region,
           c.CountyName,
           Received          = COUNT(a.ApplicationId),
           Approved          = SUM(CASE WHEN a.Status = 'Approved' THEN 1 ELSE 0 END),
           Denied            = SUM(CASE WHEN a.Status = 'Denied'   THEN 1 ELSE 0 END),
           Pending           = SUM(CASE WHEN a.Status IN ('Submitted','UnderReview') THEN 1 ELSE 0 END),
           Withdrawn         = SUM(CASE WHEN a.Status = 'Withdrawn' THEN 1 ELSE 0 END),
           AvgDaysToDecide   = AVG(CASE WHEN a.DecisionOn IS NOT NULL
                                        THEN DATEDIFF(DAY, a.SubmittedOn, a.DecisionOn) * 1.0 END),
           MonthlyCommitment = COALESCE(SUM(a.ApprovedMonthlyAmount), 0)
    FROM dbo.County AS c
    LEFT JOIN dbo.Application AS a                      -- LEFT JOIN: counties with no applications still appear
           ON  a.CountyId    = c.CountyId
           AND a.SubmittedOn >= @FromDate
           AND a.SubmittedOn <  DATEADD(DAY, 1, CAST(@ToDate AS datetime2(0)))
           AND (@ProgramId = 0 OR a.ProgramId = @ProgramId)
    GROUP BY c.Region, c.CountyName
    ORDER BY c.Region, c.CountyName
    OPTION (RECOMPILE);
END;
GO

/* ---------------------------------------------------------------------
   Report 2 - Monthly Trend
   Calendar CTE so every month appears; LAG for month-over-month change.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_MonthlyTrend
    @FromMonth date,
    @ToMonth   date,
    @ProgramId int = 0,
    @CountyId  int = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @From date = DATEFROMPARTS(YEAR(@FromMonth), MONTH(@FromMonth), 1),
            @To   date = DATEFROMPARTS(YEAR(@ToMonth),   MONTH(@ToMonth),   1);

    WITH Calendar AS
    (
        SELECT MonthStart = @From
        UNION ALL
        SELECT DATEADD(MONTH, 1, MonthStart) FROM Calendar WHERE MonthStart < @To
    ),
    Apps AS
    (
        SELECT MonthStart = DATEFROMPARTS(YEAR(SubmittedOn), MONTH(SubmittedOn), 1),
               Received   = COUNT(*),
               Approved   = SUM(CASE WHEN Status = 'Approved' THEN 1 ELSE 0 END),
               Denied     = SUM(CASE WHEN Status = 'Denied'   THEN 1 ELSE 0 END)
        FROM dbo.Application
        WHERE SubmittedOn >= @From AND SubmittedOn < DATEADD(MONTH, 1, @To)
          AND (@ProgramId = 0 OR ProgramId = @ProgramId)
          AND (@CountyId  = 0 OR CountyId  = @CountyId)
        GROUP BY DATEFROMPARTS(YEAR(SubmittedOn), MONTH(SubmittedOn), 1)
    ),
    Paid AS
    (
        SELECT pay.PaymentMonth, AmountPaid = SUM(pay.Amount), Recipients = COUNT(*)
        FROM dbo.Payment AS pay
        JOIN dbo.Application AS a ON a.ApplicationId = pay.ApplicationId
        WHERE pay.PaymentMonth BETWEEN @From AND @To
          AND (@ProgramId = 0 OR a.ProgramId = @ProgramId)
          AND (@CountyId  = 0 OR a.CountyId  = @CountyId)
        GROUP BY pay.PaymentMonth
    ),
    Joined AS
    (
        SELECT cal.MonthStart,
               Received   = COALESCE(ap.Received, 0),
               Approved   = COALESCE(ap.Approved, 0),
               Denied     = COALESCE(ap.Denied, 0),
               Recipients = COALESCE(pd.Recipients, 0),
               AmountPaid = COALESCE(pd.AmountPaid, 0)
        FROM Calendar AS cal
        LEFT JOIN Apps AS ap ON ap.MonthStart   = cal.MonthStart
        LEFT JOIN Paid AS pd ON pd.PaymentMonth = cal.MonthStart
    )
    SELECT MonthStart,
           MonthLabel        = FORMAT(MonthStart, 'MMM yyyy'),
           Received,
           Approved,
           Denied,
           ApprovalRate      = CAST(Approved * 1.0 / NULLIF(Approved + Denied, 0) AS decimal(5,4)),
           ReceivedChangePct = CAST((Received - LAG(Received) OVER (ORDER BY MonthStart)) * 1.0
                                    / NULLIF(LAG(Received) OVER (ORDER BY MonthStart), 0) AS decimal(7,4)),
           Recipients,
           AmountPaid,
           AmountPaidYTD     = SUM(AmountPaid) OVER (PARTITION BY YEAR(MonthStart) ORDER BY MonthStart
                                                     ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
    FROM Joined
    ORDER BY MonthStart
    OPTION (MAXRECURSION 400, RECOMPILE);
END;
GO

/* ---------------------------------------------------------------------
   Report 3 - Payment Gaps (gaps and islands)
   Lists every break in monthly payments that started in the date range.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_PaymentGaps
    @FromMonth       date,
    @ToMonth         date,
    @CountyId        int = 0,
    @MinMonthsMissed int = 1
AS
BEGIN
    SET NOCOUNT ON;

    WITH Numbered AS
    (
        SELECT pay.ApplicationId, pay.PaymentMonth,
               GroupKey = DATEADD(MONTH, -ROW_NUMBER() OVER (PARTITION BY pay.ApplicationId ORDER BY pay.PaymentMonth),
                                  pay.PaymentMonth)
        FROM dbo.Payment AS pay
        JOIN dbo.Application AS a ON a.ApplicationId = pay.ApplicationId
        WHERE (@CountyId = 0 OR a.CountyId = @CountyId)
    ),
    Islands AS
    (
        SELECT ApplicationId, IslandStart = MIN(PaymentMonth), IslandEnd = MAX(PaymentMonth)
        FROM Numbered
        GROUP BY ApplicationId, GroupKey
    ),
    Gaps AS
    (
        SELECT ApplicationId,
               GapStart = DATEADD(MONTH, 1, IslandEnd),
               ResumedOn = LEAD(IslandStart) OVER (PARTITION BY ApplicationId ORDER BY IslandStart)
        FROM Islands
    )
    SELECT c.Region,
           c.CountyName,
           g.ApplicationId,
           Applicant    = CONCAT(ap.LastName, N', ', ap.FirstName),
           p.ProgramName,
           g.GapStart,
           GapEnd       = DATEADD(MONTH, -1, g.ResumedOn),
           MonthsMissed = DATEDIFF(MONTH, g.GapStart, g.ResumedOn),
           AmountNotPaid = DATEDIFF(MONTH, g.GapStart, g.ResumedOn) * a.ApprovedMonthlyAmount
    FROM Gaps AS g
    JOIN dbo.Application AS a  ON a.ApplicationId = g.ApplicationId
    JOIN dbo.Applicant   AS ap ON ap.ApplicantId  = a.ApplicantId
    JOIN dbo.County      AS c  ON c.CountyId      = a.CountyId
    JOIN dbo.Program     AS p  ON p.ProgramId     = a.ProgramId
    WHERE g.ResumedOn IS NOT NULL
      AND g.GapStart BETWEEN @FromMonth AND @ToMonth
      AND DATEDIFF(MONTH, g.GapStart, g.ResumedOn) >= @MinMonthsMissed
    ORDER BY c.Region, c.CountyName, MonthsMissed DESC, g.GapStart
    OPTION (RECOMPILE);
END;
GO

/* ---------------------------------------------------------------------
   Report 4 - Application Payments (drill-through from Payment Gaps)
   Every month from first to last payment, marked Paid or Missed.
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_ApplicationPayments
    @ApplicationId int
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @First date, @Last date;
    SELECT @First = MIN(PaymentMonth), @Last = MAX(PaymentMonth)
    FROM dbo.Payment WHERE ApplicationId = @ApplicationId;

    WITH Calendar AS
    (
        SELECT MonthStart = @First WHERE @First IS NOT NULL
        UNION ALL
        SELECT DATEADD(MONTH, 1, MonthStart) FROM Calendar WHERE MonthStart < @Last
    )
    SELECT a.ApplicationId,
           Applicant   = CONCAT(ap.LastName, N', ', ap.FirstName),
           p.ProgramName,
           c.CountyName,
           a.ApprovedMonthlyAmount,
           a.DecisionOn,
           cal.MonthStart,
           PaymentStatus = CASE WHEN pay.PaymentId IS NULL THEN 'Missed' ELSE 'Paid' END,
           pay.Amount,
           pay.PaidOn
    FROM dbo.Application AS a
    JOIN dbo.Applicant   AS ap ON ap.ApplicantId = a.ApplicantId
    JOIN dbo.Program     AS p  ON p.ProgramId    = a.ProgramId
    JOIN dbo.County      AS c  ON c.CountyId     = a.CountyId
    CROSS JOIN Calendar  AS cal
    LEFT JOIN dbo.Payment AS pay ON pay.ApplicationId = a.ApplicationId AND pay.PaymentMonth = cal.MonthStart
    WHERE a.ApplicationId = @ApplicationId
    ORDER BY cal.MonthStart
    OPTION (MAXRECURSION 400);
END;
GO

PRINT 'Stored procedures created.';
GO

/* ---------- Try them ----------
EXEC dbo.usp_SearchApplications @CountyId = 8, @Status = 'Approved', @SortBy = 'LastName', @SortDesc = 0;
EXEC dbo.usp_SearchApplications @LastName = N'Gar', @FromDate = '2026-06-01', @PageNumber = 2;

DECLARE @Open int = (SELECT TOP (1) ApplicationId FROM dbo.Application WHERE Status = 'UnderReview' ORDER BY ApplicationId);
EXEC dbo.usp_ApproveApplication @ApplicationId = @Open, @MonthlyAmount = 450.00;
EXEC dbo.usp_ApproveApplication @ApplicationId = @Open, @MonthlyAmount = 450.00;   -- fails: already approved (50002)

EXEC rpt.usp_CountySummary   @FromDate = '2026-01-01', @ToDate = '2026-11-30', @ProgramId = 0;
EXEC rpt.usp_MonthlyTrend    @FromMonth = '2025-01-01', @ToMonth = '2026-11-01';
EXEC rpt.usp_PaymentGaps     @FromMonth = '2025-01-01', @ToMonth = '2026-11-01', @CountyId = 0, @MinMonthsMissed = 2;
EXEC rpt.usp_ApplicationPayments @ApplicationId = 1001;
*/
