/* =====================================================================================
   20  [TARGET]  Static dimensions: calendar and time        SSIS: 20_Dim_Static
   -------------------------------------------------------------------------------------
   Generated, not extracted. Safe to re-run: only missing rows are inserted.
   ===================================================================================== */
USE WWI_BI;
GO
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
GO

-- CHECK: 9 862 calendar days + 2 special rows = 9 864; 24 hours
SELECT COUNT(*) AS DimDateRows, MIN(CASE WHEN DateKey > 19000101 THEN [Date] END) AS FirstDay,
       MAX(CASE WHEN DateKey < 99991231 THEN [Date] END) AS LastDay
FROM dw.DimDate;
SELECT * FROM dw.DimDate WHERE [Date] BETWEEN '20161226' AND '20170102';   -- ISO week and year-end flags
SELECT COUNT(*) AS DimTimeRows FROM dw.DimTime;
GO


/* =====================================================================================
   21  [TARGET]  SCD1 dimensions                             SSIS: 21_Dim_Reference
   -------------------------------------------------------------------------------------
   Pattern used by every MERGE below:
     - match on the business key (the source ID)
     - WHEN MATCHED AND <something changed>  -> overwrite the attributes
       "Something changed" is tested with EXISTS (SELECT s.cols EXCEPT SELECT t.cols),
       which treats NULL = NULL as equal (a plain <> comparison does not).
     - WHEN NOT MATCHED BY TARGET -> insert the new member
   Rows that disappear from the source are kept (facts may still reference them).
   ===================================================================================== */
USE WWI_BI;
GO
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
GO

-- CHECK: row counts per SCD1 dimension (each includes the -1 Unknown row)
SELECT 'DimCity' AS Dim, COUNT(*) AS Rows FROM dw.DimCity UNION ALL
SELECT 'DimEmployee', COUNT(*) FROM dw.DimEmployee UNION ALL
SELECT 'DimDeliveryMethod', COUNT(*) FROM dw.DimDeliveryMethod UNION ALL
SELECT 'DimPaymentMethod', COUNT(*) FROM dw.DimPaymentMethod UNION ALL
SELECT 'DimTransactionType', COUNT(*) FROM dw.DimTransactionType UNION ALL
SELECT 'DimPackageType', COUNT(*) FROM dw.DimPackageType UNION ALL
SELECT 'DimStockGroup', COUNT(*) FROM dw.DimStockGroup UNION ALL
SELECT 'DimSpecialDeal', COUNT(*) FROM dw.DimSpecialDeal UNION ALL
SELECT 'DimSensor', COUNT(*) FROM dw.DimSensor;
SELECT * FROM dw.DimSpecialDeal;
SELECT TOP (10) * FROM dw.DimCity WHERE CityKey > 0 ORDER BY CityKey;
GO


/* =====================================================================================
   22  [TARGET]  SCD2 dimensions and the bridge              SSIS: 22_Dim_History
   -------------------------------------------------------------------------------------
   Versions come from the SOURCE temporal history, not from comparing attributes:
     current table (one open version per key) UNION ALL _Archive table (closed versions).
   Each source row = one dimension version, identified by (business key, ValidFrom).
   MERGE on (business key, ValidFrom):
     - new version                    -> insert
     - known version whose ValidTo changed (it was closed in the source) -> update ValidTo
   In an Incremental batch the _Archive stage table holds only versions closed since the
   last batch; older versions are already in dw. The current table is always complete.

   Simplification (documented): lookup names joined into a version (category, buying group,
   city, contact, supplier) use their CURRENT names from stage, not their name at the time.
   They almost never change in this database.

   Zero-length versions (ValidFrom = ValidTo: a row inserted and updated in the same
   transaction) are skipped: they were never visible.
   ===================================================================================== */
USE WWI_BI;
GO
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
GO

-- CHECK: versions per SCD2 dimension and an example of a customer with history
SELECT 'DimCustomer' AS Dim, COUNT(*) AS Versions, COUNT(DISTINCT CustomerID) AS BusinessKeys, SUM(CAST(IsCurrent AS int)) AS CurrentRows FROM dw.DimCustomer WHERE CustomerKey <> -1 UNION ALL
SELECT 'DimStockItem', COUNT(*), COUNT(DISTINCT StockItemID), SUM(CAST(IsCurrent AS int)) FROM dw.DimStockItem WHERE StockItemKey <> -1 UNION ALL
SELECT 'DimSupplier',  COUNT(*), COUNT(DISTINCT SupplierID),  SUM(CAST(IsCurrent AS int)) FROM dw.DimSupplier  WHERE SupplierKey  <> -1;

SELECT TOP (20) CustomerID, CustomerKey, CustomerName, CreditLimit, ValidFrom, ValidTo, RowStartDate, RowEndDate, IsCurrent
FROM dw.DimCustomer
WHERE CustomerID IN (SELECT TOP (3) CustomerID FROM dw.DimCustomer WHERE CustomerKey <> -1 GROUP BY CustomerID HAVING COUNT(*) > 1)
ORDER BY CustomerID, ValidFrom;

SELECT COUNT(*) AS BridgeRows FROM dw.BridgeStockItemGroup;
GO
