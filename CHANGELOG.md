# Changelog

## Unreleased

- Leave the coverage trend out of the summary when no build in the history has coverage.

## 0.1.2 - 2026-12-28

- Read benchmarks from the JSON of benchmark-ips, Google Benchmark, pytest-benchmark, and hyperfine.
- Record benchmarks in the history file, and show the change since the last build.
- Show the file and line of failed tests when the report has them, as RSpec's JSON and many JUnit reporters do.

## 0.1.1 - 2026-12-24

- Read coverage from LCOV, Cobertura, Clover, JaCoCo, Istanbul, and coverage.py reports.
- Read test results from `rspec --format json`, and add `--tests` as another name for `--junit`.
- Read SimpleCov's `.last_run.json`, and warn when a coverage file is missing or has no line coverage instead of reporting 0%.
- Count failed tests whose time is malformed, and accept times with thousands separators.
- Fail `--fail-on tests` when results are missing, unreadable, or empty, and reject unknown policies.
- Reject extra arguments. An unquoted `--junit` glob dropped every file after the first.
- Put text from report files in code spans in the summary, so it cannot add markup or mention people.
- Show failure messages, benchmark deltas, warnings, the branch, the commit, and a link to the run.
- Compare coverage with the last history point when `--base-coverage` is not given.
- Keep a malformed history file as `FILE.invalid` instead of overwriting it, and write history atomically.
- Draw characters missing from the bundled font, such as Japanese, with installed fonts.
- Report files that cannot be read or written without a backtrace.
- Read failure messages with more than 10 KB of escaped text, such as long backtraces and diffs, which stopped the report. Files that declare their own entities keep the limit, and a message over it becomes a warning.
- Draw the slowest tests as plain rows, and parse JUnit files faster.

## 0.1.0 - 2026-09-20

- Initial release.
