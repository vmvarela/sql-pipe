const std = @import("std");
const args = @import("args.zig");

const CompletionsShell = args.CompletionsShell;

pub fn generateCompletions(shell: CompletionsShell, writer: *std.Io.Writer) !void {
    switch (shell) {
        .bash => try generateBash(writer),
        .zsh => try generateZsh(writer),
        .fish => try generateFish(writer),
    }
}

fn generateBash(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\_sql-pipe() {
        \\  local cur prev words cword
        \\  _init_completion -s || return
        \\
        \\  case $prev in
        \\    -d|--delimiter)
        \\      return
        \\      ;;
        \\    -I|--input-format)
        \\      COMPREPLY=($(compgen -W "csv tsv json ndjson yaml xml" -- "$cur"))
        \\      return
        \\      ;;
        \\    -O|--output-format)
        \\      COMPREPLY=($(compgen -W "csv tsv json ndjson xml markdown md html sql" -- "$cur"))
        \\      return
        \\      ;;
        \\    --completions)
        \\      COMPREPLY=($(compgen -W "bash zsh fish" -- "$cur"))
        \\      return
        \\      ;;
        \\    -u|--url|--http-header|--max-body-size|--max-rows|--sql-table|--null-value|--html-class|--output|--xml-root|--xml-row|--json-path|-p|--param)
        \\      return
        \\      ;;
        \\    -S|--save)
        \\      _filedir
        \\      return
        \\      ;;
        \\    --sample)
        \\      COMPREPLY=($(compgen -W "1 5 10 25 50 100 500 1000" -- "$cur"))
        \\      return
        \\      ;;
        \\    --inspect)
        \\      COMPREPLY=($(compgen -W "columns validate sample stats schema" -- "$cur"))
        \\      return
        \\      ;;
        \\    -f|--file|--sources)
        \\      _filedir
        \\      return
        \\      ;;
        \\  esac
        \\
        \\  if [[ "$cur" == -* ]]; then
        \\    COMPREPLY=($(compgen -W '
        \\      --delimiter -d
        \\      --tsv
        \\      --input-format -I
        \\      --output-format -O
        \\      --json
        \\      --sql-table
        \\      --no-type-inference
        \\      --no-stdin
        \\      --header -H
        \\      --max-rows
        \\      --url -u
        \\      --http-header
        \\      --max-body-size
        \\      --verbose -v
        \\      --silent -s
        \\      --inspect
        \\      --sample
        \\      --output
        \\      --xml-root
        \\      --xml-row
        \\      --json-path
        \\      --disk
        \\      --save -S
        \\      --explain
        \\      --repl -r
        \\      --table --no-table
        \\      --null-value
        \\      --html-class
        \\      --checksum
        \\      --param -p
        \\      --completions
        \\      --columns
        \\      --file -f
        \\      --sources
        \\      --skill
        \\      --help -h
        \\      --profile
        \\      --schema
        \\      --stats
        \\      --validate
        \\      --version -V
        \\    ' -- "$cur"))
        \\  else
        \\    _filedir
        \\  fi
        \\}
        \\complete -F _sql-pipe sql-pipe
        \\
    );
}

fn generateZsh(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\#compdef sql-pipe
        \\
        \\_sql-pipe() {
        \\  local -a opts
        \\  opts=(
        \\    '(-d --delimiter)'{-d+,--delimiter=}'[Input field delimiter]:delimiter:'
        \\    '--tsv[Tab-separated input alias]'
        \\    '*'{-I+,--input-format=}'[Input format for the last URL or all inputs]:format:(csv tsv json ndjson yaml xml)'
        \\    '(-O --output-format)'{-O+,--output-format=}'[Output format]:format:(csv tsv json ndjson xml markdown html sql)'
        \\    '--json[Alias for --output-format json]'
        \\    '--sql-table=[SQL INSERT table name]:table name:'
        \\    '--no-type-inference[Treat all columns as TEXT]'
        \\    '--no-stdin[Do not read from stdin]'
        \\    '(-H --header)'{-H,--header}'[Print column names as first output row]'
        \\    '--max-rows=[Row limit]:rows:'
        \\    '*'{-u+,--url=}'[Fetch HTTP/HTTPS input (repeatable, NAME=URL)]:URL:'
        \\    '*--http-header=[HTTP request header for last --url]:header:'
        \\    '--max-body-size=[Maximum response body size for all --url]:bytes:'
        \\    '(-v --verbose)'{-v,--verbose}'[Force row count to stderr]'
        \\    '(-s --silent)'{-s,--silent}'[Suppress row count output]'
        \\    '--inspect:Inspect mode:(columns validate sample stats schema)'
        \\    '--columns[Inspect columns (deprecated)]'
        \\    '--validate[Validate input (deprecated)]'
        \\    '--stats[Print stats (deprecated)]'
        \\    '--profile[Print profile (deprecated)]'
        \\    '--schema[Print schema (deprecated)]'
        \\    '--sample::Number of rows:(1 5 10 25 50 100 500 1000)'
        \\    '--output=[Write results to file]:file:_files'
        \\    '--xml-root=[Root element name]:name:'
        \\    '--xml-row=[Row element name]:name:'
        \\    '*--json-path=[JSON array path for the last URL or global default]:path:'
        \\    '--disk[Use file-backed temp database]'
        \\    '(-S --save)'{-S+,--save=}'[Persist DB to file]:file:_files'
        \\    '--explain[Print query plan to stderr]'
        \\    '(-r --repl)'{-r,--repl}'[Enter interactive REPL mode]'
        \\    '--table[Force table output]'
        \\    '--no-table[Force CSV output]'
        \\    '--null-value=[Custom NULL representation]:string:'
        \\    '--html-class=[HTML table CSS class]:class:'
        \\    '--checksum[Compute SHA-256 checksum of result set to stderr]'
        \\    '*'{-p+,--param=}'[Bind SQL named parameter :NAME as TEXT (repeatable)]:param:'
        \\    '--completions=[Generate shell completions]:shell:(bash zsh fish)'
        \\    '(-f --file)'{-f+,--file=}'[Read SQL query from file]:file:_files'
        \\    '--sources=[Resolve named inputs from a YAML catalog]:file:_files'
        \\    '--skill[Print the bundled agent skill]'
        \\    '(-h --help)'{-h,--help}'[Show help message]'
        \\    '(-V --version)'{-V,--version}'[Show version]'
        \\    '*:file:_files'
        \\  )
        \\  _arguments $opts
        \\}
        \\
        \\_sql-pipe
        \\
    );
}

fn generateFish(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\complete -c sql-pipe -f
        \\
        \\# Input options
        \\complete -c sql-pipe -s d -l delimiter -r -d "Input field delimiter"
        \\complete -c sql-pipe -l tsv -d "Alias for --delimiter \\'\\\\t\\'"
        \\complete -c sql-pipe -s I -l input-format -r -f -a "csv tsv json ndjson yaml xml" -d "Input format"
        \\complete -c sql-pipe -s O -l output-format -r -f -a "csv tsv json ndjson xml markdown html sql" -d "Output format"
        \\complete -c sql-pipe -l json -d "Alias for --output-format json"
        \\
        \\# Query options
        \\complete -c sql-pipe -l sql-table -r -d "Target table for SQL INSERT"
        \\complete -c sql-pipe -l no-type-inference -d "Treat all columns as TEXT"
        \\complete -c sql-pipe -l no-stdin -d "Do not read from stdin"
        \\complete -c sql-pipe -s H -l header -d "Print column names as first output row"
        \\complete -c sql-pipe -l max-rows -r -d "Stop if more than N data rows read"
        \\complete -c sql-pipe -s u -l url -r -d "Fetch HTTP/HTTPS input (repeatable, NAME=URL)"
        \\complete -c sql-pipe -l http-header -r -d "HTTP request header for last --url"
        \\complete -c sql-pipe -l max-body-size -r -d "Maximum response body size for all --url"
        \\complete -c sql-pipe -s v -l verbose -d "Force row count to stderr"
        \\complete -c sql-pipe -s s -l silent -d "Suppress row count output"
        \\complete -c sql-pipe -l inspect -r -f -a "columns validate sample stats schema" -d "Inspect mode"
        \\complete -c sql-pipe -l columns -d "Inspect columns (deprecated)"
        \\complete -c sql-pipe -l validate -d "Validate input (deprecated)"
        \\complete -c sql-pipe -l stats -d "Print stats (deprecated)"
        \\complete -c sql-pipe -l profile -d "Print profile (deprecated)"
        \\complete -c sql-pipe -l schema -d "Print schema (deprecated)"
        \\complete -c sql-pipe -l sample -r -f -a "1 5 10 25 50 100 500 1000" -d "Print schema and sample rows"
        \\
        \\# Output options
        \\complete -c sql-pipe -l output -r -d "Write results to file"
        \\complete -c sql-pipe -l xml-root -r -d "Root element name for XML"
        \\complete -c sql-pipe -l xml-row -r -d "Row element name for XML"
        \\complete -c sql-pipe -l json-path -r -f -d "JSON array path for the last URL or global default"
        \\complete -c sql-pipe -l disk -d "Use file-backed temp database"
        \\complete -c sql-pipe -s S -l save -r -d "Use file as SQLite DB (persisted)"
        \\complete -c sql-pipe -l explain -d "Print query plan to stderr"
        \\complete -c sql-pipe -s r -l repl -d "Enter interactive REPL mode"
        \\complete -c sql-pipe -l table -d "Force pretty-printed table output"
        \\complete -c sql-pipe -l no-table -d "Force CSV output"
        \\complete -c sql-pipe -l null-value -r -d "Custom NULL representation"
        \\complete -c sql-pipe -l html-class -r -d "CSS class for HTML table"
        \\complete -c sql-pipe -l checksum -d "Compute SHA-256 checksum of result set to stderr"
        \\complete -c sql-pipe -s p -l param -r -d "Bind SQL named parameter :NAME as TEXT (repeatable)"
        \\
        \\# Meta options
        \\complete -c sql-pipe -l completions -r -f -a "bash zsh fish" -d "Generate shell completions"
        \\complete -c sql-pipe -s f -l file -r -d "Read SQL query from file"
        \\complete -c sql-pipe -l sources -r -d "Resolve named inputs from a YAML catalog"
        \\complete -c sql-pipe -l skill -d "Print the bundled agent skill"
        \\complete -c sql-pipe -s h -l help -d "Show help message"
        \\complete -c sql-pipe -s V -l version -d "Show version"
        \\
    );
}
