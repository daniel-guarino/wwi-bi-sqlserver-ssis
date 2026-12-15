/* =====================================================================================
   E. Validation (90_Validate)
   ===================================================================================== */

-- 90.1 compares dw with the source through the linked server WWI_SRC (DEV -> SQLEXPRESS).
-- The SSIS packages do not need it; only this reconciliation does.
IF NOT EXISTS (SELECT 1 FROM sys.servers WHERE name = N'WWI_SRC')
BEGIN
    EXEC sp_addlinkedserver @server = N'WWI_SRC', @srvproduct = N'', @provider = N'MSOLEDBSQL',
                            @datasrc = N'localhost\SQLEXPRESS', @provstr = N'TrustServerCertificate=Yes;';
    EXEC sp_addlinkedsrvlogin @rmtsrvname = N'WWI_SRC', @useself = N'TRUE';
END;
GO

-- 90  Run every check, write one etl.LoadLog row per check (RowsRead = offending rows)
--     and fail the batch when a FAIL check finds rows. WARN checks are only logged.
--     The detail queries are in section 90 of the SQL walkthrough (sql/walkthrough).
CREATE OR ALTER PROCEDURE etl.usp_Validate
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
    IF @LoadBatchID IS NULL THROW 50001, 'No running batch.', 1;
    DECLARE @Up datetime2(7) = (SELECT UpperBoundLocal FROM etl.LoadBatch WHERE LoadBatchID = @LoadBatchID);

    DECLARE @r TABLE (CheckName nvarchar(128), Severity varchar(4), BadRows bigint);

    -- 90.1  Revenue by month: dw = source (FAIL)
    WITH src AS (
        SELECT CONVERT(char(7), i.InvoiceDate, 120) AS YearMonth, SUM(il.ExtendedPrice) AS Total, COUNT(*) AS Lines
        FROM WWI_SRC.WideWorldImporters.Sales.InvoiceLines il
        JOIN WWI_SRC.WideWorldImporters.Sales.Invoices i ON i.InvoiceID = il.InvoiceID
        WHERE il.LastEditedWhen <= @Up
        GROUP BY CONVERT(char(7), i.InvoiceDate, 120)
    ), dwh AS (
        SELECT d.YearMonth, SUM(f.TotalIncludingTax) AS Total, COUNT(*) AS Lines
        FROM dw.FactSale f JOIN dw.DimDate d ON d.DateKey = f.InvoiceDateKey
        GROUP BY d.YearMonth
    )
    INSERT @r SELECT N'90.1 Revenue by month vs source', 'FAIL', COUNT(*)
    FROM src s FULL JOIN dwh w ON w.YearMonth = s.YearMonth
    WHERE COALESCE(s.Total, 0) <> COALESCE(w.Total, 0) OR COALESCE(s.Lines, 0) <> COALESCE(w.Lines, 0);

    -- 90.2  Last stock snapshot = current QuantityOnHand (FAIL)
    INSERT @r SELECT N'90.2 Final stock vs source', 'FAIL', COUNT(*)
    FROM dw.FactStockDaily f
    JOIN dw.DimStockItem si ON si.StockItemKey = f.StockItemKey
    JOIN stage.Warehouse_StockItemHoldings h ON h.StockItemID = si.StockItemID
    WHERE f.DateKey = (SELECT MAX(DateKey) FROM dw.FactStockDaily)
      AND f.QuantityOnHand <> h.QuantityOnHand;

    -- 90.3  Unknown members (WARN)
    INSERT @r SELECT N'90.3 Unknown members (-1) in facts', 'WARN',
        (SELECT COUNT(*) FROM dw.FactSale WHERE CustomerKey = -1 OR StockItemKey = -1 OR SalespersonKey = -1 OR DeliveryCityKey = -1)
      + (SELECT COUNT(*) FROM dw.FactOrderLine WHERE CustomerKey = -1)
      + (SELECT COUNT(*) FROM dw.FactCustomerTransaction WHERE CustomerKey = -1)
      + (SELECT COUNT(*) FROM dw.FactPurchaseLine WHERE SupplierKey = -1)
      + (SELECT COUNT(*) FROM dw.FactStockMovement WHERE StockItemKey = -1);

    -- 90.4  SCD2: no overlapping day ranges, exactly one current version (FAIL)
    INSERT @r SELECT N'90.4 SCD2 overlapping versions', 'FAIL',
        (SELECT COUNT(*) FROM dw.DimCustomer a JOIN dw.DimCustomer b ON b.CustomerID = a.CustomerID AND b.CustomerKey > a.CustomerKey
          AND a.RowStartDate <= a.RowEndDate AND b.RowStartDate <= b.RowEndDate AND a.RowStartDate <= b.RowEndDate AND b.RowStartDate <= a.RowEndDate)
      + (SELECT COUNT(*) FROM dw.DimStockItem a JOIN dw.DimStockItem b ON b.StockItemID = a.StockItemID AND b.StockItemKey > a.StockItemKey
          AND a.RowStartDate <= a.RowEndDate AND b.RowStartDate <= b.RowEndDate AND a.RowStartDate <= b.RowEndDate AND b.RowStartDate <= a.RowEndDate)
      + (SELECT COUNT(*) FROM dw.DimSupplier a JOIN dw.DimSupplier b ON b.SupplierID = a.SupplierID AND b.SupplierKey > a.SupplierKey
          AND a.RowStartDate <= a.RowEndDate AND b.RowStartDate <= b.RowEndDate AND a.RowStartDate <= b.RowEndDate AND b.RowStartDate <= a.RowEndDate);
    INSERT @r SELECT N'90.4 SCD2 not exactly one current version', 'FAIL',
        (SELECT COUNT(*) FROM (SELECT CustomerID FROM dw.DimCustomer GROUP BY CustomerID HAVING SUM(CAST(IsCurrent AS int)) <> 1) x)
      + (SELECT COUNT(*) FROM (SELECT StockItemID FROM dw.DimStockItem GROUP BY StockItemID HAVING SUM(CAST(IsCurrent AS int)) <> 1) x)
      + (SELECT COUNT(*) FROM (SELECT SupplierID FROM dw.DimSupplier GROUP BY SupplierID HAVING SUM(CAST(IsCurrent AS int)) <> 1) x);

    -- 90.5  Grain uniqueness (FAIL)
    INSERT @r SELECT N'90.5 Duplicate grain keys', 'FAIL',
        (SELECT COUNT(*) FROM (SELECT InvoiceLineID FROM dw.FactSale GROUP BY InvoiceLineID HAVING COUNT(*) > 1) x)
      + (SELECT COUNT(*) FROM (SELECT OrderLineID FROM dw.FactOrderLine GROUP BY OrderLineID HAVING COUNT(*) > 1) x)
      + (SELECT COUNT(*) FROM (SELECT OrderID FROM dw.FactOrderFulfilment GROUP BY OrderID HAVING COUNT(*) > 1) x);

    -- 90.6 / 90.7  Open points of the design (WARN)
    INSERT @r SELECT N'90.6 Lines where Total incl. tax <> excl. tax + tax', 'WARN', COUNT(*)
    FROM dw.FactSale WHERE ABS(TotalIncludingTax - (TotalExcludingTax + TaxAmount)) > 0.01;
    INSERT @r SELECT N'90.7 Orders with more than one invoice', 'WARN', COUNT(*)
    FROM (SELECT OrderID FROM dw.FactSale WHERE IsCreditNote = 0 AND OrderID IS NOT NULL
          GROUP BY OrderID HAVING COUNT(DISTINCT InvoiceID) > 1) x;

    -- 90.8  Backorder flags agree with BackorderOrderID (FAIL)
    INSERT @r SELECT N'90.8 Backorder flags', 'FAIL', COUNT(*)
    FROM dw.FactOrderLine AS f
    LEFT JOIN (SELECT DISTINCT BackorderOrderID FROM dw.FactOrderLine WHERE BackorderOrderID IS NOT NULL) AS b
           ON b.BackorderOrderID = f.OrderID
    WHERE f.IsBackorder  <> IIF(b.BackorderOrderID IS NOT NULL, 1, 0)
       OR f.HasBackorder <> IIF(f.BackorderOrderID IS NOT NULL, 1, 0);

    -- 90.9  Every year after the first has its 6 KPI targets, none of them empty (WARN)
    INSERT @r SELECT N'90.9 Years with missing KPI targets', 'WARN', COUNT(*)
    FROM (SELECT DISTINCT InvoiceDateKey / 10000 AS Yr FROM dw.FactSale) AS y
    WHERE y.Yr > (SELECT MIN(InvoiceDateKey) / 10000 FROM dw.FactSale)
      AND (SELECT COUNT(t.TargetValue) FROM dw.KpiTarget AS t WHERE t.TargetYear = y.Yr) < 6;

    INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsRead, Status, EndedAt)
    SELECT @LoadBatchID, N'90_Validate', CheckName, BadRows,
           CASE WHEN BadRows = 0 THEN 'Passed' WHEN Severity = 'FAIL' THEN 'Failed' ELSE 'Warning' END, SYSDATETIME()
    FROM @r;

    SELECT * FROM @r;   -- visible when run by hand

    IF EXISTS (SELECT 1 FROM @r WHERE Severity = 'FAIL' AND BadRows > 0)
        THROW 50090, 'Validation failed: see etl.LoadLog rows of 90_Validate with Status = ''Failed''.', 1;
END;
GO

