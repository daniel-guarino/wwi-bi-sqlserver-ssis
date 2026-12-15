/* =====================================================================================
   12  [TARGET]  Manual stage load through a linked server  (every batch, TESTING ONLY)
   -------------------------------------------------------------------------------------
   In production the SSIS data flows copy the section 11 results into stage. To run the
   whole pipeline by hand without SSIS, this section does the same copy from DEV through a
   linked server named WWI_SRC that points to localhost\SQLEXPRESS.
   The WHERE clauses are identical to section 11; the bounds come from etl tables.
   Performance note: queries that use only remote tables are normally sent whole to the
   source. If a header/line pair (EXISTS on the other table) runs slowly, run that query
   with EXECUTE ('<section 11 query with ? parameters>', @LowerBound, @UpperBound) AT WWI_SRC
   instead (needs: EXEC sp_serveroption 'WWI_SRC', 'rpc out', 'true').
   ===================================================================================== */
USE WWI_BI;
GO
-- 12.0  One-off: create the linked server (Windows authentication, your own login).
--       MSOLEDBSQL 19 encrypts by default; TrustServerCertificate avoids a certificate
--       error on a local instance with a self-signed certificate.
IF NOT EXISTS (SELECT 1 FROM sys.servers WHERE name = N'WWI_SRC')
BEGIN
    EXEC sp_addlinkedserver @server = N'WWI_SRC', @srvproduct = N'', @provider = N'MSOLEDBSQL',
                            @datasrc = N'localhost\SQLEXPRESS', @provstr = N'TrustServerCertificate=Yes;';
    EXEC sp_addlinkedsrvlogin @rmtsrvname = N'WWI_SRC', @useself = N'TRUE';
END;
GO
-- Quick test: should return the number of orders in the source.
SELECT COUNT(*) AS SourceOrders FROM WWI_SRC.WideWorldImporters.Sales.Orders;
GO

-- 12.1  Copy every table into stage.
SET NOCOUNT ON;
DECLARE @LoadBatchID int, @LoadMode varchar(11), @UpperBound datetime2(7), @UpperBoundUtc datetime2(7);
SELECT TOP (1) @LoadBatchID = LoadBatchID, @LoadMode = LoadMode,
               @UpperBound = UpperBoundLocal, @UpperBoundUtc = UpperBoundUtc
FROM etl.LoadBatch WHERE Status = 'Running' ORDER BY LoadBatchID DESC;
IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run section 10 first.', 1;

-- All LastEditedWhen tables move their watermark together (section 99), so one lower bound
-- serves them all. A Full load (or a never-loaded table) starts at 1900-01-01.
DECLARE @LowerBound datetime2(7) =
        CASE WHEN @LoadMode = 'Full' THEN '19000101'
             ELSE COALESCE((SELECT MIN(LastValueDateTime) FROM etl.Watermark WHERE WatermarkColumn = N'LastEditedWhen'), '19000101') END;
DECLARE @LowerBoundUtc datetime2(7) =
        CASE WHEN @LoadMode = 'Full' THEN '19000101'
             ELSE COALESCE((SELECT MIN(LastValueDateTime) FROM etl.Watermark WHERE WatermarkColumn = N'ValidTo'
                                                                              AND SourceTable <> N'Warehouse.ColdRoomTemperatures_Archive'), '19000101') END;
-- Sensor tables are append-only: their watermarks are used even in a Full load, because
-- readings already in stage are never removed (and duplicates are skipped anyway).
DECLARE @LowerBoundColdRoomUtc datetime2(7) =
        COALESCE((SELECT LastValueDateTime FROM etl.Watermark WHERE SourceTable = N'Warehouse.ColdRoomTemperatures_Archive'), '19000101');
DECLARE @LastVehicleTemperatureID bigint =
        COALESCE((SELECT LastValueBigint FROM etl.Watermark WHERE SourceTable = N'Warehouse.VehicleTemperatures'), 0);

-- Application.Cities  [Full]
TRUNCATE TABLE stage.Application_Cities;
INSERT stage.Application_Cities (CityID, CityName, StateProvinceID, LatestRecordedPopulation, ValidFrom, ValidTo)
SELECT s.CityID, s.CityName, s.StateProvinceID, s.LatestRecordedPopulation, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.Cities AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_Cities', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Application.StateProvinces  [Full]
TRUNCATE TABLE stage.Application_StateProvinces;
INSERT stage.Application_StateProvinces (StateProvinceID, StateProvinceCode, StateProvinceName, CountryID, SalesTerritory, LatestRecordedPopulation, ValidFrom, ValidTo)
SELECT s.StateProvinceID, s.StateProvinceCode, s.StateProvinceName, s.CountryID, s.SalesTerritory, s.LatestRecordedPopulation, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.StateProvinces AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_StateProvinces', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Application.Countries  [Full]
TRUNCATE TABLE stage.Application_Countries;
INSERT stage.Application_Countries (CountryID, CountryName, FormalName, IsoAlpha3Code, IsoNumericCode, CountryType, LatestRecordedPopulation, Continent, Region, Subregion, ValidFrom, ValidTo)
SELECT s.CountryID, s.CountryName, s.FormalName, s.IsoAlpha3Code, s.IsoNumericCode, s.CountryType, s.LatestRecordedPopulation, s.Continent, s.Region, s.Subregion, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.Countries AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_Countries', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Application.People  [Full]
TRUNCATE TABLE stage.Application_People;
INSERT stage.Application_People (PersonID, FullName, PreferredName, IsEmployee, IsSalesperson, ValidFrom, ValidTo)
SELECT s.PersonID, s.FullName, s.PreferredName, s.IsEmployee, s.IsSalesperson, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.People AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_People', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Application.DeliveryMethods  [Full]
TRUNCATE TABLE stage.Application_DeliveryMethods;
INSERT stage.Application_DeliveryMethods (DeliveryMethodID, DeliveryMethodName, ValidFrom, ValidTo)
SELECT s.DeliveryMethodID, s.DeliveryMethodName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.DeliveryMethods AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_DeliveryMethods', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Application.PaymentMethods  [Full]
TRUNCATE TABLE stage.Application_PaymentMethods;
INSERT stage.Application_PaymentMethods (PaymentMethodID, PaymentMethodName, ValidFrom, ValidTo)
SELECT s.PaymentMethodID, s.PaymentMethodName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.PaymentMethods AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_PaymentMethods', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Application.TransactionTypes  [Full]
TRUNCATE TABLE stage.Application_TransactionTypes;
INSERT stage.Application_TransactionTypes (TransactionTypeID, TransactionTypeName, ValidFrom, ValidTo)
SELECT s.TransactionTypeID, s.TransactionTypeName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Application.TransactionTypes AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Application_TransactionTypes', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.Customers  [Full]
TRUNCATE TABLE stage.Sales_Customers;
INSERT stage.Sales_Customers (CustomerID, CustomerName, BillToCustomerID, CustomerCategoryID, BuyingGroupID, PrimaryContactPersonID, AlternateContactPersonID, DeliveryMethodID, DeliveryCityID, CreditLimit, AccountOpenedDate, StandardDiscountPercentage, IsStatementSent, IsOnCreditHold, PaymentDays, DeliveryPostalCode, ValidFrom, ValidTo)
SELECT s.CustomerID, s.CustomerName, s.BillToCustomerID, s.CustomerCategoryID, s.BuyingGroupID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.CreditLimit, s.AccountOpenedDate, s.StandardDiscountPercentage, s.IsStatementSent, s.IsOnCreditHold, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Sales.Customers AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_Customers', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.CustomerCategories  [Full]
TRUNCATE TABLE stage.Sales_CustomerCategories;
INSERT stage.Sales_CustomerCategories (CustomerCategoryID, CustomerCategoryName, ValidFrom, ValidTo)
SELECT s.CustomerCategoryID, s.CustomerCategoryName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Sales.CustomerCategories AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_CustomerCategories', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.BuyingGroups  [Full]
TRUNCATE TABLE stage.Sales_BuyingGroups;
INSERT stage.Sales_BuyingGroups (BuyingGroupID, BuyingGroupName, ValidFrom, ValidTo)
SELECT s.BuyingGroupID, s.BuyingGroupName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Sales.BuyingGroups AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_BuyingGroups', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.SpecialDeals  [Full]
TRUNCATE TABLE stage.Sales_SpecialDeals;
INSERT stage.Sales_SpecialDeals (SpecialDealID, StockItemID, CustomerID, BuyingGroupID, CustomerCategoryID, StockGroupID, DealDescription, StartDate, EndDate, DiscountAmount, DiscountPercentage, UnitPrice, LastEditedWhen)
SELECT s.SpecialDealID, s.StockItemID, s.CustomerID, s.BuyingGroupID, s.CustomerCategoryID, s.StockGroupID, s.DealDescription, s.StartDate, s.EndDate, s.DiscountAmount, s.DiscountPercentage, s.UnitPrice, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Sales.SpecialDeals AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_SpecialDeals', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.Customers_Archive  [Incremental]
TRUNCATE TABLE stage.Sales_Customers_Archive;
INSERT stage.Sales_Customers_Archive (CustomerID, CustomerName, BillToCustomerID, CustomerCategoryID, BuyingGroupID, PrimaryContactPersonID, AlternateContactPersonID, DeliveryMethodID, DeliveryCityID, CreditLimit, AccountOpenedDate, StandardDiscountPercentage, IsStatementSent, IsOnCreditHold, PaymentDays, DeliveryPostalCode, ValidFrom, ValidTo)
SELECT s.CustomerID, s.CustomerName, s.BillToCustomerID, s.CustomerCategoryID, s.BuyingGroupID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.CreditLimit, s.AccountOpenedDate, s.StandardDiscountPercentage, s.IsStatementSent, s.IsOnCreditHold, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Sales.Customers_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_Customers_Archive', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.Orders  [Incremental]
TRUNCATE TABLE stage.Sales_Orders;
INSERT stage.Sales_Orders (OrderID, CustomerID, SalespersonPersonID, PickedByPersonID, ContactPersonID, BackorderOrderID, OrderDate, ExpectedDeliveryDate, IsUndersupplyBackordered, PickingCompletedWhen, LastEditedWhen)
SELECT s.OrderID, s.CustomerID, s.SalespersonPersonID, s.PickedByPersonID, s.ContactPersonID, s.BackorderOrderID, s.OrderDate, s.ExpectedDeliveryDate, s.IsUndersupplyBackordered, s.PickingCompletedWhen, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Sales.Orders AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM WWI_SRC.WideWorldImporters.Sales.OrderLines AS x
              WHERE x.OrderID = s.OrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_Orders', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.OrderLines  [Incremental]
TRUNCATE TABLE stage.Sales_OrderLines;
INSERT stage.Sales_OrderLines (OrderLineID, OrderID, StockItemID, PackageTypeID, Quantity, UnitPrice, TaxRate, PickedQuantity, PickingCompletedWhen, LastEditedWhen)
SELECT s.OrderLineID, s.OrderID, s.StockItemID, s.PackageTypeID, s.Quantity, s.UnitPrice, s.TaxRate, s.PickedQuantity, s.PickingCompletedWhen, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Sales.OrderLines AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM WWI_SRC.WideWorldImporters.Sales.Orders AS x
              WHERE x.OrderID = s.OrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_OrderLines', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.Invoices  [Incremental]
TRUNCATE TABLE stage.Sales_Invoices;
INSERT stage.Sales_Invoices (InvoiceID, CustomerID, BillToCustomerID, OrderID, DeliveryMethodID, ContactPersonID, AccountsPersonID, SalespersonPersonID, PackedByPersonID, InvoiceDate, IsCreditNote, TotalDryItems, TotalChillerItems, ConfirmedDeliveryTime, LastEditedWhen)
SELECT s.InvoiceID, s.CustomerID, s.BillToCustomerID, s.OrderID, s.DeliveryMethodID, s.ContactPersonID, s.AccountsPersonID, s.SalespersonPersonID, s.PackedByPersonID, s.InvoiceDate, s.IsCreditNote, s.TotalDryItems, s.TotalChillerItems, s.ConfirmedDeliveryTime, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Sales.Invoices AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM WWI_SRC.WideWorldImporters.Sales.InvoiceLines AS x
              WHERE x.InvoiceID = s.InvoiceID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_Invoices', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.InvoiceLines  [Incremental]
TRUNCATE TABLE stage.Sales_InvoiceLines;
INSERT stage.Sales_InvoiceLines (InvoiceLineID, InvoiceID, StockItemID, PackageTypeID, Quantity, UnitPrice, TaxRate, TaxAmount, LineProfit, ExtendedPrice, LastEditedWhen)
SELECT s.InvoiceLineID, s.InvoiceID, s.StockItemID, s.PackageTypeID, s.Quantity, s.UnitPrice, s.TaxRate, s.TaxAmount, s.LineProfit, s.ExtendedPrice, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Sales.InvoiceLines AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM WWI_SRC.WideWorldImporters.Sales.Invoices AS x
              WHERE x.InvoiceID = s.InvoiceID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_InvoiceLines', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Sales.CustomerTransactions  [Incremental]
TRUNCATE TABLE stage.Sales_CustomerTransactions;
INSERT stage.Sales_CustomerTransactions (CustomerTransactionID, CustomerID, TransactionTypeID, InvoiceID, PaymentMethodID, TransactionDate, AmountExcludingTax, TaxAmount, TransactionAmount, OutstandingBalance, FinalizationDate, IsFinalized, LastEditedWhen)
SELECT s.CustomerTransactionID, s.CustomerID, s.TransactionTypeID, s.InvoiceID, s.PaymentMethodID, s.TransactionDate, s.AmountExcludingTax, s.TaxAmount, s.TransactionAmount, s.OutstandingBalance, s.FinalizationDate, s.IsFinalized, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Sales.CustomerTransactions AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Sales_CustomerTransactions', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Purchasing.Suppliers  [Full]
TRUNCATE TABLE stage.Purchasing_Suppliers;
INSERT stage.Purchasing_Suppliers (SupplierID, SupplierName, SupplierCategoryID, PrimaryContactPersonID, AlternateContactPersonID, DeliveryMethodID, DeliveryCityID, SupplierReference, PaymentDays, DeliveryPostalCode, ValidFrom, ValidTo)
SELECT s.SupplierID, s.SupplierName, s.SupplierCategoryID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.SupplierReference, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Purchasing.Suppliers AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Purchasing_Suppliers', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Purchasing.SupplierCategories  [Full]
TRUNCATE TABLE stage.Purchasing_SupplierCategories;
INSERT stage.Purchasing_SupplierCategories (SupplierCategoryID, SupplierCategoryName, ValidFrom, ValidTo)
SELECT s.SupplierCategoryID, s.SupplierCategoryName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Purchasing.SupplierCategories AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Purchasing_SupplierCategories', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Purchasing.Suppliers_Archive  [Incremental]
TRUNCATE TABLE stage.Purchasing_Suppliers_Archive;
INSERT stage.Purchasing_Suppliers_Archive (SupplierID, SupplierName, SupplierCategoryID, PrimaryContactPersonID, AlternateContactPersonID, DeliveryMethodID, DeliveryCityID, SupplierReference, PaymentDays, DeliveryPostalCode, ValidFrom, ValidTo)
SELECT s.SupplierID, s.SupplierName, s.SupplierCategoryID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.SupplierReference, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Purchasing.Suppliers_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Purchasing_Suppliers_Archive', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Purchasing.PurchaseOrders  [Incremental]
TRUNCATE TABLE stage.Purchasing_PurchaseOrders;
INSERT stage.Purchasing_PurchaseOrders (PurchaseOrderID, SupplierID, OrderDate, DeliveryMethodID, ContactPersonID, ExpectedDeliveryDate, SupplierReference, IsOrderFinalized, LastEditedWhen)
SELECT s.PurchaseOrderID, s.SupplierID, s.OrderDate, s.DeliveryMethodID, s.ContactPersonID, s.ExpectedDeliveryDate, s.SupplierReference, s.IsOrderFinalized, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Purchasing.PurchaseOrders AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM WWI_SRC.WideWorldImporters.Purchasing.PurchaseOrderLines AS x
              WHERE x.PurchaseOrderID = s.PurchaseOrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Purchasing_PurchaseOrders', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Purchasing.PurchaseOrderLines  [Incremental]
TRUNCATE TABLE stage.Purchasing_PurchaseOrderLines;
INSERT stage.Purchasing_PurchaseOrderLines (PurchaseOrderLineID, PurchaseOrderID, StockItemID, OrderedOuters, ReceivedOuters, PackageTypeID, ExpectedUnitPricePerOuter, LastReceiptDate, IsOrderLineFinalized, LastEditedWhen)
SELECT s.PurchaseOrderLineID, s.PurchaseOrderID, s.StockItemID, s.OrderedOuters, s.ReceivedOuters, s.PackageTypeID, s.ExpectedUnitPricePerOuter, s.LastReceiptDate, s.IsOrderLineFinalized, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Purchasing.PurchaseOrderLines AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM WWI_SRC.WideWorldImporters.Purchasing.PurchaseOrders AS x
              WHERE x.PurchaseOrderID = s.PurchaseOrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Purchasing_PurchaseOrderLines', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Purchasing.SupplierTransactions  [Incremental]
TRUNCATE TABLE stage.Purchasing_SupplierTransactions;
INSERT stage.Purchasing_SupplierTransactions (SupplierTransactionID, SupplierID, TransactionTypeID, PurchaseOrderID, PaymentMethodID, SupplierInvoiceNumber, TransactionDate, AmountExcludingTax, TaxAmount, TransactionAmount, OutstandingBalance, FinalizationDate, IsFinalized, LastEditedWhen)
SELECT s.SupplierTransactionID, s.SupplierID, s.TransactionTypeID, s.PurchaseOrderID, s.PaymentMethodID, s.SupplierInvoiceNumber, s.TransactionDate, s.AmountExcludingTax, s.TaxAmount, s.TransactionAmount, s.OutstandingBalance, s.FinalizationDate, s.IsFinalized, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Purchasing.SupplierTransactions AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Purchasing_SupplierTransactions', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.StockItems  [Full]
TRUNCATE TABLE stage.Warehouse_StockItems;
INSERT stage.Warehouse_StockItems (StockItemID, StockItemName, SupplierID, ColorID, UnitPackageID, OuterPackageID, Brand, Size, LeadTimeDays, QuantityPerOuter, IsChillerStock, Barcode, TaxRate, UnitPrice, RecommendedRetailPrice, TypicalWeightPerUnit, ValidFrom, ValidTo)
SELECT s.StockItemID, s.StockItemName, s.SupplierID, s.ColorID, s.UnitPackageID, s.OuterPackageID, s.Brand, s.Size, s.LeadTimeDays, s.QuantityPerOuter, s.IsChillerStock, s.Barcode, s.TaxRate, s.UnitPrice, s.RecommendedRetailPrice, s.TypicalWeightPerUnit, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Warehouse.StockItems AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_StockItems', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.StockItemStockGroups  [Full]
TRUNCATE TABLE stage.Warehouse_StockItemStockGroups;
INSERT stage.Warehouse_StockItemStockGroups (StockItemStockGroupID, StockItemID, StockGroupID, LastEditedWhen)
SELECT s.StockItemStockGroupID, s.StockItemID, s.StockGroupID, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Warehouse.StockItemStockGroups AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_StockItemStockGroups', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.StockGroups  [Full]
TRUNCATE TABLE stage.Warehouse_StockGroups;
INSERT stage.Warehouse_StockGroups (StockGroupID, StockGroupName, ValidFrom, ValidTo)
SELECT s.StockGroupID, s.StockGroupName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Warehouse.StockGroups AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_StockGroups', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.StockItemHoldings  [Full]
TRUNCATE TABLE stage.Warehouse_StockItemHoldings;
INSERT stage.Warehouse_StockItemHoldings (StockItemID, QuantityOnHand, BinLocation, LastStocktakeQuantity, LastCostPrice, ReorderLevel, TargetStockLevel, LastEditedWhen)
SELECT s.StockItemID, s.QuantityOnHand, s.BinLocation, s.LastStocktakeQuantity, s.LastCostPrice, s.ReorderLevel, s.TargetStockLevel, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Warehouse.StockItemHoldings AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_StockItemHoldings', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.Colors  [Full]
TRUNCATE TABLE stage.Warehouse_Colors;
INSERT stage.Warehouse_Colors (ColorID, ColorName, ValidFrom, ValidTo)
SELECT s.ColorID, s.ColorName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Warehouse.Colors AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_Colors', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.PackageTypes  [Full]
TRUNCATE TABLE stage.Warehouse_PackageTypes;
INSERT stage.Warehouse_PackageTypes (PackageTypeID, PackageTypeName, ValidFrom, ValidTo)
SELECT s.PackageTypeID, s.PackageTypeName, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Warehouse.PackageTypes AS s;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_PackageTypes', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.StockItems_Archive  [Incremental]
TRUNCATE TABLE stage.Warehouse_StockItems_Archive;
INSERT stage.Warehouse_StockItems_Archive (StockItemID, StockItemName, SupplierID, ColorID, UnitPackageID, OuterPackageID, Brand, Size, LeadTimeDays, QuantityPerOuter, IsChillerStock, Barcode, TaxRate, UnitPrice, RecommendedRetailPrice, TypicalWeightPerUnit, ValidFrom, ValidTo)
SELECT s.StockItemID, s.StockItemName, s.SupplierID, s.ColorID, s.UnitPackageID, s.OuterPackageID, s.Brand, s.Size, s.LeadTimeDays, s.QuantityPerOuter, s.IsChillerStock, s.Barcode, s.TaxRate, s.UnitPrice, s.RecommendedRetailPrice, s.TypicalWeightPerUnit, s.ValidFrom, s.ValidTo
FROM WWI_SRC.WideWorldImporters.Warehouse.StockItems_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_StockItems_Archive', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.StockItemTransactions  [Incremental]
TRUNCATE TABLE stage.Warehouse_StockItemTransactions;
INSERT stage.Warehouse_StockItemTransactions (StockItemTransactionID, StockItemID, TransactionTypeID, CustomerID, InvoiceID, SupplierID, PurchaseOrderID, TransactionOccurredWhen, Quantity, LastEditedWhen)
SELECT s.StockItemTransactionID, s.StockItemID, s.TransactionTypeID, s.CustomerID, s.InvoiceID, s.SupplierID, s.PurchaseOrderID, s.TransactionOccurredWhen, s.Quantity, s.LastEditedWhen
FROM WWI_SRC.WideWorldImporters.Warehouse.StockItemTransactions AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_StockItemTransactions', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.ColdRoomTemperatures_Archive  [Append]
INSERT stage.Warehouse_ColdRoomTemperatures_Archive (ColdRoomTemperatureID, ColdRoomSensorNumber, RecordedWhen, Temperature, ValidFrom, ValidTo, StageLoadBatchID)
SELECT s.ColdRoomTemperatureID, s.ColdRoomSensorNumber, s.RecordedWhen, s.Temperature, s.ValidFrom, s.ValidTo, @LoadBatchID
FROM WWI_SRC.WideWorldImporters.Warehouse.ColdRoomTemperatures_Archive AS s
WHERE s.ValidTo > @LowerBoundColdRoomUtc AND s.ValidTo <= @UpperBoundUtc
  AND NOT EXISTS (SELECT 1 FROM stage.Warehouse_ColdRoomTemperatures_Archive AS x WHERE x.ColdRoomTemperatureID = s.ColdRoomTemperatureID);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_ColdRoomTemperatures_Archive', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

-- Warehouse.VehicleTemperatures  [Append]
INSERT stage.Warehouse_VehicleTemperatures (VehicleTemperatureID, VehicleRegistration, ChillerSensorNumber, RecordedWhen, Temperature, StageLoadBatchID)
SELECT s.VehicleTemperatureID, s.VehicleRegistration, s.ChillerSensorNumber, s.RecordedWhen, s.Temperature, @LoadBatchID
FROM WWI_SRC.WideWorldImporters.Warehouse.VehicleTemperatures AS s
WHERE s.VehicleTemperatureID > @LastVehicleTemperatureID
  AND NOT EXISTS (SELECT 1 FROM stage.Warehouse_VehicleTemperatures AS x WHERE x.VehicleTemperatureID = s.VehicleTemperatureID);
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) VALUES (@LoadBatchID, N'12_manual', N'stage.Warehouse_VehicleTemperatures', @@ROWCOUNT, 'Succeeded', SYSDATETIME());

GO

-- CHECK: rows landed in each stage table by this batch
SELECT l.TargetObject, l.RowsInserted
FROM etl.LoadLog l
WHERE l.LoadBatchID = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running')
  AND l.TargetObject LIKE N'stage.%'
ORDER BY l.TargetObject;
GO
