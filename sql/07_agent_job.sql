/* =====================================================================================
   07  SQL Server Agent job on localhost\DEV: run 00_Master daily from SSISDB
   -------------------------------------------------------------------------------------
   - The job step runs as the SQL Server Agent service account (NT SERVICE\SQLAgent$DEV).
     On DEV that account is sysadmin. On SQLEXPRESS it has no login, so section A gives it
     read access to WideWorldImporters (used by the stage data flows and by the linked
     server WWI_SRC in the validation).
   - Schedule: every day at 02:00. pLoadMode comes from the environment DEV (Incremental).
   ===================================================================================== */
USE master;
GO
-- A. Read access on the source for the Agent account (through the linked server WWI_SRC)
EXEC sp_serveroption @server = N'WWI_SRC', @optname = N'rpc out', @optvalue = N'true';
EXEC (N'IF SUSER_ID(N''NT SERVICE\SQLAgent$DEV'') IS NULL CREATE LOGIN [NT SERVICE\SQLAgent$DEV] FROM WINDOWS;
USE WideWorldImporters;
IF USER_ID(N''NT SERVICE\SQLAgent$DEV'') IS NULL CREATE USER [NT SERVICE\SQLAgent$DEV] FOR LOGIN [NT SERVICE\SQLAgent$DEV];
ALTER ROLE db_datareader ADD MEMBER [NT SERVICE\SQLAgent$DEV];') AT WWI_SRC;
GO

-- B. The job
USE msdb;
GO
DECLARE @ref bigint = (SELECT r.reference_id
                       FROM SSISDB.catalog.environment_references r
                       JOIN SSISDB.catalog.projects p ON p.project_id = r.project_id
                       WHERE p.name = N'WWI_BI_ETL' AND r.environment_name = N'DEV');
DECLARE @cmd nvarchar(4000) =
      N'/ISSERVER "\"\SSISDB\WWI_BI\WWI_BI_ETL\00_Master.dtsx\"" /SERVER "\"localhost\DEV\"" '
    + N'/ENVREFERENCE ' + CAST(@ref AS nvarchar(20)) + N' '
    + N'/Par "\"$ServerOption::LOGGING_LEVEL(Int16)\"";1 '
    + N'/Par "\"$ServerOption::SYNCHRONIZED(Boolean)\"";True /CALLERINFO SQLAGENT /REPORTING E';

IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'WWI_BI - daily load')
    EXEC msdb.dbo.sp_delete_job @job_name = N'WWI_BI - daily load';

EXEC msdb.dbo.sp_add_job @job_name = N'WWI_BI - daily load', @enabled = 1,
     @description = N'Runs SSISDB\WWI_BI\WWI_BI_ETL\00_Master.dtsx (environment DEV, incremental).',
     @category_name = N'[Uncategorized (Local)]';
EXEC msdb.dbo.sp_add_jobstep @job_name = N'WWI_BI - daily load', @step_name = N'Run 00_Master',
     @subsystem = N'SSIS', @command = @cmd, @database_name = N'master',
     @on_success_action = 1, @on_fail_action = 2, @retry_attempts = 0;
EXEC msdb.dbo.sp_add_jobschedule @job_name = N'WWI_BI - daily load', @name = N'Daily 02:00',
     @enabled = 1, @freq_type = 4, @freq_interval = 1, @active_start_time = 020000;
EXEC msdb.dbo.sp_add_jobserver @job_name = N'WWI_BI - daily load', @server_name = N'(local)';
GO

-- CHECK: the job, its step and the next run
SELECT j.name, j.enabled, s.step_name, s.subsystem, s.command
FROM msdb.dbo.sysjobs j JOIN msdb.dbo.sysjobsteps s ON s.job_id = j.job_id
WHERE j.name = N'WWI_BI - daily load';
EXEC msdb.dbo.sp_help_jobschedule @job_name = N'WWI_BI - daily load';
GO
