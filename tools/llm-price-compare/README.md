# llm-price-compare

Estimate the monthly cost of a text workload across the [OpenRouter model catalog](https://openrouter.ai/api/v1/models). The tool reads public pricing metadata. It needs no API key and sends no prompts. All filtering and cost calculations run locally in [compare.sql](compare.sql).

## Run

Use Bash and a recent `sql-pipe` on your PATH, or set `SQL_PIPE` to the binary path. From the repository root:

```bash
tool=tools/llm-price-compare/llm-price-compare

# 50 million input tokens and 10 million output tokens per month
"$tool" --input 50M --output 10M --context 128K

# Models that accept images and support tool calls, up to $50 per month
"$tool" --input 50M --output 10M --tools --vision --budget 50

# Save the five cheapest matches from two model families
"$tool" --provider openai,anthropic --limit 5 --json > prices.json
```

By default the comparison uses **1M input and 1M output tokens per month** and shows the 20 cheapest matches as Markdown. Counts accept whole numbers with optional decimal K (1,000) or M (1,000,000) suffixes. Run `--help` for all options.

- `--context` sets the minimum context window for a single request. Monthly totals may span many requests.
- `--provider` matches the entire prefix before the slash in a model ID, ignoring case. This identifies the model publisher, not the inference host.
- `--vision` requires image input and `--tools` requires the `tools` parameter. Both can be combined.
- `--budget` is inclusive. Results are ordered by estimated cost before display rounding, then by model ID. An empty JSON result is `[]`.

## Try it offline

```bash
tools/llm-price-compare/llm-price-compare \
  --fixture tools/llm-price-compare/fixture.json \
  --input 50M --output 10M --context 128K --tools
```

| model | context_length | input_usd_per_m | output_usd_per_m | monthly_usd |
| --- | ---: | ---: | ---: | ---: |
| atlas/vision | 128000 | 0.1 | 0.4 | 9.0 |

The synthetic model costs $0.10 per million input tokens and $0.40 per million output tokens. The estimate is 50 × $0.10 + 10 × $0.40 = **$9 per month**.

The live command uses `sql-pipe --url`. When an HTTPS proxy is configured and curl is installed, curl fetches the catalog through the proxy and pipes it to sql-pipe. Use `--fixture FILE` for a saved OpenRouter response or `--fixture -` for stdin. Both paths use `--json-path data` and the same query.

## What the estimate covers

The query multiplies OpenRouter's base per-token `pricing.prompt` and `pricing.completion` rates by the supplied counts. It excludes missing, nonnumeric or negative token rates and models with a nonzero per-request charge. Zero token rates are eligible. Free plans may have usage limits.

The estimate assumes the same token counts across models. It omits tiered context pricing, caching, separate reasoning charges, media and tool fees. In particular, `--vision` filters capabilities without pricing images. Check the provider's terms and the model variant (such as batch) before budgeting.

## Tests

```bash
SQL_PIPE="$PWD/zig-out/bin/sql-pipe" bash tools/llm-price-compare/test.sh
```

Tests use the bundled synthetic catalog and make no network requests.
