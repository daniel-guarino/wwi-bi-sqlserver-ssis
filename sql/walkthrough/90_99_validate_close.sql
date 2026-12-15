/* =====================================================================================
   90  [TARGET]  Validation                                  SSIS: 90_Validate
   -------------------------------------------------------------------------------------
   Every query returns the PROBLEM rows: an empty result means the check passed.
   In SSIS each check becomes an Execute SQL Task that fails the batch when a row comes back
   (except the "warn" checks). Checks 90.1 and 90.2 read the source through the linked
   server WWI_SRC (section 12.0); in SSIS they would compare two result sets instead.
   ===================================================================================== */
USE WWI_BI;
GO

-- 90.1  Revenue reconciliation (FAIL): dw totals by month = source totals by month.
WITH src AS (
    SELECT CONVERT(char(7), i.InvoiceDate, 120) AS YearMonth, SUM(il.ExtendedPrice) AS Total, COUNT(*) AS Lines
    FROM WWI_SRC.WideWorldImporters.Sales.InvoiceLines il
    JOIN WWI_SRC.WideWorldImporters.Sales.Invoices i ON i.InvoiceID = il.InvoiceID
    WHERE il.LastEditedWhen <= (SELECT UpperBoundLocal FROM etl.LoadBatch WHERE Status = 'Running')
    GROUP BY CONVERT(char(7), i.InvoiceDate, 120)
), dwh AS (
    SELECT d.YearMonth, SUM(f.TotalIncludingTax) AS Total, COUNT(*) AS Lines
    FROM dw.FactSale f JOIN dw.DimDate d ON d.DateKey = f.InvoiceDateKey
    GROUP BY d.YearMonth
)
SELECT COALESCE(s.YearMonth, w.YearMonth) AS YearMonth, s.Total AS SourceTotal, w.Total AS DwTotal, s.Lines AS SourceLines, w.Lines AS DwLines
FROM src s FULL JOIN dwh w ON w.YearMonth = s.YearMonth
WHERE COALESCE(s.Total, 0) <> COALESCE(w.Total, 0) OR COALESCE(s.Lines, 0) <> COALESCE(w.Lines, 0)
ORDER BY 1;

-- 90.2  Stock reconciliation (FAIL): last snapshot day = current QuantityOnHand.
SELECT si.StockItemID, f.QuantityOnHand AS DwLastDay, h.QuantityOnHand AS SourceNow
FROM dw.FactStockDaily f
JOIN dw.DimStockItem si ON si.StockItemKey = f.StockItemKey
JOIN stage.Warehouse_StockItemHoldings h ON h.StockItemID = si.StockItemID
WHERE f.DateKey = (SELECT MAX(DateKey) FROM dw.FactStockDaily)
  AND f.QuantityOnHand <> h.QuantityOnHand;

-- 90.3  Unknown members (WARN): how many fact rows point to -1, per fact and role.
SELECT 'FactSale' AS Fact, 'Customer' AS Role, COUNT(*) AS UnknownRows FROM dw.FactSale WHERE CustomerKey = -1 UNION ALL
SELECT 'FactSale', 'StockItem',      COUNT(*) FROM dw.FactSale WHERE StockItemKey = -1 UNION ALL
SELECT 'FactSale', 'Salesperson',    COUNT(*) FROM dw.FactSale WHERE SalespersonKey = -1 UNION ALL
SELECT 'FactSale', 'DeliveryCity',   COUNT(*) FROM dw.FactSale WHERE DeliveryCityKey = -1 UNION ALL
SELECT 'FactOrderLine', 'Customer',  COUNT(*) FROM dw.FactOrderLine WHERE CustomerKey = -1 UNION ALL
SELECT 'FactOrderLine', 'Picker',    COUNT(*) FROM dw.FactOrderLine WHERE PickerKey = -1 UNION ALL   -- expected for unpicked orders
SELECT 'FactCustomerTransaction', 'Customer', COUNT(*) FROM dw.FactCustomerTransaction WHERE CustomerKey = -1 UNION ALL
SELECT 'FactPurchaseLine', 'Supplier', COUNT(*) FROM dw.FactPurchaseLine WHERE SupplierKey = -1 UNION ALL
SELECT 'FactStockMovement', 'StockItem', COUNT(*) FROM dw.FactStockMovement WHERE StockItemKey = -1;

-- 90.4  SCD2 integrity (FAIL): no overlapping day ranges for the same business key...
SELECT 'DimCustomer' AS Dim, a.CustomerID AS BusinessKey, a.CustomerKey, b.CustomerKey AS OverlapsWith
FROM dw.DimCustomer a JOIN dw.DimCustomer b
  ON b.CustomerID = a.CustomerID AND b.CustomerKey > a.CustomerKey
 AND a.RowStartDate <= a.RowEndDate AND b.RowStartDate <= b.RowEndDate          -- ignore never-matched versions
 AND a.RowStartDate <= b.RowEndDate AND b.RowStartDate <= a.RowEndDate
UNION ALL
SELECT 'DimStockItem', a.StockItemID, a.StockItemKey, b.StockItemKey
FROM dw.DimStockItem a JOIN dw.DimStockItem b
  ON b.StockItemID = a.StockItemID AND b.StockItemKey > a.StockItemKey
 AND a.RowStartDate <= a.RowEndDate AND b.RowStartDate <= b.RowEndDate
 AND a.RowStartDate <= b.RowEndDate AND b.RowStartDate <= a.RowEndDate
UNION ALL
SELECT 'DimSupplier', a.SupplierID, a.SupplierKey, b.SupplierKey
FROM dw.DimSupplier a JOIN dw.DimSupplier b
  ON b.SupplierID = a.SupplierID AND b.SupplierKey > a.SupplierKey
 AND a.RowStartDate <= a.RowEndDate AND b.RowStartDate <= b.RowEndDate
 AND a.RowStartDate <= b.RowEndDate AND b.RowStartDate <= a.RowEndDate;

-- ...and exactly one current version per business key.
SELECT 'DimCustomer' AS Dim, CustomerID AS BusinessKey, SUM(CAST(IsCurrent AS int)) AS CurrentRows FROM dw.DimCustomer GROUP BY CustomerID HAVING SUM(CAST(IsCurrent AS int)) <> 1 UNION ALL
SELECT 'DimStockItem', StockItemID, SUM(CAST(IsCurrent AS int)) FROM dw.DimStockItem GROUP BY StockItemID HAVING SUM(CAST(IsCurrent AS int)) <> 1 UNION ALL
SELECT 'DimSupplier',  SupplierID,  SUM(CAST(IsCurrent AS int)) FROM dw.DimSupplier  GROUP BY SupplierID  HAVING SUM(CAST(IsCurrent AS int)) <> 1;

-- 90.5  Grain uniqueness (FAIL). The UNIQUE constraints already enforce it for transaction
--       facts and the primary keys for snapshots; this query shows it explicitly.
SELECT 'FactSale' AS Fact, InvoiceLineID AS GrainKey, COUNT(*) AS Rows FROM dw.FactSale GROUP BY InvoiceLineID HAVING COUNT(*) > 1 UNION ALL
SELECT 'FactOrderLine', OrderLineID, COUNT(*) FROM dw.FactOrderLine GROUP BY OrderLineID HAVING COUNT(*) > 1 UNION ALL
SELECT 'FactOrderFulfilment', OrderID, COUNT(*) FROM dw.FactOrderFulfilment GROUP BY OrderID HAVING COUNT(*) > 1;

-- 90.6  Open point: does ExtendedPrice include tax? (DECIDES the TotalExcludingTax formula)
--       Lines where TotalIncludingTax <> Quantity x UnitPrice + TaxAmount (tolerance 1 cent).
SELECT COUNT(*) AS LinesThatBreakTheAssumption,
       (SELECT COUNT(*) FROM dw.FactSale) AS AllLines
FROM dw.FactSale
WHERE ABS(TotalIncludingTax - (TotalExcludingTax + TaxAmount)) > 0.01;

-- 90.7  Open point: one non-credit invoice per order? (assumed by FactOrderFulfilment)
SELECT OrderID, COUNT(DISTINCT InvoiceID) AS Invoices
FROM dw.FactSale
WHERE IsCreditNote = 0 AND OrderID IS NOT NULL
GROUP BY OrderID HAVING COUNT(DISTINCT InvoiceID) > 1;

-- 90.8  Backorder flags agree with BackorderOrderID (FAIL).
SELECT f.OrderLineID, f.OrderID, f.BackorderOrderID, f.IsBackorder, f.HasBackorder
FROM dw.FactOrderLine AS f
LEFT JOIN (SELECT DISTINCT BackorderOrderID FROM dw.FactOrderLine WHERE BackorderOrderID IS NOT NULL) AS b
       ON b.BackorderOrderID = f.OrderID
WHERE f.IsBackorder  <> IIF(b.BackorderOrderID IS NOT NULL, 1, 0)
   OR f.HasBackorder <> IIF(f.BackorderOrderID IS NOT NULL, 1, 0);

-- 90.9  Years after the first without their 6 KPI targets (WARN). Targets are loaded by
--       etl.usp_LoadKpiTarget (package 40_Semantic_Prep, table from sql/10_semantic_layer.sql).
SELECT y.Yr
FROM (SELECT DISTINCT InvoiceDateKey / 10000 AS Yr FROM dw.FactSale) AS y
WHERE y.Yr > (SELECT MIN(InvoiceDateKey) / 10000 FROM dw.FactSale)
  AND (SELECT COUNT(t.TargetValue) FROM dw.KpiTarget AS t WHERE t.TargetYear = y.Yr) < 6;
GO


/* =====================================================================================
   99  [TARGET]  Close the batch and move the watermarks     SSIS: etl.EndBatch + etl.SetWatermark
   -------------------------------------------------------------------------------------
   Run ONLY when every previous section succeeded and section 90 returned no FAIL rows.
   If something failed: do NOT run this section. Mark the batch as Failed instead
   (statement at the end), fix the problem and start a new batch: the watermarks did not
   move, so the next batch extracts the same delta again.
   ===================================================================================== */
USE WWI_BI;
GO
DECLARE @LoadBatchID int, @UpperBound datetime2(7), @UpperBoundUtc datetime2(7);
SELECT @LoadBatchID = LoadBatchID, @UpperBound = UpperBoundLocal, @UpperBoundUtc = UpperBoundUtc
FROM etl.LoadBatch WHERE Status = 'Running';
IF @LoadBatchID IS NULL THROW 50001, 'No running batch.', 1;

BEGIN TRANSACTION;
    -- LastEditedWhen tables: the local-time upper bound of this batch
    UPDATE etl.Watermark SET LastValueDateTime = @UpperBound, UpdatedAt = SYSDATETIME()
    WHERE WatermarkColumn = N'LastEditedWhen';

    -- _Archive tables: the UTC upper bound of this batch
    UPDATE etl.Watermark SET LastValueDateTime = @UpperBoundUtc, UpdatedAt = SYSDATETIME()
    WHERE WatermarkColumn = N'ValidTo';

    -- Vehicle readings: the highest ID now in stage
    UPDATE etl.Watermark
    SET LastValueBigint = (SELECT MAX(VehicleTemperatureID) FROM stage.Warehouse_VehicleTemperatures), UpdatedAt = SYSDATETIME()
    WHERE SourceTable = N'Warehouse.VehicleTemperatures';

    UPDATE etl.LoadBatch SET Status = 'Succeeded', EndedAt = SYSDATETIME() WHERE LoadBatchID = @LoadBatchID;
COMMIT;
GO

-- CHECK: the batch history and the new watermarks
SELECT TOP (5) * FROM etl.LoadBatch ORDER BY LoadBatchID DESC;
SELECT * FROM etl.Watermark ORDER BY SourceTable;
GO

-- If the batch failed, run this instead of the block above:
-- UPDATE etl.LoadBatch SET Status = 'Failed', EndedAt = SYSDATETIME() WHERE Status = 'Running';
