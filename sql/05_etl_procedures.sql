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


/* =====================================================================================
   B. Batch control (00_Master)
   ===================================================================================== */

-- 10  Open a batch: freeze the upper bounds, return the new LoadBatchID.
CREATE OR ALTER PROCEDURE etl.usp_StartBatch @LoadMode varchar(11) = 'Incremental'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
    IF EXISTS (SELECT 1 FROM etl.LoadBatch WHERE Status = 'Running')
        THROW 50000, 'A batch is already Running. Finish it (section 99) or mark it Failed first.', 1;

    -- Both clocks are read on DEV. Source and target run on the same machine, so the clocks match.
    INSERT etl.LoadBatch (LoadMode, BatchDate, UpperBoundLocal, UpperBoundUtc, Status)
    VALUES (@LoadMode, CAST(SYSDATETIME() AS date), SYSDATETIME(), SYSUTCDATETIME(), 'Running');
    DECLARE @NewBatchID int = SCOPE_IDENTITY();

    -- Example of the step log written by every SSIS package (one row per step):
    INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, EndedAt)
    VALUES (@NewBatchID, N'00_Master', N'etl.LoadBatch', 'Succeeded', SYSDATETIME());

    -- One row back to SSIS (Execute SQL Task, single-row result set -> User::LoadBatchID).
    SELECT @NewBatchID AS LoadBatchID;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'00_Master', N'etl.usp_StartBatch', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 99  Close the batch: move every watermark and mark it Succeeded (one transaction).
CREATE OR ALTER PROCEDURE etl.usp_EndBatch
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'00_Master', N'etl.usp_EndBatch', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- OnError handler of 00_Master: mark the running batch Failed. Watermarks do not move,
-- so the next batch extracts the same delta again.
CREATE OR ALTER PROCEDURE etl.usp_FailBatch
    @ErrorMessage nvarchar(4000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
    IF @LoadBatchID IS NULL RETURN;
    INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
    VALUES (@LoadBatchID, N'00_Master', N'etl.LoadBatch', 'Failed', @ErrorMessage, SYSDATETIME());
    UPDATE etl.LoadBatch SET Status = 'Failed', EndedAt = SYSDATETIME() WHERE LoadBatchID = @LoadBatchID;
END;
GO


/* =====================================================================================
   C. Dimensions (20_Dim_Static, 21_Dim_Reference, 22_Dim_History)
   ===================================================================================== */

-- 20  DimDate (2000-01-01 .. 2026-12-31 + 2 special rows) and DimTime. Re-run is a no-op.
CREATE OR ALTER PROCEDURE etl.usp_LoadDimStatic
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
    -- 20.1  DimDate: one row per day from 2000-01-01 to 2026-12-31.
    --       Day and month names are built with CHOOSE(), so they do not depend on the
    --       session language or on SET DATEFIRST.
    DECLARE @First date = '20000101', @Last date = '20261231';

    WITH n AS (                       -- a numbers list 0..N-1 (N = number of days)
        SELECT TOP (DATEDIFF(day, @First, @Last) + 1)
               ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS i
        FROM sys.all_objects a CROSS JOIN sys.all_objects b
    ), d AS (
        SELECT DATEADD(day, i, @First) AS dt FROM n
    ), x AS (
        SELECT dt,
               (DATEDIFF(day, '19000101', dt) % 7) + 1 AS dow   -- 1900-01-01 was a Monday -> 1 = Monday
        FROM d
    )
    INSERT dw.DimDate (DateKey, [Date], DayOfMonth, DayName, DayOfWeekISO, IsWeekend, DayOfYear, ISOWeek,
                       MonthNumber, MonthName, MonthShortName, [Quarter], QuarterLabel, [Year], YearMonth,
                       YearQuarter, IsMonthEnd, IsQuarterEnd, IsYearEnd, FiscalYear)
    SELECT CONVERT(int, CONVERT(char(8), dt, 112)),
           dt,
           DAY(dt),
           CHOOSE(dow, 'Monday','Tuesday','Wednesday','Thursday','Friday','Saturday','Sunday'),
           dow,
           CASE WHEN dow IN (6, 7) THEN 1 ELSE 0 END,
           DATEPART(dayofyear, dt),
           DATEPART(iso_week, dt),
           MONTH(dt),
           CHOOSE(MONTH(dt), 'January','February','March','April','May','June','July','August','September','October','November','December'),
           CHOOSE(MONTH(dt), 'Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'),
           DATEPART(quarter, dt),
           'Q' + CAST(DATEPART(quarter, dt) AS char(1)),
           YEAR(dt),
           CONVERT(char(7), dt, 120),                                         -- yyyy-mm
           CAST(YEAR(dt) AS char(4)) + '-Q' + CAST(DATEPART(quarter, dt) AS char(1)),
           CASE WHEN dt = EOMONTH(dt) THEN 1 ELSE 0 END,
           CASE WHEN dt = EOMONTH(dt) AND MONTH(dt) % 3 = 0 THEN 1 ELSE 0 END,
           CASE WHEN MONTH(dt) = 12 AND DAY(dt) = 31 THEN 1 ELSE 0 END,
           YEAR(dt)                                                           -- fiscal year = calendar year
    FROM x
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimDate t WHERE t.[Date] = x.dt);

    -- 20.2  The two special dates used by facts:
    --       19000101 = unknown date, 99991231 = milestone not reached yet.
    INSERT dw.DimDate (DateKey, [Date], DayOfMonth, DayName, DayOfWeekISO, IsWeekend, DayOfYear, ISOWeek,
                       MonthNumber, MonthName, MonthShortName, [Quarter], QuarterLabel, [Year], YearMonth,
                       YearQuarter, IsMonthEnd, IsQuarterEnd, IsYearEnd, FiscalYear)
    SELECT s.DateKey, s.[Date], 0, s.Label, 0, 0, 0, 0, 0, s.Label, 'N/A', 0, 'NA', 0, s.Label, s.Label, 0, 0, 0, 0
    FROM (VALUES (19000101, CAST('19000101' AS date), 'Unknown'),
                 (99991231, CAST('99991231' AS date), 'Not yet')) AS s (DateKey, [Date], Label)
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimDate t WHERE t.DateKey = s.DateKey);

    -- 20.3  DimTime: one row per hour.
    INSERT dw.DimTime (TimeKey, HourLabel, DayPart)
    SELECT h.h,
           RIGHT('0' + CAST(h.h AS varchar(2)), 2) + ':00',
           CASE WHEN h.h < 6 THEN 'Night' WHEN h.h < 12 THEN 'Morning' WHEN h.h < 18 THEN 'Afternoon' ELSE 'Evening' END
    FROM (SELECT TOP (24) CAST(ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS tinyint) AS h FROM sys.all_objects) AS h
    WHERE NOT EXISTS (SELECT 1 FROM dw.DimTime t WHERE t.TimeKey = h.h);
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'20_Dim_Static', N'etl.usp_LoadDimStatic', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 21  SCD1 dimensions: City, Employee, methods, types, package types, stock groups, deals, sensors.
CREATE OR ALTER PROCEDURE etl.usp_LoadDimReference
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
    DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
    IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run section 10 first.', 1;

    -- 21.1  DimCity: city + state/province + sales territory + country, flattened (star, not snowflake).
    MERGE dw.DimCity AS t
    USING (
        SELECT c.CityID, c.CityName, sp.StateProvinceCode, sp.StateProvinceName, sp.SalesTerritory,
               co.CountryName, co.Continent, co.Region, co.Subregion, c.LatestRecordedPopulation
        FROM stage.Application_Cities c
        JOIN stage.Application_StateProvinces sp ON sp.StateProvinceID = c.StateProvinceID
        JOIN stage.Application_Countries      co ON co.CountryID       = sp.CountryID
    ) AS s
    ON t.CityID = s.CityID
    WHEN MATCHED AND EXISTS (SELECT s.CityName, s.StateProvinceCode, s.StateProvinceName, s.SalesTerritory, s.CountryName,
                                    s.Continent, s.Region, s.Subregion, s.LatestRecordedPopulation
                             EXCEPT
                             SELECT t.CityName, t.StateProvinceCode, t.StateProvinceName, t.SalesTerritory, t.CountryName,
                                    t.Continent, t.Region, t.Subregion, t.LatestRecordedPopulation)
        THEN UPDATE SET CityName = s.CityName, StateProvinceCode = s.StateProvinceCode, StateProvinceName = s.StateProvinceName,
                        SalesTerritory = s.SalesTerritory, CountryName = s.CountryName, Continent = s.Continent,
                        Region = s.Region, Subregion = s.Subregion, LatestRecordedPopulation = s.LatestRecordedPopulation,
                        LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (CityID, CityName, StateProvinceCode, StateProvinceName, SalesTerritory, CountryName, Continent, Region, Subregion, LatestRecordedPopulation, LoadBatchID)
             VALUES (s.CityID, s.CityName, s.StateProvinceCode, s.StateProvinceName, s.SalesTerritory, s.CountryName, s.Continent, s.Region, s.Subregion, s.LatestRecordedPopulation, @LoadBatchID);

    -- 21.2  DimEmployee: only people flagged as employees.
    MERGE dw.DimEmployee AS t
    USING (SELECT PersonID, FullName, PreferredName, IsSalesperson FROM stage.Application_People WHERE IsEmployee = 1) AS s
    ON t.PersonID = s.PersonID
    WHEN MATCHED AND EXISTS (SELECT s.FullName, s.PreferredName, s.IsSalesperson EXCEPT SELECT t.FullName, t.PreferredName, t.IsSalesperson)
        THEN UPDATE SET FullName = s.FullName, PreferredName = s.PreferredName, IsSalesperson = s.IsSalesperson,
                        LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (PersonID, FullName, PreferredName, IsSalesperson, LoadBatchID)
             VALUES (s.PersonID, s.FullName, s.PreferredName, s.IsSalesperson, @LoadBatchID);

    -- 21.3  The five small lookup dimensions (same pattern: ID + Name).
    MERGE dw.DimDeliveryMethod AS t
    USING stage.Application_DeliveryMethods AS s ON t.DeliveryMethodID = s.DeliveryMethodID
    WHEN MATCHED AND t.DeliveryMethodName <> s.DeliveryMethodName
        THEN UPDATE SET DeliveryMethodName = s.DeliveryMethodName, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET THEN INSERT (DeliveryMethodID, DeliveryMethodName, LoadBatchID) VALUES (s.DeliveryMethodID, s.DeliveryMethodName, @LoadBatchID);

    MERGE dw.DimPaymentMethod AS t
    USING stage.Application_PaymentMethods AS s ON t.PaymentMethodID = s.PaymentMethodID
    WHEN MATCHED AND t.PaymentMethodName <> s.PaymentMethodName
        THEN UPDATE SET PaymentMethodName = s.PaymentMethodName, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET THEN INSERT (PaymentMethodID, PaymentMethodName, LoadBatchID) VALUES (s.PaymentMethodID, s.PaymentMethodName, @LoadBatchID);

    MERGE dw.DimTransactionType AS t
    USING stage.Application_TransactionTypes AS s ON t.TransactionTypeID = s.TransactionTypeID
    WHEN MATCHED AND t.TransactionTypeName <> s.TransactionTypeName
        THEN UPDATE SET TransactionTypeName = s.TransactionTypeName, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET THEN INSERT (TransactionTypeID, TransactionTypeName, LoadBatchID) VALUES (s.TransactionTypeID, s.TransactionTypeName, @LoadBatchID);

    MERGE dw.DimPackageType AS t
    USING stage.Warehouse_PackageTypes AS s ON t.PackageTypeID = s.PackageTypeID
    WHEN MATCHED AND t.PackageTypeName <> s.PackageTypeName
        THEN UPDATE SET PackageTypeName = s.PackageTypeName, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET THEN INSERT (PackageTypeID, PackageTypeName, LoadBatchID) VALUES (s.PackageTypeID, s.PackageTypeName, @LoadBatchID);

    MERGE dw.DimStockGroup AS t
    USING stage.Warehouse_StockGroups AS s ON t.StockGroupID = s.StockGroupID
    WHEN MATCHED AND t.StockGroupName <> s.StockGroupName
        THEN UPDATE SET StockGroupName = s.StockGroupName, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET THEN INSERT (StockGroupID, StockGroupName, LoadBatchID) VALUES (s.StockGroupID, s.StockGroupName, @LoadBatchID);

    -- 21.4  DimSpecialDeal: the deal plus its filters (used to match sales in section 30.1).
    MERGE dw.DimSpecialDeal AS t
    USING (
        SELECT SpecialDealID, DealDescription, StartDate, EndDate, DiscountAmount, DiscountPercentage,
               UnitPrice AS DealUnitPrice, StockItemID, CustomerID, BuyingGroupID, CustomerCategoryID, StockGroupID,
               -- readable scope: the list of filters the deal uses
               COALESCE(NULLIF(CONCAT_WS(N' + ',
                    IIF(StockItemID        IS NULL, NULL, N'Stock item'),
                    IIF(StockGroupID       IS NULL, NULL, N'Stock group'),
                    IIF(CustomerID         IS NULL, NULL, N'Customer'),
                    IIF(BuyingGroupID      IS NULL, NULL, N'Buying group'),
                    IIF(CustomerCategoryID IS NULL, NULL, N'Customer category')), N''), N'All sales') AS DealScope
        FROM stage.Sales_SpecialDeals
    ) AS s
    ON t.SpecialDealID = s.SpecialDealID
    WHEN MATCHED AND EXISTS (SELECT s.DealDescription, s.StartDate, s.EndDate, s.DiscountAmount, s.DiscountPercentage, s.DealUnitPrice,
                                    s.StockItemID, s.CustomerID, s.BuyingGroupID, s.CustomerCategoryID, s.StockGroupID
                             EXCEPT
                             SELECT t.DealDescription, t.StartDate, t.EndDate, t.DiscountAmount, t.DiscountPercentage, t.DealUnitPrice,
                                    t.StockItemID, t.CustomerID, t.BuyingGroupID, t.CustomerCategoryID, t.StockGroupID)
        THEN UPDATE SET DealDescription = s.DealDescription, StartDate = s.StartDate, EndDate = s.EndDate,
                        DiscountAmount = s.DiscountAmount, DiscountPercentage = s.DiscountPercentage, DealUnitPrice = s.DealUnitPrice,
                        DealScope = s.DealScope, StockItemID = s.StockItemID, CustomerID = s.CustomerID, BuyingGroupID = s.BuyingGroupID,
                        CustomerCategoryID = s.CustomerCategoryID, StockGroupID = s.StockGroupID,
                        LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (SpecialDealID, DealDescription, StartDate, EndDate, DiscountAmount, DiscountPercentage, DealUnitPrice, DealScope,
                     StockItemID, CustomerID, BuyingGroupID, CustomerCategoryID, StockGroupID, LoadBatchID)
             VALUES (s.SpecialDealID, s.DealDescription, s.StartDate, s.EndDate, s.DiscountAmount, s.DiscountPercentage, s.DealUnitPrice, s.DealScope,
                     s.StockItemID, s.CustomerID, s.BuyingGroupID, s.CustomerCategoryID, s.StockGroupID, @LoadBatchID);

    -- 21.5  DimSensor: every sensor seen in the (append-only) sensor stage tables.
    --       The four temperature thresholds come from etl.Parameter (see section 01).
    --       Changing a parameter updates the sensors here; the next temperature load uses it.
    DECLARE @CrMin  decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'ColdRoomMinTemperature'),
            @CrMax  decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'ColdRoomMaxTemperature'),
            @CrWarn decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'ColdRoomWarningTemperature'),
            @CrCrit decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'ColdRoomCriticalTemperature'),
            @VhMin  decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'VehicleMinTemperature'),
            @VhMax  decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'VehicleMaxTemperature'),
            @VhWarn decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'VehicleWarningTemperature'),
            @VhCrit decimal(10,2) = (SELECT CAST(ParameterValue AS decimal(10,2)) FROM etl.Parameter WHERE ParameterName = N'VehicleCriticalTemperature');

    MERGE dw.DimSensor AS t
    USING (
        SELECT DISTINCT N'ColdRoom-' + CAST(ColdRoomSensorNumber AS nvarchar(10)) AS SensorCode, 'ColdRoom' AS SensorType,
               ColdRoomSensorNumber, CAST(NULL AS nvarchar(20)) AS VehicleRegistration, CAST(NULL AS int) AS ChillerSensorNumber,
               @CrMin AS MinT, @CrMax AS MaxT, @CrWarn AS WarnT, @CrCrit AS CritT
        FROM stage.Warehouse_ColdRoomTemperatures_Archive
        UNION
        SELECT DISTINCT VehicleRegistration + N'-' + CAST(ChillerSensorNumber AS nvarchar(10)), 'Vehicle',
               NULL, VehicleRegistration, ChillerSensorNumber, @VhMin, @VhMax, @VhWarn, @VhCrit
        FROM stage.Warehouse_VehicleTemperatures
    ) AS s
    ON t.SensorCode = s.SensorCode
    WHEN MATCHED AND EXISTS (SELECT s.MinT, s.MaxT, s.WarnT, s.CritT
                             EXCEPT
                             SELECT t.MinAllowedTemperature, t.MaxAllowedTemperature, t.WarningTemperature, t.CriticalTemperature)
        THEN UPDATE SET MinAllowedTemperature = s.MinT, MaxAllowedTemperature = s.MaxT, WarningTemperature = s.WarnT,
                        CriticalTemperature = s.CritT, LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (SensorCode, SensorType, ColdRoomSensorNumber, VehicleRegistration, ChillerSensorNumber,
                     MinAllowedTemperature, MaxAllowedTemperature, WarningTemperature, CriticalTemperature, LoadBatchID)
             VALUES (s.SensorCode, s.SensorType, s.ColdRoomSensorNumber, s.VehicleRegistration, s.ChillerSensorNumber,
                     s.MinT, s.MaxT, s.WarnT, s.CritT, @LoadBatchID);
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'21_Dim_Reference', N'etl.usp_LoadDimReference', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 22  SCD2 dimensions Customer, StockItem, Supplier (versions from the temporal history) + bridge.
CREATE OR ALTER PROCEDURE etl.usp_LoadDimHistory
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
    DECLARE @LoadBatchID int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
    DECLARE @OpenEnd datetime2(7) = '9999-12-31 23:59:59.9999999';   -- ValidTo of an open temporal row
    IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run section 10 first.', 1;

    -- 22.1  DimCustomer
    WITH v AS (
        SELECT CustomerID, CustomerName, BillToCustomerID, CustomerCategoryID, BuyingGroupID, PrimaryContactPersonID,
               DeliveryCityID, DeliveryPostalCode, CreditLimit, PaymentDays, StandardDiscountPercentage, IsOnCreditHold,
               AccountOpenedDate, ValidFrom, ValidTo
        FROM stage.Sales_Customers
        UNION ALL
        SELECT CustomerID, CustomerName, BillToCustomerID, CustomerCategoryID, BuyingGroupID, PrimaryContactPersonID,
               DeliveryCityID, DeliveryPostalCode, CreditLimit, PaymentDays, StandardDiscountPercentage, IsOnCreditHold,
               AccountOpenedDate, ValidFrom, ValidTo
        FROM stage.Sales_Customers_Archive
    ), s AS (
        SELECT v.CustomerID, v.CustomerName, v.BillToCustomerID,
               COALESCE(bt.CustomerName, v.CustomerName)          AS BillToCustomerName,
               COALESCE(cc.CustomerCategoryName, N'Unknown')      AS CustomerCategoryName,
               COALESCE(bg.BuyingGroupName, N'Independent')       AS BuyingGroupName,
               v.DeliveryCityID,
               COALESCE(ci.CityName, N'Unknown')                  AS DeliveryCityName,
               COALESCE(sp.StateProvinceName, N'Unknown')         AS StateProvinceName,
               COALESCE(sp.SalesTerritory, N'Unknown')            AS SalesTerritory,
               COALESCE(co.CountryName, N'Unknown')               AS CountryName,
               v.DeliveryPostalCode, p.FullName AS PrimaryContactName,
               v.CreditLimit, v.PaymentDays, v.StandardDiscountPercentage, v.IsOnCreditHold, v.AccountOpenedDate,
               v.ValidFrom, v.ValidTo
        FROM v
        LEFT JOIN stage.Sales_Customers            bt ON bt.CustomerID         = v.BillToCustomerID
        LEFT JOIN stage.Sales_CustomerCategories   cc ON cc.CustomerCategoryID = v.CustomerCategoryID
        LEFT JOIN stage.Sales_BuyingGroups         bg ON bg.BuyingGroupID      = v.BuyingGroupID
        LEFT JOIN stage.Application_Cities         ci ON ci.CityID             = v.DeliveryCityID
        LEFT JOIN stage.Application_StateProvinces sp ON sp.StateProvinceID    = ci.StateProvinceID
        LEFT JOIN stage.Application_Countries      co ON co.CountryID          = sp.CountryID
        LEFT JOIN stage.Application_People         p  ON p.PersonID            = v.PrimaryContactPersonID
        WHERE v.ValidFrom < v.ValidTo
    )
    MERGE dw.DimCustomer AS t
    USING s ON t.CustomerID = s.CustomerID AND t.ValidFrom = s.ValidFrom
    WHEN MATCHED AND t.ValidTo <> s.ValidTo
        THEN UPDATE SET ValidTo = s.ValidTo, IsCurrent = IIF(s.ValidTo = @OpenEnd, 1, 0),
                        LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (CustomerID, CustomerName, BillToCustomerID, BillToCustomerName, CustomerCategoryName, BuyingGroupName,
                     DeliveryCityID, DeliveryCityName, StateProvinceName, SalesTerritory, CountryName, DeliveryPostalCode,
                     PrimaryContactName, CreditLimit, PaymentDays, StandardDiscountPercentage, IsOnCreditHold, AccountOpenedDate,
                     ValidFrom, ValidTo, IsCurrent, LoadBatchID)
             VALUES (s.CustomerID, s.CustomerName, s.BillToCustomerID, s.BillToCustomerName, s.CustomerCategoryName, s.BuyingGroupName,
                     s.DeliveryCityID, s.DeliveryCityName, s.StateProvinceName, s.SalesTerritory, s.CountryName, s.DeliveryPostalCode,
                     s.PrimaryContactName, s.CreditLimit, s.PaymentDays, s.StandardDiscountPercentage, s.IsOnCreditHold, s.AccountOpenedDate,
                     s.ValidFrom, s.ValidTo, IIF(s.ValidTo = @OpenEnd, 1, 0), @LoadBatchID);

    -- 22.2  DimStockItem
    WITH v AS (
        SELECT StockItemID, StockItemName, SupplierID, ColorID, UnitPackageID, OuterPackageID, Brand, Size, LeadTimeDays,
               QuantityPerOuter, IsChillerStock, Barcode, TaxRate, UnitPrice, RecommendedRetailPrice, TypicalWeightPerUnit,
               ValidFrom, ValidTo
        FROM stage.Warehouse_StockItems
        UNION ALL
        SELECT StockItemID, StockItemName, SupplierID, ColorID, UnitPackageID, OuterPackageID, Brand, Size, LeadTimeDays,
               QuantityPerOuter, IsChillerStock, Barcode, TaxRate, UnitPrice, RecommendedRetailPrice, TypicalWeightPerUnit,
               ValidFrom, ValidTo
        FROM stage.Warehouse_StockItems_Archive
    ), s AS (
        SELECT v.StockItemID, v.StockItemName, v.SupplierID,
               COALESCE(su.SupplierName, N'Unknown')   AS SupplierName,
               COALESCE(cl.ColorName, N'N/A')          AS ColorName,          -- items without colour
               COALESCE(up.PackageTypeName, N'Unknown') AS UnitPackageType,
               COALESCE(op.PackageTypeName, N'Unknown') AS OuterPackageType,
               v.Brand, v.Size, v.LeadTimeDays, v.QuantityPerOuter, v.IsChillerStock, v.Barcode, v.TaxRate, v.UnitPrice,
               v.RecommendedRetailPrice, v.TypicalWeightPerUnit, v.ValidFrom, v.ValidTo
        FROM v
        LEFT JOIN stage.Purchasing_Suppliers   su ON su.SupplierID    = v.SupplierID
        LEFT JOIN stage.Warehouse_Colors       cl ON cl.ColorID       = v.ColorID
        LEFT JOIN stage.Warehouse_PackageTypes up ON up.PackageTypeID = v.UnitPackageID
        LEFT JOIN stage.Warehouse_PackageTypes op ON op.PackageTypeID = v.OuterPackageID
        WHERE v.ValidFrom < v.ValidTo
    )
    MERGE dw.DimStockItem AS t
    USING s ON t.StockItemID = s.StockItemID AND t.ValidFrom = s.ValidFrom
    WHEN MATCHED AND t.ValidTo <> s.ValidTo
        THEN UPDATE SET ValidTo = s.ValidTo, IsCurrent = IIF(s.ValidTo = @OpenEnd, 1, 0),
                        LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (StockItemID, StockItemName, SupplierID, SupplierName, ColorName, UnitPackageType, OuterPackageType, Brand, Size,
                     LeadTimeDays, QuantityPerOuter, IsChillerStock, Barcode, TaxRate, UnitPrice, RecommendedRetailPrice,
                     TypicalWeightPerUnit, ValidFrom, ValidTo, IsCurrent, LoadBatchID)
             VALUES (s.StockItemID, s.StockItemName, s.SupplierID, s.SupplierName, s.ColorName, s.UnitPackageType, s.OuterPackageType, s.Brand, s.Size,
                     s.LeadTimeDays, s.QuantityPerOuter, s.IsChillerStock, s.Barcode, s.TaxRate, s.UnitPrice, s.RecommendedRetailPrice,
                     s.TypicalWeightPerUnit, s.ValidFrom, s.ValidTo, IIF(s.ValidTo = @OpenEnd, 1, 0), @LoadBatchID);

    -- 22.3  DimSupplier
    WITH v AS (
        SELECT SupplierID, SupplierName, SupplierCategoryID, PrimaryContactPersonID, DeliveryCityID, PaymentDays,
               SupplierReference, ValidFrom, ValidTo
        FROM stage.Purchasing_Suppliers
        UNION ALL
        SELECT SupplierID, SupplierName, SupplierCategoryID, PrimaryContactPersonID, DeliveryCityID, PaymentDays,
               SupplierReference, ValidFrom, ValidTo
        FROM stage.Purchasing_Suppliers_Archive
    ), s AS (
        SELECT v.SupplierID, v.SupplierName,
               COALESCE(sc.SupplierCategoryName, N'Unknown') AS SupplierCategoryName,
               p.FullName AS PrimaryContactName,
               COALESCE(ci.CityName, N'Unknown')             AS DeliveryCityName,
               COALESCE(sp.StateProvinceName, N'Unknown')    AS StateProvinceName,
               COALESCE(co.CountryName, N'Unknown')          AS CountryName,
               v.PaymentDays, v.SupplierReference, v.ValidFrom, v.ValidTo
        FROM v
        LEFT JOIN stage.Purchasing_SupplierCategories sc ON sc.SupplierCategoryID = v.SupplierCategoryID
        LEFT JOIN stage.Application_People            p  ON p.PersonID            = v.PrimaryContactPersonID
        LEFT JOIN stage.Application_Cities            ci ON ci.CityID             = v.DeliveryCityID
        LEFT JOIN stage.Application_StateProvinces    sp ON sp.StateProvinceID    = ci.StateProvinceID
        LEFT JOIN stage.Application_Countries         co ON co.CountryID          = sp.CountryID
        WHERE v.ValidFrom < v.ValidTo
    )
    MERGE dw.DimSupplier AS t
    USING s ON t.SupplierID = s.SupplierID AND t.ValidFrom = s.ValidFrom
    WHEN MATCHED AND t.ValidTo <> s.ValidTo
        THEN UPDATE SET ValidTo = s.ValidTo, IsCurrent = IIF(s.ValidTo = @OpenEnd, 1, 0),
                        LoadBatchID = @LoadBatchID, LoadedAt = SYSDATETIME()
    WHEN NOT MATCHED BY TARGET
        THEN INSERT (SupplierID, SupplierName, SupplierCategoryName, PrimaryContactName, DeliveryCityName, StateProvinceName, CountryName,
                     PaymentDays, SupplierReference, ValidFrom, ValidTo, IsCurrent, LoadBatchID)
             VALUES (s.SupplierID, s.SupplierName, s.SupplierCategoryName, s.PrimaryContactName, s.DeliveryCityName, s.StateProvinceName, s.CountryName,
                     s.PaymentDays, s.SupplierReference, s.ValidFrom, s.ValidTo, IIF(s.ValidTo = @OpenEnd, 1, 0), @LoadBatchID);

    -- 22.4  Day-level validity (RowStartDate / RowEndDate) for the three SCD2 dimensions.
    --       For each business key, ordered by ValidFrom:
    --         RowStartDate = date of ValidFrom; the FIRST version starts at 1900-01-01 so that
    --                        facts older than the first recorded version still find a key
    --         RowEndDate   = the day before the next version starts; the last version ends 9999-12-31
    --       When two versions start on the same day, the earlier one gets RowEndDate < RowStartDate
    --       and is never matched: facts (which only have a date) use the version in force at the
    --       end of that day.
    WITH x AS (
        SELECT RowStartDate, RowEndDate,
               IIF(ROW_NUMBER() OVER (PARTITION BY CustomerID ORDER BY ValidFrom) = 1,
                   CAST('19000101' AS date), CAST(ValidFrom AS date)) AS NewStart,
               COALESCE(DATEADD(day, -1, CAST(LEAD(ValidFrom) OVER (PARTITION BY CustomerID ORDER BY ValidFrom) AS date)),
                        CAST('99991231' AS date)) AS NewEnd
        FROM dw.DimCustomer WHERE CustomerKey <> -1
    )
    UPDATE x SET RowStartDate = NewStart, RowEndDate = NewEnd
    WHERE RowStartDate IS NULL OR RowEndDate IS NULL OR RowStartDate <> NewStart OR RowEndDate <> NewEnd;

    WITH x AS (
        SELECT RowStartDate, RowEndDate,
               IIF(ROW_NUMBER() OVER (PARTITION BY StockItemID ORDER BY ValidFrom) = 1,
                   CAST('19000101' AS date), CAST(ValidFrom AS date)) AS NewStart,
               COALESCE(DATEADD(day, -1, CAST(LEAD(ValidFrom) OVER (PARTITION BY StockItemID ORDER BY ValidFrom) AS date)),
                        CAST('99991231' AS date)) AS NewEnd
        FROM dw.DimStockItem WHERE StockItemKey <> -1
    )
    UPDATE x SET RowStartDate = NewStart, RowEndDate = NewEnd
    WHERE RowStartDate IS NULL OR RowEndDate IS NULL OR RowStartDate <> NewStart OR RowEndDate <> NewEnd;

    WITH x AS (
        SELECT RowStartDate, RowEndDate,
               IIF(ROW_NUMBER() OVER (PARTITION BY SupplierID ORDER BY ValidFrom) = 1,
                   CAST('19000101' AS date), CAST(ValidFrom AS date)) AS NewStart,
               COALESCE(DATEADD(day, -1, CAST(LEAD(ValidFrom) OVER (PARTITION BY SupplierID ORDER BY ValidFrom) AS date)),
                        CAST('99991231' AS date)) AS NewEnd
        FROM dw.DimSupplier WHERE SupplierKey <> -1
    )
    UPDATE x SET RowStartDate = NewStart, RowEndDate = NewEnd
    WHERE RowStartDate IS NULL OR RowEndDate IS NULL OR RowStartDate <> NewStart OR RowEndDate <> NewEnd;

    -- 22.5  Bridge stock item <-> stock group: rebuilt every batch (small).
    --       Current group membership is applied to every version of the item
    --       (StockItemStockGroups is not versioned in the source).
    DELETE FROM dw.BridgeStockItemGroup;
    INSERT dw.BridgeStockItemGroup (StockItemKey, StockGroupKey, LoadBatchID)
    SELECT DISTINCT d.StockItemKey, g.StockGroupKey, @LoadBatchID
    FROM stage.Warehouse_StockItemStockGroups sg
    JOIN dw.DimStockItem  d ON d.StockItemID  = sg.StockItemID
    JOIN dw.DimStockGroup g ON g.StockGroupID = sg.StockGroupID;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'22_Dim_History', N'etl.usp_LoadDimHistory', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

/* =====================================================================================
   D. Facts (30_Fact_Transaction, 31_Fact_Accumulating, 32_Fact_Snapshot)
   ===================================================================================== */

-- 30.1  FactSale, grain: one invoice line.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactSale
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'30_Fact_Transaction', N'etl.usp_LoadFactSale', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 30.2  FactOrderLine, grain: one order line.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactOrderLine
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'30_Fact_Transaction', N'etl.usp_LoadFactOrderLine', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 30.3  FactCustomerTransaction, grain: one customer transaction.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactCustomerTransaction
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'30_Fact_Transaction', N'etl.usp_LoadFactCustomerTransaction', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 30.4  FactPurchaseLine, grain: one purchase order line.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactPurchaseLine
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'30_Fact_Transaction', N'etl.usp_LoadFactPurchaseLine', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 30.5  FactSupplierTransaction, grain: one supplier transaction.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactSupplierTransaction
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'30_Fact_Transaction', N'etl.usp_LoadFactSupplierTransaction', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 30.6  FactStockMovement, grain: one stock movement (insert only).
CREATE OR ALTER PROCEDURE etl.usp_LoadFactStockMovement
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'30_Fact_Transaction', N'etl.usp_LoadFactStockMovement', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 31  FactOrderFulfilment, accumulating snapshot, grain: one order.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactOrderFulfilment
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'31_Fact_Accumulating', N'etl.usp_LoadFactOrderFulfilment', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 32.1  FactCustomerBalanceDaily, grain: one customer x day.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactCustomerBalanceDaily
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'32_Fact_Snapshot', N'etl.usp_LoadFactCustomerBalanceDaily', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 32.2  FactStockDaily, grain: one stock item x day.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactStockDaily
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'32_Fact_Snapshot', N'etl.usp_LoadFactStockDaily', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

-- 32.3  FactTemperatureHourly, grain: one sensor x hour.
CREATE OR ALTER PROCEDURE etl.usp_LoadFactTemperatureHourly
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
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
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'32_Fact_Snapshot', N'etl.usp_LoadFactTemperatureHourly', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO

/* =====================================================================================
   D2. Semantic preparation (40_Semantic_Prep)
   ===================================================================================== */

-- 40  dw.KpiTarget   GRAIN: one KPI x year.
--     Revenue: actual of the previous year x growth (parameter KpiRevenueGrowthPct), so the
--     first year has no target. The other KPIs: a fixed standard, the same every year, from the
--     parameters KpiTarget_<KpiCode>. Rows with IsManual = 1 are never changed.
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
    SELECT s.Yr, k.KpiCode, k.KpiName, k.Unit, k.LowerIsBetter, k.GrowthFactor, k.ActualValue,
           CAST(p.ParameterValue AS decimal(9,4)) / 100 AS FixedTarget      -- parameter in percent, target as a fraction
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
    ) AS k (KpiCode, KpiName, Unit, LowerIsBetter, GrowthFactor, ActualValue)
    LEFT JOIN etl.Parameter AS p ON p.ParameterName = N'KpiTarget_' + k.KpiCode;

    BEGIN TRANSACTION;
        DELETE FROM dw.KpiTarget WHERE IsManual = 0;

        -- Fixed: the same standard every year. Growth: previous year x factor, so the first year has no target.
        INSERT dw.KpiTarget (TargetYear, KpiCode, KpiName, Unit, LowerIsBetter, BaseValue, TargetRule, GrowthFactor, TargetValue, IsManual, LoadBatchID)
        SELECT a.Yr, a.KpiCode, a.KpiName, a.Unit, a.LowerIsBetter, py.ActualValue,
               CASE WHEN a.FixedTarget IS NULL THEN 'Growth' ELSE 'Fixed' END,
               CASE WHEN a.FixedTarget IS NULL THEN a.GrowthFactor END,
               CAST(COALESCE(a.FixedTarget, py.ActualValue * a.GrowthFactor) AS decimal(18,6)), 0, @LoadBatchID
        FROM #Actual AS a
        LEFT JOIN #Actual AS py ON py.Yr = a.Yr - 1 AND py.KpiCode = a.KpiCode
        WHERE COALESCE(a.FixedTarget, py.ActualValue) IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM dw.KpiTarget AS t WHERE t.TargetYear = a.Yr AND t.KpiCode = a.KpiCode);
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


-- CHECK: the procedures (expect 20)
SELECT name, create_date, modify_date FROM sys.procedures WHERE SCHEMA_NAME(schema_id) = N'etl' ORDER BY name;
GO
