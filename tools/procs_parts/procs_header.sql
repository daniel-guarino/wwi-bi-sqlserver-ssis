/* =====================================================================================
   WWI_BI  -  etl stored procedures called by the SSIS packages
   -------------------------------------------------------------------------------------
   Target : localhost\DEV, database WWI_BI (run sql/00_04_setup.sql first)
   Source : the batch sections 10, 20-22, 30-32, 90 and 99 of the SQL walkthrough (sql/walkthrough),
            wrapped as procedures. The SQL inside each procedure is the same as in that
            script, so you can still test any step by hand there.

   Every procedure:
     - finds the running batch itself (etl.LoadBatch.Status = 'Running');
     - writes its own row in etl.LoadLog (Succeeded, or Failed with the error message);
     - re-throws the error, so the SSIS task fails and the batch stops.

   SSIS package          -> procedures
     00_Master           -> etl.usp_StartBatch, etl.usp_EndBatch, etl.usp_FailBatch (OnError)
     10..13_Stage_*      -> etl.usp_BeginExtract / etl.usp_EndExtract around each data flow
     20_Dim_Static       -> etl.usp_LoadDimStatic
     21_Dim_Reference    -> etl.usp_LoadDimReference
     22_Dim_History      -> etl.usp_LoadDimHistory
     30_Fact_Transaction -> etl.usp_LoadFactSale ... etl.usp_LoadFactStockMovement
     31_Fact_Accumulating-> etl.usp_LoadFactOrderFulfilment
     32_Fact_Snapshot    -> etl.usp_LoadFactCustomerBalanceDaily, StockDaily, TemperatureHourly
     40_Semantic_Prep    -> etl.usp_LoadKpiTarget (table created by sql/10_semantic_layer.sql)
     90_Validate         -> etl.usp_Validate
   ===================================================================================== */
USE WWI_BI;
GO

/* =====================================================================================
   A. Stage extraction helpers (10..13_Stage_*)
   ===================================================================================== */

-- Before a data flow: empty the stage table and return the extraction window.
--   Full-reload and incremental tables: TRUNCATE (stage holds only the current delta).
--   Sensor tables (append-only): keep readings of succeeded batches, remove leftovers of
--   failed batches, so a rerun does not hit the unique index on the reading ID.
-- Bounds are returned as text (yyyy-mm-dd hh:mi:ss.fffffff). SSIS date variables keep only
-- milliseconds; text keeps all 7 decimals of LastEditedWhen / ValidTo.
CREATE OR ALTER PROCEDURE etl.usp_BeginExtract
    @SourceTable sysname            -- e.g. N'Sales.Orders'
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @LoadBatchID int, @LoadMode varchar(11), @UpLocal datetime2(7), @UpUtc datetime2(7);
    SELECT @LoadBatchID = LoadBatchID, @LoadMode = LoadMode, @UpLocal = UpperBoundLocal, @UpUtc = UpperBoundUtc
    FROM etl.LoadBatch WHERE Status = 'Running';
    IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run etl.usp_StartBatch first.', 1;

    DECLARE @Stage nvarchar(300) = N'stage.' + QUOTENAME(REPLACE(@SourceTable, N'.', N'_'));
    IF OBJECT_ID(@Stage) IS NULL THROW 50002, 'Unknown source table: no matching stage table.', 1;

    DECLARE @IsSensor bit = IIF(@SourceTable IN (N'Warehouse.ColdRoomTemperatures_Archive', N'Warehouse.VehicleTemperatures'), 1, 0);
    DECLARE @sql nvarchar(max) =
        CASE WHEN @IsSensor = 1
             THEN N'DELETE FROM ' + @Stage + N' WHERE StageLoadBatchID IS NULL OR StageLoadBatchID IN (SELECT LoadBatchID FROM etl.LoadBatch WHERE Status <> ''Succeeded'');'
             ELSE N'TRUNCATE TABLE ' + @Stage + N';' END;
    EXEC sys.sp_executesql @sql;

    -- Window. Full mode starts at 1900-01-01, except the append-only sensor tables,
    -- which always continue from their watermark.
    SELECT @LoadBatchID AS LoadBatchID,
           CONVERT(varchar(27),
               CASE WHEN w.SourceTable IS NULL THEN CAST('19000101' AS datetime2(7))
                    WHEN @LoadMode = 'Full' AND @IsSensor = 0 THEN CAST('19000101' AS datetime2(7))
                    ELSE COALESCE(w.LastValueDateTime, CAST('19000101' AS datetime2(7))) END, 121) AS LowerBound,
           CONVERT(varchar(27), IIF(w.WatermarkColumn = N'ValidTo', @UpUtc, @UpLocal), 121) AS UpperBound,
           CONVERT(varchar(20), COALESCE(w.LastValueBigint, 0)) AS LastID
    FROM (SELECT 1 AS x) AS one
    LEFT JOIN etl.Watermark w ON w.SourceTable = @SourceTable;
END;
GO

-- After a data flow: tag new sensor readings with the batch and log the row count.
CREATE OR ALTER PROCEDURE etl.usp_EndExtract
    @SourceTable sysname,
    @PackageName nvarchar(100)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
    IF @LoadBatchID IS NULL THROW 50001, 'No running batch.', 1;

    DECLARE @Stage nvarchar(300) = N'stage.' + QUOTENAME(REPLACE(@SourceTable, N'.', N'_'));
    DECLARE @Rows bigint, @sql nvarchar(max);
    IF @SourceTable IN (N'Warehouse.ColdRoomTemperatures_Archive', N'Warehouse.VehicleTemperatures')
        SET @sql = N'UPDATE ' + @Stage + N' SET StageLoadBatchID = @b WHERE StageLoadBatchID IS NULL;
                     SELECT @r = COUNT_BIG(*) FROM ' + @Stage + N' WHERE StageLoadBatchID = @b;';
    ELSE
        SET @sql = N'SELECT @r = COUNT_BIG(*) FROM ' + @Stage + N';';
    EXEC sys.sp_executesql @sql, N'@b int, @r bigint OUTPUT', @b = @LoadBatchID, @r = @Rows OUTPUT;

    INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsRead, RowsInserted, Status, EndedAt)
    VALUES (@LoadBatchID, @PackageName, @Stage, @Rows, @Rows, 'Succeeded', SYSDATETIME());
END;
GO

