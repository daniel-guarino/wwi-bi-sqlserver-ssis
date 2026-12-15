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
