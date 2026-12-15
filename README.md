# Wide World Importers · SQL Server BI pipeline with SSIS

![SQL Server 2025](https://img.shields.io/badge/SQL%20Server-2025-CC2927?logo=microsoftsqlserver&logoColor=white)
![SSIS](https://img.shields.io/badge/SSIS-Project%20deployment%20%C2%B7%20SSISDB-0078D4)
![T-SQL](https://img.shields.io/badge/T--SQL-set--based-243A5E)
![SQL Server Agent](https://img.shields.io/badge/SQL%20Server%20Agent-scheduled%20daily-50E6FF?labelColor=243A5E)
![Python](https://img.shields.io/badge/Python-metadata--driven%20generation-3776AB?logo=python&logoColor=white)
![License: MIT](https://img.shields.io/badge/License-MIT-green)

An end-to-end, production-style **data warehouse on SQL Server**: from Microsoft's *WideWorldImporters* OLTP database to a Kimball star schema with **10 fact tables, 14 dimensions and slowly changing history**. The load is orchestrated by **SSIS**, controlled by an `etl` framework (batches, watermarks, step log), checked by a **validation gate that reconciles the warehouse with the source**, deployed to the **SSISDB catalog** and **scheduled by SQL Server Agent**.

It is built the way a real BI engagement is built. A business briefing comes first, with 20 questions. Then a source-to-target mapping, a design document and a step-by-step SQL walkthrough. The packages come last, and the pipeline is running on a schedule.

---

## At a glance

| | |
| --- | --- |
| **Source** | `WideWorldImporters` (SQL Server 2025 Express): 33 of its 48 tables, from orders and invoices to stock movements and cold-chain sensor readings |
| **Target** | `WWI_BI` (SQL Server 2025 Developer), four schemas: `stage` → `etl` → `dw` → `rpt` |
| **Model** | 10 facts (transaction, accumulating snapshot, periodic snapshot) · 14 dimensions (3 with SCD2 history) · 1 bridge · 27 reporting views · yearly KPI targets |
| **SSIS** | 13 packages, 33 data flows, one master package, project deployment model, SSISDB environment |
| **T-SQL** | 20 stored procedures, all set-based and idempotent |
| **Volume** | ~6.8 million sensor readings · 256,544 invoice lines · 1.39 million daily stock snapshots |
| **Run time** | Full load ≈ 6 minutes · incremental load ≈ 0.5–1.5 minutes (laptop, SQL Server Developer) |
| **Quality** | 10 automated checks; the batch fails, and the watermarks stay put, if a check fails |
| **Operations** | Deployed to SSISDB, daily SQL Server Agent job, every run logged per step |

---

## The business case

**Wide World Importers (WWI)** is Microsoft's reference sample company for SQL Server: a fictitious **wholesale importer and distributor of novelty goods** in the San Francisco Bay Area. Its customers are mainly businesses that resell to individuals: novelty shops, supermarkets, tourist attractions and corporate buyers. The sample database is designed to look like a real operational system. It has **system-versioned temporal tables** (full change history), **row-level security**, in-memory OLTP tables for IoT sensor data and a **data-load simulator** that generates daily activity.

| Area (source schema) | What happens there |
| --- | --- |
| `Sales` | Customers, buying groups, orders and order lines, invoices and invoice lines, customer transactions (invoices, payments, credit notes), special deals |
| `Purchasing` | Suppliers, purchase orders and lines, supplier transactions |
| `Warehouse` | Stock items, stock groups, stock holdings, every stock movement, and the **cold chain**: temperature readings from the chilled room and the delivery vans |
| `Application` | Cities, states, countries, people (employees, salespeople, contacts), delivery and payment methods, transaction types |

The project answers **20 business questions** written as a BI briefing. Some examples:

- *Where is the margin?* Revenue and profit by month, category and territory. Most and least profitable items. The effect of promotions.
- *Where is the cash?* Receivables aging at month end, customers over their credit limit, collection period against agreed terms, stock value and days of cover.
- *How good is the service?* Order cycle time, on-time delivery, backorder and fill rate, supplier lead time and late deliveries.
- *Is the cold chain safe?* Readings outside the food-safety range, per sensor and hour.

→ Full briefing: [docs/business-briefing.md](docs/business-briefing.md)

## Source data and mapping

A BI project is only as good as its understanding of the source. On real engagements this is often a separate workstream, with analysts who map every table, column and relationship before a single package is built. This project works the same way.

- **Data dictionary:** the [Dataedo documentation of WideWorldImporters](https://dataedo.com/samples/html/WideWorldImporters/doc/WideWorldImporters_5/home.html) was the reference for every table, column, key and relationship. It is a very rich public catalogue of the sample.
- **Source-to-target mapping:** [docs/source-table-mapping.xlsx](docs/source-table-mapping.xlsx) covers the 33 tables used, their 440 columns and 98 relationships, plus a question × table matrix that traces each business question to its sources.
- **Profiling before modelling:** for example, the sensor data was profiled first (6.76 M cold room readings, uniformly 3–5 °C). Food-safety references were researched, and the temperature thresholds were then set as configurable parameters (see the [design document](docs/ssis-pipeline-design.md#8-fact-layer)).

Microsoft references: [Wide World Importers overview](https://learn.microsoft.com/sql/samples/wide-world-importers-what-is) · [installation and configuration](https://learn.microsoft.com/sql/samples/wide-world-importers-oltp-install-configure) · [data generation](https://learn.microsoft.com/sql/samples/wide-world-importers-generate-data) · [samples on GitHub](https://github.com/microsoft/sql-server-samples/tree/master/samples/databases/wide-world-importers)

---

## Architecture

```mermaid
flowchart LR
    subgraph SRC["Source instance · SQLEXPRESS"]
        WWI[("WideWorldImporters<br/>OLTP · temporal tables")]
    end
    subgraph BI["BI instance · DEV · database WWI_BI"]
        STG["stage<br/>33 raw tables<br/>full · delta · append-only"]
        DW["dw<br/>14 dimensions · 1 bridge<br/>10 facts"]
        RPT["rpt<br/>27 views"]
        ETL[["etl<br/>LoadBatch · LoadLog<br/>Watermark · Parameter<br/>20 procedures"]]
    end
    PBI(["Power BI<br/>semantic model"])

    WWI -- "SSIS data flows<br/>(extract only)" --> STG
    STG -- "set-based T-SQL<br/>called by SSIS" --> DW
    DW --> RPT
    RPT -- "role rpt_reader" --> PBI
    ETL -. controls .-> STG
    ETL -. controls .-> DW
```

| Layer | Role | Rule |
| --- | --- | --- |
| `stage` | Working copy of the source | Same names and types, no keys, no business rules |
| `etl` | Control: batches, watermarks, step log, parameters, load procedures | Nothing moves forward unless the batch succeeds |
| `dw` | Dimensional model, the single source of truth | Surrogate keys, unknown member `-1`, SCD2, declared grain, lineage on every row |
| `rpt` | Stable interface for reporting | Business-friendly columns, no technical columns, read-only role |

**Why SSIS + T-SQL and not SSIS alone?** SSIS orchestrates, extracts and logs. The modelling runs in set-based T-SQL. The SCD wizard and Lookup transformations of SSIS work row by row and cannot do range lookups, but an SCD2 key lookup is a range join (`fact date BETWEEN RowStartDate AND RowEndDate`), and T-SQL does that in one statement.

## Orchestration

```mermaid
flowchart TB
    S["Start batch<br/>etl.usp_StartBatch"] --> A["10 Stage Application<br/>7 data flows"] & B["11 Stage Sales<br/>10 data flows"] & C["12 Stage Purchasing<br/>6 data flows"] & D["13 Stage Warehouse<br/>10 data flows"]
    A & B & C & D --> D20["20 Dim Static<br/>Date · Time"]
    D20 --> D21["21 Dim Reference<br/>SCD1 dimensions"]
    D21 --> D22["22 Dim History<br/>SCD2 + bridge"]
    D22 --> F30["30 Fact Transaction<br/>6 facts in parallel"]
    F30 --> F31["31 Fact Accumulating<br/>order fulfilment"] & F32["32 Fact Snapshot<br/>3 facts in parallel"]
    F31 & F32 --> S40["40 Semantic Prep<br/>KPI targets"]
    S40 --> V["90 Validate<br/>10 checks"]
    V --> E["End batch<br/>move watermarks"]
    S -. OnError .-> X["etl.usp_FailBatch<br/>batch = Failed, watermarks unchanged"]
```

The same flow, as built in Visual Studio (`00_Master.dtsx`):

<p align="center"><img src="images/00_master_control_flow.png" alt="00_Master control flow in Visual Studio: start batch, four stage packages in parallel, dimensions, facts, KPI targets, validation and end batch" width="820"></p>

Each source table has its own Sequence Container: **Begin extract** (empty the stage table, read the extraction window) → **Data Flow** (OLE DB source to fast-load destination) → **End extract** (log the row count). The containers have no constraints between them, so SSIS runs them in parallel.

## Dimensional model

| Fact | Type | Grain | Answers |
| --- | --- | --- | --- |
| `FactSale` | Transaction | one invoice line | revenue, profit, promotions, price elasticity |
| `FactOrderLine` | Transaction | one order line | backorders, fill rate |
| `FactOrderFulfilment` | Accumulating snapshot | one order, from order to delivery | cycle time, on-time delivery |
| `FactCustomerTransaction` | Transaction | one customer transaction | collection period vs terms |
| `FactCustomerBalanceDaily` | Periodic snapshot | one customer × day | receivables aging, credit limit breaches |
| `FactPurchaseLine` | Transaction | one purchase order line | supplier lead time, late deliveries, cost trend |
| `FactSupplierTransaction` | Transaction | one supplier transaction | supplier spend |
| `FactStockMovement` | Transaction (insert-only) | one stock movement | units in and out by movement type |
| `FactStockDaily` | Periodic snapshot | one stock item × day | stock on hand, turnover, days of cover, reorder alerts |
| `FactTemperatureHourly` | Periodic snapshot (aggregate) | one sensor × hour | cold-chain warnings, out-of-range and critical readings |

Dimensions: **Date** (2000–2026 plus *Unknown* and *Not yet*) · **Time** · **Customer**, **Stock Item**, **Supplier** (*SCD2*) · Employee · City · Delivery Method · Payment Method · Transaction Type · Package Type · Stock Group (through a bridge) · Special Deal · Sensor.

```mermaid
erDiagram
    FactSale }o--|| DimDate : "invoice date"
    FactSale }o--|| DimCustomer : "customer (SCD2)"
    FactSale }o--|| DimCustomer : "bill-to customer"
    FactSale }o--|| DimStockItem : "stock item (SCD2)"
    FactSale }o--|| DimEmployee : salesperson
    FactSale }o--|| DimCity : "delivery city"
    FactSale }o--|| DimDeliveryMethod : "delivery method"
    FactSale }o--|| DimPackageType : "package type"
    FactSale }o--|| DimSpecialDeal : promotion
    DimStockItem ||--o{ BridgeStockItemGroup : "belongs to"
    BridgeStockItemGroup }o--|| DimStockGroup : "group"
```

The [design document](docs/ssis-pipeline-design.md) has the full bus matrix and load strategy, and the [interactive presentation](https://htmlpreview.github.io/?https://github.com/daniel-guarino/wwi-bi-sqlserver-ssis/blob/main/docs/presentations/pipeline-and-star-model.html) draws the star of every fact.

---

## Engineering decisions

These are the details that make the difference between a demo and a pipeline someone can run every day.

- **History comes from the source.** WWI keeps every version of customers, stock items and suppliers in system-versioned temporal tables. The SCD2 dimensions are built from `current ∪ _Archive` instead of comparing attributes, so the history is exact. Each version gets a day range (`RowStartDate` to `RowEndDate`). The first version starts in 1900, so older facts still find a key, and a fact joins to the version in force on its date.
- **One frozen window per batch.** Upper bounds are captured once, when the batch starts: local time for `LastEditedWhen` and UTC for temporal `ValidTo`. That way headers and lines are cut at the same instant. Watermarks move only in `etl.usp_EndBatch`, after validation passes.
- **Header and line pairs.** An order is extracted when it changed *or* when one of its lines changed, and the reverse, with an `OR EXISTS`. A late picking update never leaves a line without its header.
- **No lost precision.** Extraction bounds travel from T-SQL to SSIS as text (`yyyy-mm-dd hh:mi:ss.fffffff`). SSIS date variables stop at milliseconds, while the source has 7 decimals, and that difference would silently drop or repeat rows.
- **Append-only sensors with safe reruns.** The 6.8 M sensor readings are never truncated. Readings left by a failed batch are removed before the next extract, so a rerun cannot hit the unique index.
- **Idempotent everything.** Steps upsert on the grain key, rebuild snapshot windows inside a transaction and de-duplicate insert-only facts. A failed batch is marked `Failed` by the `OnError` handler and simply rerun, with no checkpoints and no manual clean-up.
- **Validation gate.** Every batch reconciles revenue by month with the source, through a linked server, and checks the final stock against `StockItemHoldings`. It also checks SCD2 integrity (no overlapping versions, one current version) and grain uniqueness. Any FAIL stops the batch before the watermarks move.
- **Unknown members and special dates.** A missing match becomes key `-1`, so totals still reconcile. Date keys are `yyyymmdd`; `19000101` means unknown and `99991231` means "not yet" for milestones of the accumulating snapshot.
- **Snapshots stop at the data horizon.** Daily snapshots end on the last day with activity in the source, not on today's date, so the history is not padded with identical rows.
- **Metadata-driven packages.** The 33 data flows are not drawn by hand. [`tools/gen_ssis.py`](tools/gen_ssis.py) generates them from the stage DDL and the extraction queries, with column metadata, variables, expressions and layout. [`tools/gen_procs.py`](tools/gen_procs.py) wraps the reviewed SQL walkthrough into the stored procedures. Changing a table means changing one query, not 30 clicks in a designer.
- **Configuration, not code.** Load mode and connection strings live in an SSISDB **environment**. Temperature thresholds and the snapshot start date live in `etl.Parameter`.
- **Secure by default.** Windows authentication, packages with `DontSaveSensitive`, a least-privilege login for the Agent on the source (`db_datareader`) and a read-only `rpt_reader` role for reporting.

## Data quality

| Check | Rule | Severity | First Full load |
| --- | --- | --- | --- |
| Revenue reconciliation | `FactSale` = source invoice lines, by month (total and count) | FAIL | ✅ 0 differences |
| Stock reconciliation | last `FactStockDaily` day = `StockItemHoldings.QuantityOnHand` | FAIL | ✅ 0 differences |
| SCD2 overlaps | no overlapping day ranges per business key | FAIL | ✅ 0 |
| SCD2 current version | exactly one current version per business key | FAIL | ✅ 0 |
| Grain uniqueness | no duplicate grain keys in the facts | FAIL | ✅ 0 |
| Unknown members | `-1` keys per fact and role | WARN | ✅ 0 |
| Tax assumption | total incl. tax = total excl. tax + tax | WARN | ✅ 0 |
| One invoice per order | assumption behind the accumulating snapshot | WARN | ✅ 0 |
| Backorder flags | `IsBackorder` / `HasBackorder` agree with `BackorderOrderID` | FAIL | added later · ✅ 0 in batch 6 |
| KPI targets | every year after the first has its 6 targets | WARN | added later · ✅ 0 in batch 6 |

Every check is written to `etl.LoadLog`, with its name, the offending row count and its status.

## KPI layer for Power BI

`sql/10_semantic_layer.sql` prepares what the semantic model needs, and each number has one place where it is calculated:

| Where | What | Why |
| --- | --- | --- |
| `dw` / `rpt` | Additive bases at the grain of the fact, such as `FirstPickQuantity`, `IsDue` and `DeliveryStatus` | They can be summed under any filter |
| `dw.KpiTarget` | Yearly targets for 6 KPIs, loaded by package `40_Semantic_Prep`: revenue +5 % on the previous year, and five fixed standards from `etl.Parameter`. A target set by hand (`IsManual = 1`) is never overwritten | The source has no targets |
| DAX | Ratios, year over year, actual against target | A stored percentage cannot be summed or averaged correctly |

**Why fixed standards.** The first version copied each ratio from the previous year. The final fill rate fell every year (98.1 %, 96.6 %, 95.2 %, 94.8 %) and the target fell with it, so the decline looked almost on target. The standards are now the same for every year: margin 50 %, first-pick fill 95 %, final fill 98 % (the level of 2013), on-time delivery 95 % and at most 5 % of orders split by a backorder. They are assumptions of this project, not figures published by the sample.

The report is in its own repository: [wwi-bi-powerbi](https://github.com/daniel-guarino/wwi-bi-powerbi).

<p align="center"><a href="https://github.com/daniel-guarino/wwi-bi-powerbi"><img src="images/power_bi_executive.png" alt="Executive page of the Power BI report: revenue, margin and service KPIs against their targets" width="820"></a></p>

## What this data can and cannot answer

Before any dashboard, each KPI was tested against the loaded data and against the source code of Microsoft's data simulator. Reconciling with the source proves that the load is right, not that the source makes sense.

| Finding | Evidence | Decision |
| --- | --- | --- |
| `Orders.BackorderOrderID` works the opposite way to its documented description: it sits on the original order and points to the new one | 8,498 orders point to a newer order, 0 to an older one | Flags corrected in the load and protected by a FAIL check |
| Recorded movements do not explain the stock on hand | 218 of 227 items received 25,569 units and issued 9.7 million | No stock value, turnover or days of cover in the report |
| Purchases are distorted | 9 items hold $1,199 M of purchases, against $194 M of total revenue | No supplier spend in the report |
| Some questions have no signal | Every invoice is paid after 1 day; no late purchase line; no price or cost change | Documented here instead of shown as flat charts |
| Fulfilment has a real story | Orders picked on the order date: 100 % on time, in 1 day. Picked later: 0 % on time, 75 days on average | First-pick fill rate, backorder rate and on-time delivery become the core service KPIs |
| The service problem has one cause | In 2016, 1,949 of the 1,956 orders not on time were short of at least one of the same nine items at the first pick; the other 218 items are almost never short | The report leads with those nine items |

## Results

Rows after the first Full load, from 2013-01-01 to 2016-10-18 of simulated activity:

| Fact | Rows |
| --- | ---: |
| `FactSale` | 256,544 |
| `FactOrderLine` | 260,106 |
| `FactOrderFulfilment` | 82,770 |
| `FactCustomerTransaction` | 109,472 |
| `FactCustomerBalanceDaily` | 885,410 |
| `FactPurchaseLine` | 9,327 |
| `FactSupplierTransaction` | 2,710 |
| `FactStockMovement` | 265,911 |
| `FactStockDaily` | 1,392,872 |
| `FactTemperatureHourly` | 34,364 |

| Run | Mode | Started from | Duration | Result |
| --- | --- | --- | --- | --- |
| Batch 2 | Full | Visual Studio | ≈ 6 min | Succeeded, 8/8 checks passed |
| Batch 3 | Incremental | SSISDB catalog | ≈ 1.5 min | Succeeded |
| Batch 4 | Incremental | SQL Server Agent job | 47 s | Succeeded |
| Batch 5 | Incremental | Visual Studio | ≈ 3 min, about 100 s of it waiting for a memory grant (since fixed) | Succeeded, 10/10 checks passed |
| Batch 6 | Incremental | SQL Server Agent job | 31 s | Succeeded, 10/10 checks passed |
| Batch 7 | Incremental | SQL Server Agent job | under 1 min | Succeeded, 10/10 checks passed, fixed KPI standards loaded |

---

## Repository layout

```
├── images/                       screenshots of the packages and the report
├── docs/
│   ├── business-briefing.md          20 business questions, sources and grain
│   ├── ssis-pipeline-design.md       architecture, layers, load patterns, validation, deployment
│   ├── source-table-mapping.xlsx     33 tables · 440 columns · 98 relationships · question matrix
│   └── presentations/                two interactive HTML decks (business areas; pipeline and model)
├── sql/
│   ├── 00_04_setup.sql               database, schemas, control tables, stage, dw, rpt views
│   ├── 05_etl_procedures.sql         the 20 etl.usp_* procedures called by SSIS
│   ├── 07_agent_job.sql              SQL Server Agent job + least-privilege source login
│   ├── 10_semantic_layer.sql         KPI target table and the rpt views adjusted for Power BI
│   └── walkthrough/                  every step of the pipeline as plain, commented T-SQL
├── ssis/
│   ├── WWI_BI_ETL.slnx
│   └── WWI_BI_ETL/                   SSIS project: 13 packages, 2 connection managers, parameters
└── tools/
    ├── gen_ssis.py                   generates the .dtsx packages from the DDL and the extraction queries
    ├── gen_procs.py                  generates 05_etl_procedures.sql from the walkthrough
    ├── gen_stage.py                  generated the stage DDL and extraction queries from the data dictionary
    └── make_deploy_script.py         builds the SSISDB deployment script from the .ispac
```

## How to run it

**Prerequisites:** SQL Server 2025 (Developer or higher for SSIS and Agent), with the [WideWorldImporters backup](https://github.com/microsoft/sql-server-samples/releases/tag/wide-world-importers-v1.0) restored on the source instance. You also need SSMS and Visual Studio with *SQL Server Integration Services Projects 2022+*. Instance names in the scripts: source `localhost\SQLEXPRESS`, target `localhost\DEV`.

1. **Create the warehouse.** Run [`sql/00_04_setup.sql`](sql/00_04_setup.sql), then [`sql/05_etl_procedures.sql`](sql/05_etl_procedures.sql) and [`sql/10_semantic_layer.sql`](sql/10_semantic_layer.sql), on the target.
2. **Open and build.** Open [`ssis/WWI_BI_ETL.slnx`](ssis) in Visual Studio and adjust the two connection managers if your instance names differ. Then *Build → Rebuild Solution*.
3. **First load.** Set `pLoadMode = Full` and run `00_Master.dtsx`.
4. **Deploy.** Run `python tools/make_deploy_script.py` and execute the generated `sql/06_deploy_to_ssisdb.sql`. It creates the folder, the project, the `DEV` environment and the parameter bindings.
5. **Schedule.** Run [`sql/07_agent_job.sql`](sql/07_agent_job.sql). The job `WWI_BI - daily load` runs every day at 02:00.
6. **Monitor.** Use `SELECT * FROM etl.LoadBatch` and `etl.LoadLog`, or the SSISDB *All Executions* report.

Prefer to understand before running? [`sql/walkthrough/`](sql/walkthrough) runs the whole pipeline as plain queries, section by section, with a CHECK query after each step.

## Documentation

- [Business briefing](docs/business-briefing.md): the 20 questions, their sources and grain, and how the project creates value
- [SSIS pipeline design](docs/ssis-pipeline-design.md): layers, conventions, load patterns, SCD2, facts, validation and deployment
- [Source-to-target mapping](docs/source-table-mapping.xlsx)
- Interactive presentations, which open in the browser:
  - [WideWorldImporters inside out](https://htmlpreview.github.io/?https://github.com/daniel-guarino/wwi-bi-sqlserver-ssis/blob/main/docs/presentations/wideworldimporters-inside-out.html): the business areas and how data flows between them
  - [Pipeline and star model](https://htmlpreview.github.io/?https://github.com/daniel-guarino/wwi-bi-sqlserver-ssis/blob/main/docs/presentations/pipeline-and-star-model.html): one batch step by step, the bus matrix and the star of each fact, the KPI targets and the Power BI report

## Roadmap

- Fiscal calendar. WWI's financial year starts on 1 November; the current `DimDate` uses the calendar year.
- Extend the source data with the WWI data-load simulator, to exercise the incremental path with real daily deltas
- CI: build the `.ispac` and deploy it to SSISDB from a pipeline

## License and credits

Code and documents: [MIT](LICENSE) © 2026 Daniel Guarino.
The WideWorldImporters sample database is © Microsoft and published under the MIT license in [microsoft/sql-server-samples](https://github.com/microsoft/sql-server-samples). The data dictionary used for the mapping is the public [Dataedo sample documentation](https://dataedo.com/samples/html/WideWorldImporters/doc/WideWorldImporters_5/home.html).
