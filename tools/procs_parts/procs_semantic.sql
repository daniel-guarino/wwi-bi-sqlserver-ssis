/* =====================================================================================
   D2. Semantic preparation (40_Semantic_Prep)
   ===================================================================================== */

-- 40  dw.KpiTarget   GRAIN: one KPI x year.
--     Target = actual of the previous year x growth factor. Only revenue grows (parameter
--     KpiRevenueGrowthPct); the percentages keep the level of the previous year.
--     The first year with data has no target. Rows with IsManual = 1 are never changed.
--     These definitions must match the DAX measures of the report:
--       REVENUE          sum of TotalExcludingTax, by invoice year
--       MARGIN_PCT       Profit / Revenue, by invoice year
--       FIRST_PICK_FILL  units picked on the order date / units ordered, by order year
--       FINAL_FILL       units picked / units ordered, by order year
--       BACKORDER_RATE   customer orders that generated a backorder / customer orders
--                        (orders that ARE backorders are left out of both sides)
--       ON_TIME          on-time orders / orders due by the last day with data, by order year
CREATE OR ALTER PROCEDURE etl.usp_LoadKpiTarget
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
    DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
    IF @LoadBatchID IS NULL THROW 50001, 'No running batch.', 1;
    DECLARE @Growth decimal(9,4) =
        1 + COALESCE((SELECT CAST(ParameterValue AS decimal(9,4)) FROM etl.Parameter WHERE ParameterName = N'KpiRevenueGrowthPct'), 0) / 100;
    DECLARE @LastDateKey int = (SELECT MAX(InvoiceDateKey) FROM dw.FactSale);
    DECLARE @Rows int;

    DROP TABLE IF EXISTS #Actual;

    WITH sales AS (
        SELECT f.InvoiceDateKey / 10000 AS Yr, SUM(f.TotalExcludingTax) AS Revenue, SUM(f.Profit) AS Profit
        FROM dw.FactSale AS f
        GROUP BY f.InvoiceDateKey / 10000
    ), lines AS (
        SELECT f.OrderDateKey / 10000 AS Yr,
               SUM(CAST(f.OrderedQuantity AS bigint)) AS Ordered,
               SUM(CAST(f.PickedQuantity AS bigint))  AS Picked,
               SUM(CAST(CASE WHEN f.PickingCompletedDateKey = f.OrderDateKey THEN f.PickedQuantity ELSE 0 END AS bigint)) AS FirstPicked,
               COUNT(DISTINCT CASE WHEN f.IsBackorder = 0 THEN f.OrderID END) AS CustomerOrders,
               COUNT(DISTINCT CASE WHEN f.IsBackorder = 0 AND f.HasBackorder = 1 THEN f.OrderID END) AS SplitOrders
        FROM dw.FactOrderLine AS f
        GROUP BY f.OrderDateKey / 10000
    ), deliveries AS (
        SELECT f.OrderDateKey / 10000 AS Yr, COUNT(*) AS DueOrders, SUM(CAST(f.IsOnTime AS int)) AS OnTimeOrders
        FROM dw.FactOrderFulfilment AS f
        WHERE f.ExpectedDeliveryDateKey <= @LastDateKey
        GROUP BY f.OrderDateKey / 10000
    )
    SELECT s.Yr, k.KpiCode, k.KpiName, k.Unit, k.LowerIsBetter, k.GrowthFactor, k.ActualValue
    INTO #Actual
    FROM sales AS s
    LEFT JOIN lines AS l      ON l.Yr = s.Yr
    LEFT JOIN deliveries AS d ON d.Yr = s.Yr
    CROSS APPLY (VALUES
        ('REVENUE',         N'Revenue (excl. tax)',    'USD',     0, @Growth, CAST(s.Revenue AS decimal(18,6))),
        ('MARGIN_PCT',      N'Gross margin %',         'Percent', 0, 1.0, CAST(s.Profit / NULLIF(s.Revenue, 0) AS decimal(18,6))),
        ('FIRST_PICK_FILL', N'First-pick fill rate %', 'Percent', 0, 1.0, CAST(1.0 * l.FirstPicked / NULLIF(l.Ordered, 0) AS decimal(18,6))),
        ('FINAL_FILL',      N'Final fill rate %',      'Percent', 0, 1.0, CAST(1.0 * l.Picked / NULLIF(l.Ordered, 0) AS decimal(18,6))),
        ('BACKORDER_RATE',  N'Backorder rate %',       'Percent', 1, 1.0, CAST(1.0 * l.SplitOrders / NULLIF(l.CustomerOrders, 0) AS decimal(18,6))),
        ('ON_TIME',         N'On-time delivery %',     'Percent', 0, 1.0, CAST(1.0 * d.OnTimeOrders / NULLIF(d.DueOrders, 0) AS decimal(18,6)))
    ) AS k (KpiCode, KpiName, Unit, LowerIsBetter, GrowthFactor, ActualValue);

    BEGIN TRANSACTION;
        DELETE FROM dw.KpiTarget WHERE IsManual = 0;

        INSERT dw.KpiTarget (TargetYear, KpiCode, KpiName, Unit, LowerIsBetter, BaseValue, GrowthFactor, TargetValue, IsManual, LoadBatchID)
        SELECT a.Yr + 1, a.KpiCode, a.KpiName, a.Unit, a.LowerIsBetter, a.ActualValue, a.GrowthFactor,
               CAST(a.ActualValue * a.GrowthFactor AS decimal(18,6)), 0, @LoadBatchID
        FROM #Actual AS a
        WHERE a.Yr + 1 <= @LastDateKey / 10000
          AND NOT EXISTS (SELECT 1 FROM dw.KpiTarget AS t WHERE t.TargetYear = a.Yr + 1 AND t.KpiCode = a.KpiCode);
        SET @Rows = @@ROWCOUNT;
    COMMIT;

    INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt)
    VALUES (@LoadBatchID, N'40_Semantic_Prep', N'dw.KpiTarget', @Rows, 'Succeeded', SYSDATETIME());
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'40_Semantic_Prep', N'etl.usp_LoadKpiTarget', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO
