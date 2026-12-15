/* =====================================================================================
   11  [SOURCE]  Extraction queries  (every batch)
   -------------------------------------------------------------------------------------
   Run on localhost\SQLEXPRESS, database WideWorldImporters.
   These are exactly the OLE DB Source queries of the SSIS stage data flows (packages
   10_Stage_Application .. 13_Stage_Warehouse). In SSIS the variables below are "?"
   parameters mapped from SSIS variables filled in section 10:

     @LowerBound     = etl.Watermark.LastValueDateTime for the table
                       (1900-01-01 in a Full load or when the watermark is NULL)
     @UpperBound     = etl.LoadBatch.UpperBoundLocal   (compared with LastEditedWhen)
     @LowerBoundUtc / @UpperBoundUtc                   (compared with ValidTo, UTC)
     @LastVehicleTemperatureID = etl.Watermark.LastValueBigint (0 when NULL)

   To try them by hand, copy the bounds of the running batch from section 10's CHECK
   output into the DECLARE below, then select and run ONE query at a time together with
   the DECLARE. Do not run the whole section at once: in a Full load it returns all 33
   tables, including millions of cold room readings.

   Header/line consistency: Orders/OrderLines, Invoices/InvoiceLines and
   PurchaseOrders/PurchaseOrderLines are extracted as PAIRS. A header comes along when one of
   its lines changed, and all lines come along when their header changed. Without this, a
   line could reach stage without its header (or the reverse) and the fact join would drop it.
   ===================================================================================== */
USE WideWorldImporters;
GO
DECLARE @LowerBound    datetime2(7) = '19000101',                     -- replace with the watermark
        @UpperBound    datetime2(7) = SYSDATETIME(),                  -- replace with UpperBoundLocal
        @LowerBoundUtc datetime2(7) = '19000101',                     -- replace with the watermark
        @UpperBoundUtc datetime2(7) = SYSUTCDATETIME(),               -- replace with UpperBoundUtc
        @LastVehicleTemperatureID bigint = 0;                         -- replace with the watermark

-- Application.Cities -> stage.Application_Cities   [Full]
SELECT s.CityID, s.CityName, s.StateProvinceID, s.LatestRecordedPopulation, s.ValidFrom, s.ValidTo
FROM Application.Cities AS s;

-- Application.StateProvinces -> stage.Application_StateProvinces   [Full]
SELECT s.StateProvinceID, s.StateProvinceCode, s.StateProvinceName, s.CountryID, s.SalesTerritory, s.LatestRecordedPopulation, s.ValidFrom, s.ValidTo
FROM Application.StateProvinces AS s;

-- Application.Countries -> stage.Application_Countries   [Full]
SELECT s.CountryID, s.CountryName, s.FormalName, s.IsoAlpha3Code, s.IsoNumericCode, s.CountryType, s.LatestRecordedPopulation, s.Continent, s.Region, s.Subregion, s.ValidFrom, s.ValidTo
FROM Application.Countries AS s;

-- Application.People -> stage.Application_People   [Full]
SELECT s.PersonID, s.FullName, s.PreferredName, s.IsEmployee, s.IsSalesperson, s.ValidFrom, s.ValidTo
FROM Application.People AS s;

-- Application.DeliveryMethods -> stage.Application_DeliveryMethods   [Full]
SELECT s.DeliveryMethodID, s.DeliveryMethodName, s.ValidFrom, s.ValidTo
FROM Application.DeliveryMethods AS s;

-- Application.PaymentMethods -> stage.Application_PaymentMethods   [Full]
SELECT s.PaymentMethodID, s.PaymentMethodName, s.ValidFrom, s.ValidTo
FROM Application.PaymentMethods AS s;

-- Application.TransactionTypes -> stage.Application_TransactionTypes   [Full]
SELECT s.TransactionTypeID, s.TransactionTypeName, s.ValidFrom, s.ValidTo
FROM Application.TransactionTypes AS s;

-- Sales.Customers -> stage.Sales_Customers   [Full]
SELECT s.CustomerID, s.CustomerName, s.BillToCustomerID, s.CustomerCategoryID, s.BuyingGroupID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.CreditLimit, s.AccountOpenedDate, s.StandardDiscountPercentage, s.IsStatementSent, s.IsOnCreditHold, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM Sales.Customers AS s;

-- Sales.CustomerCategories -> stage.Sales_CustomerCategories   [Full]
SELECT s.CustomerCategoryID, s.CustomerCategoryName, s.ValidFrom, s.ValidTo
FROM Sales.CustomerCategories AS s;

-- Sales.BuyingGroups -> stage.Sales_BuyingGroups   [Full]
SELECT s.BuyingGroupID, s.BuyingGroupName, s.ValidFrom, s.ValidTo
FROM Sales.BuyingGroups AS s;

-- Sales.SpecialDeals -> stage.Sales_SpecialDeals   [Full]
SELECT s.SpecialDealID, s.StockItemID, s.CustomerID, s.BuyingGroupID, s.CustomerCategoryID, s.StockGroupID, s.DealDescription, s.StartDate, s.EndDate, s.DiscountAmount, s.DiscountPercentage, s.UnitPrice, s.LastEditedWhen
FROM Sales.SpecialDeals AS s;

-- Sales.Customers_Archive -> stage.Sales_Customers_Archive   [Incremental]
SELECT s.CustomerID, s.CustomerName, s.BillToCustomerID, s.CustomerCategoryID, s.BuyingGroupID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.CreditLimit, s.AccountOpenedDate, s.StandardDiscountPercentage, s.IsStatementSent, s.IsOnCreditHold, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM Sales.Customers_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;

-- Sales.Orders -> stage.Sales_Orders   [Incremental]
SELECT s.OrderID, s.CustomerID, s.SalespersonPersonID, s.PickedByPersonID, s.ContactPersonID, s.BackorderOrderID, s.OrderDate, s.ExpectedDeliveryDate, s.IsUndersupplyBackordered, s.PickingCompletedWhen, s.LastEditedWhen
FROM Sales.Orders AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM Sales.OrderLines AS x
              WHERE x.OrderID = s.OrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);

-- Sales.OrderLines -> stage.Sales_OrderLines   [Incremental]
SELECT s.OrderLineID, s.OrderID, s.StockItemID, s.PackageTypeID, s.Quantity, s.UnitPrice, s.TaxRate, s.PickedQuantity, s.PickingCompletedWhen, s.LastEditedWhen
FROM Sales.OrderLines AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM Sales.Orders AS x
              WHERE x.OrderID = s.OrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);

-- Sales.Invoices -> stage.Sales_Invoices   [Incremental]
SELECT s.InvoiceID, s.CustomerID, s.BillToCustomerID, s.OrderID, s.DeliveryMethodID, s.ContactPersonID, s.AccountsPersonID, s.SalespersonPersonID, s.PackedByPersonID, s.InvoiceDate, s.IsCreditNote, s.TotalDryItems, s.TotalChillerItems, s.ConfirmedDeliveryTime, s.LastEditedWhen
FROM Sales.Invoices AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM Sales.InvoiceLines AS x
              WHERE x.InvoiceID = s.InvoiceID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);

-- Sales.InvoiceLines -> stage.Sales_InvoiceLines   [Incremental]
SELECT s.InvoiceLineID, s.InvoiceID, s.StockItemID, s.PackageTypeID, s.Quantity, s.UnitPrice, s.TaxRate, s.TaxAmount, s.LineProfit, s.ExtendedPrice, s.LastEditedWhen
FROM Sales.InvoiceLines AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM Sales.Invoices AS x
              WHERE x.InvoiceID = s.InvoiceID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);

-- Sales.CustomerTransactions -> stage.Sales_CustomerTransactions   [Incremental]
SELECT s.CustomerTransactionID, s.CustomerID, s.TransactionTypeID, s.InvoiceID, s.PaymentMethodID, s.TransactionDate, s.AmountExcludingTax, s.TaxAmount, s.TransactionAmount, s.OutstandingBalance, s.FinalizationDate, s.IsFinalized, s.LastEditedWhen
FROM Sales.CustomerTransactions AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound);

-- Purchasing.Suppliers -> stage.Purchasing_Suppliers   [Full]
SELECT s.SupplierID, s.SupplierName, s.SupplierCategoryID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.SupplierReference, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM Purchasing.Suppliers AS s;

-- Purchasing.SupplierCategories -> stage.Purchasing_SupplierCategories   [Full]
SELECT s.SupplierCategoryID, s.SupplierCategoryName, s.ValidFrom, s.ValidTo
FROM Purchasing.SupplierCategories AS s;

-- Purchasing.Suppliers_Archive -> stage.Purchasing_Suppliers_Archive   [Incremental]
SELECT s.SupplierID, s.SupplierName, s.SupplierCategoryID, s.PrimaryContactPersonID, s.AlternateContactPersonID, s.DeliveryMethodID, s.DeliveryCityID, s.SupplierReference, s.PaymentDays, s.DeliveryPostalCode, s.ValidFrom, s.ValidTo
FROM Purchasing.Suppliers_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;

-- Purchasing.PurchaseOrders -> stage.Purchasing_PurchaseOrders   [Incremental]
SELECT s.PurchaseOrderID, s.SupplierID, s.OrderDate, s.DeliveryMethodID, s.ContactPersonID, s.ExpectedDeliveryDate, s.SupplierReference, s.IsOrderFinalized, s.LastEditedWhen
FROM Purchasing.PurchaseOrders AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM Purchasing.PurchaseOrderLines AS x
              WHERE x.PurchaseOrderID = s.PurchaseOrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);

-- Purchasing.PurchaseOrderLines -> stage.Purchasing_PurchaseOrderLines   [Incremental]
SELECT s.PurchaseOrderLineID, s.PurchaseOrderID, s.StockItemID, s.OrderedOuters, s.ReceivedOuters, s.PackageTypeID, s.ExpectedUnitPricePerOuter, s.LastReceiptDate, s.IsOrderLineFinalized, s.LastEditedWhen
FROM Purchasing.PurchaseOrderLines AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound)
   OR EXISTS (SELECT 1 FROM Purchasing.PurchaseOrders AS x
              WHERE x.PurchaseOrderID = s.PurchaseOrderID
                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound);

-- Purchasing.SupplierTransactions -> stage.Purchasing_SupplierTransactions   [Incremental]
SELECT s.SupplierTransactionID, s.SupplierID, s.TransactionTypeID, s.PurchaseOrderID, s.PaymentMethodID, s.SupplierInvoiceNumber, s.TransactionDate, s.AmountExcludingTax, s.TaxAmount, s.TransactionAmount, s.OutstandingBalance, s.FinalizationDate, s.IsFinalized, s.LastEditedWhen
FROM Purchasing.SupplierTransactions AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound);

-- Warehouse.StockItems -> stage.Warehouse_StockItems   [Full]
SELECT s.StockItemID, s.StockItemName, s.SupplierID, s.ColorID, s.UnitPackageID, s.OuterPackageID, s.Brand, s.Size, s.LeadTimeDays, s.QuantityPerOuter, s.IsChillerStock, s.Barcode, s.TaxRate, s.UnitPrice, s.RecommendedRetailPrice, s.TypicalWeightPerUnit, s.ValidFrom, s.ValidTo
FROM Warehouse.StockItems AS s;

-- Warehouse.StockItemStockGroups -> stage.Warehouse_StockItemStockGroups   [Full]
SELECT s.StockItemStockGroupID, s.StockItemID, s.StockGroupID, s.LastEditedWhen
FROM Warehouse.StockItemStockGroups AS s;

-- Warehouse.StockGroups -> stage.Warehouse_StockGroups   [Full]
SELECT s.StockGroupID, s.StockGroupName, s.ValidFrom, s.ValidTo
FROM Warehouse.StockGroups AS s;

-- Warehouse.StockItemHoldings -> stage.Warehouse_StockItemHoldings   [Full]
SELECT s.StockItemID, s.QuantityOnHand, s.BinLocation, s.LastStocktakeQuantity, s.LastCostPrice, s.ReorderLevel, s.TargetStockLevel, s.LastEditedWhen
FROM Warehouse.StockItemHoldings AS s;

-- Warehouse.Colors -> stage.Warehouse_Colors   [Full]
SELECT s.ColorID, s.ColorName, s.ValidFrom, s.ValidTo
FROM Warehouse.Colors AS s;

-- Warehouse.PackageTypes -> stage.Warehouse_PackageTypes   [Full]
SELECT s.PackageTypeID, s.PackageTypeName, s.ValidFrom, s.ValidTo
FROM Warehouse.PackageTypes AS s;

-- Warehouse.StockItems_Archive -> stage.Warehouse_StockItems_Archive   [Incremental]
SELECT s.StockItemID, s.StockItemName, s.SupplierID, s.ColorID, s.UnitPackageID, s.OuterPackageID, s.Brand, s.Size, s.LeadTimeDays, s.QuantityPerOuter, s.IsChillerStock, s.Barcode, s.TaxRate, s.UnitPrice, s.RecommendedRetailPrice, s.TypicalWeightPerUnit, s.ValidFrom, s.ValidTo
FROM Warehouse.StockItems_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;

-- Warehouse.StockItemTransactions -> stage.Warehouse_StockItemTransactions   [Incremental]
SELECT s.StockItemTransactionID, s.StockItemID, s.TransactionTypeID, s.CustomerID, s.InvoiceID, s.SupplierID, s.PurchaseOrderID, s.TransactionOccurredWhen, s.Quantity, s.LastEditedWhen
FROM Warehouse.StockItemTransactions AS s
WHERE (s.LastEditedWhen > @LowerBound AND s.LastEditedWhen <= @UpperBound);

-- Warehouse.ColdRoomTemperatures_Archive -> stage.Warehouse_ColdRoomTemperatures_Archive   [Append]
SELECT s.ColdRoomTemperatureID, s.ColdRoomSensorNumber, s.RecordedWhen, s.Temperature, s.ValidFrom, s.ValidTo
FROM Warehouse.ColdRoomTemperatures_Archive AS s
WHERE s.ValidTo > @LowerBoundUtc AND s.ValidTo <= @UpperBoundUtc;

-- Warehouse.VehicleTemperatures -> stage.Warehouse_VehicleTemperatures   [Append]
SELECT s.VehicleTemperatureID, s.VehicleRegistration, s.ChillerSensorNumber, s.RecordedWhen, s.Temperature
FROM Warehouse.VehicleTemperatures AS s
WHERE s.VehicleTemperatureID > @LastVehicleTemperatureID;

GO
