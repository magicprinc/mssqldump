# TODO

- [ ] Empty database handling in batch exports: an empty database should not abort or fail the whole run. Report it explicitly (for example, `SKIP <db>: empty database`) and continue with the remaining databases. Required for both Python and PowerShell implementations, including `export -Database A,B,C` and `-AllDatabases`: if A and B are empty and C is not, report A and B as empty and still export C.
