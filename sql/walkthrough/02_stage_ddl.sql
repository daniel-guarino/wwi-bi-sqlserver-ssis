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
