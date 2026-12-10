/* =====================================================================
   benefits-data-portfolio
   01 - Create database and tables
   Target : SQL Server 2017 or later (Developer / Express / Standard)
   Data   : All data in this project is synthetic.
   ===================================================================== */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF DB_ID(N'BenefitsData') IS NULL
    CREATE DATABASE BenefitsData;
GO

USE BenefitsData;
GO

/* Drop existing tables (children first) so this script can be re-run */
DROP TABLE IF EXISTS dbo.Payment, dbo.StatusHistory, dbo.Application, dbo.Applicant,
                     dbo.Program, dbo.County,
                     staging.ApplicationImport, etl.ImportError, etl.ImportLog;
GO

/* Schemas: dbo = core data, rpt = report procedures, staging/etl = SSIS import */
IF SCHEMA_ID(N'rpt')     IS NULL EXEC (N'CREATE SCHEMA rpt');
IF SCHEMA_ID(N'staging') IS NULL EXEC (N'CREATE SCHEMA staging');
IF SCHEMA_ID(N'etl')     IS NULL EXEC (N'CREATE SCHEMA etl');
GO

/* ---------------------------------------------------------------------
   Reference tables
   --------------------------------------------------------------------- */
CREATE TABLE dbo.County
(
    CountyId    tinyint      NOT NULL CONSTRAINT PK_County PRIMARY KEY,
    CountyName  nvarchar(50) NOT NULL CONSTRAINT UQ_County_Name UNIQUE,
    Region      nvarchar(20) NOT NULL
);

CREATE TABLE dbo.Program
(
    ProgramId         tinyint       NOT NULL CONSTRAINT PK_Program PRIMARY KEY,
    ProgramCode       varchar(10)   NOT NULL CONSTRAINT UQ_Program_Code UNIQUE,
    ProgramName       nvarchar(100) NOT NULL,
    MaxMonthlyBenefit decimal(10,2) NOT NULL
);
GO

/* ---------------------------------------------------------------------
   Core tables
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Applicant
(
    ApplicantId   int           NOT NULL IDENTITY(1,1) CONSTRAINT PK_Applicant PRIMARY KEY,
    FirstName     nvarchar(50)  NOT NULL,
    LastName      nvarchar(50)  NOT NULL,
    DateOfBirth   date          NOT NULL,
    CountyId      tinyint       NOT NULL CONSTRAINT FK_Applicant_County REFERENCES dbo.County (CountyId),
    HouseholdSize tinyint       NOT NULL CONSTRAINT CK_Applicant_HouseholdSize CHECK (HouseholdSize BETWEEN 1 AND 20),
    MonthlyIncome decimal(10,2) NOT NULL CONSTRAINT CK_Applicant_Income CHECK (MonthlyIncome >= 0),
    CreatedOn     datetime2(0)  NOT NULL CONSTRAINT DF_Applicant_CreatedOn DEFAULT (SYSDATETIME())
);

CREATE TABLE dbo.Application
(
    ApplicationId         int           NOT NULL IDENTITY(1,1) CONSTRAINT PK_Application PRIMARY KEY,
    ApplicantId           int           NOT NULL CONSTRAINT FK_Application_Applicant REFERENCES dbo.Applicant (ApplicantId),
    ProgramId             tinyint       NOT NULL CONSTRAINT FK_Application_Program   REFERENCES dbo.Program (ProgramId),
    CountyId              tinyint       NOT NULL CONSTRAINT FK_Application_County    REFERENCES dbo.County (CountyId),
    Status                varchar(15)   NOT NULL CONSTRAINT DF_Application_Status DEFAULT ('Submitted')
                          CONSTRAINT CK_Application_Status CHECK (Status IN ('Submitted','UnderReview','Approved','Denied','Withdrawn')),
    SubmittedOn           datetime2(0)  NOT NULL CONSTRAINT DF_Application_SubmittedOn DEFAULT (SYSDATETIME()),
    DecisionOn            datetime2(0)  NULL,
    ApprovedMonthlyAmount decimal(10,2) NULL,
    SourceSystem          varchar(20)   NOT NULL CONSTRAINT DF_Application_Source DEFAULT ('Online'),
    ExternalRef           varchar(30)   NULL,     -- key from the partner file loaded by SSIS
    CONSTRAINT CK_Application_Decision CHECK
        (   (Status IN ('Approved','Denied') AND DecisionOn IS NOT NULL)
         OR (Status NOT IN ('Approved','Denied')) ),
    CONSTRAINT CK_Application_Amount CHECK
        (   (Status = 'Approved' AND ApprovedMonthlyAmount > 0)
         OR (Status <> 'Approved' AND ApprovedMonthlyAmount IS NULL) )
);

/* Audit trail: one row per status change */
CREATE TABLE dbo.StatusHistory
(
    StatusHistoryId bigint        NOT NULL IDENTITY(1,1) CONSTRAINT PK_StatusHistory PRIMARY KEY,
    ApplicationId   int           NOT NULL CONSTRAINT FK_StatusHistory_Application REFERENCES dbo.Application (ApplicationId),
    FromStatus      varchar(15)   NULL,
    ToStatus        varchar(15)   NOT NULL,
    ChangedOn       datetime2(0)  NOT NULL CONSTRAINT DF_StatusHistory_ChangedOn DEFAULT (SYSDATETIME()),
    ChangedBy       nvarchar(128) NOT NULL CONSTRAINT DF_StatusHistory_ChangedBy DEFAULT (SUSER_SNAME())
);

/* One payment per approved application per month */
CREATE TABLE dbo.Payment
(
    PaymentId     bigint        NOT NULL IDENTITY(1,1) CONSTRAINT PK_Payment PRIMARY KEY,
    ApplicationId int           NOT NULL CONSTRAINT FK_Payment_Application REFERENCES dbo.Application (ApplicationId),
    PaymentMonth  date          NOT NULL CONSTRAINT CK_Payment_FirstOfMonth CHECK (DAY(PaymentMonth) = 1),
    Amount        decimal(10,2) NOT NULL CONSTRAINT CK_Payment_Amount CHECK (Amount > 0),
    PaidOn        date          NOT NULL,
    CONSTRAINT UQ_Payment_App_Month UNIQUE (ApplicationId, PaymentMonth)
);
GO

/* Indexes that support foreign keys and common joins.
   Workload indexes are added later in 05_performance_tuning.sql
   so the before/after difference can be measured. */
CREATE INDEX IX_Application_ApplicantId  ON dbo.Application (ApplicantId);
CREATE INDEX IX_StatusHistory_App        ON dbo.StatusHistory (ApplicationId, ChangedOn);
CREATE UNIQUE INDEX UX_Application_ExternalRef
    ON dbo.Application (SourceSystem, ExternalRef) WHERE ExternalRef IS NOT NULL;
GO

/* ---------------------------------------------------------------------
   Staging and ETL tables (used by the SSIS package)
   Staging columns are text on purpose: the load never fails on a bad
   value; the procedure validates and logs a reason for each bad row.
   --------------------------------------------------------------------- */
CREATE TABLE staging.ApplicationImport
(
    StagingId     int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ApplicationImport PRIMARY KEY,
    BatchId       uniqueidentifier  NOT NULL,
    ExternalRef   varchar(50)   NULL,
    FirstName     nvarchar(100) NULL,
    LastName      nvarchar(100) NULL,
    DateOfBirth   varchar(50)   NULL,
    CountyName    nvarchar(100) NULL,
    HouseholdSize varchar(50)   NULL,
    MonthlyIncome varchar(50)   NULL,
    ProgramCode   varchar(50)   NULL,
    SubmittedOn   varchar(50)   NULL
);

CREATE TABLE etl.ImportError
(
    ImportErrorId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ImportError PRIMARY KEY,
    BatchId       uniqueidentifier  NOT NULL,
    StagingId     int               NOT NULL,
    ExternalRef   varchar(50)       NULL,
    ErrorReason   nvarchar(400)     NOT NULL,
    LoggedOn      datetime2(0)      NOT NULL CONSTRAINT DF_ImportError_LoggedOn DEFAULT (SYSDATETIME())
);

CREATE TABLE etl.ImportLog
(
    BatchId       uniqueidentifier NOT NULL CONSTRAINT PK_ImportLog PRIMARY KEY,
    SourceFile    nvarchar(260)    NULL,
    StartedOn     datetime2(0)     NOT NULL,
    FinishedOn    datetime2(0)     NULL,
    RowsInFile    int              NULL,
    RowsInserted  int              NULL,
    RowsUpdated   int              NULL,
    RowsRejected  int              NULL,
    Outcome       varchar(15)      NOT NULL
);
GO

PRINT 'Database and tables created.';
GO
