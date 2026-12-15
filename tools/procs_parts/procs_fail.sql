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

