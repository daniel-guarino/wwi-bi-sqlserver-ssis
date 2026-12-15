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
-- Fixed standards, the same for every year, in percent. A target copied from the previous year
-- falls together with the result and hides a slow decline (final fill rate: 98.1, 96.6, 95.2, 94.8).
-- Delete a row to go back to "previous year x GrowthFactor" for that KPI.
INSERT etl.Parameter (ParameterName, ParameterValue, Description)
SELECT v.ParameterName, v.ParameterValue, v.Description
FROM (VALUES
    (N'KpiTarget_MARGIN_PCT',      N'50', N'KPI target, fixed: gross margin, in percent'),
    (N'KpiTarget_FIRST_PICK_FILL', N'95', N'KPI target, fixed: units picked on the order date, in percent'),
    (N'KpiTarget_FINAL_FILL',      N'98', N'KPI target, fixed: units picked in the end, in percent (level of 2013)'),
    (N'KpiTarget_BACKORDER_RATE',  N'5',  N'KPI target, fixed: customer orders split by a backorder, in percent (maximum)'),
    (N'KpiTarget_ON_TIME',         N'95', N'KPI target, fixed: due orders delivered on time, in percent')
) AS v (ParameterName, ParameterValue, Description)
WHERE NOT EXISTS (SELECT 1 FROM etl.Parameter AS p WHERE p.ParameterName = v.ParameterName);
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
    TargetRule    varchar(10)   NOT NULL CONSTRAINT DF_dw_KpiTarget_TargetRule DEFAULT 'Growth',   -- Growth / Fixed
    GrowthFactor  decimal(9,4)  NULL,       -- rule Growth: TargetValue = BaseValue x GrowthFactor; rule Fixed: NULL
    TargetValue   decimal(18,6) NULL,       -- full-year target
    IsManual      bit           NOT NULL CONSTRAINT DF_dw_KpiTarget_IsManual DEFAULT 0,
    LoadBatchID   int           NOT NULL,
    LoadedAt      datetime2(0)  NOT NULL CONSTRAINT DF_dw_KpiTarget_LoadedAt DEFAULT SYSDATETIME(),
    CONSTRAINT PK_dw_KpiTarget PRIMARY KEY (TargetYear, KpiCode)
);
GO
-- Upgrade of a table created before the fixed standards existed
IF COL_LENGTH(N'dw.KpiTarget', N'TargetRule') IS NULL
BEGIN
    ALTER TABLE dw.KpiTarget ADD TargetRule varchar(10) NOT NULL CONSTRAINT DF_dw_KpiTarget_TargetRule DEFAULT 'Growth';
    ALTER TABLE dw.KpiTarget ALTER COLUMN GrowthFactor decimal(9,4) NULL;
END;
GO
CREATE OR ALTER VIEW rpt.KpiTarget AS
SELECT TargetYear, KpiCode, KpiName, Unit, LowerIsBetter, BaseValue, TargetRule, GrowthFactor, TargetValue, IsManual
FROM dw.KpiTarget;
GO

-- 10.3  One row: when the data was last loaded, how many checks of 90_Validate that batch passed,
--       and the last day with sales.
CREATE OR ALTER VIEW rpt.DataStatus AS
SELECT b.LoadBatchID AS LastLoadBatchID, b.EndedAt AS LastLoadAt,
       (SELECT COUNT(*) FROM etl.LoadLog AS l WHERE l.LoadBatchID = b.LoadBatchID AND l.PackageName = N'90_Validate'
                                                AND l.TargetObject LIKE N'90.%') AS ChecksRun,
       (SELECT COUNT(*) FROM etl.LoadLog AS l WHERE l.LoadBatchID = b.LoadBatchID AND l.PackageName = N'90_Validate'
                                                AND l.TargetObject LIKE N'90.%' AND l.Status = 'Passed') AS ChecksPassed,
       (SELECT d.[Date] FROM dw.DimDate AS d WHERE d.DateKey = (SELECT MIN(InvoiceDateKey) FROM dw.FactSale)) AS FirstDataDate,
       (SELECT d.[Date] FROM dw.DimDate AS d WHERE d.DateKey = (SELECT MAX(InvoiceDateKey) FROM dw.FactSale)) AS LastDataDate
FROM etl.LoadBatch AS b
WHERE b.LoadBatchID = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Succeeded');
GO

-- 10.4  Calendar: full years that hold data, without the 1900 and 9999 rows, so Power BI can
--       mark it as a date table. HasData separates real days from the rest of the last year;
--       IsCompleteMonth lets monthly charts leave out a month that has only some of its days.
CREATE OR ALTER VIEW rpt.[Date] AS
SELECT d.DateKey, d.[Date], d.DayOfMonth, d.DayName, d.DayOfWeekISO, d.IsWeekend, d.DayOfYear, d.ISOWeek,
       d.MonthNumber, d.MonthName, d.MonthShortName, d.[Quarter], d.QuarterLabel, d.[Year], d.YearMonth,
       d.YearQuarter, d.IsMonthEnd, d.IsQuarterEnd, d.IsYearEnd, d.FiscalYear,
       CAST(CASE WHEN d.[Date] BETWEEN s.FirstDataDate AND s.LastDataDate THEN 1 ELSE 0 END AS bit) AS HasData,
       CAST(CASE WHEN DATEFROMPARTS(d.[Year], d.MonthNumber, 1) >= s.FirstDataDate AND EOMONTH(d.[Date]) <= s.LastDataDate
                 THEN 1 ELSE 0 END AS bit) AS IsCompleteMonth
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
            ELSE 'Open' END AS DeliveryStatus,
       b.DelayBand, b.DelayBandSort
FROM dw.FactOrderFulfilment AS f
CROSS JOIN (SELECT MAX(InvoiceDateKey) AS LastDateKey FROM dw.FactSale) AS h
CROSS APPLY (SELECT CASE WHEN f.IsOnTime = 1 THEN 0
                         WHEN f.IsDelivered = 1 AND f.DaysOrderToDelivery <= 7  THEN 1
                         WHEN f.IsDelivered = 1 AND f.DaysOrderToDelivery <= 30 THEN 2
                         WHEN f.IsDelivered = 1 AND f.DaysOrderToDelivery <= 90 THEN 3
                         WHEN f.IsDelivered = 1 THEN 4
                         WHEN f.ExpectedDeliveryDateKey <= h.LastDateKey THEN 5
                         ELSE 6 END AS DelayBandSort) AS s
CROSS APPLY (SELECT CHOOSE(s.DelayBandSort + 1, 'On time', '2 to 7 days', '8 to 30 days', '31 to 90 days', 'Over 90 days',
                           'Not delivered yet', 'Not due yet') AS DelayBand, s.DelayBandSort) AS b;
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
-- CHECK: targets per year (after the next load)
SELECT * FROM rpt.KpiTarget ORDER BY TargetYear, KpiCode;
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
