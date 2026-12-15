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
