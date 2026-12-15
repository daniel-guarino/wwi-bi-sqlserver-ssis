# tools

Small Python scripts (standard library only) that generate the repetitive parts of the
project from a single source of truth, so a change to a table is a change to one query.

| Script | Input | Output |
| --- | --- | --- |
| `gen_stage.py` | Data dictionary export of WideWorldImporters (Dataedo crawl, JSON) | `sql/walkthrough/02_stage_ddl.sql`, `11_extract.sql`, `12_stage_load.sql` |
| `gen_ssis.py` | `sql/walkthrough/02_stage_ddl.sql` (column metadata) and `11_extract.sql` (queries) | `ssis/WWI_BI_ETL/*.dtsx`, `*.conmgr`, `Project.params` |
| `gen_procs.py` | Batch sections of `sql/walkthrough/` + `procs_parts/` | `sql/05_etl_procedures.sql` |
| `make_deploy_script.py` | `WWI_BI_ETL.ispac` built by Visual Studio | `sql/06_deploy_to_ssisdb.sql` (git-ignored, embeds the .ispac) |

```bash
python tools/gen_ssis.py        # regenerate the packages
python tools/gen_procs.py       # regenerate the procedures
python tools/make_deploy_script.py ssis/WWI_BI_ETL/bin/Development/WWI_BI_ETL.ispac
```

`gen_stage.py` takes the crawl as arguments:
`python tools/gen_stage.py crawl.json 02_stage_ddl.sql 11_extract.sql 12_stage_load.sql`.
The crawl itself is not versioned; the generated SQL is.

The generated `.dtsx` files are valid SSIS 2025 packages (package format 8), with column
metadata, variables, expressions and designer layout, and open directly in Visual Studio.
