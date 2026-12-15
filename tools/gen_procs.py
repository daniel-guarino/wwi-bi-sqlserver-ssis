"""Wraps the batch sections of the SQL walkthrough (10, 20-22, 30-32, 90-99) into the
etl.usp_* stored procedures called by the SSIS packages -> sql/05_etl_procedures.sql.
Usage:  python tools/gen_procs.py"""
import re
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
W=ROOT/'sql'/'walkthrough'; P=ROOT/'tools'/'procs_parts'
def chunks(f): return re.split(r'(?m)^GO\s*$', open(W/f).read())
c10=chunks('10_start_batch.sql'); c20=chunks('20_22_dimensions.sql'); c30=chunks('30_32_facts.sql'); c90=chunks('90_99_validate_close.sql')
def clean(body):
    body=re.sub(r'(?ms)^-- CHECK before writing.*?\n\n','',body)   # inline check query
    return body.strip('\n')
def wrap(name, pkg, desc, body, params=''):
    body=clean(body)
    ind='\n'.join(('    '+l if l.strip() else '') for l in body.splitlines())
    return f"""-- {desc}
CREATE OR ALTER PROCEDURE etl.{name}{(' '+params) if params else ''}
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
{ind}
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK;
        DECLARE @ErrBatch int = (SELECT MAX(LoadBatchID) FROM etl.LoadBatch WHERE Status = 'Running');
        IF @ErrBatch IS NOT NULL
            INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, ErrorMessage, EndedAt)
            VALUES (@ErrBatch, N'{pkg}', N'etl.{name}', 'Failed', LEFT(ERROR_MESSAGE(), 4000), SYSDATETIME());
        THROW;
    END CATCH
END;
GO
"""
out=[open(P/'procs_header.sql').read()]
# 10 start batch
b=c10[1].replace("DECLARE @LoadMode varchar(11) = 'Full';     -- <<< 'Full' for the first run, then 'Incremental'\n","")
b=b.replace("VALUES (SCOPE_IDENTITY(), N'00_Master'","VALUES (@NewBatchID, N'00_Master'")
b=b.replace("VALUES (@LoadMode, CAST(SYSDATETIME() AS date), SYSDATETIME(), SYSUTCDATETIME(), 'Running');",
 "VALUES (@LoadMode, CAST(SYSDATETIME() AS date), SYSDATETIME(), SYSUTCDATETIME(), 'Running');\nDECLARE @NewBatchID int = SCOPE_IDENTITY();")
b+= "\n-- One row back to SSIS (Execute SQL Task, single-row result set -> User::LoadBatchID).\nSELECT @NewBatchID AS LoadBatchID;"
out.append("""/* =====================================================================================
   B. Batch control (00_Master)
   ===================================================================================== */
""")
out.append(wrap('usp_StartBatch','00_Master','10  Open a batch: freeze the upper bounds, return the new LoadBatchID.',b,"@LoadMode varchar(11) = 'Incremental'"))
out.append(wrap('usp_EndBatch','00_Master','99  Close the batch: move every watermark and mark it Succeeded (one transaction).',c90[3]))
out.append(open(P/'procs_fail.sql').read())
out.append("""/* =====================================================================================
   C. Dimensions (20_Dim_Static, 21_Dim_Reference, 22_Dim_History)
   ===================================================================================== */
""")
out.append(wrap('usp_LoadDimStatic','20_Dim_Static','20  DimDate (2000-01-01 .. 2026-12-31 + 2 special rows) and DimTime. Re-run is a no-op.',c20[1]))
out.append(wrap('usp_LoadDimReference','21_Dim_Reference','21  SCD1 dimensions: City, Employee, methods, types, package types, stock groups, deals, sensors.',c20[4]))
out.append(wrap('usp_LoadDimHistory','22_Dim_History','22  SCD2 dimensions Customer, StockItem, Supplier (versions from the temporal history) + bridge.',c20[7]))
out.append("""/* =====================================================================================
   D. Facts (30_Fact_Transaction, 31_Fact_Accumulating, 32_Fact_Snapshot)
   ===================================================================================== */
""")
facts=[(1,'usp_LoadFactSale','30_Fact_Transaction','30.1  FactSale, grain: one invoice line.'),
 (3,'usp_LoadFactOrderLine','30_Fact_Transaction','30.2  FactOrderLine, grain: one order line.'),
 (5,'usp_LoadFactCustomerTransaction','30_Fact_Transaction','30.3  FactCustomerTransaction, grain: one customer transaction.'),
 (7,'usp_LoadFactPurchaseLine','30_Fact_Transaction','30.4  FactPurchaseLine, grain: one purchase order line.'),
 (9,'usp_LoadFactSupplierTransaction','30_Fact_Transaction','30.5  FactSupplierTransaction, grain: one supplier transaction.'),
 (11,'usp_LoadFactStockMovement','30_Fact_Transaction','30.6  FactStockMovement, grain: one stock movement (insert only).'),
 (14,'usp_LoadFactOrderFulfilment','31_Fact_Accumulating','31  FactOrderFulfilment, accumulating snapshot, grain: one order.'),
 (17,'usp_LoadFactCustomerBalanceDaily','32_Fact_Snapshot','32.1  FactCustomerBalanceDaily, grain: one customer x day.'),
 (19,'usp_LoadFactStockDaily','32_Fact_Snapshot','32.2  FactStockDaily, grain: one stock item x day.'),
 (21,'usp_LoadFactTemperatureHourly','32_Fact_Snapshot','32.3  FactTemperatureHourly, grain: one sensor x hour.')]
for i,n,p,d in facts: out.append(wrap(n,p,d,c30[i]))
out.append(open(P/'procs_semantic.sql').read())
out.append(open(P/'procs_validate.sql').read())
out.append(open(P/'procs_footer.sql').read())
open(ROOT/'sql'/'05_etl_procedures.sql','w').write('\n'.join(out))
