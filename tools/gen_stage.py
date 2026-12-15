"""Generates sections 02 (stage DDL), 11 (source extraction queries) and 12 (manual
stage load through a linked server) from the Dataedo crawl, so column names and types
match the source exactly."""
import json, re, sys

data = json.load(open(sys.argv[1]))["data"]

def clean(s):
    s = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", s)
    s = s.replace("\\_", "_").replace("\\[", "[").replace("\\]", "]")
    return re.sub(r"\s+", " ", re.sub(r"<br>\s*", " ", s)).strip()

cols = {}
for p in data:
    m = re.search(r"/tables/([A-Za-z]+)_(.+)_(\d+)\.html$", p["metadata"]["sourceURL"])
    full = f"{m.group(1)}.{m.group(2)}"
    md = p["markdown"]
    j = md.find("\nColumns\n", md.find("# " + full.replace("_", "\\_")))
    end = md.find("\nRelations\n", j)
    if end < 0:
        end = md.find("\nUnique keys\n", j)
    out = []
    for l in md[j:end].splitlines():
        mm = re.match(r"^\|\s*[^|]*\|\s*(\d+)\s*\|([^|]*)\|([^|]*)\|([^|]*)\|", l)
        if mm:
            out.append((clean(mm.group(3)), clean(mm.group(4))))
    cols[full] = out

# Columns not needed for BI (binary, JSON settings, secrets, addresses, free text, geography).
EXCLUDE = {"Location", "Border", "DeliveryLocation", "Photo", "HashedPassword", "UserPreferences",
           "CustomFields", "OtherLanguages", "SearchName", "SearchDetails", "Tags", "MarketingComments",
           "InternalComments", "Comments", "DeliveryInstructions", "ReturnedDeliveryData", "FullSensorData",
           "CompressedSensorData", "IsCompressed", "BankAccountName", "BankAccountBranch", "BankAccountCode",
           "BankAccountNumber", "BankInternationalCode", "LogonName", "IsExternalLogonProvider",
           "IsPermittedToLogon", "IsSystemUser", "PhoneNumber", "FaxNumber", "EmailAddress", "WebsiteURL",
           "DeliveryAddressLine1", "DeliveryAddressLine2", "PostalAddressLine1", "PostalAddressLine2",
           "PostalPostalCode", "PostalCityID", "DeliveryRun", "RunPosition", "CustomerPurchaseOrderNumber",
           "CreditNoteReason", "ConfirmedReceivedBy", "Description", "LastEditedBy"}

# (source table, load type, watermark column)  -- order = package order 10..13
TABLES = [
 ("Application.Cities", "Full", None), ("Application.StateProvinces", "Full", None),
 ("Application.Countries", "Full", None), ("Application.People", "Full", None),
 ("Application.DeliveryMethods", "Full", None), ("Application.PaymentMethods", "Full", None),
 ("Application.TransactionTypes", "Full", None),
 ("Sales.Customers", "Full", None), ("Sales.CustomerCategories", "Full", None),
 ("Sales.BuyingGroups", "Full", None), ("Sales.SpecialDeals", "Full", None),
 ("Sales.Customers_Archive", "Incremental", "ValidTo"),
 ("Sales.Orders", "Incremental", "LastEditedWhen"), ("Sales.OrderLines", "Incremental", "LastEditedWhen"),
 ("Sales.Invoices", "Incremental", "LastEditedWhen"), ("Sales.InvoiceLines", "Incremental", "LastEditedWhen"),
 ("Sales.CustomerTransactions", "Incremental", "LastEditedWhen"),
 ("Purchasing.Suppliers", "Full", None), ("Purchasing.SupplierCategories", "Full", None),
 ("Purchasing.Suppliers_Archive", "Incremental", "ValidTo"),
 ("Purchasing.PurchaseOrders", "Incremental", "LastEditedWhen"),
 ("Purchasing.PurchaseOrderLines", "Incremental", "LastEditedWhen"),
 ("Purchasing.SupplierTransactions", "Incremental", "LastEditedWhen"),
 ("Warehouse.StockItems", "Full", None), ("Warehouse.StockItemStockGroups", "Full", None),
 ("Warehouse.StockGroups", "Full", None), ("Warehouse.StockItemHoldings", "Full", None),
 ("Warehouse.Colors", "Full", None), ("Warehouse.PackageTypes", "Full", None),
 ("Warehouse.StockItems_Archive", "Incremental", "ValidTo"),
 ("Warehouse.StockItemTransactions", "Incremental", "LastEditedWhen"),
 ("Warehouse.ColdRoomTemperatures_Archive", "Append", "ValidTo"),
 ("Warehouse.VehicleTemperatures", "Append", "VehicleTemperatureID"),
]
assert len(TABLES) == 33
APPEND_ID = {"Warehouse.ColdRoomTemperatures_Archive": "ColdRoomTemperatureID",
             "Warehouse.VehicleTemperatures": "VehicleTemperatureID"}
# header/line pairs: extract a header when any of its lines changed, and all lines of a changed header
PAIRS = {
 "Sales.Orders": ("Sales.OrderLines", "OrderID"), "Sales.OrderLines": ("Sales.Orders", "OrderID"),
 "Sales.Invoices": ("Sales.InvoiceLines", "InvoiceID"), "Sales.InvoiceLines": ("Sales.Invoices", "InvoiceID"),
 "Purchasing.PurchaseOrders": ("Purchasing.PurchaseOrderLines", "PurchaseOrderID"),
 "Purchasing.PurchaseOrderLines": ("Purchasing.PurchaseOrders", "PurchaseOrderID"),
}

def kept(t):
    return [(n, ty) for n, ty in cols[t] if n not in EXCLUDE]

def stage_name(t):
    s, n = t.split(".")
    return f"stage.{s}_{n}"

def sqltype(ty):
    ty = ty.replace("(MAX)", "(max)")
    return ty

out = []
A = out.append

# ---------------- 02 stage DDL ----------------
A("""/* =====================================================================================
   02  [TARGET]  Stage tables  (one-off)
   -------------------------------------------------------------------------------------
   One table per source table: stage.<SourceSchema>_<SourceTable>.
   - Same column names and data types as the source (taken from the Dataedo dictionary).
   - Columns with no BI use are left out: photos, passwords, JSON settings, geography
     borders and locations, free-text comments, phone/fax/e-mail, address lines, bank details.
   - No keys, no constraints, all columns NULL-able: stage only lands data.
   - "Full" and "Incremental" tables are TRUNCATED before every load (they hold one load).
   - The two sensor tables are APPEND-ONLY (exception): FactTemperatureHourly re-aggregates
     whole hours, so it needs every reading of an hour, not only the latest delta.
     They carry StageLoadBatchID to know which readings arrived in which batch.
   ===================================================================================== */
USE WWI_BI;
GO""")
for t, lt, wm in TABLES:
    k = kept(t)
    lines = [f"    {n:<28} {sqltype(ty)} NULL" for n, ty in k]
    extra = ""
    if lt == "Append":
        lines.append(f"    {'StageLoadBatchID':<28} int NULL")
    excl = [n for n, _ in cols[t] if n in EXCLUDE]
    A(f"\n-- {t}  ({lt}{', watermark ' + wm if wm else ''})" + (f"\n-- left out: {', '.join(excl)}" if excl else ""))
    A(f"IF OBJECT_ID(N'{stage_name(t)}') IS NULL\nCREATE TABLE {stage_name(t)} (\n" + ",\n".join(lines) + "\n);")
    if lt == "Append":
        A(f"IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_{stage_name(t).replace('.', '_')}_ID')\n"
          f"    CREATE UNIQUE CLUSTERED INDEX IX_{stage_name(t).replace('.', '_')}_ID ON {stage_name(t)} ({APPEND_ID[t]});")
A("""GO

-- CHECK: 33 stage tables
SELECT COUNT(*) AS StageTables FROM sys.tables WHERE SCHEMA_NAME(schema_id) = N'stage';
GO
""")
open(sys.argv[2], "w").write("\n".join(out))

# ---------------- 11 source extraction ----------------
out = []
A = out.append
A("""/* =====================================================================================
   11  [SOURCE]  Extraction queries  (every batch)
   -------------------------------------------------------------------------------------
   Run on localhost\\SQLEXPRESS, database WideWorldImporters.
   These are exactly the OLE DB Source queries of the SSIS stage data flows (packages
   10_Stage_Application .. 13_Stage_Warehouse). In SSIS the variables below are "?"
   parameters mapped from SSIS variables filled in section 10:

     @LowerBound     = etl.Watermark.LastValueDateTime for the table
                       (1900-01-01 in a Full load or when the watermark is NULL)
     @UpperBound     = etl.LoadBatch.UpperBoundLocal   (compared with LastEditedWhen)
     @LowerBoundUtc / @UpperBoundUtc                   (compared with ValidTo, UTC)
     @LastVehicleTemperatureID = etl.Watermark.LastValueBigint (0 when NULL)

   To try them by hand, copy the bounds of the running batch from section 10's CHECK
   output into the DECLARE below.

   Header/line consistency: Orders/OrderLines, Invoices/InvoiceLines and
   PurchaseOrders/PurchaseOrderLines are extracted as PAIRS. A header comes along when one of
   its lines changed, and all lines come along when their header changed. Without this, a
   line could reach stage without its header (or the reverse) and the fact join would drop it.
   ===================================================================================== */
USE WideWorldImporters;
GO
DECLARE @LowerBound    datetime2(7) = '19000101',                     -- replace with the watermark
        @UpperBound    datetime2(7) = SYSDATETIME(),                  -- replace with UpperBoundLocal
        @LowerBoundUtc datetime2(7) = '19000101',                     -- replace with the watermark
        @UpperBoundUtc datetime2(7) = SYSUTCDATETIME(),               -- replace with UpperBoundUtc
        @LastVehicleTemperatureID bigint = 0;                         -- replace with the watermark
""")

def where_for(t, lt, wm, alias, prefix):
    """prefix = '' for local source, or 'WWI_SRC.WideWorldImporters.' for the linked server."""
    if lt == "Full":
        return ""
    if wm == "ValidTo":
        return f"WHERE {alias}.ValidTo > @LowerBoundUtc AND {alias}.ValidTo <= @UpperBoundUtc"
    if wm == "VehicleTemperatureID":
        return f"WHERE {alias}.VehicleTemperatureID > @LastVehicleTemperatureID"
    w = f"WHERE ({alias}.LastEditedWhen > @LowerBound AND {alias}.LastEditedWhen <= @UpperBound)"
    if t in PAIRS:
        other, key = PAIRS[t]
        w += (f"\n   OR EXISTS (SELECT 1 FROM {prefix}{other} AS x\n"
              f"              WHERE x.{key} = {alias}.{key}\n"
              f"                AND x.LastEditedWhen > @LowerBound AND x.LastEditedWhen <= @UpperBound)")
    return w

for t, lt, wm in TABLES:
    k = kept(t)
    collist = ", ".join(f"s.{n}" for n, _ in k)
    w = where_for(t, lt, wm, "s", "")
    A(f"-- {t} -> {stage_name(t)}   [{lt}]")
    A(f"SELECT {collist}\nFROM {t} AS s" + (f"\n{w}" if w else "") + ";\n")
A("GO\n")
open(sys.argv[3], "w").write("\n".join(out))

# ---------------- 12 manual stage load through linked server ----------------
out = []
A = out.append
A("""/* =====================================================================================
   12  [TARGET]  Manual stage load through a linked server  (every batch, TESTING ONLY)
   -------------------------------------------------------------------------------------
   In production the SSIS data flows copy the section 11 results into stage. To run the
   whole pipeline by hand without SSIS, this section does the same copy from DEV through a
   linked server named WWI_SRC that points to localhost\\SQLEXPRESS.
   The WHERE clauses are identical to section 11; the bounds come from etl tables.
   ===================================================================================== */
USE WWI_BI;
GO
-- 12.0  One-off: create the linked server (Windows authentication, your own login).
--       MSOLEDBSQL 19 encrypts by default; TrustServerCertificate avoids a certificate
--       error on a local instance with a self-signed certificate.
IF NOT EXISTS (SELECT 1 FROM sys.servers WHERE name = N'WWI_SRC')
BEGIN
    EXEC sp_addlinkedserver @server = N'WWI_SRC', @srvproduct = N'', @provider = N'MSOLEDBSQL',
                            @datasrc = N'localhost\\SQLEXPRESS', @provstr = N'TrustServerCertificate=Yes;';
    EXEC sp_addlinkedsrvlogin @rmtsrvname = N'WWI_SRC', @useself = N'TRUE';
END;
GO
-- Quick test: should return the number of orders in the source.
SELECT COUNT(*) AS SourceOrders FROM WWI_SRC.WideWorldImporters.Sales.Orders;
GO

-- 12.1  Copy every table into stage.
SET NOCOUNT ON;
DECLARE @LoadBatchID int, @LoadMode varchar(11), @UpperBound datetime2(7), @UpperBoundUtc datetime2(7);
SELECT TOP (1) @LoadBatchID = LoadBatchID, @LoadMode = LoadMode,
               @UpperBound = UpperBoundLocal, @UpperBoundUtc = UpperBoundUtc
FROM etl.LoadBatch WHERE Status = 'Running' ORDER BY LoadBatchID DESC;
IF @LoadBatchID IS NULL THROW 50001, 'No running batch: run section 10 first.', 1;

-- All LastEditedWhen tables move their watermark together (section 99), so one lower bound
-- serves them all. A Full load (or a never-loaded table) starts at 1900-01-01.
DECLARE @LowerBound datetime2(7) =
        CASE WHEN @LoadMode = 'Full' THEN '19000101'
             ELSE COALESCE((SELECT MIN(LastValueDateTime) FROM etl.Watermark WHERE WatermarkColumn = N'LastEditedWhen'), '19000101') END;
DECLARE @LowerBoundUtc datetime2(7) =
        CASE WHEN @LoadMode = 'Full' THEN '19000101'
             ELSE COALESCE((SELECT MIN(LastValueDateTime) FROM etl.Watermark WHERE WatermarkColumn = N'ValidTo'
                                                                              AND SourceTable <> N'Warehouse.ColdRoomTemperatures_Archive'), '19000101') END;
-- Sensor tables are append-only: their watermarks are used even in a Full load, because
-- readings already in stage are never removed (and duplicates are skipped anyway).
DECLARE @LowerBoundColdRoomUtc datetime2(7) =
        COALESCE((SELECT LastValueDateTime FROM etl.Watermark WHERE SourceTable = N'Warehouse.ColdRoomTemperatures_Archive'), '19000101');
DECLARE @LastVehicleTemperatureID bigint =
        COALESCE((SELECT LastValueBigint FROM etl.Watermark WHERE SourceTable = N'Warehouse.VehicleTemperatures'), 0);
""")
SRC = "WWI_SRC.WideWorldImporters."
for t, lt, wm in TABLES:
    k = kept(t)
    names = ", ".join(n for n, _ in k)
    sel = ", ".join(f"s.{n}" for n, _ in k)
    st = stage_name(t)
    A(f"-- {t}  [{lt}]")
    if lt == "Append":
        idc = APPEND_ID[t]
        w = where_for(t, lt, wm, "s", SRC)
        if wm == "ValidTo":
            w = w.replace("@LowerBoundUtc", "@LowerBoundColdRoomUtc")
        A(f"INSERT {st} ({names}, StageLoadBatchID)\nSELECT {sel}, @LoadBatchID\nFROM {SRC}{t} AS s\n{w}\n"
          f"  AND NOT EXISTS (SELECT 1 FROM {st} AS x WHERE x.{idc} = s.{idc});")
    else:
        w = where_for(t, lt, wm, "s", SRC)
        A(f"TRUNCATE TABLE {st};\nINSERT {st} ({names})\nSELECT {sel}\nFROM {SRC}{t} AS s" + (f"\n{w}" if w else "") + ";")
    A(f"INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, RowsInserted, Status, EndedAt) "
      f"VALUES (@LoadBatchID, N'12_manual', N'{st}', @@ROWCOUNT, 'Succeeded', SYSDATETIME());\n")
A("""GO

-- CHECK: rows landed in each stage table by this batch
SELECT l.TargetObject, l.RowsInserted
FROM etl.LoadLog l
WHERE l.LoadBatchID = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running')
  AND l.TargetObject LIKE N'stage.%'
ORDER BY l.TargetObject;
GO
""")
open(sys.argv[4], "w").write("\n".join(out))
print("ok")
for t, lt, wm in TABLES:
    print(t, len(kept(t)), "of", len(cols[t]))
