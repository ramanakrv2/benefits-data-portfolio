# SSIS package: LoadPartnerApplications

This package loads a partner agency's monthly CSV file of benefit applications into SQL Server. It uses the standard **staging → validate → load** pattern:

1. **SSIS copies the file into `staging.ApplicationImport`** exactly as it is. Every column is loaded as text, so a bad value can't make the load fail.
2. **`etl.usp_LoadApplications` applies the business rules.**
   - Converts each value to its type and logs every bad row to `etl.ImportError` with a reason.
   - Inserts new applicants.
   - Runs a `MERGE` on the applications: inserts new ones and updates corrected ones.
   - Writes a summary row to `etl.ImportLog`.
3. **On success, the file is moved to an archive folder.** On failure it stays in place, so it can be fixed and re-run.

Keeping the rules in a stored procedure, not in SSIS transforms, makes them easy to test, review and change. It's also set-based, so it's fast at volume.

```
[Execute SQL]  Start batch            SELECT NEWID()  ->  User::BatchId
      |
[Data Flow]    CSV -> staging         Flat File Source -> Derived Column (BatchId) -> OLE DB Destination
      |
[Execute SQL]  Validate and load      EXEC etl.usp_LoadApplications ?, ?   ->  row counts
      |  (on success)
[File System]  Archive the file       Move file to the Archive folder
```

---

## Build it (Visual Studio 2022 + SQL Server Integration Services Projects extension)

### 1. Project, parameters and variables
1. Create an **Integration Services Project** named `BenefitsData.ETL`, and rename `Package.dtsx` to `LoadPartnerApplications.dtsx`.
2. Add these **project parameters**:

   | Name | Type | Value |
   |---|---|---|
   | `SqlServer` | String | `localhost` |
   | `InboundFolder` | String | `C:\Projects\benefits-data-portfolio\benefits-data-portfolio\ssis\sample-data\` |
   | `ArchiveFolder` | String | `C:\Projects\benefits-data-portfolio\benefits-data-portfolio\ssis\archive\` |

3. Add these **package variables**:

   | Name | Type | Value / expression |
   |---|---|---|
   | `BatchId` | String | (set by step 3) |
   | `FileName` | String | `partner_applications_2026_11.csv` |
   | `FilePath` | String | Expression: `@[$Project::InboundFolder] + @[User::FileName]` |
   | `RowsInserted` | Int32 | 0 |
   | `RowsUpdated` | Int32 | 0 |
   | `RowsRejected` | Int32 | 0 |

### 2. Connection managers
- **OLE DB, named `BenefitsData`**
  - Provider: *Microsoft OLE DB Driver for SQL Server*.
  - Database: `BenefitsData`, with Windows authentication.
  - Properties → Expressions: set `ServerName` = `@[$Project::SqlServer]`.
- **Flat File, named `PartnerCsv`**
  - Point it at the sample CSV file.
  - Format: Delimited. Text qualifier: `"`. Tick **Column names in the first data row**.
  - **Advanced page:** select all columns and set DataType = **Unicode string [DT_WSTR]** with OutputColumnWidth = **100**. Loading everything as text means the stored procedure does all the validation.
  - Properties → Expressions: set `ConnectionString` = `@[User::FilePath]`.

### 3. Execute SQL Task: "Start batch"
- Connection: `BenefitsData`. ResultSet: **Single row**.
- SQLStatement: `SELECT BatchId = CAST(NEWID() AS varchar(36));`
- Result Set page: map result name `BatchId` → `User::BatchId`.

### 4. Data Flow Task: "CSV to staging"
1. **Flat File Source** using the `PartnerCsv` connection.
2. **Derived Column** that adds a new column `BatchId` with the expression `(DT_GUID)("{" + @[User::BatchId] + "}")`.
3. **OLE DB Destination**
   - Connection: `BenefitsData`. Table: `[staging].[ApplicationImport]`. Data access mode: **Table or view – fast load**.
   - Mappings: map each CSV column to the column with the same name, and map `BatchId` → `BatchId`. Leave `StagingId` unmapped (it's an identity column).

### 5. Execute SQL Task: "Validate and load"
- SQLStatement: `EXEC etl.usp_LoadApplications @BatchId = ?, @SourceFile = ?;`
- **Parameter Mapping:**

  | Variable | Direction | Data type | Parameter name |
  |---|---|---|---|
  | `User::BatchId` | Input | VARCHAR | 0 |
  | `User::FileName` | Input | NVARCHAR | 1 |

- **ResultSet:** Single row. Map `RowsInserted`, `RowsUpdated` and `RowsRejected` to the package variables with the same names.

### 6. File System Task: "Archive the file"
- Operation: **Move file**. Source: variable `User::FilePath`. Destination: a connection to the `ArchiveFolder` folder.
- Connect it with a **Success** precedence constraint. While you are testing, you can disable this task so the sample file stays where it is.

### 7. Deploy and schedule (optional)
1. Right-click the project and choose **Deploy** to the SSIS Catalog (SSISDB).
2. Create an environment that sets `SqlServer` and the folder paths for each server (Dev, QA, Prod).
3. Schedule it with a **SQL Server Agent** job.

---

## Test it

**Run 1:** run the package with `partner_applications_2026_11.csv` (21 rows).

| Result | Count | Rows |
|---|---|---|
| Inserted | 12 | 0001–0006, 0010 (first copy), 0013, 0017–0020 |
| Rejected | 9 | unknown county (0007), unknown program (0008), invalid date of birth (0009), duplicate in the file (second 0010), missing ExternalRef, household size 0 (0012), negative income (0014), under 18 (0015), income "two thousand" (0016) |

Rows 0006 and 0020 also show that the cleanup works: `food` in lower case and `" Somerset "` with spaces are both accepted.

**Run 2: the same file again.** It inserts **0** rows and updates **0**, because the load is idempotent (safe to re-run).

**Run 3: change `FileName` to `partner_applications_2026_11_corrections.csv`.** It inserts **1** row (0021) and updates **2**: 0003 changes program and 0019 changes county.

Check the results in SSMS:
```sql
SELECT * FROM etl.ImportLog ORDER BY StartedOn DESC;
SELECT * FROM etl.ImportError ORDER BY ImportErrorId DESC;
SELECT * FROM dbo.Application WHERE SourceSystem = 'PartnerFile' AND ExternalRef LIKE 'PF-%';
```

You can also test the procedure without SSIS by loading the staging table by hand:
```sql
DECLARE @b uniqueidentifier = NEWID();
INSERT staging.ApplicationImport (BatchId, ExternalRef, FirstName, LastName, DateOfBirth, CountyName, HouseholdSize, MonthlyIncome, ProgramCode, SubmittedOn)
VALUES (@b, 'PF-TEST-1', N'Test', N'User', '1980-01-01', N'Adams', '2', '1500', 'FOOD', '2026-11-20T10:00:00'),
       (@b, 'PF-TEST-2', N'Bad',  N'Row',  '1980-01-01', N'Nowhere', '2', '1500', 'FOOD', '2026-11-20T10:00:00');
EXEC etl.usp_LoadApplications @BatchId = @b, @SourceFile = N'manual test';
```
