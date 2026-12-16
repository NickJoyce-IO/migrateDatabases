# migrateDatabases
A tool to migrate 1 or more SQL databases. Database names are read from a CSV file, the databases are then migrated from the source server to the destination server. 

This may be useful if you need to migrate SQL databases between Non-Production environments. It also may be useful if you need to copy back Production SQL databases to Non-Production environment.

Steps for use:

1. Rename `databasesSample.csv` to `databases.csv`.
2. Populate it with a `databases` column and the database names to copy.
3. Run the script with source, destination, and CSV parameters.
4. Use `-WhatIf` to preview the migration and `-LogPath` to append a transcript.

``` PowerShell
./migrateDatabases.ps1 `
    -srcSQLServer mySourceSQLServer `
    -destSQLServer myDestSQLServer `
    -databaseCSV ./databases.csv `
    -LogPath ./migration.log
```

The script requires the `SqlServer` PowerShell module and Windows access to the source and destination `g$\backup\temp` paths. It validates the CSV, prevents known blocked destinations, asks for confirmation, uses SQL-escaped identifiers, and cleans up backup files and directories it creates.

Additional blocked destination servers can be supplied with `-BlockedDestinationServer`, for example:

``` PowerShell
./migrateDatabases.ps1 `
    -srcSQLServer mySourceSQLServer `
    -destSQLServer myDestSQLServer `
    -databaseCSV ./databases.csv `
    -BlockedDestinationServer @('prod-sql01', 'prod-sql02')
```