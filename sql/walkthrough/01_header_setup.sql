/* =====================================================================================
   WideWorldImporters BI pipeline: every query, step by step
   -------------------------------------------------------------------------------------
   Project : WideWorldImporters BI (SQL Server project)
   Target  : localhost\DEV, database WWI_BI      (SQL Server 2025 Enterprise Developer)
   Source  : localhost\SQLEXPRESS, database WideWorldImporters (SQL Server 2025 Express)
   Author  : Daniel Guarino
   Date    : 2026-12-14

   WHAT THIS SCRIPT IS
   These are the plain queries that the SSIS pipeline will run later, one step at a time,
   so each step can be executed and checked by hand before it is wrapped in a stored
   procedure or an SSIS task. Nothing here is a stored procedure.

   HOW TO RUN IT
   - Every section header says WHERE it runs:
       [TARGET]  run on localhost\DEV, database WWI_BI
       [SOURCE]  run on localhost\SQLEXPRESS, database WideWorldImporters
   - Sections 00-04 are one-off: they create the database and all objects.
   - Sections 10-99 are ONE BATCH (one pipeline run). Run them in order, top to bottom.
     Section 10 opens the batch; section 99 closes it and moves the watermarks.
   - Each load section ends with "-- CHECK" queries: run them to see what the step did.
   - Each section is its own T-SQL batch (it ends with GO), so local variables are
     re-declared at the top of every section. The running batch is always:
         SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running'

   CONTENTS
     One-off  00 Database and schemas        01 etl control tables      02 33 stage tables
              03 dw dimensions/bridge/facts  04 rpt views
     Batch    10 Start batch                 11 [SOURCE] extraction     12 Manual stage load
              20 Calendar and time           21 SCD1 dimensions         22 SCD2 dimensions + bridge
              30 Transaction facts           31 Accumulating snapshot   32 Periodic snapshots
              90 Validation                  99 Close batch, move watermarks

   HOW SSIS MAPS TO THIS SCRIPT
   - Section 11 (extraction SELECTs) = the OLE DB Source queries of the stage data flows.
     The "?" parameters of SSIS appear here as @LowerBound / @UpperBound variables.
   - Section 12 (linked-server INSERTs) is ONLY for manual testing on DEV: it does the
     same copy as the SSIS data flows, through a linked server to SQLEXPRESS.
   - Sections 20-32 = the Execute SQL Tasks that will later call etl.Load* procedures.
   - Section 90 = package 90_Validate.  Section 99 = etl.EndBatch + etl.SetWatermark.

   CONVENTIONS (see "WideWorldImporters SSIS pipeline design.md")
   - Surrogate keys: <Entity>Key int IDENTITY. Unknown member = -1.
   - Date keys: int yyyymmdd.  19000101 = Unknown date.  99991231 = Not yet happened.
     Expression used everywhere:  CONVERT(int, CONVERT(char(8), <date>, 112))
   - SCD2 dimensions keep the source temporal period (ValidFrom/ValidTo, datetime2) and a
     day-level range (RowStartDate/RowEndDate, date) used by fact lookups:
         fact date BETWEEN RowStartDate AND RowEndDate
     The first version of each business key starts at 1900-01-01, so facts dated before
     the first recorded version still find a key.
   - Every dw row carries LoadBatchID and LoadedAt (lineage).
   ===================================================================================== */


/* =====================================================================================
   00  [TARGET]  Database and schemas  (one-off)
   ===================================================================================== */
-- Run while connected to localhost\DEV (any database).
IF DB_ID(N'WWI_BI') IS NULL
    CREATE DATABASE WWI_BI;
GO
ALTER DATABASE WWI_BI SET RECOVERY SIMPLE;   -- BI database: reloadable, no point-in-time restore needed
GO
USE WWI_BI;
GO
-- One schema per layer.
IF SCHEMA_ID(N'stage') IS NULL EXEC (N'CREATE SCHEMA stage AUTHORIZATION dbo');  -- raw copy of the source
IF SCHEMA_ID(N'etl')   IS NULL EXEC (N'CREATE SCHEMA etl   AUTHORIZATION dbo');  -- load control
IF SCHEMA_ID(N'dw')    IS NULL EXEC (N'CREATE SCHEMA dw    AUTHORIZATION dbo');  -- dimensional model
IF SCHEMA_ID(N'rpt')   IS NULL EXEC (N'CREATE SCHEMA rpt   AUTHORIZATION dbo');  -- views for Power BI
GO


/* =====================================================================================
   01  [TARGET]  Control tables in schema etl  (one-off)
   ===================================================================================== */
USE WWI_BI;
GO
-- One row per pipeline run. The upper bounds are captured ONCE when the batch starts and
-- shared by every incremental extract, so headers and lines are cut at the same instant.
--   UpperBoundLocal: compared with LastEditedWhen (source uses SYSDATETIME, local time)
--   UpperBoundUtc  : compared with ValidTo of the _Archive tables (temporal tables use UTC)
IF OBJECT_ID(N'etl.LoadBatch') IS NULL
CREATE TABLE etl.LoadBatch (
    LoadBatchID      int IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_LoadBatch PRIMARY KEY,
    LoadMode         varchar(11)  NOT NULL CONSTRAINT CK_etl_LoadBatch_Mode CHECK (LoadMode IN ('Full','Incremental')),
    BatchDate        date         NOT NULL,
    UpperBoundLocal  datetime2(7) NOT NULL,
    UpperBoundUtc    datetime2(7) NOT NULL,
    Status           varchar(10)  NOT NULL CONSTRAINT CK_etl_LoadBatch_Status CHECK (Status IN ('Running','Succeeded','Failed')),
    StartedAt        datetime2(0) NOT NULL CONSTRAINT DF_etl_LoadBatch_StartedAt DEFAULT SYSDATETIME(),
    EndedAt          datetime2(0) NULL
);

-- One row per step of a batch (SSIS writes it from every package and OnError handler).
IF OBJECT_ID(N'etl.LoadLog') IS NULL
CREATE TABLE etl.LoadLog (
    LoadLogID     bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_etl_LoadLog PRIMARY KEY,
    LoadBatchID   int           NOT NULL CONSTRAINT FK_etl_LoadLog_Batch REFERENCES etl.LoadBatch (LoadBatchID),
    PackageName   nvarchar(100) NULL,
    TargetObject  nvarchar(128) NOT NULL,
    RowsRead      bigint        NULL,
    RowsInserted  bigint        NULL,
    RowsUpdated   bigint        NULL,
    RowsDeleted   bigint        NULL,
    Status        varchar(10)   NOT NULL,
    ErrorMessage  nvarchar(4000) NULL,
    StartedAt     datetime2(0)  NOT NULL CONSTRAINT DF_etl_LoadLog_StartedAt DEFAULT SYSDATETIME(),
    EndedAt       datetime2(0)  NULL
);

-- Last successful upper bound per incremental source table.
-- Date/time watermarks go in LastValueDateTime, ID watermarks in LastValueBigint.
IF OBJECT_ID(N'etl.Watermark') IS NULL
CREATE TABLE etl.Watermark (
    SourceTable        sysname      NOT NULL CONSTRAINT PK_etl_Watermark PRIMARY KEY,
    WatermarkColumn    sysname      NOT NULL,
    LastValueDateTime  datetime2(7) NULL,
    LastValueBigint    bigint       NULL,
    UpdatedAt          datetime2(0) NULL
);

-- Configurable values used by the loads.
IF OBJECT_ID(N'etl.Parameter') IS NULL
CREATE TABLE etl.Parameter (
    ParameterName   sysname       NOT NULL CONSTRAINT PK_etl_Parameter PRIMARY KEY,
    ParameterValue  nvarchar(100) NOT NULL,
    Description     nvarchar(400) NULL
);
GO

-- Seed the 14 incremental tables (see section 6 of the design document).
-- NULL watermark = never loaded: the first extract takes everything.
MERGE etl.Watermark AS t
USING (VALUES
    (N'Sales.Orders',                         N'LastEditedWhen'),
    (N'Sales.OrderLines',                     N'LastEditedWhen'),
    (N'Sales.Invoices',                       N'LastEditedWhen'),
    (N'Sales.InvoiceLines',                   N'LastEditedWhen'),
    (N'Sales.CustomerTransactions',           N'LastEditedWhen'),
    (N'Purchasing.PurchaseOrders',            N'LastEditedWhen'),
    (N'Purchasing.PurchaseOrderLines',        N'LastEditedWhen'),
    (N'Purchasing.SupplierTransactions',      N'LastEditedWhen'),
    (N'Warehouse.StockItemTransactions',      N'LastEditedWhen'),
    (N'Sales.Customers_Archive',              N'ValidTo'),
    (N'Warehouse.StockItems_Archive',         N'ValidTo'),
    (N'Purchasing.Suppliers_Archive',         N'ValidTo'),
    (N'Warehouse.ColdRoomTemperatures_Archive', N'ValidTo'),
    (N'Warehouse.VehicleTemperatures',        N'VehicleTemperatureID')
) AS s (SourceTable, WatermarkColumn)
ON t.SourceTable = s.SourceTable
WHEN NOT MATCHED THEN INSERT (SourceTable, WatermarkColumn) VALUES (s.SourceTable, s.WatermarkColumn);

-- Temperature thresholds (decision of 2026-12-14, "option B": regulation + early warning).
-- Three levels per equipment type, used by FactTemperatureHourly:
--   Min/Max   acceptable range. Outside it = OutOfRangeCount.
--             Cold room 0-5 deg C: UK FSA recommended range for chilled storage.
--             Vehicles  1-5 deg C: common HACCP operating range for refrigerated vehicles.
--   Warning   still in range but close to the upper limit (> 4.5 deg C) = WarningCount.
--   Critical  above the UK legal maximum for chilled food (> 8 deg C) = CriticalCount.
-- The source data is synthetic (uniform 3-5 deg C), so OutOfRange and Critical stay at 0;
-- the Warning level is what varies in the analysis.
MERGE etl.Parameter AS t
USING (VALUES
    (N'ColdRoomMinTemperature',      N'0.0', N'Cold room: lowest acceptable temperature (deg C). FSA recommended range 0-5'),
    (N'ColdRoomMaxTemperature',      N'5.0', N'Cold room: highest acceptable temperature (deg C). FSA recommended range 0-5'),
    (N'ColdRoomWarningTemperature',  N'4.5', N'Cold room: early warning above this value (deg C), still within range'),
    (N'ColdRoomCriticalTemperature', N'8.0', N'Cold room: critical breach above this value (deg C). UK legal maximum for chilled food'),
    (N'VehicleMinTemperature',       N'1.0', N'Vehicles: lowest acceptable temperature (deg C). HACCP operating range 1-5'),
    (N'VehicleMaxTemperature',       N'5.0', N'Vehicles: highest acceptable temperature (deg C). HACCP operating range 1-5'),
    (N'VehicleWarningTemperature',   N'4.5', N'Vehicles: early warning above this value (deg C), still within range'),
    (N'VehicleCriticalTemperature',  N'8.0', N'Vehicles: critical breach above this value (deg C). UK legal maximum in transport'),
    (N'SnapshotStartDate',      N'2000-01-01', N'First day of the daily snapshot facts in a Full load (source data starts 2013-01-01)')
) AS s (ParameterName, ParameterValue, Description)
ON t.ParameterName = s.ParameterName
WHEN NOT MATCHED THEN INSERT (ParameterName, ParameterValue, Description) VALUES (s.ParameterName, s.ParameterValue, s.Description);
GO

-- CHECK
SELECT * FROM etl.Watermark ORDER BY SourceTable;
SELECT * FROM etl.Parameter ORDER BY ParameterName;
GO
