/* =====================================================================================
   10  [TARGET]  Start a batch  (every batch)            SSIS: 00_Master -> etl.StartBatch
   -------------------------------------------------------------------------------------
   Opens one pipeline run and freezes the upper bounds of every incremental extract.
   Choose the mode:
     'Full'        first load, or a complete reload (lower bounds start at 1900-01-01)
     'Incremental' daily run (lower bounds = watermarks of the last successful batch)
   Only one batch may be Running at a time.
   ===================================================================================== */
USE WWI_BI;
GO
DECLARE @LoadMode varchar(11) = 'Full';     -- <<< 'Full' for the first run, then 'Incremental'

IF EXISTS (SELECT 1 FROM etl.LoadBatch WHERE Status = 'Running')
    THROW 50000, 'A batch is already Running. Finish it (section 99) or mark it Failed first.', 1;

-- Both clocks are read on DEV. Source and target run on the same machine, so the clocks match.
INSERT etl.LoadBatch (LoadMode, BatchDate, UpperBoundLocal, UpperBoundUtc, Status)
VALUES (@LoadMode, CAST(SYSDATETIME() AS date), SYSDATETIME(), SYSUTCDATETIME(), 'Running');

-- Example of the step log written by every SSIS package (one row per step):
INSERT etl.LoadLog (LoadBatchID, PackageName, TargetObject, Status, EndedAt)
VALUES (SCOPE_IDENTITY(), N'00_Master', N'etl.LoadBatch', 'Succeeded', SYSDATETIME());
GO

-- CHECK: the running batch and the bounds to use in section 11
SELECT b.LoadBatchID, b.LoadMode, b.BatchDate, b.UpperBoundLocal, b.UpperBoundUtc,
       w.SourceTable, w.WatermarkColumn,
       CASE WHEN b.LoadMode = 'Full' AND w.SourceTable NOT IN (N'Warehouse.ColdRoomTemperatures_Archive', N'Warehouse.VehicleTemperatures')
            THEN NULL ELSE COALESCE(CONVERT(varchar(30), w.LastValueDateTime, 121), CONVERT(varchar(30), w.LastValueBigint)) END AS LowerBound
FROM etl.LoadBatch b
CROSS JOIN etl.Watermark w
WHERE b.Status = 'Running'
ORDER BY w.SourceTable;
GO
