/* =====================================================================================
   30  [TARGET]  Transaction facts                           SSIS: 30_Fact_Transaction
   -------------------------------------------------------------------------------------
   Same pattern for every fact:
     1. Build the incoming rows from stage into a #temp table, resolving every surrogate key:
          - SCD2 dimension: version valid on the fact date
                LEFT JOIN dw.DimCustomer c ON c.CustomerID = <id> AND <date> BETWEEN c.RowStartDate AND c.RowEndDate
          - SCD1 dimension: plain join on the business key
          - no match -> -1 (Unknown), via COALESCE(key, -1)
          - date -> int key yyyymmdd; a missing date -> 19000101 (unknown) or 99991231 (not yet)
     2. Look at the #temp table (CHECK queries) before writing anything to dw.
     3. Upsert into dw on the grain key (MERGE), or insert-only for immutable facts.
   Stage holds only the delta of this batch (plus complete header/line pairs).
   ===================================================================================== */
USE WWI_BI;
GO

/* ---------- 30.1  dw.FactSale   GRAIN: one invoice line ---------------------------- */
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run section 10 first.', 1;

DROP TABLE IF EXISTS #Sale;

SELECT il.InvoiceLineID, il.InvoiceID, i.OrderID,
       CONVERT(int, CONVERT(char(8), i.InvoiceDate, 112)) AS InvoiceDateKey,
       COALESCE(cu.CustomerKey, -1)        AS CustomerKey,
       COALESCE(bt.CustomerKey, -1)        AS BillToCustomerKey,
       COALESCE(si.StockItemKey, -1)       AS StockItemKey,
       COALESCE(sp.EmployeeKey, -1)        AS SalespersonKey,
       COALESCE(ci.CityKey, -1)            AS DeliveryCityKey,     -- customer's delivery city in the version valid that day
       COALESCE(dm.DeliveryMethodKey, -1)  AS DeliveryMethodKey,
       COALESCE(pt.PackageTypeKey, -1)     AS PackageTypeKey,
       -1                                  AS SpecialDealKey,      -- resolved in the next step
       i.IsCreditNote,
       il.Quantity, il.UnitPrice, il.TaxRate,
       CAST(il.Quantity * COALESCE(il.UnitPrice, 0) AS decimal(18,2)) AS TotalExcludingTax,   -- assumption, checked in section 90
       il.TaxAmount,
       il.ExtendedPrice                    AS TotalIncludingTax,
       il.LineProfit                       AS Profit,
       -- helper columns for the promotion match (not stored in dw)
       i.InvoiceDate, i.CustomerID, il.StockItemID
INTO #Sale
FROM stage.Sales_InvoiceLines il
JOIN stage.Sales_Invoices i              ON i.InvoiceID = il.InvoiceID
LEFT JOIN dw.DimCustomer cu              ON cu.CustomerID = i.CustomerID       AND i.InvoiceDate BETWEEN cu.RowStartDate AND cu.RowEndDate
LEFT JOIN dw.DimCustomer bt              ON bt.CustomerID = i.BillToCustomerID AND i.InvoiceDate BETWEEN bt.RowStartDate AND bt.RowEndDate
LEFT JOIN dw.DimStockItem si             ON si.StockItemID = il.StockItemID    AND i.InvoiceDate BETWEEN si.RowStartDate AND si.RowEndDate
LEFT JOIN dw.DimEmployee sp              ON sp.PersonID = i.SalespersonPersonID
LEFT JOIN dw.DimCity ci                  ON ci.CityID = cu.DeliveryCityID
LEFT JOIN dw.DimDeliveryMethod dm        ON dm.DeliveryMethodID = i.DeliveryMethodID
LEFT JOIN dw.DimPackageType pt           ON pt.PackageTypeID = il.PackageTypeID;

-- Promotion match: a deal applies when the invoice date is inside the deal period and every
-- filter the deal sets (item, customer, buying group, customer category, stock group)
-- matches the sale. A filter left NULL in the deal matches anything.
-- If several deals match, the lowest SpecialDealID wins (deterministic).
-- Customer category / buying group come from the CURRENT customer row in stage.
UPDATE s
SET SpecialDealKey = d.SpecialDealKey
FROM #Sale s
LEFT JOIN stage.Sales_Customers cu ON cu.CustomerID = s.CustomerID
CROSS APPLY (
    SELECT TOP (1) sd.SpecialDealKey
    FROM dw.DimSpecialDeal sd
    WHERE sd.SpecialDealKey <> -1
      AND s.InvoiceDate BETWEEN sd.StartDate AND sd.EndDate
      AND (sd.StockItemID        IS NULL OR sd.StockItemID        = s.StockItemID)
      AND (sd.CustomerID         IS NULL OR sd.CustomerID         = s.CustomerID)
      AND (sd.BuyingGroupID      IS NULL OR sd.BuyingGroupID      = cu.BuyingGroupID)
      AND (sd.CustomerCategoryID IS NULL OR sd.CustomerCategoryID = cu.CustomerCategoryID)
      AND (sd.StockGroupID       IS NULL OR EXISTS (SELECT 1 FROM stage.Warehouse_StockItemStockGroups g
                                                    WHERE g.StockItemID = s.StockItemID AND g.StockGroupID = sd.StockGroupID))
    ORDER BY sd.SpecialDealID
) AS d;

-- CHECK before writing: rows, unknown keys, deal matches
SELECT COUNT(*) AS IncomingRows,
       SUM(IIF(CustomerKey = -1, 1, 0))   AS UnknownCustomer,
       SUM(IIF(StockItemKey = -1, 1, 0))  AS UnknownStockItem,
       SUM(IIF(SalespersonKey = -1, 1, 0)) AS UnknownSalesperson,
       SUM(IIF(SpecialDealKey <> -1, 1, 0)) AS LinesOnPromotion
FROM #Sale;

MERGE dw.FactSale AS t
USING #Sale AS s ON t.InvoiceLineID = s.InvoiceLineID
WHEN MATCHED THEN UPDATE SET
     InvoiceDateKey = s.InvoiceDateKey, CustomerKey = s.CustomerKey, BillToCustomerKey = s.BillToCustomerKey,
     StockItemKey = s.StockItemKey, SalespersonKey = s.SalespersonKey, DeliveryCityKey = s.DeliveryCityKey,
     DeliveryMethodKey = s.DeliveryMethodKey, PackageTypeKey = s.PackageTypeKey, SpecialDealKey = s.SpecialDealKey,
     InvoiceID = s.InvoiceID, OrderID = s.OrderID, IsCreditNote = s.IsCreditNote, Quantity = s.Quantity,
     UnitPrice = s.UnitPrice, TaxRate = s.TaxRate, TotalExcludingTax = s.TotalExcludingTax, TaxAmount = s.TaxAmount,
     TotalIncludingTax = s.TotalIncludingTax, Profit = s.Profit, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT
    (InvoiceDateKey, CustomerKey, BillToCustomerKey, StockItemKey, SalespersonKey, DeliveryCityKey, DeliveryMethodKey,
     PackageTypeKey, SpecialDealKey, InvoiceID, InvoiceLineID, OrderID, IsCreditNote, Quantity, UnitPrice, TaxRate,
     TotalExcludingTax, TaxAmount, TotalIncludingTax, Profit, LoadBatchID)
VALUES
    (s.InvoiceDateKey, s.CustomerKey, s.BillToCustomerKey, s.StockItemKey, s.SalespersonKey, s.DeliveryCityKey, s.DeliveryMethodKey,
     s.PackageTypeKey, s.SpecialDealKey, s.InvoiceID, s.InvoiceLineID, s.OrderID, s.IsCreditNote, s.Quantity, s.UnitPrice, s.TaxRate,
     s.TotalExcludingTax, s.TaxAmount, s.TotalIncludingTax, s.Profit, @LoadBatchID);

INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsRead, Status, EndedAt)
VALUES (@LoadBatchID, N'30_Fact_Transaction', N'dw.FactSale', (SELECT COUNT(*) FROM #Sale), 'Succeeded', SYSDATETIME());
GO

-- CHECK: sales by year
SELECT d.[Year], COUNT(*) AS InvoiceLines, SUM(f.Quantity) AS Units,
       SUM(f.TotalExcludingTax) AS RevenueExTax, SUM(f.Profit) AS Profit
FROM dw.FactSale f JOIN dw.DimDate d ON d.DateKey = f.InvoiceDateKey
GROUP BY d.[Year] ORDER BY d.[Year];
GO


/* ---------- 30.2  dw.FactOrderLine   GRAIN: one order line ------------------------- */
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DROP TABLE IF EXISTS #OrderLine;

SELECT ol.OrderLineID, ol.OrderID, o.BackorderOrderID,
       CONVERT(int, CONVERT(char(8), o.OrderDate, 112))            AS OrderDateKey,
       CONVERT(int, CONVERT(char(8), o.ExpectedDeliveryDate, 112)) AS ExpectedDeliveryDateKey,
       COALESCE(CONVERT(int, CONVERT(char(8), CAST(ol.PickingCompletedWhen AS date), 112)), 99991231) AS PickingCompletedDateKey,
       COALESCE(cu.CustomerKey, -1)    AS CustomerKey,
       COALESCE(si.StockItemKey, -1)   AS StockItemKey,
       COALESCE(sp.EmployeeKey, -1)    AS SalespersonKey,
       COALESCE(pk.EmployeeKey, -1)    AS PickerKey,
       COALESCE(pt.PackageTypeKey, -1) AS PackageTypeKey,
       0 AS IsBackorder,               -- both backorder flags are set by the last UPDATE of this section
       ol.Quantity                     AS OrderedQuantity,
       ol.PickedQuantity,
       ol.Quantity - ol.PickedQuantity AS UnfilledQuantity,
       ol.UnitPrice, ol.TaxRate,
       CAST(ol.Quantity * ol.UnitPrice AS decimal(18,2)) AS OrderValueExcludingTax
INTO #OrderLine
FROM stage.Sales_OrderLines ol
JOIN stage.Sales_Orders o         ON o.OrderID = ol.OrderID
LEFT JOIN dw.DimCustomer cu       ON cu.CustomerID = o.CustomerID   AND o.OrderDate BETWEEN cu.RowStartDate AND cu.RowEndDate
LEFT JOIN dw.DimStockItem si      ON si.StockItemID = ol.StockItemID AND o.OrderDate BETWEEN si.RowStartDate AND si.RowEndDate
LEFT JOIN dw.DimEmployee sp       ON sp.PersonID = o.SalespersonPersonID
LEFT JOIN dw.DimEmployee pk       ON pk.PersonID = o.PickedByPersonID
LEFT JOIN dw.DimPackageType pt    ON pt.PackageTypeID = ol.PackageTypeID;

SELECT COUNT(*) AS IncomingRows, SUM(UnfilledQuantity) AS UnitsNotPicked FROM #OrderLine;

MERGE dw.FactOrderLine AS t
USING #OrderLine AS s ON t.OrderLineID = s.OrderLineID
WHEN MATCHED THEN UPDATE SET
     OrderDateKey = s.OrderDateKey, ExpectedDeliveryDateKey = s.ExpectedDeliveryDateKey,
     PickingCompletedDateKey = s.PickingCompletedDateKey, CustomerKey = s.CustomerKey, StockItemKey = s.StockItemKey,
     SalespersonKey = s.SalespersonKey, PickerKey = s.PickerKey, PackageTypeKey = s.PackageTypeKey, OrderID = s.OrderID,
     BackorderOrderID = s.BackorderOrderID, IsBackorder = s.IsBackorder, OrderedQuantity = s.OrderedQuantity,
     PickedQuantity = s.PickedQuantity, UnfilledQuantity = s.UnfilledQuantity, UnitPrice = s.UnitPrice, TaxRate = s.TaxRate,
     OrderValueExcludingTax = s.OrderValueExcludingTax, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT
    (OrderDateKey, ExpectedDeliveryDateKey, PickingCompletedDateKey, CustomerKey, StockItemKey, SalespersonKey, PickerKey,
     PackageTypeKey, OrderID, OrderLineID, BackorderOrderID, IsBackorder, HasBackorder, OrderedQuantity, PickedQuantity,
     UnfilledQuantity, UnitPrice, TaxRate, OrderValueExcludingTax, LoadBatchID)
VALUES
    (s.OrderDateKey, s.ExpectedDeliveryDateKey, s.PickingCompletedDateKey, s.CustomerKey, s.StockItemKey, s.SalespersonKey, s.PickerKey,
     s.PackageTypeKey, s.OrderID, s.OrderLineID, s.BackorderOrderID, s.IsBackorder, 0, s.OrderedQuantity, s.PickedQuantity,
     s.UnfilledQuantity, s.UnitPrice, s.TaxRate, s.OrderValueExcludingTax, @LoadBatchID);

-- Backorder flags (question 6), recomputed over the whole fact, changing only rows that differ.
-- In the source, BackorderOrderID sits on the ORIGINAL order and holds the number of the NEW
-- order created for the missing items (the opposite of Microsoft's column description):
--   HasBackorder = this order generated a backorder  (its BackorderOrderID is filled)
--   IsBackorder  = this order IS a backorder         (another order points to it)
UPDATE f
SET IsBackorder = x.NewIsBackorder, HasBackorder = x.NewHasBackorder, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
FROM dw.FactOrderLine AS f
LEFT JOIN (SELECT DISTINCT BackorderOrderID FROM dw.FactOrderLine WHERE BackorderOrderID IS NOT NULL) AS b
       ON b.BackorderOrderID = f.OrderID
CROSS APPLY (SELECT IIF(b.BackorderOrderID IS NOT NULL, 1, 0) AS NewIsBackorder,
                    IIF(f.BackorderOrderID IS NOT NULL, 1, 0) AS NewHasBackorder) AS x
WHERE f.IsBackorder <> x.NewIsBackorder OR f.HasBackorder <> x.NewHasBackorder
OPTION (MAXDOP 1);   -- a serial plan needs a much smaller memory grant (this step once waited ~100 s for one)
GO

-- CHECK: fill rate and backorder rate by year
SELECT d.[Year],
       COUNT(DISTINCT f.OrderID) AS Orders,
       CAST(1.0 * SUM(f.PickedQuantity) / NULLIF(SUM(f.OrderedQuantity), 0) AS decimal(6,4)) AS FillRate,
       CAST(1.0 * COUNT(DISTINCT IIF(f.IsBackorder = 0 AND f.HasBackorder = 1, f.OrderID, NULL))
            / COUNT(DISTINCT IIF(f.IsBackorder = 0, f.OrderID, NULL)) AS decimal(6,4)) AS BackorderRate
FROM dw.FactOrderLine f JOIN dw.DimDate d ON d.DateKey = f.OrderDateKey
GROUP BY d.[Year] ORDER BY d.[Year];
GO


/* ---------- 30.3  dw.FactCustomerTransaction   GRAIN: one customer transaction ------ */
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DROP TABLE IF EXISTS #CustTx;

SELECT ct.CustomerTransactionID, ct.InvoiceID,
       CONVERT(int, CONVERT(char(8), ct.TransactionDate, 112)) AS TransactionDateKey,
       COALESCE(CONVERT(int, CONVERT(char(8), ct.FinalizationDate, 112)), 99991231) AS FinalizationDateKey,
       COALESCE(cu.CustomerKey, -1)        AS CustomerKey,
       COALESCE(tt.TransactionTypeKey, -1) AS TransactionTypeKey,
       COALESCE(pm.PaymentMethodKey, -1)   AS PaymentMethodKey,
       ct.AmountExcludingTax, ct.TaxAmount, ct.TransactionAmount, ct.OutstandingBalance, ct.IsFinalized,
       DATEDIFF(day, ct.TransactionDate, ct.FinalizationDate) AS DaysToFinalize,   -- NULL while open
       COALESCE(cu.PaymentDays, 0)         AS PaymentDaysAgreed
INTO #CustTx
FROM stage.Sales_CustomerTransactions ct
LEFT JOIN dw.DimCustomer cu        ON cu.CustomerID = ct.CustomerID AND ct.TransactionDate BETWEEN cu.RowStartDate AND cu.RowEndDate
LEFT JOIN dw.DimTransactionType tt ON tt.TransactionTypeID = ct.TransactionTypeID
LEFT JOIN dw.DimPaymentMethod pm   ON pm.PaymentMethodID = ct.PaymentMethodID;

SELECT COUNT(*) AS IncomingRows, SUM(IIF(IsFinalized = 0, 1, 0)) AS StillOpen FROM #CustTx;

MERGE dw.FactCustomerTransaction AS t
USING #CustTx AS s ON t.CustomerTransactionID = s.CustomerTransactionID
WHEN MATCHED THEN UPDATE SET
     TransactionDateKey = s.TransactionDateKey, FinalizationDateKey = s.FinalizationDateKey, CustomerKey = s.CustomerKey,
     TransactionTypeKey = s.TransactionTypeKey, PaymentMethodKey = s.PaymentMethodKey, InvoiceID = s.InvoiceID,
     AmountExcludingTax = s.AmountExcludingTax, TaxAmount = s.TaxAmount, TransactionAmount = s.TransactionAmount,
     OutstandingBalance = s.OutstandingBalance, IsFinalized = s.IsFinalized, DaysToFinalize = s.DaysToFinalize,
     PaymentDaysAgreed = s.PaymentDaysAgreed, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT
    (TransactionDateKey, FinalizationDateKey, CustomerKey, TransactionTypeKey, PaymentMethodKey, CustomerTransactionID, InvoiceID,
     AmountExcludingTax, TaxAmount, TransactionAmount, OutstandingBalance, IsFinalized, DaysToFinalize, PaymentDaysAgreed, LoadBatchID)
VALUES
    (s.TransactionDateKey, s.FinalizationDateKey, s.CustomerKey, s.TransactionTypeKey, s.PaymentMethodKey, s.CustomerTransactionID, s.InvoiceID,
     s.AmountExcludingTax, s.TaxAmount, s.TransactionAmount, s.OutstandingBalance, s.IsFinalized, s.DaysToFinalize, s.PaymentDaysAgreed, @LoadBatchID);
GO

-- CHECK: transactions by type, average days to settle vs agreed terms (question 10)
SELECT tt.TransactionTypeName, COUNT(*) AS Transactions, SUM(f.TransactionAmount) AS Amount,
       AVG(CAST(f.DaysToFinalize AS decimal(9,2))) AS AvgDaysToFinalize, AVG(CAST(f.PaymentDaysAgreed AS decimal(9,2))) AS AvgAgreedDays
FROM dw.FactCustomerTransaction f JOIN dw.DimTransactionType tt ON tt.TransactionTypeKey = f.TransactionTypeKey
GROUP BY tt.TransactionTypeName;
GO


/* ---------- 30.4  dw.FactPurchaseLine   GRAIN: one purchase order line -------------- */
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DROP TABLE IF EXISTS #Purchase;

SELECT pol.PurchaseOrderLineID, pol.PurchaseOrderID,
       CONVERT(int, CONVERT(char(8), po.OrderDate, 112))            AS OrderDateKey,
       CONVERT(int, CONVERT(char(8), po.ExpectedDeliveryDate, 112)) AS ExpectedDeliveryDateKey,
       COALESCE(CONVERT(int, CONVERT(char(8), pol.LastReceiptDate, 112)), 99991231) AS LastReceiptDateKey,
       COALESCE(su.SupplierKey, -1)       AS SupplierKey,
       COALESCE(si.StockItemKey, -1)      AS StockItemKey,
       COALESCE(pt.PackageTypeKey, -1)    AS PackageTypeKey,
       COALESCE(dm.DeliveryMethodKey, -1) AS DeliveryMethodKey,
       pol.OrderedOuters, pol.ReceivedOuters,
       pol.OrderedOuters - pol.ReceivedOuters AS OutstandingOuters,
       pol.ExpectedUnitPricePerOuter,
       CAST(pol.ExpectedUnitPricePerOuter / NULLIF(si.QuantityPerOuter, 0) AS decimal(18,4)) AS ExpectedUnitCost,
       CAST(pol.OrderedOuters * pol.ExpectedUnitPricePerOuter AS decimal(18,2))             AS ExpectedLineCost,
       DATEDIFF(day, po.OrderDate, pol.LastReceiptDate)            AS LeadTimeDays,   -- NULL until something is received
       DATEDIFF(day, po.ExpectedDeliveryDate, pol.LastReceiptDate) AS DelayDays,
       IIF(pol.LastReceiptDate > po.ExpectedDeliveryDate, 1, 0)   AS IsLate,
       pol.IsOrderLineFinalized                                    AS IsFinalized
INTO #Purchase
FROM stage.Purchasing_PurchaseOrderLines pol
JOIN stage.Purchasing_PurchaseOrders po ON po.PurchaseOrderID = pol.PurchaseOrderID
LEFT JOIN dw.DimSupplier su       ON su.SupplierID = po.SupplierID   AND po.OrderDate BETWEEN su.RowStartDate AND su.RowEndDate
LEFT JOIN dw.DimStockItem si      ON si.StockItemID = pol.StockItemID AND po.OrderDate BETWEEN si.RowStartDate AND si.RowEndDate
LEFT JOIN dw.DimPackageType pt    ON pt.PackageTypeID = pol.PackageTypeID
LEFT JOIN dw.DimDeliveryMethod dm ON dm.DeliveryMethodID = po.DeliveryMethodID;

SELECT COUNT(*) AS IncomingRows, SUM(IsLate) AS LateLines, SUM(OutstandingOuters) AS OutersStillExpected FROM #Purchase;

MERGE dw.FactPurchaseLine AS t
USING #Purchase AS s ON t.PurchaseOrderLineID = s.PurchaseOrderLineID
WHEN MATCHED THEN UPDATE SET
     OrderDateKey = s.OrderDateKey, ExpectedDeliveryDateKey = s.ExpectedDeliveryDateKey, LastReceiptDateKey = s.LastReceiptDateKey,
     SupplierKey = s.SupplierKey, StockItemKey = s.StockItemKey, PackageTypeKey = s.PackageTypeKey, DeliveryMethodKey = s.DeliveryMethodKey,
     PurchaseOrderID = s.PurchaseOrderID, OrderedOuters = s.OrderedOuters, ReceivedOuters = s.ReceivedOuters,
     OutstandingOuters = s.OutstandingOuters, ExpectedUnitPricePerOuter = s.ExpectedUnitPricePerOuter,
     ExpectedUnitCost = s.ExpectedUnitCost, ExpectedLineCost = s.ExpectedLineCost, LeadTimeDays = s.LeadTimeDays,
     DelayDays = s.DelayDays, IsLate = s.IsLate, IsFinalized = s.IsFinalized, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT
    (OrderDateKey, ExpectedDeliveryDateKey, LastReceiptDateKey, SupplierKey, StockItemKey, PackageTypeKey, DeliveryMethodKey,
     PurchaseOrderID, PurchaseOrderLineID, OrderedOuters, ReceivedOuters, OutstandingOuters, ExpectedUnitPricePerOuter,
     ExpectedUnitCost, ExpectedLineCost, LeadTimeDays, DelayDays, IsLate, IsFinalized, LoadBatchID)
VALUES
    (s.OrderDateKey, s.ExpectedDeliveryDateKey, s.LastReceiptDateKey, s.SupplierKey, s.StockItemKey, s.PackageTypeKey, s.DeliveryMethodKey,
     s.PurchaseOrderID, s.PurchaseOrderLineID, s.OrderedOuters, s.ReceivedOuters, s.OutstandingOuters, s.ExpectedUnitPricePerOuter,
     s.ExpectedUnitCost, s.ExpectedLineCost, s.LeadTimeDays, s.DelayDays, s.IsLate, s.IsFinalized, @LoadBatchID);
GO

-- CHECK: supplier lead time and late deliveries (question 14)
SELECT su.SupplierName, COUNT(*) AS Lines, AVG(CAST(f.LeadTimeDays AS decimal(9,2))) AS AvgLeadTimeDays,
       CAST(1.0 * SUM(CAST(f.IsLate AS int)) / COUNT(*) AS decimal(6,4)) AS LateShare
FROM dw.FactPurchaseLine f JOIN dw.DimSupplier su ON su.SupplierKey = f.SupplierKey
GROUP BY su.SupplierName ORDER BY Lines DESC;
GO


/* ---------- 30.5  dw.FactSupplierTransaction   GRAIN: one supplier transaction ------ */
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DROP TABLE IF EXISTS #SupTx;

SELECT st.SupplierTransactionID, st.PurchaseOrderID, st.SupplierInvoiceNumber,
       CONVERT(int, CONVERT(char(8), st.TransactionDate, 112)) AS TransactionDateKey,
       COALESCE(CONVERT(int, CONVERT(char(8), st.FinalizationDate, 112)), 99991231) AS FinalizationDateKey,
       COALESCE(su.SupplierKey, -1)        AS SupplierKey,
       COALESCE(tt.TransactionTypeKey, -1) AS TransactionTypeKey,
       COALESCE(pm.PaymentMethodKey, -1)   AS PaymentMethodKey,
       st.AmountExcludingTax, st.TaxAmount, st.TransactionAmount, st.OutstandingBalance, st.IsFinalized
INTO #SupTx
FROM stage.Purchasing_SupplierTransactions st
LEFT JOIN dw.DimSupplier su        ON su.SupplierID = st.SupplierID AND st.TransactionDate BETWEEN su.RowStartDate AND su.RowEndDate
LEFT JOIN dw.DimTransactionType tt ON tt.TransactionTypeID = st.TransactionTypeID
LEFT JOIN dw.DimPaymentMethod pm   ON pm.PaymentMethodID = st.PaymentMethodID;

SELECT COUNT(*) AS IncomingRows FROM #SupTx;

MERGE dw.FactSupplierTransaction AS t
USING #SupTx AS s ON t.SupplierTransactionID = s.SupplierTransactionID
WHEN MATCHED THEN UPDATE SET
     TransactionDateKey = s.TransactionDateKey, FinalizationDateKey = s.FinalizationDateKey, SupplierKey = s.SupplierKey,
     TransactionTypeKey = s.TransactionTypeKey, PaymentMethodKey = s.PaymentMethodKey, PurchaseOrderID = s.PurchaseOrderID,
     SupplierInvoiceNumber = s.SupplierInvoiceNumber, AmountExcludingTax = s.AmountExcludingTax, TaxAmount = s.TaxAmount,
     TransactionAmount = s.TransactionAmount, OutstandingBalance = s.OutstandingBalance, IsFinalized = s.IsFinalized,
     LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT
    (TransactionDateKey, FinalizationDateKey, SupplierKey, TransactionTypeKey, PaymentMethodKey, SupplierTransactionID,
     PurchaseOrderID, SupplierInvoiceNumber, AmountExcludingTax, TaxAmount, TransactionAmount, OutstandingBalance, IsFinalized, LoadBatchID)
VALUES
    (s.TransactionDateKey, s.FinalizationDateKey, s.SupplierKey, s.TransactionTypeKey, s.PaymentMethodKey, s.SupplierTransactionID,
     s.PurchaseOrderID, s.SupplierInvoiceNumber, s.AmountExcludingTax, s.TaxAmount, s.TransactionAmount, s.OutstandingBalance, s.IsFinalized, @LoadBatchID);
GO

-- CHECK: spend per supplier (question 13). Supplier invoices are the positive amounts.
SELECT su.SupplierName, SUM(IIF(f.AmountExcludingTax > 0, f.AmountExcludingTax, 0)) AS InvoicedExTax
FROM dw.FactSupplierTransaction f JOIN dw.DimSupplier su ON su.SupplierKey = f.SupplierKey
GROUP BY su.SupplierName ORDER BY InvoicedExTax DESC;
GO


/* ---------- 30.6  dw.FactStockMovement   GRAIN: one stock movement (insert only) ---- */
-- Movements never change after they happen, so only new StockItemTransactionIDs are inserted.
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');

INSERT dw.FactStockMovement (DateKey, StockItemKey, TransactionTypeKey, CustomerKey, SupplierKey, StockItemTransactionID,
                             InvoiceID, PurchaseOrderID, Quantity, QuantityIn, QuantityOut, LoadBatchID)
SELECT CONVERT(int, CONVERT(char(8), CAST(m.TransactionOccurredWhen AS date), 112)),
       COALESCE(si.StockItemKey, -1),
       COALESCE(tt.TransactionTypeKey, -1),
       COALESCE(cu.CustomerKey, -1),               -- receipts have no customer
       COALESCE(su.SupplierKey, -1),               -- issues have no supplier
       m.StockItemTransactionID, m.InvoiceID, m.PurchaseOrderID,
       m.Quantity,
       IIF(m.Quantity > 0, m.Quantity, 0),
       IIF(m.Quantity < 0, -m.Quantity, 0),
       @LoadBatchID
FROM stage.Warehouse_StockItemTransactions m
LEFT JOIN dw.DimStockItem si       ON si.StockItemID = m.StockItemID AND CAST(m.TransactionOccurredWhen AS date) BETWEEN si.RowStartDate AND si.RowEndDate
LEFT JOIN dw.DimTransactionType tt ON tt.TransactionTypeID = m.TransactionTypeID
LEFT JOIN dw.DimCustomer cu        ON cu.CustomerID = m.CustomerID   AND CAST(m.TransactionOccurredWhen AS date) BETWEEN cu.RowStartDate AND cu.RowEndDate
LEFT JOIN dw.DimSupplier su        ON su.SupplierID = m.SupplierID   AND CAST(m.TransactionOccurredWhen AS date) BETWEEN su.RowStartDate AND su.RowEndDate
WHERE NOT EXISTS (SELECT 1 FROM dw.FactStockMovement f WHERE f.StockItemTransactionID = m.StockItemTransactionID);

INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt)
VALUES (@LoadBatchID, N'30_Fact_Transaction', N'dw.FactStockMovement', @@ROWCOUNT, 'Succeeded', SYSDATETIME());
GO

-- CHECK: units in and out by movement type (question 18)
SELECT tt.TransactionTypeName, COUNT(*) AS Movements, SUM(f.QuantityIn) AS UnitsIn, SUM(f.QuantityOut) AS UnitsOut
FROM dw.FactStockMovement f JOIN dw.DimTransactionType tt ON tt.TransactionTypeKey = f.TransactionTypeKey
GROUP BY tt.TransactionTypeName;
GO


/* =====================================================================================
   31  [TARGET]  Accumulating snapshot                       SSIS: 31_Fact_Accumulating
   -------------------------------------------------------------------------------------
   dw.FactOrderFulfilment   GRAIN: one order, from order to delivery.
   The row is created when the order first appears and UPDATED as milestones happen.
   Three steps:
     31.1  orders in stage    -> insert new orders / refresh order-side columns
     31.2  invoices in stage  -> fill invoice and delivery milestones of their order
     31.3  recompute lags and flags (cheap: one row per order)
   Assumption to verify (open point): one non-credit invoice per order.
   ===================================================================================== */
USE WWI_BI;
GO
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run section 10 first.', 1;

-- 31.1  Order side. Lines of every changed order are in stage (pair extraction), so the
--       line counts below are complete for those orders.
WITH lines AS (
    SELECT OrderID, COUNT(*) AS OrderLineCount, SUM(Quantity) AS OrderedQuantity, SUM(PickedQuantity) AS PickedQuantity
    FROM stage.Sales_OrderLines GROUP BY OrderID
), s AS (
    SELECT o.OrderID,
           CONVERT(int, CONVERT(char(8), o.OrderDate, 112))            AS OrderDateKey,
           CONVERT(int, CONVERT(char(8), o.ExpectedDeliveryDate, 112)) AS ExpectedDeliveryDateKey,
           COALESCE(CONVERT(int, CONVERT(char(8), CAST(o.PickingCompletedWhen AS date), 112)), 99991231) AS PickingCompletedDateKey,
           COALESCE(cu.CustomerKey, -1) AS CustomerKey,
           COALESCE(sp.EmployeeKey, -1) AS SalespersonKey,
           COALESCE(ci.CityKey, -1)     AS DeliveryCityKey,
           COALESCE(l.OrderLineCount, 0) AS OrderLineCount,
           COALESCE(l.OrderedQuantity, 0) AS OrderedQuantity,
           COALESCE(l.PickedQuantity, 0) AS PickedQuantity
    FROM stage.Sales_Orders o
    LEFT JOIN lines l           ON l.OrderID = o.OrderID
    LEFT JOIN dw.DimCustomer cu ON cu.CustomerID = o.CustomerID AND o.OrderDate BETWEEN cu.RowStartDate AND cu.RowEndDate
    LEFT JOIN dw.DimEmployee sp ON sp.PersonID = o.SalespersonPersonID
    LEFT JOIN dw.DimCity ci     ON ci.CityID = cu.DeliveryCityID
)
MERGE dw.FactOrderFulfilment AS t
USING s ON t.OrderID = s.OrderID
WHEN MATCHED THEN UPDATE SET
     OrderDateKey = s.OrderDateKey, ExpectedDeliveryDateKey = s.ExpectedDeliveryDateKey,
     PickingCompletedDateKey = s.PickingCompletedDateKey, CustomerKey = s.CustomerKey, SalespersonKey = s.SalespersonKey,
     DeliveryCityKey = s.DeliveryCityKey, OrderLineCount = s.OrderLineCount, OrderedQuantity = s.OrderedQuantity,
     PickedQuantity = s.PickedQuantity, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
WHEN NOT MATCHED BY TARGET THEN INSERT
    (OrderDateKey, PickingCompletedDateKey, InvoiceDateKey, ExpectedDeliveryDateKey, ConfirmedDeliveryDateKey, CustomerKey,
     SalespersonKey, DeliveryMethodKey, DeliveryCityKey, OrderID, InvoiceID, OrderLineCount, OrderedQuantity, PickedQuantity,
     IsDelivered, IsOnTime, LoadBatchID)
VALUES
    (s.OrderDateKey, s.PickingCompletedDateKey, 99991231, s.ExpectedDeliveryDateKey, 99991231, s.CustomerKey,
     s.SalespersonKey, -1, s.DeliveryCityKey, s.OrderID, NULL, s.OrderLineCount, s.OrderedQuantity, s.PickedQuantity,
     0, 0, @LoadBatchID);

-- 31.2  Invoice side: the first non-credit invoice of each order fills the invoice and
--       delivery milestones. ConfirmedDeliveryTime is NULL until the delivery is confirmed.
WITH inv AS (
    SELECT i.OrderID, i.InvoiceID, i.InvoiceDate, i.ConfirmedDeliveryTime, i.DeliveryMethodID,
           ROW_NUMBER() OVER (PARTITION BY i.OrderID ORDER BY i.InvoiceID) AS rn
    FROM stage.Sales_Invoices i
    WHERE i.OrderID IS NOT NULL AND i.IsCreditNote = 0
)
UPDATE f
SET InvoiceID                = inv.InvoiceID,
    InvoiceDateKey           = CONVERT(int, CONVERT(char(8), inv.InvoiceDate, 112)),
    ConfirmedDeliveryDateKey = COALESCE(CONVERT(int, CONVERT(char(8), CAST(inv.ConfirmedDeliveryTime AS date), 112)), 99991231),
    DeliveryMethodKey        = COALESCE(dm.DeliveryMethodKey, -1),
    LoadBatchID              = @LoadBatchID,
    LoadedAt                 = SYSDATETIME()
FROM dw.FactOrderFulfilment f
JOIN inv ON inv.OrderID = f.OrderID AND inv.rn = 1
LEFT JOIN dw.DimDeliveryMethod dm ON dm.DeliveryMethodID = inv.DeliveryMethodID;

-- 31.3  Lags and flags. Dates come back from the date keys through DimDate.
--       A lag stays NULL until both of its milestones exist (key 99991231 = not yet).
UPDATE f
SET DaysOrderToPicking    = IIF(f.PickingCompletedDateKey  < 99991231, DATEDIFF(day, od.[Date], pd.[Date]), NULL),
    DaysPickingToInvoice  = IIF(f.PickingCompletedDateKey  < 99991231 AND f.InvoiceDateKey < 99991231, DATEDIFF(day, pd.[Date], idt.[Date]), NULL),
    DaysInvoiceToDelivery = IIF(f.InvoiceDateKey < 99991231 AND f.ConfirmedDeliveryDateKey < 99991231, DATEDIFF(day, idt.[Date], cd.[Date]), NULL),
    DaysOrderToDelivery   = IIF(f.ConfirmedDeliveryDateKey < 99991231, DATEDIFF(day, od.[Date], cd.[Date]), NULL),
    IsDelivered           = IIF(f.ConfirmedDeliveryDateKey < 99991231, 1, 0),
    IsOnTime              = IIF(f.ConfirmedDeliveryDateKey < 99991231 AND f.ConfirmedDeliveryDateKey <= f.ExpectedDeliveryDateKey, 1, 0)
FROM dw.FactOrderFulfilment f
JOIN dw.DimDate od  ON od.DateKey  = f.OrderDateKey
JOIN dw.DimDate pd  ON pd.DateKey  = f.PickingCompletedDateKey
JOIN dw.DimDate idt ON idt.DateKey = f.InvoiceDateKey
JOIN dw.DimDate cd  ON cd.DateKey  = f.ConfirmedDeliveryDateKey;
GO

-- CHECK: order cycle and on-time share by year (questions 8 and 9)
SELECT d.[Year], COUNT(*) AS Orders, SUM(CAST(f.IsDelivered AS int)) AS Delivered,
       AVG(CAST(f.DaysOrderToDelivery AS decimal(9,2))) AS AvgDaysOrderToDelivery,
       CAST(1.0 * SUM(CAST(f.IsOnTime AS int)) / NULLIF(SUM(CAST(f.IsDelivered AS int)), 0) AS decimal(6,4)) AS OnTimeShare
FROM dw.FactOrderFulfilment f JOIN dw.DimDate d ON d.DateKey = f.OrderDateKey
GROUP BY d.[Year] ORDER BY d.[Year];
GO


/* =====================================================================================
   32  [TARGET]  Periodic snapshots                          SSIS: 32_Fact_Snapshot
   -------------------------------------------------------------------------------------
   Snapshots are REBUILT for a window of days: delete the window, insert it again.
     Full load        : window = SnapshotStartDate (2000-01-01) .. data horizon
     Incremental load : window = earliest date touched by this batch's delta .. data horizon
   Data horizon = the last day with source activity. In a live system it would be the batch
   date; here the source data stops in 2016-10, and running snapshots up to 2026 would add
   ten years of identical rows.
   ===================================================================================== */
USE WWI_BI;
GO

/* ---------- 32.1  dw.FactCustomerBalanceDaily   GRAIN: one customer x day ---------- */
-- Definition: at the end of each day, a customer's open items are the transactions dated on
-- or before that day and not yet finalized that day (FinalizationDate after the day, or NULL).
--   OutstandingBalance = sum of their TransactionAmount (invoices +, payments/credits -)
--   Balance<a>To<b>    = the same, split by age in days (day - TransactionDate)
-- Each transaction is expanded to the days it stayed open (a range join with DimDate),
-- which keeps the work proportional to open items instead of customers x days x transactions.
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DECLARE @LoadMode varchar(11) = (SELECT LoadMode FROM etl.LoadBatch WHERE LoadBatchID = @LoadBatchID);
DECLARE @ToDate date = (SELECT CONVERT(date, CONVERT(char(8), MAX(TransactionDateKey))) FROM dw.FactCustomerTransaction);
DECLARE @FromDate date =
    CASE WHEN @LoadMode = 'Full'
         THEN (SELECT CAST(ParameterValue AS date) FROM etl.Parameter WHERE ParameterName = N'SnapshotStartDate')
         ELSE (SELECT MIN(d) FROM (SELECT MIN(TransactionDate) FROM stage.Sales_CustomerTransactions
                                   UNION ALL
                                   SELECT MIN(FinalizationDate) FROM stage.Sales_CustomerTransactions) AS x (d)) END;
SELECT @FromDate AS WindowFrom, @ToDate AS WindowTo;   -- CHECK the window before rebuilding

IF @FromDate IS NOT NULL AND @ToDate IS NOT NULL AND @FromDate <= @ToDate
BEGIN
    DROP TABLE IF EXISTS #OpenItemDays, #CustBal;

    -- every (customer, day) on which a transaction was open, with its age that day
    SELECT dc.CustomerID, d.[Date], f.TransactionAmount, DATEDIFF(day, td.[Date], d.[Date]) AS AgeDays
    INTO #OpenItemDays
    FROM dw.FactCustomerTransaction f
    JOIN dw.DimCustomer dc ON dc.CustomerKey = f.CustomerKey
    JOIN dw.DimDate td     ON td.DateKey     = f.TransactionDateKey
    JOIN dw.DimDate fd     ON fd.DateKey     = f.FinalizationDateKey      -- 9999-12-31 when still open
    JOIN dw.DimDate d      ON d.[Date] >= td.[Date]
                          AND d.[Date] <  fd.[Date]                        -- finalized that day -> no longer open
                          AND d.[Date] BETWEEN @FromDate AND @ToDate
    WHERE dc.CustomerID <> -1;

    -- one row per customer and day from the day the account opened (zero balance included)
    SELECT CONVERT(int, CONVERT(char(8), d.[Date], 112)) AS DateKey,
           COALESCE(ver.CustomerKey, -1) AS CustomerKey,
           COALESCE(SUM(o.TransactionAmount), 0)                                            AS OutstandingBalance,
           COALESCE(SUM(IIF(o.AgeDays <= 30,              o.TransactionAmount, 0)), 0)     AS Balance0To30,
           COALESCE(SUM(IIF(o.AgeDays BETWEEN 31 AND 60,  o.TransactionAmount, 0)), 0)     AS Balance31To60,
           COALESCE(SUM(IIF(o.AgeDays BETWEEN 61 AND 90,  o.TransactionAmount, 0)), 0)     AS Balance61To90,
           COALESCE(SUM(IIF(o.AgeDays > 90,               o.TransactionAmount, 0)), 0)     AS BalanceOver90,
           MAX(ver.CreditLimit) AS CreditLimit
    INTO #CustBal
    FROM (SELECT CustomerID, AccountOpenedDate FROM dw.DimCustomer WHERE IsCurrent = 1 AND CustomerKey <> -1) c
    JOIN dw.DimDate d             ON d.[Date] BETWEEN IIF(c.AccountOpenedDate > @FromDate, c.AccountOpenedDate, @FromDate) AND @ToDate
    LEFT JOIN dw.DimCustomer ver  ON ver.CustomerID = c.CustomerID AND d.[Date] BETWEEN ver.RowStartDate AND ver.RowEndDate
    LEFT JOIN #OpenItemDays o     ON o.CustomerID = c.CustomerID AND o.[Date] = d.[Date]
    GROUP BY d.[Date], ver.CustomerKey;

    BEGIN TRANSACTION;   -- delete + insert together, so readers never see a half-rebuilt window
        DELETE FROM dw.FactCustomerBalanceDaily
        WHERE DateKey BETWEEN CONVERT(int, CONVERT(char(8), @FromDate, 112)) AND CONVERT(int, CONVERT(char(8), @ToDate, 112));

        INSERT dw.FactCustomerBalanceDaily (DateKey, CustomerKey, OutstandingBalance, Balance0To30, Balance31To60, Balance61To90,
                                            BalanceOver90, CreditLimit, IsOverCreditLimit, LoadBatchID)
        SELECT DateKey, CustomerKey, OutstandingBalance, Balance0To30, Balance31To60, Balance61To90, BalanceOver90, CreditLimit,
               IIF(CreditLimit IS NOT NULL AND OutstandingBalance > CreditLimit, 1, 0),   -- NULL limit = unlimited
               @LoadBatchID
        FROM #CustBal;
    COMMIT;
END;
GO

-- CHECK: month-end receivables and customers over their limit (questions 11 and 12)
SELECT d.YearMonth, SUM(f.OutstandingBalance) AS Receivables, SUM(f.BalanceOver90) AS Over90Days,
       SUM(CAST(f.IsOverCreditLimit AS int)) AS CustomersOverLimit
FROM dw.FactCustomerBalanceDaily f JOIN dw.DimDate d ON d.DateKey = f.DateKey
WHERE d.IsMonthEnd = 1
GROUP BY d.YearMonth ORDER BY d.YearMonth;
GO


/* ---------- 32.2  dw.FactStockDaily   GRAIN: one stock item x day ------------------- */
-- The source keeps only TODAY's stock (StockItemHoldings.QuantityOnHand). History is
-- rebuilt from the movements:
--   opening stock (before the first movement) = current QuantityOnHand - SUM(all movements)
--   stock at the end of day D                 = opening + running SUM(movements up to D)
-- The running sum always starts at the first day, even when only a window is rewritten.
-- ReorderLevel, TargetStockLevel and LastCostPrice exist only as CURRENT values.
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DECLARE @LoadMode varchar(11) = (SELECT LoadMode FROM etl.LoadBatch WHERE LoadBatchID = @LoadBatchID);
DECLARE @Start date = (SELECT CAST(ParameterValue AS date) FROM etl.Parameter WHERE ParameterName = N'SnapshotStartDate');
DECLARE @ToDate date = (SELECT CONVERT(date, CONVERT(char(8), MAX(DateKey))) FROM dw.FactStockMovement);
DECLARE @FromDate date =
    CASE WHEN @LoadMode = 'Full' THEN @Start
         ELSE (SELECT MIN(d) FROM (SELECT MIN(CAST(TransactionOccurredWhen AS date)) FROM stage.Warehouse_StockItemTransactions
                                   UNION ALL
                                   SELECT MIN(InvoiceDate) FROM stage.Sales_Invoices) AS x (d)) END;
SELECT @FromDate AS WindowFrom, @ToDate AS WindowTo;   -- CHECK the window before rebuilding

IF @FromDate IS NOT NULL AND @ToDate IS NOT NULL AND @FromDate <= @ToDate
BEGIN
    DROP TABLE IF EXISTS #Move, #Sold, #StockDaily;

    -- net movement per item and day
    SELECT si.StockItemID, f.DateKey, SUM(f.Quantity) AS NetQty, SUM(f.QuantityIn) AS QtyIn, SUM(f.QuantityOut) AS QtyOut
    INTO #Move
    FROM dw.FactStockMovement f JOIN dw.DimStockItem si ON si.StockItemKey = f.StockItemKey
    GROUP BY si.StockItemID, f.DateKey;

    -- invoiced units per item and day (credit notes excluded)
    SELECT si.StockItemID, f.InvoiceDateKey AS DateKey, SUM(f.Quantity) AS UnitsSold
    INTO #Sold
    FROM dw.FactSale f JOIN dw.DimStockItem si ON si.StockItemKey = f.StockItemKey
    WHERE f.IsCreditNote = 0
    GROUP BY si.StockItemID, f.InvoiceDateKey;

    WITH items AS (
        SELECT h.StockItemID, h.QuantityOnHand, h.ReorderLevel, h.TargetStockLevel, h.LastCostPrice,
               h.QuantityOnHand - COALESCE((SELECT SUM(m.NetQty) FROM #Move m WHERE m.StockItemID = h.StockItemID), 0) AS OpeningQty
        FROM stage.Warehouse_StockItemHoldings h
    ), grid AS (                                   -- every item x every day from the very first day
        SELECT i.StockItemID, d.DateKey, d.[Date], i.OpeningQty, i.ReorderLevel, i.TargetStockLevel, i.LastCostPrice
        FROM items i CROSS JOIN dw.DimDate d
        WHERE d.[Date] BETWEEN @Start AND @ToDate
    ), calc AS (
        SELECT g.StockItemID, g.DateKey, g.[Date],
               g.OpeningQty + SUM(COALESCE(m.NetQty, 0)) OVER (PARTITION BY g.StockItemID ORDER BY g.DateKey
                                                              ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS QuantityOnHand,
               COALESCE(m.QtyIn, 0) AS UnitsIn, COALESCE(m.QtyOut, 0) AS UnitsOut, COALESCE(s.UnitsSold, 0) AS UnitsSold,
               g.ReorderLevel, g.TargetStockLevel, g.LastCostPrice
        FROM grid g
        LEFT JOIN #Move m ON m.StockItemID = g.StockItemID AND m.DateKey = g.DateKey
        LEFT JOIN #Sold s ON s.StockItemID = g.StockItemID AND s.DateKey = g.DateKey
    )
    SELECT c.DateKey, COALESCE(si.StockItemKey, -1) AS StockItemKey, c.QuantityOnHand, c.UnitsIn, c.UnitsOut, c.UnitsSold,
           c.ReorderLevel, c.TargetStockLevel,
           IIF(c.QuantityOnHand < c.ReorderLevel, 1, 0) AS IsBelowReorderLevel,
           CAST(c.QuantityOnHand * c.LastCostPrice AS decimal(18,2)) AS StockValueAtLastCost
    INTO #StockDaily
    FROM calc c
    LEFT JOIN dw.DimStockItem si ON si.StockItemID = c.StockItemID AND c.[Date] BETWEEN si.RowStartDate AND si.RowEndDate
    WHERE c.[Date] BETWEEN @FromDate AND @ToDate;   -- only the window is written

    BEGIN TRANSACTION;
        DELETE FROM dw.FactStockDaily
        WHERE DateKey BETWEEN CONVERT(int, CONVERT(char(8), @FromDate, 112)) AND CONVERT(int, CONVERT(char(8), @ToDate, 112));

        INSERT dw.FactStockDaily (DateKey, StockItemKey, QuantityOnHand, UnitsIn, UnitsOut, UnitsSold, ReorderLevel,
                                  TargetStockLevel, IsBelowReorderLevel, StockValueAtLastCost, LoadBatchID)
        SELECT DateKey, StockItemKey, QuantityOnHand, UnitsIn, UnitsOut, UnitsSold, ReorderLevel,
               TargetStockLevel, IsBelowReorderLevel, StockValueAtLastCost, @LoadBatchID
        FROM #StockDaily;
    COMMIT;
END;
GO

-- CHECK: items below reorder level and negative stock (negative = opening-stock assumption is wrong)
SELECT TOP (12) d.YearMonth, SUM(CAST(f.IsBelowReorderLevel AS int)) AS ItemsBelowReorder,
       SUM(IIF(f.QuantityOnHand < 0, 1, 0)) AS NegativeStockRows
FROM dw.FactStockDaily f JOIN dw.DimDate d ON d.DateKey = f.DateKey
WHERE d.IsMonthEnd = 1
GROUP BY d.YearMonth ORDER BY d.YearMonth DESC;
GO


/* ---------- 32.3  dw.FactTemperatureHourly   GRAIN: one sensor x hour -------------- */
-- The sensor stage tables are append-only. Only the (sensor, hour) pairs that received
-- readings in THIS batch are recomputed, from ALL readings of those hours (old and new).
DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
DROP TABLE IF EXISTS #Hours, #TempHourly;

-- 1. the (sensor, hour) pairs touched by this batch.
--    DATEADD(hour, DATEDIFF(hour, 0, t), 0) truncates a timestamp to the start of its hour.
SELECT DISTINCT SensorCode, HourStart
INTO #Hours
FROM (SELECT N'ColdRoom-' + CAST(ColdRoomSensorNumber AS nvarchar(10)) AS SensorCode,
             DATEADD(hour, DATEDIFF(hour, 0, RecordedWhen), 0) AS HourStart
      FROM stage.Warehouse_ColdRoomTemperatures_Archive WHERE StageLoadBatchID = @LoadBatchID
      UNION ALL
      SELECT VehicleRegistration + N'-' + CAST(ChillerSensorNumber AS nvarchar(10)),
             DATEADD(hour, DATEDIFF(hour, 0, RecordedWhen), 0)
      FROM stage.Warehouse_VehicleTemperatures WHERE StageLoadBatchID = @LoadBatchID) AS x;
SELECT COUNT(*) AS SensorHoursToRebuild FROM #Hours;   -- CHECK

-- 2. aggregate every reading of those hours (all batches), classified with the sensor thresholds:
--      Warning    : inside [Min, Max] but above the warning level   (e.g. 4.5 < t <= 5.0)
--      OutOfRange : below Min or above Max                          (e.g. t < 0.0 or t > 5.0)
--      Critical   : above the critical level (subset of OutOfRange) (e.g. t > 8.0)
WITH r AS (
    SELECT N'ColdRoom-' + CAST(ColdRoomSensorNumber AS nvarchar(10)) AS SensorCode,
           DATEADD(hour, DATEDIFF(hour, 0, RecordedWhen), 0) AS HourStart, Temperature
    FROM stage.Warehouse_ColdRoomTemperatures_Archive
    UNION ALL
    SELECT VehicleRegistration + N'-' + CAST(ChillerSensorNumber AS nvarchar(10)),
           DATEADD(hour, DATEDIFF(hour, 0, RecordedWhen), 0), Temperature
    FROM stage.Warehouse_VehicleTemperatures
)
SELECT CONVERT(int, CONVERT(char(8), r.HourStart, 112)) AS DateKey,
       CAST(DATEPART(hour, r.HourStart) AS tinyint)     AS TimeKey,
       COALESCE(s.SensorKey, -1)                        AS SensorKey,
       COUNT(*)                                         AS ReadingCount,
       SUM(IIF(r.Temperature > s.WarningTemperature AND r.Temperature <= s.MaxAllowedTemperature, 1, 0)) AS WarningCount,
       SUM(IIF(r.Temperature < s.MinAllowedTemperature OR r.Temperature > s.MaxAllowedTemperature, 1, 0)) AS OutOfRangeCount,
       SUM(IIF(r.Temperature > s.CriticalTemperature, 1, 0))                                           AS CriticalCount,
       MIN(r.Temperature) AS MinTemperature, MAX(r.Temperature) AS MaxTemperature, SUM(r.Temperature) AS SumTemperature
INTO #TempHourly
FROM r
JOIN #Hours h            ON h.SensorCode = r.SensorCode AND h.HourStart = r.HourStart
LEFT JOIN dw.DimSensor s ON s.SensorCode = r.SensorCode
GROUP BY r.HourStart, s.SensorKey;

-- 3. replace those hours in the fact
BEGIN TRANSACTION;
    DELETE f
    FROM dw.FactTemperatureHourly f
    JOIN #TempHourly t ON t.DateKey = f.DateKey AND t.TimeKey = f.TimeKey AND t.SensorKey = f.SensorKey;

    INSERT dw.FactTemperatureHourly (DateKey, TimeKey, SensorKey, ReadingCount, WarningCount, OutOfRangeCount, CriticalCount,
                                     MinTemperature, MaxTemperature, SumTemperature, LoadBatchID)
    SELECT DateKey, TimeKey, SensorKey, ReadingCount, WarningCount, OutOfRangeCount, CriticalCount,
           MinTemperature, MaxTemperature, SumTemperature, @LoadBatchID
    FROM #TempHourly;
COMMIT;
GO

-- CHECK: question 19 per sensor. With the synthetic data (uniform 3-5 deg C) expect about
-- 25% warning, 0% out of range and 0% critical.
SELECT s.SensorCode, SUM(f.ReadingCount) AS Readings,
       CAST(1.0 * SUM(f.WarningCount)    / NULLIF(SUM(f.ReadingCount), 0) AS decimal(6,4)) AS WarningShare,
       CAST(1.0 * SUM(f.OutOfRangeCount) / NULLIF(SUM(f.ReadingCount), 0) AS decimal(6,4)) AS OutOfRangeShare,
       CAST(1.0 * SUM(f.CriticalCount)   / NULLIF(SUM(f.ReadingCount), 0) AS decimal(6,4)) AS CriticalShare,
       CAST(SUM(f.SumTemperature) / NULLIF(SUM(f.ReadingCount), 0) AS decimal(10,2)) AS AvgTemperature
FROM dw.FactTemperatureHourly f JOIN dw.DimSensor s ON s.SensorKey = f.SensorKey
GROUP BY s.SensorCode ORDER BY s.SensorCode;
GO
