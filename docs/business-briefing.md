# BI project briefing: Wide World Importers

2026-12-13 · Daniel Guarino

## Executive summary

The project builds a dimensional model and a set of reports on top of the WideWorldImporters transactional database, to answer 20 business questions across sales, purchasing, inventory and cash management. Today the company has the data, but every answer requires a hand-written SQL query against operational tables.

The expected value comes from three fronts: understanding where the margin is, freeing cash tied up in inventory and receivables, and measuring service levels to customers and from suppliers. Designing the fact-dimension model is the project team's job; this briefing provides the questions, the sources and the grain of each one.

## Business context

Wide World Importers is a fictitious importer and wholesale distributor of novelty goods, based in the San Francisco Bay Area. It sells mainly to resellers (specialty stores, supermarkets, computer stores and tourist attraction shops), some of them organised in buying groups, and also to individuals through its website.

Operations rest on two cycles linked by the warehouse:

- **Sales (order-to-cash):** customer order, picking in the warehouse, invoice, stock issue, payment received.
- **Purchasing (procure-to-pay):** stock below minimum, purchase order to the supplier, receipt, stock receipt, payment.

There are also chilled items, stored in a cold room and delivered in vans fitted with temperature sensors. The cold chain is therefore an operational risk in its own right.

## Objectives and business value

Each area gains a concrete decision that is made today without consolidated figures. The project does not promise financial targets: it first measures the current situation, so that management can set targets afterwards.

| Area | Decision that gains support | How it creates value | Main indicators |
| --- | --- | --- | --- |
| Executive management | Where to invest: which customers, items and regions bring margin | Commercial focus on the most profitable segments | Revenue, gross profit, margin % |
| Sales | Which salespeople, buying groups and promotions work | Promotions and sales effort with measured return | Revenue per salesperson, average order value, promotion effect |
| Operations and warehouse | How much to replenish and when, where stock-outs happen | Fewer stock-outs and less idle stock | Fill rate, backorders, days of cover, turnover |
| Logistics | Which methods and routes deliver on time | Better customer service level | Delivery lead time, % on-time deliveries |
| Purchasing | Which suppliers deliver and at what cost | Negotiation backed by lead-time and price data | Spend per supplier, lead time, delays, cost trend |
| Finance | Who pays late and how much cash is tied up | Faster collections, tighter credit control | Outstanding balance, aging, days sales outstanding |
| Quality | Whether the cold chain is under control | Fewer losses of chilled product | % of readings out of range per device |

## Scope, sources and period

The single source is the WideWorldImporters transactional database on the local instance `localhost\SQLEXPRESS`. Data runs from 2013-01-01 to 2016-05-31 (73,595 orders in `Sales.Orders`). Running `DataLoadSimulation.PopulateDataToCurrentDate` extends it to the current date, if needed.

**In scope**

- The `Sales`, `Purchasing`, `Warehouse` and `Application` schemas, plus the `_Archive` tables for master-data history.
- A dimensional model in its own target database, loaded with T-SQL or SSIS, and a Power BI reporting layer.

**Out of scope**

- The `WideWorldImportersDW` database. It serves only as an answer key to compare the model against once it is finished.
- The `Integration` schema as an extraction shortcut: the load logic is built by the team.
- The `Website` schema, since it holds only views and procedures over the same tables.

**Useful starting points**

- The sales territory is in `Application.StateProvinces.SalesTerritory`. It links to the customer through `Customers.DeliveryCityID` → `Cities` → `StateProvinces`.
- Salespeople, employees and contacts all live in `Application.People`, distinguished by flags.
- Tables marked System-Versioned keep old versions in the `_Archive` tables, with `ValidFrom` and `ValidTo`.

## The 20 business questions

Each question lists the tables its data comes from and the grain of the fact that answers it, that is, what one row represents. Questions with the same grain and the same sources can share a fact; working out which ones is part of the exercise.

| # | Question | Area | Source tables | Grain (one row =) |
| --- | --- | --- | --- | --- |
| 1 | What are revenue, gross profit and quantity sold by month, customer category and sales territory? | Executive | Sales.Invoices, Sales.InvoiceLines, Sales.Customers, Sales.CustomerCategories, Application.Cities, Application.StateProvinces | One invoice line (item × invoice) |
| 2 | Which items and stock groups bring the most profit, and which have the lowest margin? | Executive | Sales.InvoiceLines, Warehouse.StockItems, Warehouse.StockItemStockGroups, Warehouse.StockGroups | One invoice line |
| 3 | How does each salesperson perform per quarter: revenue, number of orders and average order value? | Sales | Sales.Invoices, Sales.InvoiceLines, Sales.Orders, Application.People | One invoice line; order count at order level |
| 4 | Do buying-group customers buy more, and at what margin, than independent customers? | Sales | Sales.InvoiceLines, Sales.Invoices, Sales.Customers, Sales.BuyingGroups | One invoice line |
| 5 | What effect do promotions have on quantity sold and on the margin of the items they cover? | Sales | Sales.SpecialDeals, Sales.InvoiceLines, Sales.Invoices, Warehouse.StockItems | One invoice line, matched to the promotion valid on the invoice date |
| 6 | What percentage of orders generate a backorder, by item and by month? | Operations | Sales.Orders (BackorderOrderID), Sales.OrderLines | One order line |
| 7 | What is the fill rate, i.e. quantity picked versus quantity ordered, by item and by customer? | Operations | Sales.OrderLines (Quantity, PickedQuantity), Sales.Orders | One order line |
| 8 | How many days pass between order, picking completion, invoice and delivery? | Logistics | Sales.Orders (OrderDate, PickingCompletedWhen), Sales.Invoices (InvoiceDate, ConfirmedDeliveryTime) | One order, with several dates (accumulating snapshot) |
| 9 | What percentage of deliveries arrive by the expected date, by delivery method and by city? | Logistics | Sales.Orders (ExpectedDeliveryDate), Sales.Invoices, Application.DeliveryMethods, Application.Cities | One invoice |
| 10 | What is the average collection period per customer, compared with the agreed payment terms? | Finance | Sales.CustomerTransactions (TransactionDate, FinalizationDate), Sales.Customers (PaymentDays) | One customer transaction |
| 11 | What is the outstanding balance per customer at each month end, by aging bucket? | Finance | Sales.CustomerTransactions, Sales.Customers | One customer × month end (periodic snapshot) |
| 12 | Which customers exceed their credit limit, and what was the limit on each date? | Finance | Sales.Customers, Sales.Customers_Archive, Sales.CustomerTransactions | One customer × day (snapshot), with the limit valid on that date |
| 13 | How much is spent per supplier and per supplier category each month, and how concentrated is spend in the largest ones? | Purchasing | Purchasing.SupplierTransactions, Purchasing.Suppliers, Purchasing.SupplierCategories | One supplier transaction |
| 14 | Which suppliers deliver on time, and what is the actual lead time versus the expected one? | Purchasing | Purchasing.PurchaseOrders (OrderDate, ExpectedDeliveryDate), Purchasing.PurchaseOrderLines (LastReceiptDate, ReceivedOuters) | One purchase order line |
| 15 | How does the purchase cost of each item change over time? | Purchasing | Purchasing.PurchaseOrderLines (ExpectedUnitPricePerOuter), Warehouse.StockItemHoldings (LastCostPrice), Warehouse.StockItems | One purchase order line |
| 16 | What is the stock of each item at each month end, and what is its turnover? | Operations | Warehouse.StockItemTransactions, Warehouse.StockItemHoldings, Sales.InvoiceLines | One item × month end (periodic snapshot derived from movements) |
| 17 | Which items are below the reorder point, and how many days of sales does current stock cover? | Operations | Warehouse.StockItemHoldings (QuantityOnHand, ReorderLevel, TargetStockLevel), Sales.InvoiceLines | One item × day (snapshot) |
| 18 | How many units come in and go out by movement type, item and month? | Operations | Warehouse.StockItemTransactions, Application.TransactionTypes | One stock movement |
| 19 | What percentage of the time are the cold room and each van outside the temperature range? | Quality | Warehouse.ColdRoomTemperatures_Archive, Warehouse.VehicleTemperatures | One sensor reading; aggregate by sensor × hour |
| 20 | When an item's selling price changed, did the volume sold change too? | Sales | Warehouse.StockItems, Warehouse.StockItems_Archive, Sales.InvoiceLines | One invoice line, linked to the item version valid on that date |

Before modelling, check in the data: whether `InvoiceLines.ExtendedPrice` includes tax, which values `ColdRoomTemperatures` holds outside the `_Archive` table, and where the actual delivery date is filled in.

## Guidelines for modelling from the grain

The grain is decided before choosing measures or dimensions. These rules help move from the table above to the model without a ready-made answer.

1. **State the grain in one sentence.** For example: "one row per item on each invoice line". Everything that goes into the fact must be true at that level.
2. **Do not mix levels in the same fact.** Invoice header values, such as the delivery cost, are not repeated on every line. Either they are allocated by an explicit rule, or they go into another fact.
3. **Tell the three fact types apart.** There is the transaction fact (one event), the periodic snapshot (the state at the end of each period) and the accumulating snapshot (a process with several dates filled in over time). Questions 8, 11, 16 and 17 are not transaction facts.
4. **Know what is additive.** Quantities and amounts add up across all dimensions. Balances and stock levels do not add up over time. Percentages and margins are calculated, never summed.
5. **Find the dimensions in the word "by".** "By month, by customer, by territory" points to the candidate dimensions. When the same dimension appears in several questions, it should be shared (conformed).
6. **Decide the history of each dimension.** The `_Archive` tables make it possible to keep versions (type 2) for customers, suppliers and items. Questions 12 and 20 require knowing the value valid on a given date.
7. **Handle the several dates of one event.** An order has an order date, a picking date, an invoice date and a delivery date. Each is a different role of the same date dimension.
8. **Validate against the source.** The total of each fact, by month, must match the total calculated directly from the source tables.

Once the model is finished, comparing it with `WideWorldImportersDW` shows where the choices match Microsoft's and where they differ.

## Deliverables and work plan

The project moves through five sequential phases. Each one ends with a verifiable deliverable.

1. **Data discovery.** Profile the source tables: volumes, nulls, keys, date ranges and the open questions listed above. Deliverable: profiling note.
2. **Dimensional model.** Bus matrix (facts × dimensions), grain statement for each fact and model diagram. Deliverable: design approved before any load.
3. **Load (ETL).** Target database, dimension and fact tables, initial load and incremental logic, in T-SQL or SSIS. Deliverable: loads that run end to end without intervention.
4. **Semantic model and reports.** Star-schema Power BI model, DAX measures for the indicators and one report per area. Deliverable: the 20 questions answered in the report.
5. **Validation and handover.** Reconciliation of totals with the source, performance tests and documentation. Deliverable: data dictionary and signed-off reconciliation checklist.

- [ ] Profiling note
- [ ] Bus matrix and grain of each fact
- [ ] Dimensional model diagram
- [ ] Load scripts or packages
- [ ] Power BI model with measures
- [ ] Reports per area
- [ ] Reconciliation and data dictionary

## Success criteria, risks and assumptions

The project is complete when the 20 questions are answered in the report and the totals match the source.

**Success criteria**

- Every question is answered in Power BI without ad hoc SQL.
- Revenue, quantities and balances by month match the source (zero difference, or an explained one).
- Each fact has its grain stated in writing, and no measure mixes levels.
- An incremental load adds a new day of data without reloading everything.

| Risk | Effect | Mitigation |
| --- | --- | --- |
| Data stops at 2016-05-31 | Analyses unrelated to the current calendar | Run DataLoadSimulation to generate data up to today, with a backup first |
| Long simulation on SQL Express | Hours of processing and a growing database | Reduce orders per day or simulate in blocks of years |
| Ambiguous definitions (revenue with or without tax, reference date of the sale) | Different numbers for the same question | Fix each definition in the data dictionary before phase 4 |
| Very high sensor volume | Heavy fact and slow reports | Aggregate by hour at load time and keep the detail only if needed |
| Synthetic data | Patterns more regular than in a real business | Treat conclusions as a method exercise, not as results |

**Assumptions**

- The fictitious company uses the calendar year as its fiscal year; if not, the date dimension is adjusted.
- Amounts are in US dollars, the database's currency.
- The project runs on a single local instance, with no row-level security requirements in the BI model.
