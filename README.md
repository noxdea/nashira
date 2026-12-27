<h1 align="center">Nashira</h1>

<p align="center">
  <strong>Deterministic CI report cards for JUnit, SimpleCov, and benchmark JSON.</strong>
</p>

<p align="center">
  <a href="https://rubygems.org/gems/nashira"><img src="https://img.shields.io/gem/v/nashira?style=flat-square" alt="Gem version"></a>
  <a href="https://rubygems.org/gems/nashira"><img src="https://img.shields.io/gem/dt/nashira?style=flat-square" alt="Gem downloads"></a>
  <a href="https://github.com/noxdea/nashira/actions/workflows/main.yml"><img src="https://github.com/noxdea/nashira/actions/workflows/main.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Ruby-%3E%3D%203.2-CC342D?style=flat-square" alt="Ruby 3.2 or newer">
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#github-action">GitHub Action</a> ·
  <a href="#failure-policies">Failure policies</a> ·
  <a href="#development">Development</a>
</p>

---

Nashira creates deterministic CI report cards from JUnit, SimpleCov, and
benchmark JSON. Every build writes both a PNG and a Markdown summary, so the
report remains useful when images are unavailable.

## Features

- **One CI snapshot** — combine tests, coverage, benchmarks, and run metadata.
- **Common formats** — read JUnit XML and RSpec JSON, and seven coverage formats.
- **Resilient parsing** — malformed report files become visible warnings.
- **Deterministic output** — render repeatable PNG cards through Zaniah.
- **Markdown fallback** — always emit a readable table for Job Summaries.
- **Coverage history** — retain up to 50 points and show recent trends.
- **Failure policies** — fail on test failures or coverage regression.
- **GitHub integration** — cache history, publish a history branch, or update a pull request comment.

## Installation

```bash
gem install nashira
```

Nashira requires Ruby 3.2 or newer.

## Quick start

```bash
nashira build \
  --junit "tmp/junit/*.xml" \
  --coverage coverage/.last_run.json \
  --bench tmp/benchmarks.json \
  --history .ci-history/history.json \
  --out nashira-card.png \
  --summary nashira-summary.md
```

The Markdown output includes test counts, coverage and delta, benchmark values
and deltas, slow tests, failures with their messages and locations, warnings, and a
coverage trend when enough history exists. Coverage deltas compare with
`--base-coverage`, or with the last coverage in the history file. Benchmark deltas
compare with the last value in the history file that has the same unit.

Quote globs so that Nashira expands them, and repeat `--junit` for more. A report
file that is missing or malformed becomes a warning on standard error and in the
summary. Text from report files appears in code spans, so it cannot add markup or
mention people when the summary is posted.

`--tests`, also named `--junit`, reads JUnit XML and the output of
`rspec --format json --out tmp/rspec.json`, which needs no extra gem.
`--coverage` recognizes these line coverage reports by their content:

| Format | Written by |
|---|---|
| SimpleCov JSON | `coverage/.last_run.json` |
| LCOV | `simplecov-lcov`, c8, Vitest, `node --test` |
| Cobertura XML | `simplecov-cobertura`, `coverage xml`, Coverlet |
| Clover XML | PHPUnit |
| JaCoCo XML | Gradle and Maven |
| Istanbul JSON summary | nyc, Jest, Vitest |
| coverage.py JSON | `coverage json` |

`--bench` reads the JSON of benchmark-ips (`x.json! "tmp/benchmarks.json"`), Google
Benchmark, pytest-benchmark, and hyperfine. For other tools, write an array, or an
object with the array under `benchmarks` or `results`. `delta` is
shown as written instead of the comparison:

```json
[{ "name": "parse", "value": 12.5, "unit": "ms", "delta": "-3.1%" }]
```

## GitHub Action

```yaml
permissions:
  contents: read

steps:
  - uses: actions/checkout@v4
  - name: Run tests
    run: bundle exec rake
  - uses: noxdea/nashira@v0.1.1
    with:
      junit: "tmp/junit/*.xml"
      coverage: coverage/.last_run.json
      bench: tmp/benchmarks.json
```

The action appends the generated Markdown to `GITHUB_STEP_SUMMARY` and caches
history by default. It adds the branch, the commit, and a link to the run.

| Input | Default | Description |
|---|---|---|
| `junit` | — | JUnit XML or RSpec JSON glob |
| `coverage` | — | Coverage report path |
| `bench` | — | Benchmark JSON path |
| `history` | `.ci-history/history.json` | History JSON path |
| `out` | `nashira-card.png` | PNG output path |
| `summary` | `nashira-summary.md` | Markdown output path |
| `history-branch` | — | Orphan branch used for persistent history and the image |
| `comment-on-pr` | `false` | Update one Nashira pull request comment |

`history-branch` requires `contents: write`. Pull request comments require
`issues: write`; pass `github-token` only when the default token is not
suitable.

## Failure policies

Fail when tests fail:

```bash
nashira build --junit "tmp/junit/*.xml" --fail-on tests
```

Missing, unreadable, or empty test results fail this policy too.

Fail when coverage drops below an explicit baseline:

```bash
nashira build \
  --coverage coverage/.last_run.json \
  --base-coverage 92.5 \
  --fail-on coverage-drop
```

Without `--base-coverage`, the policy compares with the last coverage in the
`--history` file. Each build adds a point, so a second build after a drop compares
with the lower value. Repeat `--fail-on` to apply both policies.

Use `--theme`, `--title`, `--branch`, `--commit`, and `--run-url` to attach
presentation and run metadata. Characters missing from the bundled font come from
the fonts installed on the machine.

## Development

```bash
bundle install
bundle exec rake
bundle exec rbs -I sig validate
gem build --strict nashira.gemspec
```

## Contributing

Bug reports and pull requests are welcome on
[GitHub](https://github.com/noxdea/nashira).

## License

Nashira is available under the [MIT License](LICENSE.txt).
