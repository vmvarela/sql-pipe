const std = @import("std");
const format = @import("format.zig");
const sources = @import("sources.zig");

const InputFormat = format.InputFormat;
const OutputFormat = format.OutputFormat;

pub const ExitCode = enum(u8) {
    success = 0,
    usage = 1,
    csv_error = 2,
    sql_error = 3,
};

pub const TableMode = enum {
    auto,
    always,
    never,
};

pub const FileInput = struct {
    path: []const u8,
    table_name: []const u8,
    format: InputFormat,
    json_path: ?[]const u8 = null,
};

pub const UrlInput = struct {
    url: []const u8,
    table_name: []const u8,
    format: ?InputFormat = null,
    json_path: ?[]const u8 = null,
    headers: []const []const u8 = &.{},
    pagination: bool = false,
};

pub const SqlParam = struct {
    name: []const u8,
    value: []const u8,
};

pub const ParseError = error{
    MissingQuery,
    InvalidDelimiter,
    IncompatibleFlags,
    SilentVerboseConflict,
    InvalidMaxRows,
    InvalidSavePath,
    InvalidInputFormat,
    InvalidOutputFormat,
    MissingXmlFlagValue,
    MissingJsonFlagValue,
    InvalidXmlName,
    JsonPathRequiresJson,
    InvalidOutputPath,
    SaveIncompatibleDisk,
    SaveIncompatibleMode,
    InvalidSampleCount,
    DuplicateTableName,
    TableWithNonCsv,
    InvalidQueryFile,
    MultipleQueryFiles,
    MissingSqlTableValue,
    MissingNullValue,
    MissingHtmlClassValue,
    InvalidCompletionsShell,
    InvalidUrl,
    InvalidHttpHeader,
    InvalidMaxBodySize,
    HttpFlagsRequireUrl,
    UrlIncompatibleMode,
    ReplIncompatibleMode,
    ReplWithQueryFile,
    ReplWithOutput,
    ReplIncompatibleExplain,
    DuplicateUrlTableName,
    UrlHeaderRequiresUrl,
    InspectWithQuery,
    InspectWithOutput,
    InspectWithExplain,
    InspectNoInput,
    InspectSampleWithJson,
    InvalidInspectMode,
    MissingInspectMode,
    ExplainWithOutput,
    InvalidParam,
    ParamsIncompatibleMode,
    InvalidSourceCatalog,
    UnknownSource,
};

pub const ParsedArgs = struct {
    query: []const u8 = "",
    query_file: ?[]const u8 = null,
    files: []const FileInput = &.{},
    urls: []const UrlInput = &.{},
    has_stdin: bool = false,
    type_inference: bool = true,
    no_stdin: bool = false,
    delimiter: []const u8 = ",",
    input_format: InputFormat = .csv,
    output_format: OutputFormat = .csv,
    write_options: format.WriteOpts = .{},
    max_rows: ?usize = null,
    verbose: bool = false,
    silent: bool = false,
    output: ?[]const u8 = null,
    xml_root_input: ?[]const u8 = null,
    xml_row_input: ?[]const u8 = null,
    json_path: ?[]const u8 = null,
    disk: bool = false,
    save_path: ?[:0]const u8 = null,
    explain: bool = false,
    table_mode: TableMode = .auto,
    checksum: bool = false,
    max_body_size: usize = 100 * 1024 * 1024,
    sample_n: usize = 10,
    params: []const SqlParam = &.{},

    pub fn hasLocalJson(self: ParsedArgs, include_stdin: bool) bool {
        if (include_stdin and self.input_format == .json) return true;
        for (self.files) |file| if (file.format == .json) return true;
        return false;
    }
};

pub const CompletionsShell = enum {
    bash,
    zsh,
    fish,

    pub fn parse(s: []const u8) error{InvalidCompletionsShell}!CompletionsShell {
        return std.meta.stringToEnum(CompletionsShell, s) orelse error.InvalidCompletionsShell;
    }
};

pub const InspectMode = enum {
    columns,
    validate,
    sample,
    stats,
    schema,

    pub fn parse(s: []const u8) error{InvalidInspectMode}!InspectMode {
        return std.meta.stringToEnum(InspectMode, s) orelse error.InvalidInspectMode;
    }
};

pub const InspectArgs = struct {
    parsed: ParsedArgs,
    mode: InspectMode,
    deprecated: bool = false,
};

pub const ArgsResult = union(enum) {
    parsed: ParsedArgs,
    repl: ParsedArgs,
    help,
    skill,
    version,
    inspect: InspectArgs,
    completions: CompletionsShell,
};

pub fn errorMessage(err: (ParseError || std.mem.Allocator.Error)) ?[]const u8 {
    return switch (err) {
        error.IncompatibleFlags => "--header cannot be combined with non-CSV/TSV/HTML output format",
        error.InvalidUrl => "--url requires a non-empty HTTP/HTTPS URL",
        error.InvalidHttpHeader => "--http-header requires 'Name: Value' or @PATH; @- is not supported",
        error.UrlHeaderRequiresUrl => "--http-header requires a preceding --url",
        error.InvalidMaxBodySize => "--max-body-size requires a positive integer",
        error.HttpFlagsRequireUrl => "--http-header and --max-body-size require --url",
        error.UrlIncompatibleMode => "--url cannot be combined with --columns, --validate, or --sample",
        error.InvalidInspectMode => "unknown inspect mode; supported: columns, validate, sample, stats, schema",
        error.MissingInspectMode => "--inspect requires a mode argument (columns, validate, sample, stats, schema)",
        error.InspectWithQuery => "--inspect cannot be combined with a query argument",
        error.InspectWithOutput => "--inspect cannot be combined with --output",
        error.InspectWithExplain => "--inspect cannot be combined with --explain",
        error.InspectNoInput => "--inspect requires an input source when --no-stdin is set",
        error.InspectSampleWithJson => "--inspect sample cannot be combined with --json or a JSON output format",
        error.ExplainWithOutput => "--explain cannot be combined with --output",
        error.SilentVerboseConflict => "--silent cannot be combined with --verbose",
        error.InvalidMaxRows => "--max-rows must be a positive integer",
        error.InvalidInputFormat => "unknown input format; supported: csv, tsv, json, ndjson, xml, yaml, parquet",
        error.InvalidOutputFormat => "unknown output format; supported: csv, tsv, json, ndjson, xml, markdown (md), html, sql",
        error.InvalidOutputPath => "--output requires a non-empty file path",
        error.InvalidSampleCount => "sample count must be a positive integer (--inspect sample or --sample)",
        error.InvalidQueryFile => "-f/--file requires a non-empty file path",
        error.MultipleQueryFiles => "only one -f/--file flag is allowed",
        error.MissingSqlTableValue => "--sql-table requires a value",
        error.MissingXmlFlagValue => "--xml-root and --xml-row require a value",
        error.MissingJsonFlagValue => "--json-path requires a value",
        error.JsonPathRequiresJson => "--json-path requires -I json",
        error.InvalidXmlName => "--xml-root and --xml-row must be valid XML element names (letter/underscore first, then letters/digits/-/._/:)",
        error.DuplicateTableName, error.DuplicateUrlTableName => "duplicate table name — input table names must be unique",
        error.TableWithNonCsv => "--table requires CSV or TSV output format (not compatible with --json, -O json, etc.)",
        error.InvalidSavePath => "--save requires a non-empty file path",
        error.SaveIncompatibleMode => "--save cannot be combined with special modes",
        error.SaveIncompatibleDisk => "--save implies --disk; remove --disk",
        error.MissingNullValue => "--null-value requires a value",
        error.MissingHtmlClassValue => "--html-class requires a value",
        error.InvalidParam => "-p/--param requires NAME=VALUE with a non-empty NAME",
        error.ParamsIncompatibleMode => "--param cannot be combined with --inspect or --repl",
        error.InvalidCompletionsShell => "unknown shell; supported: bash, zsh, fish",
        error.ReplIncompatibleMode => "--repl cannot be combined with other special modes",
        error.ReplWithQueryFile => "--repl cannot be combined with -f/--file",
        error.ReplWithOutput => "--repl cannot be combined with --output",
        error.ReplIncompatibleExplain => "--repl cannot be combined with --explain",
        error.InvalidSourceCatalog => "invalid --sources catalog (expected YAML mappings of names to location, optional format, json_path, pagination and headers_file)",
        error.UnknownSource => "unknown source reference in --sources catalog",
        error.OutOfMemory => "out of memory",
        error.MissingQuery, error.InvalidDelimiter => null,
    };
}

pub fn printUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\Usage: sql-pipe [OPTIONS] <query>
        \\       sql-pipe [OPTIONS] <file>... <query>
        \\       sql-pipe -f <file> [OPTIONS] [<file>...]
        \\       sql-pipe --repl [OPTIONS] [<file>...]
        \\
        \\Reads input from stdin, files or HTTP URLs, loads each into an in-memory
        \\SQLite table, runs <query>, and prints results to stdout (table in a
        \\terminal, CSV when piped or redirected, by default).
        \\
        \\File arguments: each becomes a table named after its basename (sans extension).
        \\Stdin alone uses table `t`; with files or URLs it uses `stdin`.
        \\Combine sources with SQL, e.g. SELECT ... FROM stdin JOIN lookup ...
        \\
        \\Options:
        \\  --sources <yaml>             Resolve @name inputs using this local catalog
        \\  -d, --delimiter <string>     Input field delimiter for CSV: 1–8 bytes (default: ,)
        \\  --tsv                        Alias for --delimiter '\t'
        \\  -I, --input-format <fmt>     Input format: csv (default), tsv, json, ndjson, xml, yaml, parquet
        \\                               Overrides file extension auto-detection; stdin always uses this value
        \\  -O, --output-format <fmt>    Output format: csv (default), tsv, json, ndjson, xml, markdown (alias: md), html, sql
        \\  --json                       Alias for --output-format json
        \\  --sql-table <name>           Target table name for -O sql INSERT output (default: t)
        \\  --no-type-inference          Treat all columns as TEXT (CSV input only)
        \\  --no-stdin                   Do not read from stdin (prevent hang in CI)
        \\  -H, --header                 Print column names as the first output row (CSV/TSV/HTML)
        \\  --max-rows <n>               Stop if more than <n> data rows are read (exit 1)
        \\  -v, --verbose                Force row count to stderr (shown automatically on TTY)
        \\                               With --columns: show inferred type per column
        \\  -s, --silent                 Suppress row count output unconditionally
        \\                               Cannot be combined with -v/--verbose
        \\  --inspect <mode>             Inspect mode: columns, validate, sample, stats, schema
        \\                               columns — list column names (use -v for types)
        \\                               validate — parse and print summary (exit 2 on error)
        \\                               sample [n] — print schema to stderr and n rows to stdout (default: 10)
        \\                                           n must be a positive integer placed directly after the mode
        \\                               stats — per-column statistics (type, non-null, min, max, mean)
        \\                               schema — print inferred CREATE TABLE DDL
        \\  --sample [<n>]               (deprecated) Print schema and first <n> rows, use --inspect sample
        \\  --output <file>              Write results to file instead of stdout
        \\                               Output format is inferred from the extension; -O overrides it
        \\  --xml-root <name>            Root element name for XML I/O (default: results)
        \\  --xml-row <name>             Row element name for XML I/O (default: row)
        \\  --json-path <path>           Dot-separated path to a JSON array (e.g. results.items)
        \\                               Applies to the preceding --url or sets the default before any URL
        \\  --disk                       Use a file-backed temp database instead of :memory:
        \\                               Enables processing datasets larger than available RAM
        \\                               Also sets PRAGMA temp_store = FILE for transient structures
        \\  --save <file> / -S <file>    Use <file> as the SQLite database (disk-backed, persisted)
        \\  --explain                    Print SQLite query plan to stderr before executing
        \\  -r, --repl                   Enter interactive REPL after loading input data.
        \\                               No query required. Type .exit, .quit, .q, Ctrl-D, or Ctrl-C to quit.
        \\                               Arrow-key history via linenoise; persisted at $HOME/.sqlpipe_history.
        \\                               Incompatible with special modes, -f/--file, --explain, and --output.
        \\                               Compatible with --save, --disk, -O, and file arguments.
        \\  --table                      Force pretty-printed table output (auto-detected on TTY)
        \\  --no-table                   Force CSV output even when stdout is a TTY
        \\  --null-value <string>        Custom NULL representation in output (default: "NULL" for CSV/TSV/table)
        \\  --html-class <class>         CSS class name for the HTML <table> element (-O html only)
        \\  --checksum                   Emit SHA-256 hash of result set to stderr
        \\  -p, --param NAME=VAL         Bind SQL named parameter :NAME as TEXT (repeatable)
        \\  -f, --file <file>            Read SQL query from file instead of command line
        \\  --completions <shell>        Generate shell completion script (bash, zsh, fish)
        \\  --skill                      Print the bundled agent skill (Markdown) and exit
        \\  -h, --help                   Show this help message and exit
        \\  -V, --version                Show version and exit
        \\
        \\HTTP Input:
        \\  -u, --url <url>              Fetch one HTTP/HTTPS response (repeatable; pagination only via --sources)
        \\                               Each URL becomes a table: url0, url1... or use NAME=URL
        \\                               Can combine with file arguments and stdin
        \\                               30-second timeout per source, including permitted redirects
        \\  --input-format <fmt>         Override input format for the preceding --url
        \\                               csv (default), tsv, json, ndjson, xml, yaml, parquet
        \\                               Before the first --url, sets the default for all inputs
        \\  --http-header <header>       Custom HTTP header for the preceding --url (repeatable)
        \\                               Format: "Key: Value" or @PATH (one header per line, max 64 KiB).
        \\                               Requests with headers don't follow redirects.
        \\                               Must appear after a --url flag
        \\  --max-body-size <bytes>      Maximum body size per URL / paginated source, cumulative over pages (default: 104857600 = 100 MiB)
        \\
        \\Exit codes:
        \\  0  Success
        \\  1  Usage error (missing query, bad arguments, network/HTTP errors)
        \\  2  Input parse error
        \\  3  SQL error
        \\
        \\Examples:
        \\  echo 'name,age\nAlice,30' | sql-pipe 'SELECT * FROM t'
        \\  cat data.tsv | sql-pipe --tsv 'SELECT * FROM t'
        \\  cat data.psv | sql-pipe -d '|' 'SELECT * FROM t'
        \\  cat data.csv | sql-pipe 'SELECT region, SUM(revenue) FROM t GROUP BY region'
        \\  sql-pipe orders.csv 'SELECT * FROM orders WHERE amount > 100'
        \\  sql-pipe data.json 'SELECT * FROM data WHERE score > 80'
        \\  sql-pipe -I tsv data.txt 'SELECT * FROM data'
        \\  sql-pipe orders.csv customers.csv 'SELECT c.name, SUM(o.amount) FROM orders o JOIN customers c ON o.cust_id = c.id GROUP BY c.name'
        \\  cat events.csv | sql-pipe users.csv 'SELECT * FROM t JOIN users ON t.uid = users.id'
        \\  cat data.csv | sql-pipe --output-format json 'SELECT * FROM t'
        \\  cat data.json | sql-pipe --input-format json 'SELECT * FROM t'
        \\  cat data.ndjson | sql-pipe -I ndjson -O ndjson 'SELECT name FROM t WHERE age > 18'
        \\  cat data.xml | sql-pipe -I xml --xml-root channel --xml-row item "SELECT title FROM t"
        \\  cat data.csv | sql-pipe --inspect sample 5
        \\  sql-pipe -f query.sql data.csv
        \\  cat data.csv | sql-pipe -f query.sql
        \\
        \\HTTP Examples:
        \\  # Fetch CSV directly from URL
        \\  sql-pipe --url https://example.com/data.csv 'SELECT * FROM url0'
        \\
        \\  # Fetch JSON from API with auto-detection
        \\  sql-pipe --url "https://api.github.com/repos/owner/repo/issues" 'SELECT * FROM url0'
        \\
        \\  # With custom headers (e.g., Authorization)
        \\  sql-pipe --url https://api.example.com/data.json --http-header "Authorization: Bearer token" 'SELECT * FROM url0'
        \\
        \\  # Explicit format override with -I
        \\  sql-pipe --url https://example.com/data --input-format csv 'SELECT * FROM url0'
        \\
        \\  # Multiple URLs with joins
        \\  sql-pipe --url https://api.example.com/users.json --url https://api.example.com/orders.json 'SELECT * FROM url0 JOIN url1 ON url0.id = url1.user_id'
        \\
        \\  # Named URLs for clearer queries
        \\  sql-pipe --url users=https://api.example.com/users.json --url orders=https://api.example.com/orders.json 'SELECT * FROM users JOIN orders ON users.id = orders.user_id'
        \\
        \\  # Combine URL with file arguments (joins)
        \\  sql-pipe --url https://api.example.com/orders.json orders.csv 'SELECT * FROM url0 JOIN orders ON url0.id = orders.id'
        \\
        \\  # Per-URL format and headers
        \\  sql-pipe --url https://api.example.com/data.json --input-format json --http-header "Accept: application/json" --url https://example.com/data.csv 'SELECT * FROM url0 JOIN url1 ON url0.id = url1.id'
        \\
    );
}

pub fn parseDelimiter(value: []const u8) ParseError![]const u8 {
    if (std.mem.eql(u8, value, "\\t")) return "\t";
    if (value.len == 0) return error.InvalidDelimiter;
    if (value.len > 8) return error.InvalidDelimiter;
    return value;
}

pub fn isValidXmlName(s: []const u8) bool {
    if (s.len == 0) return false;
    switch (s[0]) {
        'a'...'z', 'A'...'Z', '_', ':' => {},
        else => return false,
    }
    for (s[1..]) |ch| {
        switch (ch) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', ':' => {},
            else => return false,
        }
    }
    return true;
}

const Option = struct {
    name: []const u8,
    attached: ?[:0]const u8,
    remaining: *[]const [:0]const u8,

    fn next(remaining: *[]const [:0]const u8) Option {
        const arg = remaining.*[0];
        remaining.* = remaining.*[1..];
        const split = std.mem.findScalar(u8, arg, '=') orelse arg.len;
        return .{
            .name = arg[0..split],
            .attached = if (split < arg.len) arg[split + 1 ..] else null,
            .remaining = remaining,
        };
    }

    fn is(self: Option, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }

    fn value(self: Option, missing: ParseError) ParseError![:0]const u8 {
        if (self.attached) |v| return v;
        if (self.remaining.*.len == 0) return missing;
        const v = self.remaining.*[0];
        self.remaining.* = self.remaining.*[1..];
        return v;
    }
};

fn positive(value: []const u8, invalid: ParseError) ParseError!usize {
    const n = std.fmt.parseUnsigned(usize, value, 10) catch return invalid;
    if (n == 0) return invalid;
    return n;
}

fn parseUrl(allocator: std.mem.Allocator, value: []const u8, index: usize) !UrlInput {
    if (value.len == 0) return error.InvalidUrl;
    if (!std.ascii.startsWithIgnoreCase(value, "http://") and !std.ascii.startsWithIgnoreCase(value, "https://")) {
        if (std.mem.findScalar(u8, value, '=')) |split| {
            if (split == 0 or split + 1 == value.len) return error.InvalidUrl;
            return .{ .table_name = value[0..split], .url = value[split + 1 ..] };
        }
    }
    return .{ .table_name = try std.fmt.allocPrint(allocator, "url{d}", .{index}), .url = value };
}

pub fn parseArgs(allocator: std.mem.Allocator, args: []const [:0]const u8) (ParseError || std.mem.Allocator.Error)!ArgsResult {
    return parseArgsWithSources(allocator, args, null);
}

pub fn parseArgsWithSources(allocator: std.mem.Allocator, args: []const [:0]const u8, io: ?std.Io) (ParseError || std.mem.Allocator.Error)!ArgsResult {
    var p: ParsedArgs = .{};
    var catalog_path: ?[]const u8 = null;
    var repl = false;
    var output_explicit = false;
    var body_size_set = false;
    var inspect: ?InspectMode = null;
    var deprecated = false;
    var positional: std.ArrayList([]const u8) = .empty;
    defer positional.deinit(allocator);
    var params: std.ArrayList(SqlParam) = .empty;
    var global_format: ?InputFormat = null;
    var urls: std.ArrayList(UrlInput) = .empty;
    var headers: std.ArrayList([]const u8) = .empty;

    var remaining = args[@min(1, args.len)..];
    while (remaining.len > 0) {
        const arg = remaining[0];
        const opt = Option.next(&remaining);
        const last_url = if (urls.items.len == 0) null else &urls.items[urls.items.len - 1];
        if (std.mem.eql(u8, arg, "--")) {
            for (remaining) |path| try positional.append(allocator, path);
            break;
        }
        if (opt.is("--sources")) {
            if (catalog_path != null) return error.InvalidSourceCatalog;
            catalog_path = try opt.value(error.InvalidSourceCatalog);
        } else if (opt.is("-d") or opt.is("--delimiter")) {
            p.delimiter = try parseDelimiter(try opt.value(error.InvalidDelimiter));
        } else if (opt.is("-O") or opt.is("--output-format")) {
            p.output_format = try OutputFormat.parse(try opt.value(error.InvalidOutputFormat));
            output_explicit = true;
        } else if (opt.is("--sql-table")) {
            p.write_options.sql_table = try opt.value(error.MissingSqlTableValue);
        } else if (opt.is("--max-rows")) {
            p.max_rows = try positive(try opt.value(error.InvalidMaxRows), error.InvalidMaxRows);
        } else if (opt.is("--inspect") or opt.is("--sample")) {
            if (opt.is("--inspect")) {
                inspect = try InspectMode.parse(try opt.value(error.MissingInspectMode));
            } else {
                deprecated = true;
                inspect = .sample;
                if (opt.attached) |n| {
                    p.sample_n = try positive(n, error.InvalidSampleCount);
                    continue;
                }
            }
            if (inspect == .sample and remaining.len > 0) {
                const n = std.fmt.parseUnsigned(usize, remaining[0], 10) catch continue;
                if (n == 0) return error.InvalidSampleCount;
                p.sample_n = n;
                remaining = remaining[1..];
            }
        } else if (opt.is("--output")) {
            const path = std.mem.trim(u8, try opt.value(error.InvalidOutputPath), " \t");
            if (path.len == 0) return error.InvalidOutputPath;
            p.output = path;
        } else if (opt.is("--xml-root")) {
            p.write_options.xml_root = try opt.value(error.MissingXmlFlagValue);
            p.xml_root_input = p.write_options.xml_root;
        } else if (opt.is("--xml-row")) {
            p.write_options.xml_row = try opt.value(error.MissingXmlFlagValue);
            p.xml_row_input = p.write_options.xml_row;
        } else if (opt.is("--save") or opt.is("-S")) {
            const path = try opt.value(error.InvalidSavePath);
            if (path.len == 0) return error.InvalidSavePath;
            p.save_path = path;
        } else if (opt.is("--null-value")) {
            p.write_options.null_value = try opt.value(error.MissingNullValue);
        } else if (opt.is("--html-class")) {
            p.write_options.html_class = try opt.value(error.MissingHtmlClassValue);
        } else if (opt.is("--param") or opt.is("-p")) {
            try setParam(allocator, &params, try parseParamValue(try opt.value(error.InvalidParam)));
        } else if (opt.is("--completions")) {
            const shell = try CompletionsShell.parse(try opt.value(error.InvalidCompletionsShell));
            return .{ .completions = shell };
        } else if (opt.is("--file") or opt.is("-f")) {
            const path = try opt.value(error.InvalidQueryFile);
            if (path.len == 0) return error.InvalidQueryFile;
            if (p.query_file != null) return error.MultipleQueryFiles;
            p.query_file = path;
        } else if (opt.is("--url") or opt.is("-u")) {
            var url = try parseUrl(allocator, try opt.value(error.InvalidUrl), urls.items.len);
            url.format = global_format;
            try urls.append(allocator, url);
            headers = .empty;
        } else if (opt.is("--input-format") or opt.is("-I")) {
            const fmt = try InputFormat.parse(try opt.value(error.InvalidInputFormat));
            if (last_url) |url| url.format = fmt else global_format = fmt;
        } else if (opt.is("--json-path")) {
            const path = try opt.value(error.MissingJsonFlagValue);
            if (last_url) |url| url.json_path = path else p.json_path = path;
        } else if (opt.is("--http-header")) {
            const header = try opt.value(error.InvalidHttpHeader);
            const is_header_file = std.mem.startsWith(u8, header, "@");
            if (is_header_file) {
                if (header.len == 1 or std.mem.eql(u8, header, "@-")) return error.InvalidHttpHeader;
            } else if (!isValidHttpHeader(header)) return error.InvalidHttpHeader;
            const url = last_url orelse return error.UrlHeaderRequiresUrl;
            try headers.append(allocator, header);
            url.headers = headers.items;
        } else if (opt.is("--max-body-size")) {
            p.max_body_size = try positive(try opt.value(error.InvalidMaxBodySize), error.InvalidMaxBodySize);
            body_size_set = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
        } else if (std.mem.eql(u8, arg, "--skill")) {
            return .skill;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            return .version;
        } else if (std.mem.eql(u8, arg, "--tsv")) {
            p.delimiter = "\t";
        } else if (std.mem.eql(u8, arg, "--no-type-inference")) {
            p.type_inference = false;
        } else if (std.mem.eql(u8, arg, "--no-stdin")) {
            p.no_stdin = true;
        } else if (std.mem.eql(u8, arg, "--header") or std.mem.eql(u8, arg, "-H")) {
            p.write_options.header = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            p.output_format = .json;
            output_explicit = true;
        } else if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            p.verbose = true;
        } else if (std.mem.eql(u8, arg, "--silent") or std.mem.eql(u8, arg, "-s")) {
            p.silent = true;
        } else if (std.mem.eql(u8, arg, "--repl") or std.mem.eql(u8, arg, "-r")) {
            repl = true;
        } else if (std.mem.eql(u8, arg, "--disk")) {
            p.disk = true;
        } else if (std.mem.eql(u8, arg, "--explain")) {
            p.explain = true;
        } else if (std.mem.eql(u8, arg, "--table")) {
            p.table_mode = .always;
        } else if (std.mem.eql(u8, arg, "--no-table")) {
            p.table_mode = .never;
        } else if (std.mem.eql(u8, arg, "--checksum")) {
            p.checksum = true;
        } else if (legacyMode(arg)) |mode| {
            inspect = mode;
            deprecated = true;
        } else try positional.append(allocator, arg);
    }

    if (p.output != null and !output_explicit)
        p.output_format = OutputFormat.fromExtension(p.output.?) orelse .csv;
    p.params = params.items;
    p.input_format = global_format orelse .csv;
    const needs_query = !repl and inspect == null and p.query_file == null;
    const query = if (needs_query) positional.pop() else null;
    var catalog = if (catalog_path) |path| try sources.read(allocator, io orelse return error.InvalidSourceCatalog, path) else null;
    defer if (catalog) |*value| value.deinit();
    var files: std.ArrayList(FileInput) = .empty;
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    for (positional.items) |path| {
        var input: FileInput = .{
            .path = path,
            .table_name = tableNameFromPath(path),
            .format = global_format orelse InputFormat.fromExtension(path) orelse .csv,
        };
        if (catalog != null and std.mem.startsWith(u8, path, "@")) {
            const source = catalog.?.get(path[1..]) orelse return error.UnknownSource;
            const name = try sources.tableName(allocator, path[1..]);
            if (sources.isRemote(source.location)) {
                const source_headers: []const []const u8 = if (source.headers_file) |header_path| blk: {
                    const path_value = try sources.localPath(allocator, catalog_path.?, header_path);
                    const header = try std.fmt.allocPrint(allocator, "@{s}", .{path_value});
                    break :blk try allocator.dupe([]const u8, &.{header});
                } else &.{};
                try urls.append(allocator, .{
                    .url = source.location,
                    .table_name = name,
                    .format = source.format orelse global_format,
                    .json_path = source.json_path,
                    .headers = source_headers,
                    .pagination = source.pagination_link,
                });
                continue;
            }
            const location = try sources.localPath(allocator, catalog_path.?, source.location);
            input = .{
                .path = location,
                .table_name = name,
                .format = source.format orelse global_format orelse InputFormat.fromExtension(location) orelse .csv,
                .json_path = source.json_path,
            };
        }
        if ((try seen.getOrPut(try tableKey(allocator, input.table_name))).found_existing) return error.DuplicateTableName;
        try files.append(allocator, input);
    }
    p.files = files.items;
    p.urls = urls.items;
    const effective = if (p.files.len == 0) p.input_format else p.files[0].format;
    try validate(p, inspect, repl, effective, body_size_set);
    for (p.urls) |url| {
        if ((try seen.getOrPut(try tableKey(allocator, url.table_name))).found_existing) return error.DuplicateUrlTableName;
    }
    if (seen.contains("stdin")) return error.DuplicateTableName;

    if (inspect) |mode| {
        if (repl) return error.ReplIncompatibleMode;
        if (mode != .stats and mode != .schema) {
            p.input_format = effective;
            if (p.files.len > 0) p.json_path = p.files[0].json_path orelse p.json_path;
        }
        return .{ .inspect = .{ .parsed = p, .mode = mode, .deprecated = deprecated } };
    }
    if (repl) {
        if (p.query_file != null) return error.ReplWithQueryFile;
        if (p.output != null) return error.ReplWithOutput;
        if (p.explain) return error.ReplIncompatibleExplain;
        return .{ .repl = p };
    }
    if (needs_query) p.query = query orelse return error.MissingQuery;
    return .{ .parsed = p };
}

fn legacyMode(arg: []const u8) ?InspectMode {
    if (std.mem.eql(u8, arg, "--profile")) return .stats;
    if (!std.mem.startsWith(u8, arg, "--")) return null;
    return InspectMode.parse(arg[2..]) catch null;
}

fn validate(p: ParsedArgs, inspect: ?InspectMode, repl: bool, effective: InputFormat, body_size_set: bool) ParseError!void {
    const delimited = p.output_format == .csv or p.output_format == .tsv;
    if (p.write_options.header and !delimited and p.output_format != .html) return error.IncompatibleFlags;
    if (inspect != null) {
        if (p.query_file != null) return error.InspectWithQuery;
        if (p.output != null) return error.InspectWithOutput;
        if (p.explain) return error.InspectWithExplain;
        if (p.no_stdin and p.files.len == 0 and p.urls.len == 0) return error.InspectNoInput;
    }
    if (p.params.len > 0 and (inspect != null or repl)) return error.ParamsIncompatibleMode;
    if (p.explain and p.output != null) return error.ExplainWithOutput;
    if (inspect == .sample and (p.output_format == .json or p.output_format == .ndjson)) return error.InspectSampleWithJson;
    if (p.save_path != null and inspect != null) return error.SaveIncompatibleMode;
    if (p.save_path != null and p.disk) return error.SaveIncompatibleDisk;
    if (p.silent and p.verbose) return error.SilentVerboseConflict;
    if (effective == .xml or p.output_format == .xml) {
        if (!isValidXmlName(p.write_options.xml_root) or !isValidXmlName(p.write_options.xml_row)) return error.InvalidXmlName;
    }
    const single_input = inspect == .columns or inspect == .validate or inspect == .sample;
    var accepts_json_path = if (single_input) effective == .json else p.hasLocalJson(!p.no_stdin);
    for (p.files) |file| {
        if (file.json_path != null and file.format != .json) return error.JsonPathRequiresJson;
    }
    for (p.urls) |url| {
        if (url.format == null or url.format == .json) {
            accepts_json_path = true;
        } else if (url.json_path != null) return error.JsonPathRequiresJson;
    }
    if (p.json_path != null and !accepts_json_path) return error.JsonPathRequiresJson;
    if (p.table_mode == .always and !delimited) return error.TableWithNonCsv;
    if (p.urls.len > 0 and inspect != null and inspect != .stats and inspect != .schema) return error.UrlIncompatibleMode;
    if (p.urls.len == 0 and body_size_set) return error.HttpFlagsRequireUrl;
}

fn isValidHttpHeader(header: []const u8) bool {
    const colon = std.mem.findScalar(u8, header, ':') orelse return false;
    return std.mem.trim(u8, header[0..colon], " \t").len > 0;
}

pub fn parseParamValue(val: []const u8) error{InvalidParam}!SqlParam {
    const eq = std.mem.findScalar(u8, val, '=') orelse return error.InvalidParam;
    if (eq == 0) return error.InvalidParam;
    return .{ .name = val[0..eq], .value = val[eq + 1 ..] };
}

fn setParam(allocator: std.mem.Allocator, params: *std.ArrayList(SqlParam), param: SqlParam) !void {
    for (params.items) |*existing| {
        if (std.mem.eql(u8, existing.name, param.name)) {
            existing.value = param.value;
            return;
        }
    }
    try params.append(allocator, param);
}

fn tableKey(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const key = try allocator.dupe(u8, name);
    for (key) |*ch| ch.* = std.ascii.toLower(ch.*);
    return key;
}

fn tableNameFromPath(path: []const u8) []const u8 {
    const stem = std.fs.path.stem(InputFormat.stripGzExtension(path));
    return if (stem.len == 0) std.fs.path.stem(path) else stem;
}

test "--skill is a meta option; skill remains a positional file name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expect((try parseArgs(allocator, &.{ "sql-pipe", "--skill" })) == .skill);
    const parsed = (try parseArgs(allocator, &.{ "sql-pipe", "skill", "SELECT * FROM skill" })).parsed;
    try std.testing.expectEqualStrings("skill", parsed.files[0].path);
    try std.testing.expectEqualStrings("SELECT * FROM skill", parsed.query);
}

test "URL query parameters stay in the URL and options belong to the preceding source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try parseArgs(arena.allocator(), &.{
        "sql-pipe",                             "-I",                 "csv",
        "--url=https://example.com/data?q=a=b", "-I=json",            "--http-header",
        "A: 1",                                 "--http-header=B: 2", "-u",
        "users=https://example.com/users?id=2", "-I",                 "ndjson",
        "--http-header=C: 3",                   "select 1",
    });
    const parsed = result.parsed;
    try std.testing.expectEqual(InputFormat.csv, parsed.input_format);
    try std.testing.expectEqual(2, parsed.urls.len);
    const first = parsed.urls[0];
    const second = parsed.urls[1];
    try std.testing.expectEqualStrings("url0", first.table_name);
    try std.testing.expectEqualStrings("https://example.com/data?q=a=b", first.url);
    try std.testing.expectEqual(InputFormat.json, first.format.?);
    try std.testing.expectEqual(2, first.headers.len);
    try std.testing.expectEqualStrings("B: 2", first.headers[1]);
    try std.testing.expectEqualStrings("users", second.table_name);
    try std.testing.expectEqualStrings("https://example.com/users?id=2", second.url);
    try std.testing.expectEqual(InputFormat.ndjson, second.format.?);
    try std.testing.expectEqual(1, second.headers.len);
    try std.testing.expectEqualStrings("C: 3", second.headers[0]);
}

test "HTTP header file references are retained and scoped to their URL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try parseArgs(arena.allocator(), &.{
        "sql-pipe",
        "--url",
        "https://example.com/first",
        "--http-header",
        "@headers.txt",
        "--http-header=@/dev/fd/3",
        "--url",
        "https://example.com/second",
        "--http-header=@more-headers.txt",
        "select 1",
    });
    const parsed = result.parsed;
    try std.testing.expectEqual(2, parsed.urls.len);
    try std.testing.expectEqual(2, parsed.urls[0].headers.len);
    try std.testing.expectEqualStrings("@headers.txt", parsed.urls[0].headers[0]);
    try std.testing.expectEqualStrings("@/dev/fd/3", parsed.urls[0].headers[1]);
    try std.testing.expectEqual(1, parsed.urls[1].headers.len);
    try std.testing.expectEqualStrings("@more-headers.txt", parsed.urls[1].headers[0]);
}

test "HTTP header file references reject empty and stdin paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidHttpHeader, parseArgs(arena.allocator(), &.{
        "sql-pipe", "--url", "https://example.com/data", "--http-header", "@", "select 1",
    }));
    try std.testing.expectError(error.InvalidHttpHeader, parseArgs(arena.allocator(), &.{
        "sql-pipe", "--url", "https://example.com/data", "--http-header", "@-", "select 1",
    }));
}

test "option values keep equals signs and double dash ends option parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try parseArgs(arena.allocator(), &.{
        "sql-pipe", "-p=x=old", "--param", "x=a=b", "--", "--header.csv.gz", "select :x",
    });
    const p = result.parsed;
    try std.testing.expectEqual(1, p.params.len);
    try std.testing.expectEqualStrings("a=b", p.params[0].value);
    try std.testing.expectEqualStrings("--header", p.files[0].table_name);
    try std.testing.expectEqualStrings("select :x", p.query);
    try std.testing.expect(!p.write_options.header);
}
