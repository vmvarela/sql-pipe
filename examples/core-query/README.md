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
one read-only SQL query and a fresh SQLite database. Set `.disk = true`
to use a temporary on-disk database. JSON loader behavior (including
first-object columns and TEXT affinity) matches the CLI.

The cursor streams typed SQLite rows. Call `deinit()` on the cursor.
Text/blob cells borrow SQLite memory until the next row or cursor close;
copy values if they must outlive the row. Input/HTTP errors occur before
iteration; SQL errors during iteration must be handled by the caller.
A successful end is indicated only by `next()` returning null.

JSON input is still buffered and parsed in memory, with a configurable
100 MiB default input limit. Disk mode reduces SQLite storage in memory,
not JSON parsing memory or all query intermediates. Queries and sources
must be trusted. This is a proof of concept, not a stable library API.
