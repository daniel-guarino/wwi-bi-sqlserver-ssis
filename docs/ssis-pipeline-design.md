# SSIS pipeline design: WideWorldImporters BI

2026-12-14, updated 2026-12-15 (implemented) · Daniel Guarino

The pipeline loads the WideWorldImporters transactional database into a separate BI database, `WWI_BI`, organised in four schemas: `stage`, `etl`, `dw` and `rpt`. SSIS orchestrates, extracts and logs; the transformations into the dimensional model run as set-based T-SQL stored procedures called from SSIS. Power BI reads only the `rpt` views.

Companion documents: [business-briefing.md](business-briefing.md) (the 20 business questions), [source-table-mapping.xlsx](source-table-mapping.xlsx) (the 33 source tables, their columns and relationships) and [`sql/walkthrough/`](../sql/walkthrough) (every query of this pipeline as plain T-SQL, step by step, to run and check by hand).

## 1. Environment and prerequisites

**Status (2026-12-15): running on `DEV`.** `WWI_BI` created, 20 `etl` procedures installed, 13 packages deployed to SSISDB and scheduled daily by SQL Server Agent. Batch 2 (Full, from Visual Studio) took about 6 minutes; batch 3 (Incremental, from the catalog) and batch 4 (Incremental, from the Agent job) took 1 to 1.5 minutes. Batch 6, the first from the Agent job with the KPI targets, took 31 seconds. All succeeded with every validation check passed.

| Item | Installed / required | Note |
| --- | --- | --- |
| Source instance | `localhost\SQLEXPRESS`, SQL Server 2025 Express (17.0) | Holds `WideWorldImporters`. Express has no SSIS and no SQL Server Agent. |
| BI / SSIS instance | `localhost\DEV`, SQL Server 2025 **Enterprise Developer** (17.0.1000.7) | Database Engine Services + Integration Services. Windows authentication. Hosts `WWI_BI`, the SSISDB catalog and the Agent job. |
| Services on `DEV` | SQL Server (DEV) and SQL Server Agent (DEV): Automatic, Running | Integration Services service: Automatic. |
| CLR | `clr enabled = 1` on `DEV` | Required by SSISDB. |
| SSISDB catalog | Created on `DEV` | `OPERATION_CLEANUP_ENABLED = TRUE`, `RETENTION_WINDOW = 365`. Keep the catalog encryption password safe (needed to back up or move the catalog key). |
| Development tool | **Visual Studio 2026** + **SQL Server Integration Services Projects 2022+ v2.2** | The same extension supports VS 2022 and VS 2026 and targets SQL Server 2017–2025. |
| SSIS project | [`ssis/WWI_BI_ETL`](../ssis/WWI_BI_ETL) | Project deployment model, `TargetServerVersion = SQL Server 2025`, protection level `DontSaveSensitive` (Windows authentication, no secrets in the packages). |
| Admin tool | SSMS 22 with the *Business Intelligence* workload | Shows the *Integration Services Catalogs* node. |
| Disk | ~20 GB free | The cold room stage table alone holds ~6.8 million readings. |
| Source state | System-versioning and Row-Level Security active | After running `DataLoadSimulation`, run `DataLoadSimulation.ReactivateTemporalTablesAfterDataLoad` and `Application.Configuration_ApplyRowLevelSecurity`. |
| Source data range | 2013-01-01 to 2016-10-18 | The last simulated day may be incomplete (orders not yet invoiced). Sensor readings: cold room from 2015-12-20, vehicles from 2016-01-01. |

Connection strings for the project connection managers (Windows authentication, provider **Microsoft OLE DB Driver 19**, `Provider=MSOLEDBSQL19.1`, with `Use Encryption for Data=Optional` because driver 19 encrypts by default and the local instances have no trusted certificate):

- `cm_WWI_Source`: `localhost\SQLEXPRESS`, database `WideWorldImporters`.
- `cm_WWI_BI`: `localhost\DEV`, database `WWI_BI`.

Sources: [Editions and supported features of SQL Server 2025](https://learn.microsoft.com/sql/sql-server/editions-and-components-of-sql-server-2025), [What's new in SQL Server 2025](https://learn.microsoft.com/sql/sql-server/what-s-new-in-sql-server-2025), [SQL Server Integration Services Projects 2022+ GA](https://techcommunity.microsoft.com/blog/ssis/sql-server-integration-services-projects-2022-ga/4507575).

## 2. Architecture

```
WideWorldImporters (OLTP source)
        │  SSIS data flows (extract only)
        ▼
  stage.*  ── raw copy of the 33 source tables (full, delta, or append-only for sensors)
        │  SSIS Execute SQL Task → etl.usp_Load* stored procedures
        ▼
  dw.Dim* / dw.Fact* / dw.Bridge*  ── dimensional model, history, business rules
        │  views
        ▼
  rpt.*  ── stable interface for Power BI
        │
        ▼
  Power BI semantic model

  etl.*  ── watermarks, batch log, parameters, load procedures (controls every step)
```

| Schema | Holds | Written by | Read by |
| --- | --- | --- | --- |
| `stage` | One table per source table, same columns minus non-analytical ones (photos, passwords, JSON settings, geography borders, free text, contact details) | SSIS data flows | `etl` procedures |
| `etl` | `Watermark`, `LoadBatch`, `LoadLog`, `Parameter`, load procedures | SSIS and the procedures | Operators, validation package |
| `dw` | Dimensions (surrogate keys, SCD2), facts (declared grain), bridge | `etl` procedures | `rpt` views |
| `rpt` | Views with business-friendly columns, no load metadata | DDL only | Power BI (read-only role `rpt_reader`) |

## 3. Naming conventions

| Object | Convention | Example |
| --- | --- | --- |
| Stage table | `stage.<SourceSchema>_<SourceTable>` | `stage.Sales_InvoiceLines` |
| Dimension | `dw.Dim<Entity>` | `dw.DimCustomer` |
| Fact | `dw.Fact<Process>` | `dw.FactSale` |
| Bridge | `dw.Bridge<A><B>` | `dw.BridgeStockItemGroup` |
| Surrogate key | `<Entity>Key`, `int IDENTITY` | `CustomerKey` |
| Date key | `int` in `yyyymmdd` | `20160531` |
| Unknown member | key `-1`, name `Unknown` | missing customer on a stock movement |
| Date not yet reached | `99991231` | accumulating snapshot milestones |
| SCD2 columns | `ValidFrom`, `ValidTo`, `IsCurrent` (source temporal periods) + `RowStartDate`, `RowEndDate` (day-level range for fact lookups) | |
| Lineage columns | `LoadBatchID`, `LoadedAt` on every `dw` row | |
| Procedure | `etl.usp_<Verb><Target>` | `etl.usp_LoadFactSale`, `etl.usp_StartBatch` |
| SSIS package | `<order>_<layer>_<subject>.dtsx` | `22_Dim_History.dtsx` |

## 4. SSIS project structure

Project `WWI_BI_ETL`, project deployment model, deployed to the SSISDB catalog.

**Project connection managers**

- `cm_WWI_Source`: OLE DB to `WideWorldImporters` (read-only login).
- `cm_WWI_BI`: OLE DB to `WWI_BI`.

**Project parameter**

- `pLoadMode`: `Full` or `Incremental`, passed to `etl.usp_StartBatch`. Project default `Incremental`; in the catalog it is bound to the environment variable `LoadMode`. For a complete reload, run `00_Master` once with `pLoadMode = Full`.

The batch date is the start time of the batch, and the snapshot start date is read from `etl.Parameter.SnapshotStartDate`, so each setting is configured in one place only.

**Packages**

| Package | Purpose | Main tasks |
| --- | --- | --- |
| `00_Master.dtsx` | Runs the whole pipeline in order | Execute SQL `etl.usp_StartBatch` (parameter `pLoadMode`, returns `LoadBatchID`) → Execute Package tasks → Execute SQL `etl.usp_EndBatch`. `OnError` event handler: `etl.usp_FailBatch` |
| `10_Stage_Application.dtsx` | Extract 7 Application tables | One Sequence Container per table (see section 6) |
| `11_Stage_Sales.dtsx` | Extract 10 Sales tables | One Sequence Container per table |
| `12_Stage_Purchasing.dtsx` | Extract 6 Purchasing tables | One Sequence Container per table |
| `13_Stage_Warehouse.dtsx` | Extract 10 Warehouse tables | One Sequence Container per table |
| `20_Dim_Static.dtsx` | `DimDate`, `DimTime` (re-run is a no-op) | Execute SQL `etl.usp_LoadDimStatic` |
| `21_Dim_Reference.dtsx` | SCD1 dimensions: City, Employee, DeliveryMethod, PaymentMethod, TransactionType, PackageType, StockGroup, SpecialDeal, Sensor | Execute SQL `etl.usp_LoadDimReference` |
| `22_Dim_History.dtsx` | SCD2 dimensions: Customer, StockItem, Supplier; day ranges; then `BridgeStockItemGroup` | Execute SQL `etl.usp_LoadDimHistory` |
| `30_Fact_Transaction.dtsx` | FactSale, FactOrderLine, FactCustomerTransaction, FactPurchaseLine, FactSupplierTransaction, FactStockMovement | Six Execute SQL tasks in parallel, one `etl.usp_LoadFact<Name>` each |
| `31_Fact_Accumulating.dtsx` | FactOrderFulfilment | Execute SQL `etl.usp_LoadFactOrderFulfilment` |
| `32_Fact_Snapshot.dtsx` | FactCustomerBalanceDaily, FactStockDaily, FactTemperatureHourly | Three Execute SQL tasks in parallel |
| `40_Semantic_Prep.dtsx` | KPI targets per year for Power BI | Execute SQL `etl.usp_LoadKpiTarget` |
| `90_Validate.dtsx` | Reconciliation and data quality checks | Execute SQL `etl.usp_Validate`, fails the batch on a broken rule |

**How the packages were built.** The `.dtsx` files are generated by [`tools/gen_ssis.py`](../tools/gen_ssis.py) from the stage DDL (column metadata) and the extraction queries of the SQL walkthrough, then opened, validated and run in Visual Studio. Opening a package in the designer and saving it rewrites the XML; that is expected.

**Run order:** stage packages run in parallel → `20` → `21` → `22` → `30` → `31` and `32` in parallel → `40` → `90`. Dimensions always finish before facts, so every fact row finds its surrogate keys.

## 5. Control tables (`etl` schema)

| Table | Key columns | Purpose |
| --- | --- | --- |
| `etl.LoadBatch` | `LoadBatchID`, `LoadMode`, `BatchDate`, `UpperBoundLocal`, `UpperBoundUtc`, `Status`, `StartedAt`, `EndedAt` | One row per pipeline run. The two upper bounds are captured once at batch start: local time for `LastEditedWhen`, UTC for the temporal `ValidTo` columns. Only one batch can be `Running`. |
| `etl.LoadLog` | `LoadLogID`, `LoadBatchID`, `PackageName`, `TargetObject`, `RowsRead`, `RowsInserted`, `RowsUpdated`, `RowsDeleted`, `Status`, `ErrorMessage`, `StartedAt`, `EndedAt` | One row per step, written by the procedures. |
| `etl.Watermark` | `SourceTable`, `WatermarkColumn`, `LastValueDateTime`, `LastValueBigint`, `UpdatedAt` | Upper bound of the last successful incremental extract per table (14 tables). Date/time watermarks and ID watermarks have separate columns. |
| `etl.Parameter` | `ParameterName`, `ParameterValue`, `Description` | Configurable values: temperature thresholds (section 8) and `SnapshotStartDate`. |

**Procedures** ([`sql/05_etl_procedures.sql`](../sql/05_etl_procedures.sql), 20 procedures). Each one finds the running batch itself, writes its own `etl.LoadLog` row (`Failed` with the error message when it fails) and re-throws the error so the SSIS task fails.

| Procedure | Called by | Does |
| --- | --- | --- |
| `etl.usp_StartBatch @LoadMode` | `00_Master` | Refuses to start if a batch is `Running`; inserts the batch with both upper bounds; returns `LoadBatchID` |
| `etl.usp_BeginExtract @SourceTable` | stage packages, before each data flow | Empties the stage table (sensor tables: removes only readings of batches that did not succeed) and returns `LowerBound`, `UpperBound` and `LastID` as text |
| `etl.usp_EndExtract @SourceTable, @PackageName` | stage packages, after each data flow | Tags new sensor readings with the batch and logs the stage row count |
| `etl.usp_LoadDim*`, `etl.usp_LoadFact*` | packages 20 to 32 | The load sections 20 to 32 of the SQL walkthrough, unchanged |
| `etl.usp_LoadKpiTarget` | `40_Semantic_Prep` | Rebuilds the rows of `dw.KpiTarget` (revenue from the previous year, the other KPIs from the fixed standards in `etl.Parameter`); keeps rows with `IsManual = 1` |
| `etl.usp_Validate` | `90_Validate` | Section 90 as counts per check, logged per check; throws if a FAIL check finds rows |
| `etl.usp_EndBatch` | `00_Master` | Moves every watermark and marks the batch `Succeeded`, in one transaction |
| `etl.usp_FailBatch @ErrorMessage` | `OnError` handler of `00_Master` | Marks the running batch `Failed`; watermarks stay where they were |

## 6. Stage layer

**Extraction pattern.** Every table has its own Sequence Container with three steps:

1. **Begin extract** (Execute SQL `etl.usp_BeginExtract`): empties the stage table and, for incremental and sensor tables, returns the window into container variables `LowerBound`, `UpperBound` and `LastID`. The bounds travel as text (`yyyy-mm-dd hh:mi:ss.fffffff`): SSIS date variables keep only milliseconds, the source columns have 7 decimals.
2. **Load stage** (Data Flow): OLE DB Source → OLE DB Destination (fast load, `TABLOCK`) into `stage.<Schema>_<Table>`. Full tables use a fixed SQL command. Incremental tables use *SQL command from variable*: the variable `SrcQuery` is an expression that puts the bounds into the extraction query, for example `WHERE s.LastEditedWhen > '<LowerBound>' AND s.LastEditedWhen <= '<UpperBound>'`. An expression is used instead of `?` parameters because the pair queries repeat each bound several times.
3. **End extract** (Execute SQL `etl.usp_EndExtract`): logs the row count.

After the whole batch succeeds, `etl.usp_EndBatch` stores the upper bounds as the new watermarks. A failed run leaves them unchanged, so the next run picks up the same delta. The containers of a package have no constraints between them, so SSIS runs them in parallel.

**Header/line pairs.** `Orders`/`OrderLines`, `Invoices`/`InvoiceLines` and `PurchaseOrders`/`PurchaseOrderLines` are extracted as pairs. A header is extracted when it, or any of its lines, changed in the window, and all lines are extracted when their header changed (an `OR EXISTS` on the other table). Without this, a line could reach stage without its header (or the reverse) and the fact join would drop it.

**Extraction pattern (full tables):** truncate and reload. These are small master-data tables, so a full reload is cheaper than tracking changes.

**Sensor tables (exception): append-only.** `stage.Warehouse_ColdRoomTemperatures_Archive` and `stage.Warehouse_VehicleTemperatures` are never truncated. New readings are appended and tagged with `StageLoadBatchID` by `etl.usp_EndExtract`. Before each extract, `etl.usp_BeginExtract` deletes readings left by batches that did not succeed, so a rerun after a failure does not collide with the unique index on the reading ID. Even in Full mode these two tables continue from their watermark. `FactTemperatureHourly` re-aggregates whole hours, so it needs every reading of an hour, not only the latest delta.

| Load type | Watermark | Tables |
| --- | --- | --- |
| Incremental | `LastEditedWhen` | Sales: Orders, OrderLines, Invoices, InvoiceLines, CustomerTransactions · Purchasing: PurchaseOrders, PurchaseOrderLines, SupplierTransactions · Warehouse: StockItemTransactions |
| Incremental | `ValidTo` | Sales.Customers_Archive, Warehouse.StockItems_Archive, Purchasing.Suppliers_Archive |
| Append-only | `ValidTo` | Warehouse.ColdRoomTemperatures_Archive |
| Append-only | `VehicleTemperatureID` | Warehouse.VehicleTemperatures (no `LastEditedWhen` column) |
| Full reload | none | Sales: Customers, CustomerCategories, BuyingGroups, SpecialDeals · Warehouse: StockItems, StockItemStockGroups, StockGroups, StockItemHoldings, Colors, PackageTypes · Purchasing: Suppliers, SupplierCategories · Application: Cities, StateProvinces, Countries, People, DeliveryMethods, PaymentMethods, TransactionTypes |

That is 9 + 3 + 1 + 1 + 19 = 33 stage tables. Orders and order lines are updated after creation (picking), so a delta contains both new and changed rows; the fact procedures must upsert, not only insert.

## 7. Dimension layer

SSIS's built-in *Slowly Changing Dimension* wizard is not used: it works row by row, is slow on larger sets and is hard to maintain. Each dimension is loaded by set-based T-SQL called from an Execute SQL Task.

**Static dimensions (`20_Dim_Static`)**

- `dw.DimDate`: one row per day from 2000-01-01 to 2026-12-31 (9 862 days), plus `19000101` (Unknown) and `99991231` (Not yet). Attributes include day, ISO week, month, quarter, year, year-month, `IsWeekend`, `IsMonthEnd`, `IsQuarterEnd`. Day and month names do not depend on the session language. The fiscal year is the calendar year.
- `dw.DimTime`: one row per hour (0–23) with hour label and day part. Used only by the temperature fact.

**SCD1 dimensions (`21_Dim_Reference`)**

`MERGE` from stage: insert new business keys, overwrite changed attributes (change detection with `EXISTS (SELECT … EXCEPT SELECT …)`, which treats NULLs as equal). Lookups are denormalised into the dimension: for example, `DimCity` carries state/province, sales territory and country, so the model stays a star rather than a snowflake.

**SCD2 dimensions (`22_Dim_History`)**

The source already keeps history in its temporal tables, so versions are taken from there instead of being detected by comparing attributes:

1. Union the current table and its `_Archive` table from stage (`Customers` + `Customers_Archive`).
2. Each source row is one version, identified by (business key, `ValidFrom`). Zero-length versions (`ValidFrom = ValidTo`) are skipped.
3. Join the lookups (category, buying group, city, contact). Simplification: lookup names are the current ones, not the names at the time; they almost never change in this database.
4. `MERGE` on (business key, `ValidFrom`): insert new versions; update `ValidTo` and `IsCurrent` when a version was closed in the source.
5. Compute the day-level range of each version: `RowStartDate` = date of `ValidFrom` (the first version of each key starts at 1900-01-01, so facts older than the first recorded version still find a key); `RowEndDate` = day before the next version starts (last version: 9999-12-31). When two versions start on the same day, the earlier one never matches; facts use the version in force at the end of the day.
6. Versions of the same business key never overlap; `90_Validate` checks it.

`BridgeStockItemGroup` is rebuilt after `DimStockItem`, with one row per stock item version and stock group (current group membership; the source does not version it).

## 8. Fact layer

Facts are also loaded by set-based T-SQL, not by SSIS Lookup transformations. An SCD2 key lookup needs a range condition, which the SSIS Lookup cannot do efficiently. A single T-SQL join can:

```sql
LEFT JOIN dw.DimCustomer c ON c.CustomerID = s.CustomerID
                          AND s.InvoiceDate BETWEEN c.RowStartDate AND c.RowEndDate
```

**Common rules**

- Resolve each surrogate key with the dimension version valid on the fact's date; a missing key gets `-1`.
- Degenerate keys (`InvoiceID`, `OrderID`, …) stay on the fact for drill-through and distinct counts.
- Every row carries `LoadBatchID` and `LoadedAt`.

| Fact | Grain | Load strategy |
| --- | --- | --- |
| `dw.FactSale` | one invoice line | Upsert on `InvoiceLineID`. Promotion (`SpecialDealKey`) matched by rule: deal period and every filter the deal sets |
| `dw.FactOrderLine` | one order line | Upsert on `OrderLineID` (orders change after picking). `IsBackorder` and `HasBackorder` recomputed over the whole fact: `BackorderOrderID` sits on the original order and points to the new one |
| `dw.FactOrderFulfilment` | one order (accumulating snapshot) | Insert new orders; fill invoice and delivery milestones from the first non-credit invoice; recompute lags and flags |
| `dw.FactCustomerTransaction` | one customer transaction | Upsert on `CustomerTransactionID` (finalisation updates the row) |
| `dw.FactPurchaseLine` | one purchase order line | Upsert on `PurchaseOrderLineID` (receipts update the row) |
| `dw.FactSupplierTransaction` | one supplier transaction | Upsert on `SupplierTransactionID` |
| `dw.FactStockMovement` | one stock movement | Insert only (movements are immutable), de-duplicated on `StockItemTransactionID` |
| `dw.FactCustomerBalanceDaily` | one customer × day | Rebuild the window from the earliest transaction or finalisation date touched by the delta up to the data horizon |
| `dw.FactStockDaily` | one stock item × day | Rebuild the window from the earliest movement or invoice date touched by the delta up to the data horizon |
| `dw.FactTemperatureHourly` | one sensor × hour | Re-aggregate the (sensor, hour) pairs that received readings in this batch, from all readings of those hours |

**Snapshot notes**

- Snapshot windows end at the **data horizon** (the last day with source activity, 2016-10-18), not at the batch date. In a live system the horizon would be the batch date; here it avoids ten years of identical rows.
- A Full load starts snapshots at `SnapshotStartDate` (2000-01-01). Source data starts on 2013-01-01, so `FactStockDaily` holds about 1.08 million rows for 2000–2012 with the opening stock and no movements; `FactCustomerBalanceDaily` only starts at each customer's account opening date.
- `FactStockDaily` rebuilds the historical stock on hand as an opening balance plus a running sum of movements. The opening balance is the current `QuantityOnHand` minus the sum of all movements; `90_Validate` checks that the last day matches the source.
- `ReorderLevel`, `TargetStockLevel` and `LastCostPrice` only exist with their current value (the source does not version `StockItemHoldings`).

**Temperature thresholds**

The source stores readings but no acceptable range, so the thresholds were set from food-safety references (regulation plus an early warning level). They live in `etl.Parameter`, are copied to `dw.DimSensor` and classify each reading in `FactTemperatureHourly`:

| Level | Cold room | Vehicles | Counted in | Basis |
| --- | --- | --- | --- | --- |
| Acceptable range | 0 to 5 °C | 1 to 5 °C | outside → `OutOfRangeCount` | UK FSA recommended chilled range 0–5 °C; common HACCP operating range for refrigerated vehicles 1–5 °C |
| Early warning | above 4.5 °C (still in range) | above 4.5 °C | `WarningCount` | Alert before the upper limit is reached |
| Critical | above 8 °C | above 8 °C | `CriticalCount` | UK legal maximum for chilled food in storage and transport |

Profiling of the source: 6 756 039 cold room readings (4 sensors, 2015-12-20 to 2016-10-18) and 126 722 vehicle readings (one vehicle, 2016-01-01 to 2016-10-18), all uniformly distributed between 3.00 and 5.00 °C (average 4.00 °C). The synthetic generator never leaves the range, so `OutOfRangeCount` and `CriticalCount` stay at zero and about 25 % of readings fall in the warning band.

Sources: [FSA, Storing chilled foods at incorrect temperatures](https://www.food.gov.uk/research/behaviour-and-perception/storing-chilled-foods-at-incorrect-temperatures), [University of Warwick, HACCP CCP11 transportation of food](https://warwick.ac.uk/services/healthsafetywellbeing/guidance/foodhygieneandsafety/manual2/hazardanalysis/ccp11_transportation_of_food_v3_05.20.pdf), [Commercial Motor, The cold chain: keeping within the law](https://archive.commercialmotor.com/article/28th-january-1999/41/the-cold-chain-keeping-within-the-law).

## 9. Presentation layer (`rpt`)

One view per dimension, bridge and fact (25 views), for example `rpt.Sale` and `rpt.Customer`, plus `rpt.KpiTarget` and `rpt.DataStatus` (last load, last day with data).

[`sql/10_semantic_layer.sql`](../sql/10_semantic_layer.sql) adjusts the views for Power BI: `rpt.Date` holds only the full years with data (no 1900 and 9999 rows), milestones that have not happened are NULL, `rpt.OrderLine` adds `FirstPickQuantity` and `rpt.OrderFulfilment` adds `IsDue`, `DeliveryStatus` and `DelayBand`. `rpt.Date.IsCompleteMonth` lets monthly charts leave out a month with only some of its days, and `rpt.DataStatus` also returns the checks run and passed by the last load. The views expose additive bases; ratios are calculated in DAX.

| KPI in `dw.KpiTarget` | Definition (by year) | Target |
| --- | --- | --- |
| `REVENUE` | sum of `TotalExcludingTax` | previous year × (1 + `KpiRevenueGrowthPct`), 5 % by default |
| `MARGIN_PCT` | profit / revenue | 50 % |
| `FIRST_PICK_FILL` | units picked on the order date / units ordered | 95 % |
| `FINAL_FILL` | units picked / units ordered | 98 % |
| `BACKORDER_RATE` | customer orders that generated a backorder / customer orders | at most 5 % |
| `ON_TIME` | on-time orders / orders due by the last day with data | 95 % |

Revenue grows on the previous year, so the first year has no target. The other five are fixed standards, the same every year, kept in `etl.Parameter` as `KpiTarget_<KpiCode>` (in percent). A standard copied from the previous year would fall together with the result and hide a slow decline. They are assumptions of this project.

- The views select only analytical columns, rename where it helps the report and hide `LoadBatchID`, `LoadedAt` and technical columns.
- SCD2 dimensions expose the durable business key (`CustomerID`, `StockItemID`, `SupplierID`) for "as it is today" analysis.
- The Power BI login is a member of role `rpt_reader`, which has `SELECT` on schema `rpt` only.
- Changes to `dw` that keep the views stable do not break the report.

## 10. Error handling and restartability

- Each procedure logs its own failure in `etl.LoadLog` and re-throws the error. The `OnError` event handler of `00_Master` (errors of child packages reach it too) calls `etl.usp_FailBatch` with the error description, which marks the batch `Failed`.
- Only one batch can be `Running`. A batch left `Running` by an interrupted debug session must be closed with `EXEC etl.usp_FailBatch` before the next run.
- Steps are idempotent: rerunning a step with the same delta gives the same result (upserts and windowed rebuilds inside a transaction, never blind inserts; `FactStockMovement` de-duplicates on `StockItemTransactionID`, the sensor stage tables on the reading ID).
- Watermarks move only when the whole batch succeeds. A failed run is marked `Failed`, fixed and simply rerun.
- SSIS checkpoints are not needed: idempotent steps make a full rerun safe.

## 11. Validation (`90_Validate`)

| Check | Rule | On failure |
| --- | --- | --- |
| Revenue reconciliation | `FactSale` total and line count by month = source `InvoiceLines` by month | Fail batch |
| Stock reconciliation | `FactStockDaily` stock on hand for the last day = `StockItemHoldings.QuantityOnHand` | Fail batch |
| Unknown members | Count of `-1` keys per fact and dimension role | Warn |
| SCD2 integrity | No overlapping day ranges, exactly one `IsCurrent = 1` per business key | Fail batch |
| Grain uniqueness | No duplicate rows at each fact's declared grain | Fail batch |
| Tax in `ExtendedPrice` | Lines where `TotalIncludingTax ≠ TotalExcludingTax + TaxAmount` | Warn (validates the revenue formula) |
| Invoices per order | Orders with more than one non-credit invoice | Warn (validates the `FactOrderFulfilment` assumption) |
| Backorder flags | `IsBackorder` and `HasBackorder` agree with `BackorderOrderID` | Fail batch |
| KPI targets | Every year after the first has its 6 targets | Warn |

`etl.usp_Validate` writes one `etl.LoadLog` row per check (`TargetObject` = check name, `RowsRead` = offending rows, `Status` = `Passed`, `Failed` or `Warning`). The revenue check reads the source through the linked server `WWI_SRC` (created by the procedures script).

**First Full load (batch 2):** all checks `Passed` with 0 offending rows. The revenue check waited about 2.5 minutes for a memory grant on the Express instance (`RESOURCE_SEMAPHORE`) before it ran; if that keeps happening, aggregate on the source side with `OPENQUERY` instead of joining remote tables.

| Table | Rows after the Full load |
| --- | --- |
| `dw.FactSale` | 256 544 |
| `dw.FactOrderLine` | 260 106 |
| `dw.FactOrderFulfilment` | 82 770 |
| `dw.FactCustomerTransaction` | 109 472 |
| `dw.FactCustomerBalanceDaily` | 885 410 |
| `dw.FactPurchaseLine` | 9 327 |
| `dw.FactSupplierTransaction` | 2 710 |
| `dw.FactStockMovement` | 265 911 |
| `dw.FactStockDaily` | 1 392 872 |
| `dw.FactTemperatureHourly` | 34 364 |

## 12. Deployment and scheduling

1. **Build:** Visual Studio, Build > Rebuild Solution → `bin\Development\WWI_BI_ETL.ispac`.
2. **Deploy:** `python tools/make_deploy_script.py <path-to.ispac>` writes `sql/06_deploy_to_ssisdb.sql`, with the `.ispac` embedded as binary so the SQL Server service account does not need to read the user folder. Run it in SSMS on `DEV`: folder `WWI_BI`, project `WWI_BI_ETL`.
3. **Environment `DEV`** (same script): variables `SourceConnectionString`, `BIConnectionString` and `LoadMode` (`Incremental`), referenced by the project and bound to `CM.cm_WWI_Source.ConnectionString`, `CM.cm_WWI_BI.ConnectionString` and `pLoadMode`. Change a value in the environment instead of redeploying.
4. **Agent job** ([`sql/07_agent_job.sql`](../sql/07_agent_job.sql)): job `WWI_BI - daily load`, one SSIS step that runs `\SSISDB\WWI_BI\WWI_BI_ETL\00_Master.dtsx` with the environment reference, synchronised, logging level Basic; schedule *Daily 02:00*. The step runs as `NT SERVICE\SQLAgent$DEV`; the script also creates its login on `SQLEXPRESS` with `db_datareader` on `WideWorldImporters` (through the linked server, after enabling `rpc out`).
5. **First load:** Full from Visual Studio. Test runs: Incremental from the catalog and from the job.

To run by hand: SSMS > Integration Services Catalogs > SSISDB > WWI_BI > WWI_BI_ETL > `00_Master.dtsx` > Execute, or `EXEC msdb.dbo.sp_start_job N'WWI_BI - daily load'`. Run history: SSISDB report *All Executions* and `etl.LoadBatch` / `etl.LoadLog`.

## 13. Open points

- Memory grant wait of the revenue check on `SQLEXPRESS` (section 11).
- Extend the source data beyond 2016-10-18 with a shorter `DataLoadSimulation` run, to exercise the incremental path with real deltas.
- Power BI semantic model and report on top of the `rpt` views, in a repository of its own.

**Limits of the data (checked on 2026-12-15).** Stock on hand is not explained by the recorded movements (218 of 227 items received 25 569 units and issued 9.7 million), and 9 items hold $1 199 M of purchases against $194 M of revenue. Stock value, turnover, days of cover and supplier spend are therefore not published. The stock check cannot see this, because the opening balance is derived from the same quantity. Receivables aging, supplier delays and price or cost changes have no variation in this data.
