# Experimental Zig core example

This separate Zig package imports the `sql_pipe` module from a local checkout.
It uses SQL to select names from a JSON response without invoking the CLI.

From this directory, with Zig 0.17.1:

```sh
zig build run -- http://127.0.0.1:8765/users.json
```

For example, serve a file containing `[{"name":"Ada","age":7}]` on that
URL to get `Ada`.

The experimental `queryJson` API supports a JSON buffer, file or HTTP URL,
one read-only SQL query and a fresh in-memory SQLite database. JSON loader
behavior (including first-object columns and TEXT affinity) matches the CLI.
Results contain column names and typed SQLite cells; `Result.deinit()`
releases all result-owned memory. Errors are returned, never process exits.
The default materialized result is limited to 100,000 rows and a 100 MiB
logical result budget. Adjust these and the input limit for the workload.
Queries must be trusted; the limits do not bound SQLite execution time or
all intermediate allocations.
This is a proof of concept, not a stable library API.
