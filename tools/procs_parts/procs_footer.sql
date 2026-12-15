-- CHECK: the procedures (expect 20)
SELECT name, create_date, modify_date FROM sys.procedures WHERE SCHEMA_NAME(schema_id) = N'etl' ORDER BY name;
GO
