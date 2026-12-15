/* =====================================================================================
   10  [TARGET]  Semantic layer for Power BI: KPI targets and adjusted rpt views
   -------------------------------------------------------------------------------------
   Run on localhost\DEV, database WWI_BI, once, when no batch is Running. Safe to re-run.
   Order: 00_04_setup.sql, 05_etl_procedures.sql, this script, then 00_Master (package
   40_Semantic_Prep fills dw.KpiTarget).

   Where each KPI is calculated:
     dw / rpt : additive bases at the grain of the fact (e.g. FirstPickQuantity)
     DAX      : ratios, year-over-year, comparison with the target
   No ratio is stored per row: a stored percentage cannot be summed or averaged correctly.
   ===================================================================================== */
USE WWI_BI;
GO

-- 10.1  Revenue growth used for the targets. Change the value here, not in the procedure.
IF NOT EXISTS (SELECT 1 FROM etl.Parameter WHERE ParameterName = N'KpiRevenueGrowthPct')
    INSERT etl.Parameter (ParameterName, ParameterValue, Description)
    VALUES (N'KpiRevenueGrowthPct', N'5', N'KPI targets: revenue growth over the previous year, in percent');
GO

-- 10.2  GRAIN: one KPI x year. Filled by etl.usp_LoadKpiTarget (package 40_Semantic_Prep).
--       To set a target by hand, change TargetValue and set IsManual = 1: the load keeps it.
IF OBJECT_ID(N'dw.KpiTarget') IS NULL
CREATE TABLE dw.KpiTarget (
    TargetYear    smallint      NOT NULL,
    KpiCode       varchar(30)   NOT NULL,
    KpiName       nvarchar(60)  NOT NULL,
    Unit          varchar(10)   NOT NULL,   -- USD / Percent (a percentage is stored as a fraction: 0.93)
    LowerIsBetter bit           NOT NULL,
    BaseValue     decimal(18,6) NULL,       -- actual of the previous year
    GrowthFactor  decimal(9,4)  NOT NULL,   -- TargetValue = BaseValue x GrowthFactor
    TargetValue   decimal(18,6) NULL,       -- full-year target
    IsManual      bit           NOT NULL CONSTRAINT DF_dw_KpiTarget_IsManual DEFAULT 0,
    LoadBatchID   int           NOT NULL,
    LoadedAt      datetime2(0)  NOT NULL CONSTRAINT DF_dw_KpiTarget_LoadedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_dw_KpiTarget PRIMARY KEY (TargetYear, KpiCode)
);
GO
CREATE OR ALTER VIEW rpt.KpiTarget AS
SELECT TargetYear, KpiCode, KpiName, Unit, LowerIsBetter, BaseValue, GrowthFactor, TargetValue, IsManual
FROM dw.KpiTarget;
GO

-- 10.3  One row: when the data was last loaded and the last day with sales.
CREATE OR ALTER VIEW rpt.DataStatus AS
SELECT (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Succeeded') AS LastLoadBatchID,
       (SELECT MAX(EndedAt)     FROM etl.LoadBatch WHERE Status = 'Succeeded') AS LastLoadAt,
       (SELECT d.[Date] FROM dw.DimDate AS d WHERE d.DateKey = (SELECT MIN(InvoiceDateKey) FROM dw.FactSale)) AS FirstDataDate,
       (SELECT d.[Date] FROM dw.DimDate AS d WHERE d.DateKey = (SELECT MAX(InvoiceDateKey) FROM dw.FactSale)) AS LastDataDate;
GO

-- 10.4  Calendar: full years that hold data, without the 1900 and 9999 rows, so Power BI can
--       mark it as a date table. HasData separates real days from the rest of the last year.
CREATE OR ALTER VIEW rpt.[Date] AS
SELECT d.DateKey, d.[Date], d.DayOfMonth, d.DayName, d.DayOfWeekISO, d.IsWeekend, d.DayOfYear, d.ISOWeek,
       d.MonthNumber, d.MonthName, d.MonthShortName, d.[Quarter], d.QuarterLabel, d.[Year], d.YearMonth,
       d.YearQuarter, d.IsMonthEnd, d.IsQuarterEnd, d.IsYearEnd, d.FiscalYear,
       CAST(CASE WHEN d.[Date] BETWEEN s.FirstDataDate AND s.LastDataDate THEN 1 ELSE 0 END AS bit) AS HasData
FROM dw.DimDate AS d
CROSS JOIN rpt.DataStatus AS s
WHERE d.[Year] BETWEEN YEAR(s.FirstDataDate) AND YEAR(s.LastDataDate);
GO

-- 10.5  Facts: a milestone that has not happened (99991231) becomes NULL, because that day is
--       no longer in rpt.Date.
CREATE OR ALTER VIEW rpt.OrderLine AS
SELECT OrderDateKey, ExpectedDeliveryDateKey, NULLIF(PickingCompletedDateKey, 99991231) AS PickingCompletedDateKey,
       CustomerKey, StockItemKey, SalespersonKey, PickerKey, PackageTypeKey, OrderID, OrderLineID, IsBackorder, HasBackorder,
       OrderedQuantity, PickedQuantity, UnfilledQuantity,
       CASE WHEN PickingCompletedDateKey = OrderDateKey THEN PickedQuantity ELSE 0 END AS FirstPickQuantity,   -- picked on the order date
       UnitPrice, TaxRate, OrderValueExcludingTax
FROM dw.FactOrderLine;
GO
-- IsDue: the expected date is not after the last day with data. On time % = on-time orders / due
-- orders, so late orders that are still open count against it.
CREATE OR ALTER VIEW rpt.OrderFulfilment AS
SELECT f.OrderDateKey,
       NULLIF(f.PickingCompletedDateKey, 99991231)  AS PickingCompletedDateKey,
       NULLIF(f.InvoiceDateKey, 99991231)           AS InvoiceDateKey,
       f.ExpectedDeliveryDateKey,
       NULLIF(f.ConfirmedDeliveryDateKey, 99991231) AS ConfirmedDeliveryDateKey,
       f.CustomerKey, f.SalespersonKey, f.DeliveryMethodKey, f.DeliveryCityKey, f.OrderID, f.InvoiceID,
       f.OrderLineCount, f.OrderedQuantity, f.PickedQuantity, f.DaysOrderToPicking, f.DaysPickingToInvoice,
       f.DaysInvoiceToDelivery, f.DaysOrderToDelivery, f.IsDelivered, f.IsOnTime,
       CAST(CASE WHEN f.ExpectedDeliveryDateKey <= h.LastDateKey THEN 1 ELSE 0 END AS bit) AS IsDue,
       CASE WHEN f.IsOnTime = 1                           THEN 'On time'
            WHEN f.IsDelivered = 1                        THEN 'Late'
            WHEN f.ExpectedDeliveryDateKey <= h.LastDateKey THEN 'Overdue, not delivered'
            ELSE 'Open' END AS DeliveryStatus
FROM dw.FactOrderFulfilment AS f
CROSS JOIN (SELECT MAX(InvoiceDateKey) AS LastDateKey FROM dw.FactSale) AS h;
GO
CREATE OR ALTER VIEW rpt.CustomerTransaction AS
SELECT TransactionDateKey, NULLIF(FinalizationDateKey, 99991231) AS FinalizationDateKey, CustomerKey, TransactionTypeKey,
       PaymentMethodKey, CustomerTransactionID, InvoiceID, AmountExcludingTax, TaxAmount, TransactionAmount,
       OutstandingBalance, IsFinalized, DaysToFinalize, PaymentDaysAgreed
FROM dw.FactCustomerTransaction;
GO
CREATE OR ALTER VIEW rpt.PurchaseLine AS
SELECT OrderDateKey, ExpectedDeliveryDateKey, NULLIF(LastReceiptDateKey, 99991231) AS LastReceiptDateKey, SupplierKey,
       StockItemKey, PackageTypeKey, DeliveryMethodKey, PurchaseOrderID, PurchaseOrderLineID, OrderedOuters, ReceivedOuters,
       OutstandingOuters, ExpectedUnitPricePerOuter, ExpectedUnitCost, ExpectedLineCost, LeadTimeDays, DelayDays, IsLate, IsFinalized
FROM dw.FactPurchaseLine;
GO
CREATE OR ALTER VIEW rpt.SupplierTransaction AS
SELECT TransactionDateKey, NULLIF(FinalizationDateKey, 99991231) AS FinalizationDateKey, SupplierKey, TransactionTypeKey,
       PaymentMethodKey, SupplierTransactionID, PurchaseOrderID, SupplierInvoiceNumber, AmountExcludingTax, TaxAmount,
       TransactionAmount, OutstandingBalance, IsFinalized
FROM dw.FactSupplierTransaction;
GO

-- CHECK 1: last load and data range
SELECT * FROM rpt.DataStatus;
-- CHECK 2: the calendar has no gaps (Days = DaysExpected)
SELECT MIN([Date]) AS FirstDay, MAX([Date]) AS LastDay, COUNT(*) AS Days,
       DATEDIFF(day, MIN([Date]), MAX([Date])) + 1 AS DaysExpected
FROM rpt.[Date];
-- CHECK 3: orders by delivery status
SELECT DeliveryStatus, COUNT(*) AS Orders FROM rpt.OrderFulfilment GROUP BY DeliveryStatus ORDER BY Orders DESC;
-- CHECK 4: purchase value of the items whose receipts are far above what was issued.
--          This decides whether spend per supplier can be shown in the report.
SELECT CASE WHEN c.UnitsIn > 2 * c.UnitsOut THEN 'Received more than twice what was issued' ELSE 'Other items' END AS ItemGroup,
       COUNT(DISTINCT c.StockItemID) AS Items, COUNT(*) AS PurchaseLines, SUM(p.ExpectedLineCost) AS PurchaseValue
FROM dw.FactPurchaseLine AS p
JOIN dw.DimStockItem AS si ON si.StockItemKey = p.StockItemKey
JOIN (SELECT s.StockItemID, SUM(m.QuantityIn) AS UnitsIn, SUM(m.QuantityOut) AS UnitsOut
      FROM dw.FactStockMovement AS m JOIN dw.DimStockItem AS s ON s.StockItemKey = m.StockItemKey
      GROUP BY s.StockItemID) AS c ON c.StockItemID = si.StockItemID
GROUP BY CASE WHEN c.UnitsIn > 2 * c.UnitsOut THEN 'Received more than twice what was issued' ELSE 'Other items' END;
GO
