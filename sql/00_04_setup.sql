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
/* =====================================================================================
   02  [TARGET]  Stage tables  (one-off)
   -------------------------------------------------------------------------------------
   One table per source table: stage.<SourceSchema>_<SourceTable>.
   - Same column names and data types as the source (taken from the Dataedo dictionary).
   - Columns with no BI use are left out: photos, passwords, JSON settings, geography
     borders and locations, free-text comments, phone/fax/e-mail, address lines, bank details.
   - No keys, no constraints, all columns NULL-able: stage only lands data.
   - "Full" and "Incremental" tables are TRUNCATED before every load (they hold one load).
   - The two sensor tables are APPEND-ONLY (exception): FactTemperatureHourly re-aggregates
     whole hours, so it needs every reading of an hour, not only the latest delta.
     They carry StageLoadBatchID to know which readings arrived in which batch.
   ===================================================================================== */
USE WWI_BI;
GO

-- Application.Cities  (Full)
-- left out: Location, LastEditedBy
IF OBJECT_ID(N'stage.Application_Cities') IS NULL
CREATE TABLE stage.Application_Cities (
    CityID                       int NULL,
    CityName                     nvarchar(50) NULL,
    StateProvinceID              int NULL,
    LatestRecordedPopulation     bigint NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Application.StateProvinces  (Full)
-- left out: Border, LastEditedBy
IF OBJECT_ID(N'stage.Application_StateProvinces') IS NULL
CREATE TABLE stage.Application_StateProvinces (
    StateProvinceID              int NULL,
    StateProvinceCode            nvarchar(5) NULL,
    StateProvinceName            nvarchar(50) NULL,
    CountryID                    int NULL,
    SalesTerritory               nvarchar(50) NULL,
    LatestRecordedPopulation     bigint NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Application.Countries  (Full)
-- left out: Border, LastEditedBy
IF OBJECT_ID(N'stage.Application_Countries') IS NULL
CREATE TABLE stage.Application_Countries (
    CountryID                    int NULL,
    CountryName                  nvarchar(60) NULL,
    FormalName                   nvarchar(60) NULL,
    IsoAlpha3Code                nvarchar(3) NULL,
    IsoNumericCode               int NULL,
    CountryType                  nvarchar(20) NULL,
    LatestRecordedPopulation     bigint NULL,
    Continent                    nvarchar(30) NULL,
    Region                       nvarchar(30) NULL,
    Subregion                    nvarchar(30) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Application.People  (Full)
-- left out: SearchName, IsPermittedToLogon, LogonName, IsExternalLogonProvider, HashedPassword, IsSystemUser, UserPreferences, PhoneNumber, FaxNumber, EmailAddress, Photo, CustomFields, OtherLanguages, LastEditedBy
IF OBJECT_ID(N'stage.Application_People') IS NULL
CREATE TABLE stage.Application_People (
    PersonID                     int NULL,
    FullName                     nvarchar(50) NULL,
    PreferredName                nvarchar(50) NULL,
    IsEmployee                   bit NULL,
    IsSalesperson                bit NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Application.DeliveryMethods  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Application_DeliveryMethods') IS NULL
CREATE TABLE stage.Application_DeliveryMethods (
    DeliveryMethodID             int NULL,
    DeliveryMethodName           nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Application.PaymentMethods  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Application_PaymentMethods') IS NULL
CREATE TABLE stage.Application_PaymentMethods (
    PaymentMethodID              int NULL,
    PaymentMethodName            nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Application.TransactionTypes  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Application_TransactionTypes') IS NULL
CREATE TABLE stage.Application_TransactionTypes (
    TransactionTypeID            int NULL,
    TransactionTypeName          nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Sales.Customers  (Full)
-- left out: PostalCityID, PhoneNumber, FaxNumber, DeliveryRun, RunPosition, WebsiteURL, DeliveryAddressLine1, DeliveryAddressLine2, DeliveryLocation, PostalAddressLine1, PostalAddressLine2, PostalPostalCode, LastEditedBy
IF OBJECT_ID(N'stage.Sales_Customers') IS NULL
CREATE TABLE stage.Sales_Customers (
    CustomerID                   int NULL,
    CustomerName                 nvarchar(100) NULL,
    BillToCustomerID             int NULL,
    CustomerCategoryID           int NULL,
    BuyingGroupID                int NULL,
    PrimaryContactPersonID       int NULL,
    AlternateContactPersonID     int NULL,
    DeliveryMethodID             int NULL,
    DeliveryCityID               int NULL,
    CreditLimit                  decimal(18, 2) NULL,
    AccountOpenedDate            date NULL,
    StandardDiscountPercentage   decimal(18, 3) NULL,
    IsStatementSent              bit NULL,
    IsOnCreditHold               bit NULL,
    PaymentDays                  int NULL,
    DeliveryPostalCode           nvarchar(10) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Sales.CustomerCategories  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Sales_CustomerCategories') IS NULL
CREATE TABLE stage.Sales_CustomerCategories (
    CustomerCategoryID           int NULL,
    CustomerCategoryName         nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Sales.BuyingGroups  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Sales_BuyingGroups') IS NULL
CREATE TABLE stage.Sales_BuyingGroups (
    BuyingGroupID                int NULL,
    BuyingGroupName              nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Sales.SpecialDeals  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Sales_SpecialDeals') IS NULL
CREATE TABLE stage.Sales_SpecialDeals (
    SpecialDealID                int NULL,
    StockItemID                  int NULL,
    CustomerID                   int NULL,
    BuyingGroupID                int NULL,
    CustomerCategoryID           int NULL,
    StockGroupID                 int NULL,
    DealDescription              nvarchar(30) NULL,
    StartDate                    date NULL,
    EndDate                      date NULL,
    DiscountAmount               decimal(18, 2) NULL,
    DiscountPercentage           decimal(18, 3) NULL,
    UnitPrice                    decimal(18, 2) NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Sales.Customers_Archive  (Incremental, watermark ValidTo)
-- left out: PostalCityID, PhoneNumber, FaxNumber, DeliveryRun, RunPosition, WebsiteURL, DeliveryAddressLine1, DeliveryAddressLine2, DeliveryLocation, PostalAddressLine1, PostalAddressLine2, PostalPostalCode, LastEditedBy
IF OBJECT_ID(N'stage.Sales_Customers_Archive') IS NULL
CREATE TABLE stage.Sales_Customers_Archive (
    CustomerID                   int NULL,
    CustomerName                 nvarchar(100) NULL,
    BillToCustomerID             int NULL,
    CustomerCategoryID           int NULL,
    BuyingGroupID                int NULL,
    PrimaryContactPersonID       int NULL,
    AlternateContactPersonID     int NULL,
    DeliveryMethodID             int NULL,
    DeliveryCityID               int NULL,
    CreditLimit                  decimal(18, 2) NULL,
    AccountOpenedDate            date NULL,
    StandardDiscountPercentage   decimal(18, 3) NULL,
    IsStatementSent              bit NULL,
    IsOnCreditHold               bit NULL,
    PaymentDays                  int NULL,
    DeliveryPostalCode           nvarchar(10) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Sales.Orders  (Incremental, watermark LastEditedWhen)
-- left out: CustomerPurchaseOrderNumber, Comments, DeliveryInstructions, InternalComments, LastEditedBy
IF OBJECT_ID(N'stage.Sales_Orders') IS NULL
CREATE TABLE stage.Sales_Orders (
    OrderID                      int NULL,
    CustomerID                   int NULL,
    SalespersonPersonID          int NULL,
    PickedByPersonID             int NULL,
    ContactPersonID              int NULL,
    BackorderOrderID             int NULL,
    OrderDate                    date NULL,
    ExpectedDeliveryDate         date NULL,
    IsUndersupplyBackordered     bit NULL,
    PickingCompletedWhen         datetime2(7) NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Sales.OrderLines  (Incremental, watermark LastEditedWhen)
-- left out: Description, LastEditedBy
IF OBJECT_ID(N'stage.Sales_OrderLines') IS NULL
CREATE TABLE stage.Sales_OrderLines (
    OrderLineID                  int NULL,
    OrderID                      int NULL,
    StockItemID                  int NULL,
    PackageTypeID                int NULL,
    Quantity                     int NULL,
    UnitPrice                    decimal(18, 2) NULL,
    TaxRate                      decimal(18, 3) NULL,
    PickedQuantity               int NULL,
    PickingCompletedWhen         datetime2(7) NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Sales.Invoices  (Incremental, watermark LastEditedWhen)
-- left out: CustomerPurchaseOrderNumber, CreditNoteReason, Comments, DeliveryInstructions, InternalComments, DeliveryRun, RunPosition, ReturnedDeliveryData, ConfirmedReceivedBy, LastEditedBy
IF OBJECT_ID(N'stage.Sales_Invoices') IS NULL
CREATE TABLE stage.Sales_Invoices (
    InvoiceID                    int NULL,
    CustomerID                   int NULL,
    BillToCustomerID             int NULL,
    OrderID                      int NULL,
    DeliveryMethodID             int NULL,
    ContactPersonID              int NULL,
    AccountsPersonID             int NULL,
    SalespersonPersonID          int NULL,
    PackedByPersonID             int NULL,
    InvoiceDate                  date NULL,
    IsCreditNote                 bit NULL,
    TotalDryItems                int NULL,
    TotalChillerItems            int NULL,
    ConfirmedDeliveryTime        datetime2(7) NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Sales.InvoiceLines  (Incremental, watermark LastEditedWhen)
-- left out: Description, LastEditedBy
IF OBJECT_ID(N'stage.Sales_InvoiceLines') IS NULL
CREATE TABLE stage.Sales_InvoiceLines (
    InvoiceLineID                int NULL,
    InvoiceID                    int NULL,
    StockItemID                  int NULL,
    PackageTypeID                int NULL,
    Quantity                     int NULL,
    UnitPrice                    decimal(18, 2) NULL,
    TaxRate                      decimal(18, 3) NULL,
    TaxAmount                    decimal(18, 2) NULL,
    LineProfit                   decimal(18, 2) NULL,
    ExtendedPrice                decimal(18, 2) NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Sales.CustomerTransactions  (Incremental, watermark LastEditedWhen)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Sales_CustomerTransactions') IS NULL
CREATE TABLE stage.Sales_CustomerTransactions (
    CustomerTransactionID        int NULL,
    CustomerID                   int NULL,
    TransactionTypeID            int NULL,
    InvoiceID                    int NULL,
    PaymentMethodID              int NULL,
    TransactionDate              date NULL,
    AmountExcludingTax           decimal(18, 2) NULL,
    TaxAmount                    decimal(18, 2) NULL,
    TransactionAmount            decimal(18, 2) NULL,
    OutstandingBalance           decimal(18, 2) NULL,
    FinalizationDate             date NULL,
    IsFinalized                  bit NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Purchasing.Suppliers  (Full)
-- left out: PostalCityID, BankAccountName, BankAccountBranch, BankAccountCode, BankAccountNumber, BankInternationalCode, InternalComments, PhoneNumber, FaxNumber, WebsiteURL, DeliveryAddressLine1, DeliveryAddressLine2, DeliveryLocation, PostalAddressLine1, PostalAddressLine2, PostalPostalCode, LastEditedBy
IF OBJECT_ID(N'stage.Purchasing_Suppliers') IS NULL
CREATE TABLE stage.Purchasing_Suppliers (
    SupplierID                   int NULL,
    SupplierName                 nvarchar(100) NULL,
    SupplierCategoryID           int NULL,
    PrimaryContactPersonID       int NULL,
    AlternateContactPersonID     int NULL,
    DeliveryMethodID             int NULL,
    DeliveryCityID               int NULL,
    SupplierReference            nvarchar(20) NULL,
    PaymentDays                  int NULL,
    DeliveryPostalCode           nvarchar(10) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Purchasing.SupplierCategories  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Purchasing_SupplierCategories') IS NULL
CREATE TABLE stage.Purchasing_SupplierCategories (
    SupplierCategoryID           int NULL,
    SupplierCategoryName         nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Purchasing.Suppliers_Archive  (Incremental, watermark ValidTo)
-- left out: PostalCityID, BankAccountName, BankAccountBranch, BankAccountCode, BankAccountNumber, BankInternationalCode, InternalComments, PhoneNumber, FaxNumber, WebsiteURL, DeliveryAddressLine1, DeliveryAddressLine2, DeliveryLocation, PostalAddressLine1, PostalAddressLine2, PostalPostalCode, LastEditedBy
IF OBJECT_ID(N'stage.Purchasing_Suppliers_Archive') IS NULL
CREATE TABLE stage.Purchasing_Suppliers_Archive (
    SupplierID                   int NULL,
    SupplierName                 nvarchar(100) NULL,
    SupplierCategoryID           int NULL,
    PrimaryContactPersonID       int NULL,
    AlternateContactPersonID     int NULL,
    DeliveryMethodID             int NULL,
    DeliveryCityID               int NULL,
    SupplierReference            nvarchar(20) NULL,
    PaymentDays                  int NULL,
    DeliveryPostalCode           nvarchar(10) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Purchasing.PurchaseOrders  (Incremental, watermark LastEditedWhen)
-- left out: Comments, InternalComments, LastEditedBy
IF OBJECT_ID(N'stage.Purchasing_PurchaseOrders') IS NULL
CREATE TABLE stage.Purchasing_PurchaseOrders (
    PurchaseOrderID              int NULL,
    SupplierID                   int NULL,
    OrderDate                    date NULL,
    DeliveryMethodID             int NULL,
    ContactPersonID              int NULL,
    ExpectedDeliveryDate         date NULL,
    SupplierReference            nvarchar(20) NULL,
    IsOrderFinalized             bit NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Purchasing.PurchaseOrderLines  (Incremental, watermark LastEditedWhen)
-- left out: Description, LastEditedBy
IF OBJECT_ID(N'stage.Purchasing_PurchaseOrderLines') IS NULL
CREATE TABLE stage.Purchasing_PurchaseOrderLines (
    PurchaseOrderLineID          int NULL,
    PurchaseOrderID              int NULL,
    StockItemID                  int NULL,
    OrderedOuters                int NULL,
    ReceivedOuters               int NULL,
    PackageTypeID                int NULL,
    ExpectedUnitPricePerOuter    decimal(18, 2) NULL,
    LastReceiptDate              date NULL,
    IsOrderLineFinalized         bit NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Purchasing.SupplierTransactions  (Incremental, watermark LastEditedWhen)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Purchasing_SupplierTransactions') IS NULL
CREATE TABLE stage.Purchasing_SupplierTransactions (
    SupplierTransactionID        int NULL,
    SupplierID                   int NULL,
    TransactionTypeID            int NULL,
    PurchaseOrderID              int NULL,
    PaymentMethodID              int NULL,
    SupplierInvoiceNumber        nvarchar(20) NULL,
    TransactionDate              date NULL,
    AmountExcludingTax           decimal(18, 2) NULL,
    TaxAmount                    decimal(18, 2) NULL,
    TransactionAmount            decimal(18, 2) NULL,
    OutstandingBalance           decimal(18, 2) NULL,
    FinalizationDate             date NULL,
    IsFinalized                  bit NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Warehouse.StockItems  (Full)
-- left out: MarketingComments, InternalComments, Photo, CustomFields, Tags, SearchDetails, LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_StockItems') IS NULL
CREATE TABLE stage.Warehouse_StockItems (
    StockItemID                  int NULL,
    StockItemName                nvarchar(100) NULL,
    SupplierID                   int NULL,
    ColorID                      int NULL,
    UnitPackageID                int NULL,
    OuterPackageID               int NULL,
    Brand                        nvarchar(50) NULL,
    Size                         nvarchar(20) NULL,
    LeadTimeDays                 int NULL,
    QuantityPerOuter             int NULL,
    IsChillerStock               bit NULL,
    Barcode                      nvarchar(50) NULL,
    TaxRate                      decimal(18, 3) NULL,
    UnitPrice                    decimal(18, 2) NULL,
    RecommendedRetailPrice       decimal(18, 2) NULL,
    TypicalWeightPerUnit         decimal(18, 3) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Warehouse.StockItemStockGroups  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_StockItemStockGroups') IS NULL
CREATE TABLE stage.Warehouse_StockItemStockGroups (
    StockItemStockGroupID        int NULL,
    StockItemID                  int NULL,
    StockGroupID                 int NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Warehouse.StockGroups  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_StockGroups') IS NULL
CREATE TABLE stage.Warehouse_StockGroups (
    StockGroupID                 int NULL,
    StockGroupName               nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Warehouse.StockItemHoldings  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_StockItemHoldings') IS NULL
CREATE TABLE stage.Warehouse_StockItemHoldings (
    StockItemID                  int NULL,
    QuantityOnHand               int NULL,
    BinLocation                  nvarchar(20) NULL,
    LastStocktakeQuantity        int NULL,
    LastCostPrice                decimal(18, 2) NULL,
    ReorderLevel                 int NULL,
    TargetStockLevel             int NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Warehouse.Colors  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_Colors') IS NULL
CREATE TABLE stage.Warehouse_Colors (
    ColorID                      int NULL,
    ColorName                    nvarchar(20) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Warehouse.PackageTypes  (Full)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_PackageTypes') IS NULL
CREATE TABLE stage.Warehouse_PackageTypes (
    PackageTypeID                int NULL,
    PackageTypeName              nvarchar(50) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Warehouse.StockItems_Archive  (Incremental, watermark ValidTo)
-- left out: MarketingComments, InternalComments, Photo, CustomFields, Tags, SearchDetails, LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_StockItems_Archive') IS NULL
CREATE TABLE stage.Warehouse_StockItems_Archive (
    StockItemID                  int NULL,
    StockItemName                nvarchar(100) NULL,
    SupplierID                   int NULL,
    ColorID                      int NULL,
    UnitPackageID                int NULL,
    OuterPackageID               int NULL,
    Brand                        nvarchar(50) NULL,
    Size                         nvarchar(20) NULL,
    LeadTimeDays                 int NULL,
    QuantityPerOuter             int NULL,
    IsChillerStock               bit NULL,
    Barcode                      nvarchar(50) NULL,
    TaxRate                      decimal(18, 3) NULL,
    UnitPrice                    decimal(18, 2) NULL,
    RecommendedRetailPrice       decimal(18, 2) NULL,
    TypicalWeightPerUnit         decimal(18, 3) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL
);

-- Warehouse.StockItemTransactions  (Incremental, watermark LastEditedWhen)
-- left out: LastEditedBy
IF OBJECT_ID(N'stage.Warehouse_StockItemTransactions') IS NULL
CREATE TABLE stage.Warehouse_StockItemTransactions (
    StockItemTransactionID       int NULL,
    StockItemID                  int NULL,
    TransactionTypeID            int NULL,
    CustomerID                   int NULL,
    InvoiceID                    int NULL,
    SupplierID                   int NULL,
    PurchaseOrderID              int NULL,
    TransactionOccurredWhen      datetime2(7) NULL,
    Quantity                     decimal(18, 3) NULL,
    LastEditedWhen               datetime2(7) NULL
);

-- Warehouse.ColdRoomTemperatures_Archive  (Append, watermark ValidTo)
IF OBJECT_ID(N'stage.Warehouse_ColdRoomTemperatures_Archive') IS NULL
CREATE TABLE stage.Warehouse_ColdRoomTemperatures_Archive (
    ColdRoomTemperatureID        bigint NULL,
    ColdRoomSensorNumber         int NULL,
    RecordedWhen                 datetime2(7) NULL,
    Temperature                  decimal(10, 2) NULL,
    ValidFrom                    datetime2(7) NULL,
    ValidTo                      datetime2(7) NULL,
    StageLoadBatchID             int NULL
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_stage_Warehouse_ColdRoomTemperatures_Archive_ID')
    CREATE UNIQUE CLUSTERED INDEX IX_stage_Warehouse_ColdRoomTemperatures_Archive_ID ON stage.Warehouse_ColdRoomTemperatures_Archive (ColdRoomTemperatureID);

-- Warehouse.VehicleTemperatures  (Append, watermark VehicleTemperatureID)
-- left out: FullSensorData, IsCompressed, CompressedSensorData
IF OBJECT_ID(N'stage.Warehouse_VehicleTemperatures') IS NULL
CREATE TABLE stage.Warehouse_VehicleTemperatures (
    VehicleTemperatureID         bigint NULL,
    VehicleRegistration          nvarchar(20) NULL,
    ChillerSensorNumber          int NULL,
    RecordedWhen                 datetime2(7) NULL,
    Temperature                  decimal(10, 2) NULL,
    StageLoadBatchID             int NULL
);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_stage_Warehouse_VehicleTemperatures_ID')
    CREATE UNIQUE CLUSTERED INDEX IX_stage_Warehouse_VehicleTemperatures_ID ON stage.Warehouse_VehicleTemperatures (VehicleTemperatureID);
GO

-- CHECK: 33 stage tables
SELECT COUNT(*) AS StageTables FROM sys.tables WHERE SCHEMA_NAME(schema_id) = N'stage';
GO
/* =====================================================================================
   03  [TARGET]  Dimensional model in schema dw  (one-off)
   -------------------------------------------------------------------------------------
   Dimensions first (facts reference them), then the bridge, then the 10 facts.
   Every dimension except DimDate/DimTime gets an Unknown member with key -1, inserted
   right after the table is created.
   ===================================================================================== */
USE WWI_BI;
GO

/* ---------- 03.1  Calendar and time ------------------------------------------------ */

-- The calendar dimension: one row per day. Populated in section 20.
IF OBJECT_ID(N'dw.DimDate') IS NULL
CREATE TABLE dw.DimDate (
    DateKey        int         NOT NULL CONSTRAINT PK_dw_DimDate PRIMARY KEY,  -- yyyymmdd
    [Date]         date        NOT NULL CONSTRAINT UQ_dw_DimDate_Date UNIQUE,
    DayOfMonth     tinyint     NOT NULL,
    DayName        varchar(10) NOT NULL,   -- Monday..Sunday (language-independent)
    DayOfWeekISO   tinyint     NOT NULL,   -- 1 = Monday .. 7 = Sunday
    IsWeekend      bit         NOT NULL,
    DayOfYear      smallint    NOT NULL,
    ISOWeek        tinyint     NOT NULL,
    MonthNumber    tinyint     NOT NULL,
    MonthName      varchar(10) NOT NULL,
    MonthShortName char(3)     NOT NULL,
    [Quarter]      tinyint     NOT NULL,
    QuarterLabel   char(2)     NOT NULL,   -- Q1..Q4
    [Year]         smallint    NOT NULL,
    YearMonth      char(7)     NOT NULL,   -- 2016-05
    YearQuarter    char(7)     NOT NULL,   -- 2016-Q2
    IsMonthEnd     bit         NOT NULL,
    IsQuarterEnd   bit         NOT NULL,
    IsYearEnd      bit         NOT NULL,
    FiscalYear     smallint    NOT NULL    -- = calendar year (briefing assumption)
);

-- One row per hour of the day. Used only by FactTemperatureHourly.
IF OBJECT_ID(N'dw.DimTime') IS NULL
CREATE TABLE dw.DimTime (
    TimeKey    tinyint     NOT NULL CONSTRAINT PK_dw_DimTime PRIMARY KEY,  -- 0..23
    HourLabel  char(5)     NOT NULL,                                       -- 08:00
    DayPart    varchar(10) NOT NULL                                        -- Night / Morning / Afternoon / Evening
);
GO

/* ---------- 03.2  SCD1 dimensions (attributes overwritten, no history) -------------- */

IF OBJECT_ID(N'dw.DimCity') IS NULL
BEGIN
    CREATE TABLE dw.DimCity (
        CityKey                  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimCity PRIMARY KEY,
        CityID                   int           NOT NULL CONSTRAINT UQ_dw_DimCity_CityID UNIQUE,  -- business key
        CityName                 nvarchar(50)  NOT NULL,
        StateProvinceCode        nvarchar(5)   NOT NULL,
        StateProvinceName        nvarchar(50)  NOT NULL,
        SalesTerritory           nvarchar(50)  NOT NULL,
        CountryName              nvarchar(60)  NOT NULL,
        Continent                nvarchar(30)  NOT NULL,
        Region                   nvarchar(30)  NOT NULL,
        Subregion                nvarchar(30)  NOT NULL,
        LatestRecordedPopulation bigint        NULL,
        LoadBatchID              int           NOT NULL,
        LoadedAt                 datetime2(0)  NOT NULL CONSTRAINT DF_dw_DimCity_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimCity ON;
    INSERT dw.DimCity (CityKey, CityID, CityName, StateProvinceCode, StateProvinceName, SalesTerritory, CountryName, Continent, Region, Subregion, LoadBatchID)
    VALUES (-1, -1, N'Unknown', N'N/A', N'Unknown', N'Unknown', N'Unknown', N'Unknown', N'Unknown', N'Unknown', 0);
    SET IDENTITY_INSERT dw.DimCity OFF;
END;

-- Employees: people with IsEmployee = 1 (salespeople, pickers, packers...).
IF OBJECT_ID(N'dw.DimEmployee') IS NULL
BEGIN
    CREATE TABLE dw.DimEmployee (
        EmployeeKey    int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimEmployee PRIMARY KEY,
        PersonID       int           NOT NULL CONSTRAINT UQ_dw_DimEmployee_PersonID UNIQUE,
        FullName       nvarchar(50)  NOT NULL,
        PreferredName  nvarchar(50)  NOT NULL,
        IsSalesperson  bit           NOT NULL,
        LoadBatchID    int           NOT NULL,
        LoadedAt       datetime2(0)  NOT NULL CONSTRAINT DF_dw_DimEmployee_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimEmployee ON;
    INSERT dw.DimEmployee (EmployeeKey, PersonID, FullName, PreferredName, IsSalesperson, LoadBatchID)
    VALUES (-1, -1, N'Unknown', N'Unknown', 0, 0);
    SET IDENTITY_INSERT dw.DimEmployee OFF;
END;

-- Small lookup dimensions share the same shape: Key, ID (business key), Name.
IF OBJECT_ID(N'dw.DimDeliveryMethod') IS NULL
BEGIN
    CREATE TABLE dw.DimDeliveryMethod (
        DeliveryMethodKey  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimDeliveryMethod PRIMARY KEY,
        DeliveryMethodID   int          NOT NULL CONSTRAINT UQ_dw_DimDeliveryMethod_ID UNIQUE,
        DeliveryMethodName nvarchar(50) NOT NULL,
        LoadBatchID        int          NOT NULL,
        LoadedAt           datetime2(0) NOT NULL CONSTRAINT DF_dw_DimDeliveryMethod_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimDeliveryMethod ON;
    INSERT dw.DimDeliveryMethod (DeliveryMethodKey, DeliveryMethodID, DeliveryMethodName, LoadBatchID) VALUES (-1, -1, N'Unknown', 0);
    SET IDENTITY_INSERT dw.DimDeliveryMethod OFF;
END;

IF OBJECT_ID(N'dw.DimPaymentMethod') IS NULL
BEGIN
    CREATE TABLE dw.DimPaymentMethod (
        PaymentMethodKey  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimPaymentMethod PRIMARY KEY,
        PaymentMethodID   int          NOT NULL CONSTRAINT UQ_dw_DimPaymentMethod_ID UNIQUE,
        PaymentMethodName nvarchar(50) NOT NULL,
        LoadBatchID       int          NOT NULL,
        LoadedAt          datetime2(0) NOT NULL CONSTRAINT DF_dw_DimPaymentMethod_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimPaymentMethod ON;
    INSERT dw.DimPaymentMethod (PaymentMethodKey, PaymentMethodID, PaymentMethodName, LoadBatchID) VALUES (-1, -1, N'Unknown', 0);
    SET IDENTITY_INSERT dw.DimPaymentMethod OFF;
END;

IF OBJECT_ID(N'dw.DimTransactionType') IS NULL
BEGIN
    CREATE TABLE dw.DimTransactionType (
        TransactionTypeKey  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimTransactionType PRIMARY KEY,
        TransactionTypeID   int          NOT NULL CONSTRAINT UQ_dw_DimTransactionType_ID UNIQUE,
        TransactionTypeName nvarchar(50) NOT NULL,
        LoadBatchID         int          NOT NULL,
        LoadedAt            datetime2(0) NOT NULL CONSTRAINT DF_dw_DimTransactionType_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimTransactionType ON;
    INSERT dw.DimTransactionType (TransactionTypeKey, TransactionTypeID, TransactionTypeName, LoadBatchID) VALUES (-1, -1, N'Unknown', 0);
    SET IDENTITY_INSERT dw.DimTransactionType OFF;
END;

IF OBJECT_ID(N'dw.DimPackageType') IS NULL
BEGIN
    CREATE TABLE dw.DimPackageType (
        PackageTypeKey  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimPackageType PRIMARY KEY,
        PackageTypeID   int          NOT NULL CONSTRAINT UQ_dw_DimPackageType_ID UNIQUE,
        PackageTypeName nvarchar(50) NOT NULL,
        LoadBatchID     int          NOT NULL,
        LoadedAt        datetime2(0) NOT NULL CONSTRAINT DF_dw_DimPackageType_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimPackageType ON;
    INSERT dw.DimPackageType (PackageTypeKey, PackageTypeID, PackageTypeName, LoadBatchID) VALUES (-1, -1, N'Unknown', 0);
    SET IDENTITY_INSERT dw.DimPackageType OFF;
END;

IF OBJECT_ID(N'dw.DimStockGroup') IS NULL
BEGIN
    CREATE TABLE dw.DimStockGroup (
        StockGroupKey  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimStockGroup PRIMARY KEY,
        StockGroupID   int          NOT NULL CONSTRAINT UQ_dw_DimStockGroup_ID UNIQUE,
        StockGroupName nvarchar(50) NOT NULL,
        LoadBatchID    int          NOT NULL,
        LoadedAt       datetime2(0) NOT NULL CONSTRAINT DF_dw_DimStockGroup_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimStockGroup ON;
    INSERT dw.DimStockGroup (StockGroupKey, StockGroupID, StockGroupName, LoadBatchID) VALUES (-1, -1, N'Unknown', 0);
    SET IDENTITY_INSERT dw.DimStockGroup OFF;
END;

-- Promotions. Key -1 means "No deal" (the sale did not match any promotion).
IF OBJECT_ID(N'dw.DimSpecialDeal') IS NULL
BEGIN
    CREATE TABLE dw.DimSpecialDeal (
        SpecialDealKey     int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimSpecialDeal PRIMARY KEY,
        SpecialDealID      int            NOT NULL CONSTRAINT UQ_dw_DimSpecialDeal_ID UNIQUE,
        DealDescription    nvarchar(30)   NOT NULL,
        StartDate          date           NOT NULL,
        EndDate            date           NOT NULL,
        DiscountAmount     decimal(18,2)  NULL,
        DiscountPercentage decimal(18,3)  NULL,
        DealUnitPrice      decimal(18,2)  NULL,
        DealScope          nvarchar(100)  NOT NULL,  -- which filters the deal uses, e.g. "Stock group + Buying group"
        StockItemID        int NULL,                 -- the deal's filters, kept to match sales in section 30
        CustomerID         int NULL,
        BuyingGroupID      int NULL,
        CustomerCategoryID int NULL,
        StockGroupID       int NULL,
        LoadBatchID        int            NOT NULL,
        LoadedAt           datetime2(0)   NOT NULL CONSTRAINT DF_dw_DimSpecialDeal_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimSpecialDeal ON;
    INSERT dw.DimSpecialDeal (SpecialDealKey, SpecialDealID, DealDescription, StartDate, EndDate, DealScope, LoadBatchID)
    VALUES (-1, -1, N'No deal', '19000101', '99991231', N'None', 0);
    SET IDENTITY_INSERT dw.DimSpecialDeal OFF;
END;

-- Temperature sensors: the cold room sensors and the vehicle chiller sensors.
IF OBJECT_ID(N'dw.DimSensor') IS NULL
BEGIN
    CREATE TABLE dw.DimSensor (
        SensorKey             int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimSensor PRIMARY KEY,
        SensorCode            nvarchar(40)  NOT NULL CONSTRAINT UQ_dw_DimSensor_Code UNIQUE,  -- ColdRoom-1 / <registration>-<sensor>
        SensorType            varchar(10)   NOT NULL,   -- ColdRoom / Vehicle
        ColdRoomSensorNumber  int           NULL,
        VehicleRegistration   nvarchar(20)  NULL,
        ChillerSensorNumber   int           NULL,
        MinAllowedTemperature decimal(10,2) NULL,  -- acceptable range (etl.Parameter)
        MaxAllowedTemperature decimal(10,2) NULL,
        WarningTemperature    decimal(10,2) NULL,  -- early warning above this value
        CriticalTemperature   decimal(10,2) NULL,  -- critical breach above this value
        LoadBatchID           int           NOT NULL,
        LoadedAt              datetime2(0)  NOT NULL CONSTRAINT DF_dw_DimSensor_LoadedAt DEFAULT SYSDATETIME()
    );
    SET IDENTITY_INSERT dw.DimSensor ON;
    INSERT dw.DimSensor (SensorKey, SensorCode, SensorType, LoadBatchID) VALUES (-1, N'Unknown', 'Unknown', 0);
    SET IDENTITY_INSERT dw.DimSensor OFF;
END;
GO

/* ---------- 03.3  SCD2 dimensions (one row per version) ----------------------------- */
-- ValidFrom/ValidTo     : the exact source period (datetime2, UTC, from the temporal table)
-- RowStartDate/RowEndDate: the days this version answers for, used by fact lookups.
--                          Filled in section 22 from ValidFrom with LEAD().
-- IsCurrent             : 1 for the open version (ValidTo = 9999-12-31 23:59:59.9999999)

IF OBJECT_ID(N'dw.DimCustomer') IS NULL
BEGIN
    CREATE TABLE dw.DimCustomer (
        CustomerKey                int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimCustomer PRIMARY KEY,
        CustomerID                 int            NOT NULL,   -- business key
        CustomerName               nvarchar(100)  NOT NULL,
        BillToCustomerID           int            NOT NULL,
        BillToCustomerName         nvarchar(100)  NOT NULL,
        CustomerCategoryName       nvarchar(50)   NOT NULL,
        BuyingGroupName            nvarchar(50)   NOT NULL,   -- 'Independent' when the customer has no buying group
        DeliveryCityID             int            NOT NULL,   -- used to resolve DeliveryCityKey on facts
        DeliveryCityName           nvarchar(50)   NOT NULL,
        StateProvinceName          nvarchar(50)   NOT NULL,
        SalesTerritory             nvarchar(50)   NOT NULL,
        CountryName                nvarchar(60)   NOT NULL,
        DeliveryPostalCode         nvarchar(10)   NULL,
        PrimaryContactName         nvarchar(50)   NULL,
        CreditLimit                decimal(18,2)  NULL,       -- NULL = unlimited
        PaymentDays                int            NOT NULL,
        StandardDiscountPercentage decimal(18,3)  NOT NULL,
        IsOnCreditHold             bit            NOT NULL,
        AccountOpenedDate          date           NOT NULL,
        ValidFrom                  datetime2(7)   NOT NULL,
        ValidTo                    datetime2(7)   NOT NULL,
        RowStartDate               date           NULL,
        RowEndDate                 date           NULL,
        IsCurrent                  bit            NOT NULL,
        LoadBatchID                int            NOT NULL,
        LoadedAt                   datetime2(0)   NOT NULL CONSTRAINT DF_dw_DimCustomer_LoadedAt DEFAULT SYSDATETIME(),
        CONSTRAINT UQ_dw_DimCustomer_Version UNIQUE (CustomerID, ValidFrom)
    );
    CREATE INDEX IX_dw_DimCustomer_Lookup ON dw.DimCustomer (CustomerID, RowStartDate, RowEndDate) INCLUDE (CustomerKey, DeliveryCityID, CreditLimit, PaymentDays);
    SET IDENTITY_INSERT dw.DimCustomer ON;
    INSERT dw.DimCustomer (CustomerKey, CustomerID, CustomerName, BillToCustomerID, BillToCustomerName, CustomerCategoryName, BuyingGroupName,
                           DeliveryCityID, DeliveryCityName, StateProvinceName, SalesTerritory, CountryName, PaymentDays,
                           StandardDiscountPercentage, IsOnCreditHold, AccountOpenedDate, ValidFrom, ValidTo, RowStartDate, RowEndDate, IsCurrent, LoadBatchID)
    VALUES (-1, -1, N'Unknown', -1, N'Unknown', N'Unknown', N'Unknown', -1, N'Unknown', N'Unknown', N'Unknown', N'Unknown', 0,
            0, 0, '19000101', '19000101', '99991231 23:59:59.9999999', '19000101', '99991231', 1, 0);
    SET IDENTITY_INSERT dw.DimCustomer OFF;
END;

IF OBJECT_ID(N'dw.DimStockItem') IS NULL
BEGIN
    CREATE TABLE dw.DimStockItem (
        StockItemKey           int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimStockItem PRIMARY KEY,
        StockItemID            int             NOT NULL,   -- business key
        StockItemName          nvarchar(100)   NOT NULL,
        SupplierID             int             NOT NULL,
        SupplierName           nvarchar(100)   NOT NULL,
        ColorName              nvarchar(20)    NOT NULL,   -- 'N/A' when the item has no colour
        UnitPackageType        nvarchar(50)    NOT NULL,
        OuterPackageType       nvarchar(50)    NOT NULL,
        Brand                  nvarchar(50)    NULL,
        Size                   nvarchar(20)    NULL,
        LeadTimeDays           int             NOT NULL,
        QuantityPerOuter       int             NOT NULL,
        IsChillerStock         bit             NOT NULL,
        Barcode                nvarchar(50)    NULL,
        TaxRate                decimal(18,3)   NOT NULL,
        UnitPrice              decimal(18,2)   NOT NULL,
        RecommendedRetailPrice decimal(18,2)   NULL,
        TypicalWeightPerUnit   decimal(18,3)   NOT NULL,
        ValidFrom              datetime2(7)    NOT NULL,
        ValidTo                datetime2(7)    NOT NULL,
        RowStartDate           date            NULL,
        RowEndDate             date            NULL,
        IsCurrent              bit             NOT NULL,
        LoadBatchID            int             NOT NULL,
        LoadedAt               datetime2(0)    NOT NULL CONSTRAINT DF_dw_DimStockItem_LoadedAt DEFAULT SYSDATETIME(),
        CONSTRAINT UQ_dw_DimStockItem_Version UNIQUE (StockItemID, ValidFrom)
    );
    CREATE INDEX IX_dw_DimStockItem_Lookup ON dw.DimStockItem (StockItemID, RowStartDate, RowEndDate) INCLUDE (StockItemKey, QuantityPerOuter);
    SET IDENTITY_INSERT dw.DimStockItem ON;
    INSERT dw.DimStockItem (StockItemKey, StockItemID, StockItemName, SupplierID, SupplierName, ColorName, UnitPackageType, OuterPackageType,
                            LeadTimeDays, QuantityPerOuter, IsChillerStock, TaxRate, UnitPrice, TypicalWeightPerUnit,
                            ValidFrom, ValidTo, RowStartDate, RowEndDate, IsCurrent, LoadBatchID)
    VALUES (-1, -1, N'Unknown', -1, N'Unknown', N'N/A', N'Unknown', N'Unknown', 0, 1, 0, 0, 0, 0,
            '19000101', '99991231 23:59:59.9999999', '19000101', '99991231', 1, 0);
    SET IDENTITY_INSERT dw.DimStockItem OFF;
END;

IF OBJECT_ID(N'dw.DimSupplier') IS NULL
BEGIN
    CREATE TABLE dw.DimSupplier (
        SupplierKey          int IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_DimSupplier PRIMARY KEY,
        SupplierID           int            NOT NULL,   -- business key
        SupplierName         nvarchar(100)  NOT NULL,
        SupplierCategoryName nvarchar(50)   NOT NULL,
        PrimaryContactName   nvarchar(50)   NULL,
        DeliveryCityName     nvarchar(50)   NOT NULL,
        StateProvinceName    nvarchar(50)   NOT NULL,
        CountryName          nvarchar(60)   NOT NULL,
        PaymentDays          int            NOT NULL,
        SupplierReference    nvarchar(20)   NULL,
        ValidFrom            datetime2(7)   NOT NULL,
        ValidTo              datetime2(7)   NOT NULL,
        RowStartDate         date           NULL,
        RowEndDate           date           NULL,
        IsCurrent            bit            NOT NULL,
        LoadBatchID          int            NOT NULL,
        LoadedAt             datetime2(0)   NOT NULL CONSTRAINT DF_dw_DimSupplier_LoadedAt DEFAULT SYSDATETIME(),
        CONSTRAINT UQ_dw_DimSupplier_Version UNIQUE (SupplierID, ValidFrom)
    );
    CREATE INDEX IX_dw_DimSupplier_Lookup ON dw.DimSupplier (SupplierID, RowStartDate, RowEndDate) INCLUDE (SupplierKey);
    SET IDENTITY_INSERT dw.DimSupplier ON;
    INSERT dw.DimSupplier (SupplierKey, SupplierID, SupplierName, SupplierCategoryName, DeliveryCityName, StateProvinceName, CountryName, PaymentDays,
                           ValidFrom, ValidTo, RowStartDate, RowEndDate, IsCurrent, LoadBatchID)
    VALUES (-1, -1, N'Unknown', N'Unknown', N'Unknown', N'Unknown', N'Unknown', 0,
            '19000101', '99991231 23:59:59.9999999', '19000101', '99991231', 1, 0);
    SET IDENTITY_INSERT dw.DimSupplier OFF;
END;
GO

/* ---------- 03.4  Bridge: stock item <-> stock group (many-to-many) ----------------- */
-- One row per stock item VERSION and stock group, so it can join on StockItemKey.
IF OBJECT_ID(N'dw.BridgeStockItemGroup') IS NULL
CREATE TABLE dw.BridgeStockItemGroup (
    StockItemKey  int NOT NULL CONSTRAINT FK_dw_Bridge_StockItem  REFERENCES dw.DimStockItem  (StockItemKey),
    StockGroupKey int NOT NULL CONSTRAINT FK_dw_Bridge_StockGroup REFERENCES dw.DimStockGroup (StockGroupKey),
    LoadBatchID   int NOT NULL,
    CONSTRAINT PK_dw_BridgeStockItemGroup PRIMARY KEY (StockItemKey, StockGroupKey)
);
GO

/* ---------- 03.5  Transaction facts ------------------------------------------------- */
-- Foreign keys to the dimensions are declared so wrong keys fail at load time.
-- (On large warehouses they are often dropped for speed; here volumes are small.)

-- GRAIN: one invoice line.  Questions 1, 2, 3, 4, 5, 20.
IF OBJECT_ID(N'dw.FactSale') IS NULL
CREATE TABLE dw.FactSale (
    SaleKey            bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactSale PRIMARY KEY,
    InvoiceDateKey     int NOT NULL CONSTRAINT FK_dw_FactSale_Date       REFERENCES dw.DimDate (DateKey),
    CustomerKey        int NOT NULL CONSTRAINT FK_dw_FactSale_Customer   REFERENCES dw.DimCustomer (CustomerKey),
    BillToCustomerKey  int NOT NULL CONSTRAINT FK_dw_FactSale_BillTo     REFERENCES dw.DimCustomer (CustomerKey),
    StockItemKey       int NOT NULL CONSTRAINT FK_dw_FactSale_StockItem  REFERENCES dw.DimStockItem (StockItemKey),
    SalespersonKey     int NOT NULL CONSTRAINT FK_dw_FactSale_Salesperson REFERENCES dw.DimEmployee (EmployeeKey),
    DeliveryCityKey    int NOT NULL CONSTRAINT FK_dw_FactSale_City       REFERENCES dw.DimCity (CityKey),
    DeliveryMethodKey  int NOT NULL CONSTRAINT FK_dw_FactSale_DelMethod  REFERENCES dw.DimDeliveryMethod (DeliveryMethodKey),
    PackageTypeKey     int NOT NULL CONSTRAINT FK_dw_FactSale_Package    REFERENCES dw.DimPackageType (PackageTypeKey),
    SpecialDealKey     int NOT NULL CONSTRAINT FK_dw_FactSale_Deal       REFERENCES dw.DimSpecialDeal (SpecialDealKey),
    InvoiceID          int NOT NULL,                       -- degenerate
    InvoiceLineID      int NOT NULL CONSTRAINT UQ_dw_FactSale_Line UNIQUE,  -- degenerate, grain key
    OrderID            int NULL,                           -- degenerate
    IsCreditNote       bit NOT NULL,
    Quantity           int NOT NULL,              -- additive
    UnitPrice          decimal(18,2) NULL,        -- NON-additive (average it, never sum it)
    TaxRate            decimal(18,3) NOT NULL,    -- NON-additive
    TotalExcludingTax  decimal(18,2) NOT NULL,    -- additive. Assumption: Quantity x UnitPrice (open point)
    TaxAmount          decimal(18,2) NOT NULL,    -- additive
    TotalIncludingTax  decimal(18,2) NOT NULL,    -- additive. Source ExtendedPrice (checked in section 90)
    Profit             decimal(18,2) NOT NULL,    -- additive. Source LineProfit
    LoadBatchID        int NOT NULL,
    LoadedAt           datetime2(0) NOT NULL CONSTRAINT DF_dw_FactSale_LoadedAt DEFAULT SYSDATETIME()
);

-- GRAIN: one order line.  Questions 6, 7.
IF OBJECT_ID(N'dw.FactOrderLine') IS NULL
CREATE TABLE dw.FactOrderLine (
    OrderLineKey             bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactOrderLine PRIMARY KEY,
    OrderDateKey             int NOT NULL CONSTRAINT FK_dw_FactOrderLine_OrderDate  REFERENCES dw.DimDate (DateKey),
    ExpectedDeliveryDateKey  int NOT NULL CONSTRAINT FK_dw_FactOrderLine_ExpDate    REFERENCES dw.DimDate (DateKey),
    PickingCompletedDateKey  int NOT NULL CONSTRAINT FK_dw_FactOrderLine_PickDate   REFERENCES dw.DimDate (DateKey),  -- 99991231 = not picked yet
    CustomerKey              int NOT NULL CONSTRAINT FK_dw_FactOrderLine_Customer   REFERENCES dw.DimCustomer (CustomerKey),
    StockItemKey             int NOT NULL CONSTRAINT FK_dw_FactOrderLine_StockItem  REFERENCES dw.DimStockItem (StockItemKey),
    SalespersonKey           int NOT NULL CONSTRAINT FK_dw_FactOrderLine_Salesperson REFERENCES dw.DimEmployee (EmployeeKey),
    PickerKey                int NOT NULL CONSTRAINT FK_dw_FactOrderLine_Picker     REFERENCES dw.DimEmployee (EmployeeKey),
    PackageTypeKey           int NOT NULL CONSTRAINT FK_dw_FactOrderLine_Package    REFERENCES dw.DimPackageType (PackageTypeKey),
    OrderID                  int NOT NULL,                        -- degenerate
    OrderLineID              int NOT NULL CONSTRAINT UQ_dw_FactOrderLine_Line UNIQUE,  -- grain key
    BackorderOrderID         int NULL,                            -- degenerate: the NEW order created for the missing items of this order
    IsBackorder              bit NOT NULL,                        -- this order is a backorder of another
    HasBackorder             bit NOT NULL,                        -- this order generated a backorder (question 6)
    OrderedQuantity          int NOT NULL,                        -- additive
    PickedQuantity           int NOT NULL,                        -- additive
    UnfilledQuantity         int NOT NULL,                        -- additive (= Ordered - Picked)
    UnitPrice                decimal(18,2) NULL,                  -- NON-additive
    TaxRate                  decimal(18,3) NOT NULL,              -- NON-additive
    OrderValueExcludingTax   decimal(18,2) NULL,                  -- additive (= Quantity x UnitPrice)
    LoadBatchID              int NOT NULL,
    LoadedAt                 datetime2(0) NOT NULL CONSTRAINT DF_dw_FactOrderLine_LoadedAt DEFAULT SYSDATETIME()
);

-- GRAIN: one customer transaction (invoice, payment, adjustment).  Question 10.
IF OBJECT_ID(N'dw.FactCustomerTransaction') IS NULL
CREATE TABLE dw.FactCustomerTransaction (
    CustomerTransactionKey bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactCustomerTransaction PRIMARY KEY,
    TransactionDateKey     int NOT NULL CONSTRAINT FK_dw_FactCustTx_Date      REFERENCES dw.DimDate (DateKey),
    FinalizationDateKey    int NOT NULL CONSTRAINT FK_dw_FactCustTx_FinDate   REFERENCES dw.DimDate (DateKey),  -- 99991231 = still open
    CustomerKey            int NOT NULL CONSTRAINT FK_dw_FactCustTx_Customer  REFERENCES dw.DimCustomer (CustomerKey),
    TransactionTypeKey     int NOT NULL CONSTRAINT FK_dw_FactCustTx_Type      REFERENCES dw.DimTransactionType (TransactionTypeKey),
    PaymentMethodKey       int NOT NULL CONSTRAINT FK_dw_FactCustTx_PayMethod REFERENCES dw.DimPaymentMethod (PaymentMethodKey),
    CustomerTransactionID  int NOT NULL CONSTRAINT UQ_dw_FactCustTx_ID UNIQUE,  -- grain key
    InvoiceID              int NULL,                       -- degenerate
    AmountExcludingTax     decimal(18,2) NOT NULL,         -- additive (invoices +, payments -)
    TaxAmount              decimal(18,2) NOT NULL,         -- additive
    TransactionAmount      decimal(18,2) NOT NULL,         -- additive
    OutstandingBalance     decimal(18,2) NOT NULL,         -- SEMI-additive: open amount of this transaction now
    IsFinalized            bit NOT NULL,
    DaysToFinalize         int NULL,                       -- NON-additive (average). NULL while open
    PaymentDaysAgreed      int NOT NULL,                   -- NON-additive: customer's terms on the transaction date
    LoadBatchID            int NOT NULL,
    LoadedAt               datetime2(0) NOT NULL CONSTRAINT DF_dw_FactCustTx_LoadedAt DEFAULT SYSDATETIME()
);

-- GRAIN: one purchase order line.  Questions 14, 15.
IF OBJECT_ID(N'dw.FactPurchaseLine') IS NULL
CREATE TABLE dw.FactPurchaseLine (
    PurchaseLineKey            bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactPurchaseLine PRIMARY KEY,
    OrderDateKey               int NOT NULL CONSTRAINT FK_dw_FactPurch_OrderDate  REFERENCES dw.DimDate (DateKey),
    ExpectedDeliveryDateKey    int NOT NULL CONSTRAINT FK_dw_FactPurch_ExpDate    REFERENCES dw.DimDate (DateKey),
    LastReceiptDateKey         int NOT NULL CONSTRAINT FK_dw_FactPurch_RcptDate   REFERENCES dw.DimDate (DateKey),  -- 99991231 = nothing received
    SupplierKey                int NOT NULL CONSTRAINT FK_dw_FactPurch_Supplier   REFERENCES dw.DimSupplier (SupplierKey),
    StockItemKey               int NOT NULL CONSTRAINT FK_dw_FactPurch_StockItem  REFERENCES dw.DimStockItem (StockItemKey),
    PackageTypeKey             int NOT NULL CONSTRAINT FK_dw_FactPurch_Package    REFERENCES dw.DimPackageType (PackageTypeKey),
    DeliveryMethodKey          int NOT NULL CONSTRAINT FK_dw_FactPurch_DelMethod  REFERENCES dw.DimDeliveryMethod (DeliveryMethodKey),
    PurchaseOrderID            int NOT NULL,                           -- degenerate
    PurchaseOrderLineID        int NOT NULL CONSTRAINT UQ_dw_FactPurch_Line UNIQUE,  -- grain key
    OrderedOuters              int NOT NULL,                           -- additive
    ReceivedOuters             int NOT NULL,                           -- additive
    OutstandingOuters          int NOT NULL,                           -- additive (= Ordered - Received)
    ExpectedUnitPricePerOuter  decimal(18,2) NULL,                     -- NON-additive
    ExpectedUnitCost           decimal(18,4) NULL,                     -- NON-additive (= price per outer / QuantityPerOuter)
    ExpectedLineCost           decimal(18,2) NULL,                     -- additive (= OrderedOuters x price per outer)
    LeadTimeDays               int NULL,                               -- NON-additive (average): order -> last receipt
    DelayDays                  int NULL,                               -- NON-additive: last receipt - expected date
    IsLate                     bit NOT NULL,
    IsFinalized                bit NOT NULL,
    LoadBatchID                int NOT NULL,
    LoadedAt                   datetime2(0) NOT NULL CONSTRAINT DF_dw_FactPurch_LoadedAt DEFAULT SYSDATETIME()
);

-- GRAIN: one supplier transaction (supplier invoice, payment).  Question 13.
IF OBJECT_ID(N'dw.FactSupplierTransaction') IS NULL
CREATE TABLE dw.FactSupplierTransaction (
    SupplierTransactionKey bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactSupplierTransaction PRIMARY KEY,
    TransactionDateKey     int NOT NULL CONSTRAINT FK_dw_FactSupTx_Date      REFERENCES dw.DimDate (DateKey),
    FinalizationDateKey    int NOT NULL CONSTRAINT FK_dw_FactSupTx_FinDate   REFERENCES dw.DimDate (DateKey),
    SupplierKey            int NOT NULL CONSTRAINT FK_dw_FactSupTx_Supplier  REFERENCES dw.DimSupplier (SupplierKey),
    TransactionTypeKey     int NOT NULL CONSTRAINT FK_dw_FactSupTx_Type      REFERENCES dw.DimTransactionType (TransactionTypeKey),
    PaymentMethodKey       int NOT NULL CONSTRAINT FK_dw_FactSupTx_PayMethod REFERENCES dw.DimPaymentMethod (PaymentMethodKey),
    SupplierTransactionID  int NOT NULL CONSTRAINT UQ_dw_FactSupTx_ID UNIQUE,   -- grain key
    PurchaseOrderID        int NULL,                         -- degenerate
    SupplierInvoiceNumber  nvarchar(20) NULL,                -- degenerate
    AmountExcludingTax     decimal(18,2) NOT NULL,           -- additive
    TaxAmount              decimal(18,2) NOT NULL,           -- additive
    TransactionAmount      decimal(18,2) NOT NULL,           -- additive
    OutstandingBalance     decimal(18,2) NOT NULL,           -- SEMI-additive
    IsFinalized            bit NOT NULL,
    LoadBatchID            int NOT NULL,
    LoadedAt               datetime2(0) NOT NULL CONSTRAINT DF_dw_FactSupTx_LoadedAt DEFAULT SYSDATETIME()
);

-- GRAIN: one stock movement.  Question 18 (and input of FactStockDaily).
IF OBJECT_ID(N'dw.FactStockMovement') IS NULL
CREATE TABLE dw.FactStockMovement (
    StockMovementKey        bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactStockMovement PRIMARY KEY,
    DateKey                 int NOT NULL CONSTRAINT FK_dw_FactStockMov_Date      REFERENCES dw.DimDate (DateKey),
    StockItemKey            int NOT NULL CONSTRAINT FK_dw_FactStockMov_StockItem REFERENCES dw.DimStockItem (StockItemKey),
    TransactionTypeKey      int NOT NULL CONSTRAINT FK_dw_FactStockMov_Type      REFERENCES dw.DimTransactionType (TransactionTypeKey),
    CustomerKey             int NOT NULL CONSTRAINT FK_dw_FactStockMov_Customer  REFERENCES dw.DimCustomer (CustomerKey),  -- -1 for receipts
    SupplierKey             int NOT NULL CONSTRAINT FK_dw_FactStockMov_Supplier  REFERENCES dw.DimSupplier (SupplierKey),  -- -1 for issues
    StockItemTransactionID  int NOT NULL CONSTRAINT UQ_dw_FactStockMov_ID UNIQUE,  -- grain key
    InvoiceID               int NULL,                 -- degenerate
    PurchaseOrderID         int NULL,                 -- degenerate
    Quantity                decimal(18,3) NOT NULL,   -- additive, signed (+ in, - out)
    QuantityIn              decimal(18,3) NOT NULL,   -- additive
    QuantityOut             decimal(18,3) NOT NULL,   -- additive (positive number)
    LoadBatchID             int NOT NULL,
    LoadedAt                datetime2(0) NOT NULL CONSTRAINT DF_dw_FactStockMov_LoadedAt DEFAULT SYSDATETIME()
);
GO

/* ---------- 03.6  Accumulating snapshot --------------------------------------------- */
-- GRAIN: one order, from order to delivery. The row is UPDATED as milestones happen.
-- Questions 8, 9.
IF OBJECT_ID(N'dw.FactOrderFulfilment') IS NULL
CREATE TABLE dw.FactOrderFulfilment (
    OrderFulfilmentKey        bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_dw_FactOrderFulfilment PRIMARY KEY,
    OrderDateKey              int NOT NULL CONSTRAINT FK_dw_FactFulfil_OrderDate REFERENCES dw.DimDate (DateKey),
    PickingCompletedDateKey   int NOT NULL CONSTRAINT FK_dw_FactFulfil_PickDate  REFERENCES dw.DimDate (DateKey),
    InvoiceDateKey            int NOT NULL CONSTRAINT FK_dw_FactFulfil_InvDate   REFERENCES dw.DimDate (DateKey),
    ExpectedDeliveryDateKey   int NOT NULL CONSTRAINT FK_dw_FactFulfil_ExpDate   REFERENCES dw.DimDate (DateKey),
    ConfirmedDeliveryDateKey  int NOT NULL CONSTRAINT FK_dw_FactFulfil_DelDate   REFERENCES dw.DimDate (DateKey),
    CustomerKey               int NOT NULL CONSTRAINT FK_dw_FactFulfil_Customer  REFERENCES dw.DimCustomer (CustomerKey),
    SalespersonKey            int NOT NULL CONSTRAINT FK_dw_FactFulfil_Salesperson REFERENCES dw.DimEmployee (EmployeeKey),
    DeliveryMethodKey         int NOT NULL CONSTRAINT FK_dw_FactFulfil_DelMethod REFERENCES dw.DimDeliveryMethod (DeliveryMethodKey),
    DeliveryCityKey           int NOT NULL CONSTRAINT FK_dw_FactFulfil_City      REFERENCES dw.DimCity (CityKey),
    OrderID                   int NOT NULL CONSTRAINT UQ_dw_FactFulfil_Order UNIQUE,  -- grain key
    InvoiceID                 int NULL,                 -- degenerate
    OrderLineCount            int NOT NULL,             -- additive
    OrderedQuantity           int NOT NULL,             -- additive
    PickedQuantity            int NOT NULL,             -- additive
    DaysOrderToPicking        int NULL,                 -- NON-additive (average). NULL until the milestone happens
    DaysPickingToInvoice      int NULL,
    DaysInvoiceToDelivery     int NULL,
    DaysOrderToDelivery       int NULL,
    IsDelivered               bit NOT NULL,
    IsOnTime                  bit NOT NULL,             -- delivered on or before the expected date
    LoadBatchID               int NOT NULL,
    LoadedAt                  datetime2(0) NOT NULL CONSTRAINT DF_dw_FactFulfil_LoadedAt DEFAULT SYSDATETIME()
);
GO

/* ---------- 03.7  Periodic snapshots ------------------------------------------------ */

-- GRAIN: one customer x day. Questions 11 (filter IsMonthEnd) and 12.
IF OBJECT_ID(N'dw.FactCustomerBalanceDaily') IS NULL
CREATE TABLE dw.FactCustomerBalanceDaily (
    DateKey            int NOT NULL CONSTRAINT FK_dw_FactCustBal_Date     REFERENCES dw.DimDate (DateKey),
    CustomerKey        int NOT NULL CONSTRAINT FK_dw_FactCustBal_Customer REFERENCES dw.DimCustomer (CustomerKey),
    OutstandingBalance decimal(18,2) NOT NULL,   -- SEMI-additive: sum across customers, never across days
    Balance0To30       decimal(18,2) NOT NULL,   -- open items aged 0-30 days at the end of the day
    Balance31To60      decimal(18,2) NOT NULL,
    Balance61To90      decimal(18,2) NOT NULL,
    BalanceOver90      decimal(18,2) NOT NULL,
    CreditLimit        decimal(18,2) NULL,       -- NON-additive: limit of the version valid that day (NULL = unlimited)
    IsOverCreditLimit  bit NOT NULL,
    LoadBatchID        int NOT NULL,
    LoadedAt           datetime2(0) NOT NULL CONSTRAINT DF_dw_FactCustBal_LoadedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_dw_FactCustomerBalanceDaily PRIMARY KEY (DateKey, CustomerKey)
);

-- GRAIN: one stock item x day. Questions 16 (filter IsMonthEnd) and 17.
IF OBJECT_ID(N'dw.FactStockDaily') IS NULL
CREATE TABLE dw.FactStockDaily (
    DateKey             int NOT NULL CONSTRAINT FK_dw_FactStockDaily_Date      REFERENCES dw.DimDate (DateKey),
    StockItemKey        int NOT NULL CONSTRAINT FK_dw_FactStockDaily_StockItem REFERENCES dw.DimStockItem (StockItemKey),
    QuantityOnHand      decimal(18,3) NOT NULL,  -- SEMI-additive: end-of-day stock
    UnitsIn             decimal(18,3) NOT NULL,  -- additive: movements in that day
    UnitsOut            decimal(18,3) NOT NULL,  -- additive: movements out that day
    UnitsSold           int           NOT NULL,  -- additive: invoiced quantity that day (from FactSale)
    ReorderLevel        int           NOT NULL,  -- NON-additive. CURRENT value only (source keeps no history)
    TargetStockLevel    int           NOT NULL,  -- NON-additive. CURRENT value only
    IsBelowReorderLevel bit           NOT NULL,
    StockValueAtLastCost decimal(18,2) NULL,     -- SEMI-additive: QuantityOnHand x CURRENT LastCostPrice
    LoadBatchID         int NOT NULL,
    LoadedAt            datetime2(0) NOT NULL CONSTRAINT DF_dw_FactStockDaily_LoadedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_dw_FactStockDaily PRIMARY KEY (DateKey, StockItemKey)
);

-- GRAIN: one sensor x hour (aggregated readings). Question 19.
IF OBJECT_ID(N'dw.FactTemperatureHourly') IS NULL
CREATE TABLE dw.FactTemperatureHourly (
    DateKey          int     NOT NULL CONSTRAINT FK_dw_FactTemp_Date   REFERENCES dw.DimDate (DateKey),
    TimeKey          tinyint NOT NULL CONSTRAINT FK_dw_FactTemp_Time   REFERENCES dw.DimTime (TimeKey),
    SensorKey        int     NOT NULL CONSTRAINT FK_dw_FactTemp_Sensor REFERENCES dw.DimSensor (SensorKey),
    ReadingCount     int     NOT NULL,          -- additive
    WarningCount     int     NOT NULL,          -- additive: in range but above the warning level
    OutOfRangeCount  int     NOT NULL,          -- additive: below Min or above Max
    CriticalCount    int     NOT NULL,          -- additive: above the critical level (legal maximum)
    MinTemperature   decimal(10,2) NOT NULL,    -- NON-additive (MIN across rows)
    MaxTemperature   decimal(10,2) NOT NULL,    -- NON-additive (MAX across rows)
    SumTemperature   decimal(18,2) NOT NULL,    -- additive: average = SUM(SumTemperature) / SUM(ReadingCount)
    LoadBatchID      int NOT NULL,
    LoadedAt         datetime2(0) NOT NULL CONSTRAINT DF_dw_FactTemp_LoadedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_dw_FactTemperatureHourly PRIMARY KEY (DateKey, TimeKey, SensorKey)
);
GO

-- CHECK: every dw table and its row count (dimensions should hold only the -1 row now)
SELECT s.name + N'.' + t.name AS TableName, SUM(p.rows) AS RowsNow
FROM sys.tables t
JOIN sys.schemas s    ON s.schema_id = t.schema_id
JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
WHERE s.name = N'dw'
GROUP BY s.name, t.name
ORDER BY t.name;
GO
/* =====================================================================================
   04  [TARGET]  Presentation views in schema rpt  (one-off)
   -------------------------------------------------------------------------------------
   Power BI connects ONLY to these views. They hide lineage columns (LoadBatchID,
   LoadedAt), technical columns (RowStartDate/RowEndDate, ValidFrom/ValidTo) and filter
   out nothing else, so totals in Power BI match dw.
   Each CREATE VIEW must be alone in its batch, hence the GO after every view.
   ===================================================================================== */
USE WWI_BI;
GO

CREATE OR ALTER VIEW rpt.[Date] AS
SELECT DateKey, [Date], DayOfMonth, DayName, DayOfWeekISO, IsWeekend, DayOfYear, ISOWeek,
       MonthNumber, MonthName, MonthShortName, [Quarter], QuarterLabel, [Year], YearMonth,
       YearQuarter, IsMonthEnd, IsQuarterEnd, IsYearEnd, FiscalYear
FROM dw.DimDate;
GO
CREATE OR ALTER VIEW rpt.[Time] AS
SELECT TimeKey, HourLabel, DayPart FROM dw.DimTime;
GO
CREATE OR ALTER VIEW rpt.City AS
SELECT CityKey, CityName, StateProvinceCode, StateProvinceName, SalesTerritory, CountryName,
       Continent, Region, Subregion, LatestRecordedPopulation
FROM dw.DimCity;
GO
CREATE OR ALTER VIEW rpt.Employee AS
SELECT EmployeeKey, FullName, PreferredName, IsSalesperson FROM dw.DimEmployee;
GO
CREATE OR ALTER VIEW rpt.DeliveryMethod AS
SELECT DeliveryMethodKey, DeliveryMethodName FROM dw.DimDeliveryMethod;
GO
CREATE OR ALTER VIEW rpt.PaymentMethod AS
SELECT PaymentMethodKey, PaymentMethodName FROM dw.DimPaymentMethod;
GO
CREATE OR ALTER VIEW rpt.TransactionType AS
SELECT TransactionTypeKey, TransactionTypeName FROM dw.DimTransactionType;
GO
CREATE OR ALTER VIEW rpt.PackageType AS
SELECT PackageTypeKey, PackageTypeName FROM dw.DimPackageType;
GO
CREATE OR ALTER VIEW rpt.StockGroup AS
SELECT StockGroupKey, StockGroupName FROM dw.DimStockGroup;
GO
CREATE OR ALTER VIEW rpt.SpecialDeal AS
SELECT SpecialDealKey, DealDescription, StartDate, EndDate, DiscountAmount, DiscountPercentage,
       DealUnitPrice, DealScope
FROM dw.DimSpecialDeal;
GO
CREATE OR ALTER VIEW rpt.Sensor AS
SELECT SensorKey, SensorCode, SensorType, VehicleRegistration, MinAllowedTemperature, MaxAllowedTemperature,
       WarningTemperature, CriticalTemperature
FROM dw.DimSensor;
GO
-- SCD2 dimensions keep CustomerID/StockItemID/SupplierID as a durable key, so Power BI can
-- also analyse "as the customer is today" (relate on the durable key to the current row).
CREATE OR ALTER VIEW rpt.Customer AS
SELECT CustomerKey, CustomerID, CustomerName, BillToCustomerName, CustomerCategoryName, BuyingGroupName,
       DeliveryCityName, StateProvinceName, SalesTerritory, CountryName, DeliveryPostalCode,
       PrimaryContactName, CreditLimit, PaymentDays, StandardDiscountPercentage, IsOnCreditHold,
       AccountOpenedDate, RowStartDate AS VersionStartDate, RowEndDate AS VersionEndDate, IsCurrent
FROM dw.DimCustomer;
GO
CREATE OR ALTER VIEW rpt.StockItem AS
SELECT StockItemKey, StockItemID, StockItemName, SupplierName, ColorName, UnitPackageType, OuterPackageType,
       Brand, Size, LeadTimeDays, QuantityPerOuter, IsChillerStock, TaxRate, UnitPrice,
       RecommendedRetailPrice, TypicalWeightPerUnit,
       RowStartDate AS VersionStartDate, RowEndDate AS VersionEndDate, IsCurrent
FROM dw.DimStockItem;
GO
CREATE OR ALTER VIEW rpt.Supplier AS
SELECT SupplierKey, SupplierID, SupplierName, SupplierCategoryName, PrimaryContactName, DeliveryCityName,
       StateProvinceName, CountryName, PaymentDays,
       RowStartDate AS VersionStartDate, RowEndDate AS VersionEndDate, IsCurrent
FROM dw.DimSupplier;
GO
CREATE OR ALTER VIEW rpt.StockItemGroup AS
SELECT StockItemKey, StockGroupKey FROM dw.BridgeStockItemGroup;
GO
CREATE OR ALTER VIEW rpt.Sale AS
SELECT InvoiceDateKey, CustomerKey, BillToCustomerKey, StockItemKey, SalespersonKey, DeliveryCityKey,
       DeliveryMethodKey, PackageTypeKey, SpecialDealKey, InvoiceID, InvoiceLineID, OrderID, IsCreditNote,
       Quantity, UnitPrice, TaxRate, TotalExcludingTax, TaxAmount, TotalIncludingTax, Profit
FROM dw.FactSale;
GO
CREATE OR ALTER VIEW rpt.OrderLine AS
SELECT OrderDateKey, ExpectedDeliveryDateKey, PickingCompletedDateKey, CustomerKey, StockItemKey,
       SalespersonKey, PickerKey, PackageTypeKey, OrderID, OrderLineID, IsBackorder, HasBackorder,
       OrderedQuantity, PickedQuantity, UnfilledQuantity, UnitPrice, TaxRate, OrderValueExcludingTax
FROM dw.FactOrderLine;
GO
CREATE OR ALTER VIEW rpt.OrderFulfilment AS
SELECT OrderDateKey, PickingCompletedDateKey, InvoiceDateKey, ExpectedDeliveryDateKey, ConfirmedDeliveryDateKey,
       CustomerKey, SalespersonKey, DeliveryMethodKey, DeliveryCityKey, OrderID, InvoiceID,
       OrderLineCount, OrderedQuantity, PickedQuantity, DaysOrderToPicking, DaysPickingToInvoice,
       DaysInvoiceToDelivery, DaysOrderToDelivery, IsDelivered, IsOnTime
FROM dw.FactOrderFulfilment;
GO
CREATE OR ALTER VIEW rpt.CustomerTransaction AS
SELECT TransactionDateKey, FinalizationDateKey, CustomerKey, TransactionTypeKey, PaymentMethodKey,
       CustomerTransactionID, InvoiceID, AmountExcludingTax, TaxAmount, TransactionAmount,
       OutstandingBalance, IsFinalized, DaysToFinalize, PaymentDaysAgreed
FROM dw.FactCustomerTransaction;
GO
CREATE OR ALTER VIEW rpt.CustomerBalanceDaily AS
SELECT DateKey, CustomerKey, OutstandingBalance, Balance0To30, Balance31To60, Balance61To90,
       BalanceOver90, CreditLimit, IsOverCreditLimit
FROM dw.FactCustomerBalanceDaily;
GO
CREATE OR ALTER VIEW rpt.PurchaseLine AS
SELECT OrderDateKey, ExpectedDeliveryDateKey, LastReceiptDateKey, SupplierKey, StockItemKey, PackageTypeKey,
       DeliveryMethodKey, PurchaseOrderID, PurchaseOrderLineID, OrderedOuters, ReceivedOuters,
       OutstandingOuters, ExpectedUnitPricePerOuter, ExpectedUnitCost, ExpectedLineCost,
       LeadTimeDays, DelayDays, IsLate, IsFinalized
FROM dw.FactPurchaseLine;
GO
CREATE OR ALTER VIEW rpt.SupplierTransaction AS
SELECT TransactionDateKey, FinalizationDateKey, SupplierKey, TransactionTypeKey, PaymentMethodKey,
       SupplierTransactionID, PurchaseOrderID, SupplierInvoiceNumber, AmountExcludingTax, TaxAmount,
       TransactionAmount, OutstandingBalance, IsFinalized
FROM dw.FactSupplierTransaction;
GO
CREATE OR ALTER VIEW rpt.StockMovement AS
SELECT DateKey, StockItemKey, TransactionTypeKey, CustomerKey, SupplierKey, StockItemTransactionID,
       InvoiceID, PurchaseOrderID, Quantity, QuantityIn, QuantityOut
FROM dw.FactStockMovement;
GO
CREATE OR ALTER VIEW rpt.StockDaily AS
SELECT DateKey, StockItemKey, QuantityOnHand, UnitsIn, UnitsOut, UnitsSold, ReorderLevel,
       TargetStockLevel, IsBelowReorderLevel, StockValueAtLastCost
FROM dw.FactStockDaily;
GO
CREATE OR ALTER VIEW rpt.TemperatureHourly AS
SELECT DateKey, TimeKey, SensorKey, ReadingCount, WarningCount, OutOfRangeCount, CriticalCount,
       MinTemperature, MaxTemperature, SumTemperature
FROM dw.FactTemperatureHourly;
GO

-- Optional: a read-only role for the Power BI login (create the login separately).
IF DATABASE_PRINCIPAL_ID(N'rpt_reader') IS NULL
    CREATE ROLE rpt_reader;
GRANT SELECT ON SCHEMA::rpt TO rpt_reader;
-- ALTER ROLE rpt_reader ADD MEMBER [<your Power BI user>];
GO

-- CHECK: the 25 rpt views (15 dimensions/bridge + 10 facts)
SELECT s.name + N'.' + v.name AS ViewName FROM sys.views v JOIN sys.schemas s ON s.schema_id = v.schema_id
WHERE s.name = N'rpt' ORDER BY v.name;
GO
