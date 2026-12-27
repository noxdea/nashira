# frozen_string_literal: true

require "tempfile"
require "stringio"
require "fileutils"

RSpec.describe Nashira do
  it "aggregates JUnit failures and skipped tests" do
    path = Tempfile.new(["nashira", ".xml"])
    path.write('<testsuite><testcase classname="a" name="ok" time="0.1"/><testcase name="bad"><failure/></testcase><testcase name="skip"><skipped/></testcase></testsuite>')
    path.close
    result = Nashira::JUnit.parse([path.path])
    expect(result.value).to have_attributes(total: 3, failed: 1, skipped: 1)
  ensure
    path&.unlink
  end

  it "parses simple coverage JSON" do
    path = Tempfile.new("coverage")
    path.write('{"metrics":{"lines":{"covered":9,"total":10}}}')
    path.close
    expect(Nashira::CoverageParser.parse(path.path).value.percent).to eq(90.0)
  ensure
    path&.unlink
  end

  it "accepts BOM-prefixed coverage JSON" do
    path = Tempfile.new("coverage")
    path.write("\uFEFF{\"percent\":91.5}")
    path.close
    expect(Nashira::CoverageParser.parse(path.path).value.percent).to eq(91.5)
  ensure
    path&.unlink
  end

  it "renders a readable summary" do
    tests = Nashira::Tests.new(total: 1, failed: 0, skipped: 0, duration: 0.1, slowest: [], failures: [])
    report = Nashira::Report.build(tests: tests)
    expect(Nashira::Summary.markdown(report)).to include("PASS")
  end

  it "keeps parser warnings visible and records the current history point" do
    dir = Dir.mktmpdir("nashira-cli")
    history = File.join(dir, "history.json")
    junit = File.join(dir, "broken.xml")
    File.write(junit, "<testsuite>")
    out = StringIO.new
    err = StringIO.new
    expect(Nashira::CLI.run(["build", "--junit", junit, "--history", history,
      "--now", "2026-01-01T00:00:00Z", "--out", File.join(dir, "card.png"),
      "--summary", File.join(dir, "summary.md")], out: out, err: err)).to eq(0)
    expect(err.string).to include("warning")
    expect(File.read(history)).to include("2026-01-01T00:00:00Z")
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  it "ignores malformed history shapes" do
    path = Tempfile.new("history")
    path.write('{"not":"an array"}')
    path.close
    expect(Nashira::History.load(path.path)).to eq([])
  ensure
    path&.unlink
  end

  it "replaces the trend with failed tests on a failed report" do
    tests = Nashira::Tests.new(total: 2, failed: 1, skipped: 0, duration: 1.0,
      slowest: [["slow", 0.9]], failures: ["broken"])
    history = [Nashira::HistoryPoint.new(commit: "a", coverage: 80, tests: 1, at: "t"),
      Nashira::HistoryPoint.new(commit: "b", coverage: 81, tests: 2, at: "t")]
    report = Nashira::Report.build(tests: tests, history: history)
    summary = Nashira::Summary.markdown(report)
    expect(summary).to include("Failed tests", "broken")
    expect(summary).not_to include("Coverage trend")
    expect(Nashira::View.call(report)).to be_a(Zaniah::Div)
  end

  def file(dir, name, content)
    File.join(dir, name).tap { |path| File.binwrite(path, content) }
  end

  # Returns the exit code, the summary, and the error output.
  def build(dir, *arguments)
    err = StringIO.new
    summary = File.join(dir, "summary.md")
    code = Nashira::CLI.run(["build", *arguments, "--out", File.join(dir, "card.png"), "--summary", summary], out: StringIO.new, err: err)
    [code, File.file?(summary) ? File.read(summary, encoding: "UTF-8") : nil, err.string]
  end

  it "reads the coverage formats of SimpleCov" do
    Dir.mktmpdir do |dir|
      {'{"result":{"line":93.5,"branch":80.0}}' => 93.5, '{"result":{"covered_percent":88.1}}' => 88.1,
        '{"metrics":{"covered_percent":75,"total_lines":4}}' => 75.0, '{"result":{"line":0.0}}' => 0.0,
        '{"lines":{"covered":1,"total":4}}' => 25.0}.each do |json, percent|
        expect(Nashira::CoverageParser.parse(file(dir, "c.json", json)).value&.percent).to eq(percent), json
      end
      ["{}", "[]", "5", '{"percent":1e999}', '{"percent":"high"}', '{"lines":{"covered":0,"total":0}}', ""].each do |json|
        expect(Nashira::CoverageParser.parse(file(dir, "c.json", json))).to have_attributes(value: nil, warnings: [/c\.json: ./]), json
      end
      expect(Nashira::CoverageParser.parse(File.join(dir, "missing.json")).warnings).to match([/missing\.json: No such file/])
    end
  end

  it "reads the coverage formats of other tools" do
    Dir.mktmpdir do |dir|
      {
        lcov: ["TN:a\nSF:x.rb\nDA:1,1\nDA:2,0\nDA:3,0\nLF:3\nLH:1\nend_of_record\nTN:b\nSF:x.rb\nDA:2,4\nend_of_record\nSF:y.js\nDA:1,1\nend_of_record\n", 3, 4],
        cobertura: ['<?xml version="1.0"?><!DOCTYPE coverage SYSTEM "http://cobertura.sourceforge.net/xml/coverage-04.dtd"><coverage line-rate="0.8" lines-covered="8" lines-valid="10"><packages/></coverage>', 8, 10],
        clover: ['<coverage generated="1"><project timestamp="1"><file name="a.php"><metrics statements="3" coveredstatements="1"/></file><metrics statements="8" coveredstatements="6"/></project></coverage>', 6, 8],
        jacoco: ['<!DOCTYPE report PUBLIC "-//JACOCO//DTD Report 1.1//EN" "report.dtd"><report name="x"><package name="p"><counter type="LINE" missed="9" covered="1"/></package><counter type="BRANCH" missed="1" covered="1"/><counter type="LINE" missed="5" covered="15"/></report>', 15, 20],
        istanbul: ['{"total":{"lines":{"total":10,"covered":9,"skipped":0,"pct":90}}}', 9, 10],
        coverage_py: ['{"files":{},"totals":{"covered_lines":3,"num_statements":4,"percent_covered":75.0}}', 3, 4]
      }.each do |name, (content, covered, total)|
        result = Nashira::CoverageParser.parse(file(dir, name.to_s, content))
        expect(result.warnings).to eq([]), name.to_s
        expect(result.value).to have_attributes(percent: covered * 100.0 / total, covered: covered, total: total)
      end
      expect(Nashira::CoverageParser.parse(file(dir, "rate", '<coverage line-rate="0.25"/>')).value.percent).to eq(25.0)
      ["<coverage/>", "<coverage", "<other/>", "SF:a\nend_of_record\n", "TN:\n", '<coverage line-rate="nope"/>'].each do |content|
        expect(Nashira::CoverageParser.parse(file(dir, "bad", content))).to have_attributes(value: nil, complete: false, warnings: [/bad: ./])
      end
    end
  end

  it "reads RSpec JSON next to JUnit files" do
    Dir.mktmpdir do |dir|
      examples = [{full_description: "Cart  adds", status: "passed", run_time: 0.5}, {full_description: "Cart removes", status: "pending", run_time: 0.1},
        {full_description: "Cart totals", status: "failed", run_time: 1.5, exception: {class: "X", message: "\nexpected: 3\n     got: 2"}}]
      file(dir, "rspec.json", JSON.generate(examples: examples, summary: {errors_outside_of_examples_count: 0}))
      file(dir, "junit.xml", '<testsuite><testcase name="ok" time="1"/></testsuite>')
      code, summary, err = build(dir, "--tests", File.join(dir, "{rspec.json,junit.xml}"), "--fail-on", "tests")
      expect([code, err]).to eq([1, "nashira: tests failed\n"])
      expect(summary).to include("4 (1 failed, 1 skipped)", "- `Cart totals`: `expected: 3`", "- `Cart totals` (1.500s)")

      broken = file(dir, "broken.json", JSON.generate(examples: examples.first(1), summary: {errors_outside_of_examples_count: 2}))
      expect(build(dir, "--junit", broken, "--fail-on", "tests")).to match([1, anything, /errors outside of examples: 2.*incomplete/m])
      expect(Nashira::JUnit.parse([file(dir, "other.json", "{}")])).to have_attributes(complete: false, warnings: [/no RSpec examples/])
    end
  end

  it "keeps the result of a test with a malformed time" do
    Dir.mktmpdir do |dir|
      path = file(dir, "a.xml", '<testsuite><testcase name="a" time="1,234.5"><failure/></testcase><testcase name="b" time="soon"><error/></testcase></testsuite>')
      result = Nashira::JUnit.parse([path])
      expect(result.value).to have_attributes(failed: 2, duration: 1234.5)
      expect(result.warnings).to match([/invalid time for b/])
      expect(Nashira::JUnit.parse([file(dir, "l.xml", %(<?xml version="1.0" encoding="ISO-8859-1"?><t><testcase name="r\xE9sum\xE9"/></t>).b)]).value.slowest).to eq([["résumé", 0.0]])
    end
  end

  it "fails a test policy that has no trustworthy results" do
    Dir.mktmpdir do |dir|
      passing = file(dir, "ok.xml", '<testsuite><testcase name="a"/></testsuite>')
      expect(build(dir, "--junit", passing, "--fail-on", "tests").first).to eq(0)
      [["--junit", file(dir, "broken.xml", "<testsuite>")], ["--junit", File.join(dir, "no*.xml")], ["--junit", file(dir, "empty.xml", "<testsuite/>")], []].each do |arguments|
        expect(build(dir, *arguments, "--fail-on", "tests")).to match([1, anything, /missing or incomplete/])
      end
      expect(build(dir, "--junit", passing, passing)).to match([1, anything, /unexpected argument.*quote globs/])
      expect(build(dir, "--fail-on", "flaky")).to match([1, anything, /--fail-on flaky/])
    end
  end

  it "reads the output of common benchmark tools" do
    Dir.mktmpdir do |dir|
      {
        [{name: "add", central_tendency: 12_897_615.56, ips: 12_897_615.56, error: 697_163}] => "12.9 M i/s",
        [{name: "add", ips: 0.25}, {name: "add", ips: 0}] => "0.25 i/s",
        {benchmarks: [{name: "add", real_time: 41.5, cpu_time: 40, time_unit: "ns"}]} => "41.5 ns",
        {benchmarks: [{name: "add", stats: {mean: 0.0021}}]} => "2.1 ms",
        {results: [{command: "add", mean: 1.234, stddev: 0.1}]} => "1.23 s"
      }.each do |data, expected|
        result = Nashira::Benchmarks.parse(file(dir, "b.json", JSON.generate(data)))
        expect(result.warnings).to eq([])
        expect(result.value.first.name).to eq("add")
        expect(Nashira.measure(result.value.first)).to eq(expected)
      end
    end
  end

  it "keeps untrusted report text inside code spans" do
    Dir.mktmpdir do |dir|
      junit = file(dir, "a.xml", '<t><testcase name="`x` &lt;img&gt; @me&#10;# h"><failure message="got ``y`` | @you"/></testcase></t>')
      bench = file(dir, "b.json", JSON.generate([{name: "a|b\\|c\n<b>", value: 1, unit: "|ms", delta: -3.1}, {name: "none"}]))
      code, summary, = build(dir, "--junit", junit, "--bench", bench, "--branch", "x|y", "--commit", "abc", "--run-url", "https://example.com/run/1")
      expect(code).to eq(0)
      expect(summary).to include("- `` `x` <img> @me # h ``: ```got ``y`` | @you```")
      expect(summary).to include("| `a\\|b\\ \\|c <b>` | `1.0 \\|ms (-3.1)` |", "| Branch | `x\\|y` |", "| Commit | `abc` |", "[View run](<https://example.com/run/1>)")
      expect(summary).to match(/### Warnings\n- `.*none has no numeric value`/)
      expect(build(dir, "--run-url", "javascript:alert(1)")).to match([1, anything, /--run-url/])
    end
  end

  it "compares benchmarks with the last history point that has them" do
    Dir.mktmpdir do |dir|
      history = File.join(dir, "history.json")
      run = lambda do |*entries|
        path = file(dir, "bench.json", JSON.generate(entries))
        build(dir, "--bench", path, "--history", history)[1]
      end
      expect(run.call({name: "parse", value: 10, unit: "ms"}, {name: "draw", value: 0, unit: "ms"})).to include("`10.0 ms`", "`0.0 ms`")
      expect(run.call({name: "draw", value: 5, unit: "ms"})).to include("`5.0 ms`")
      text = run.call({name: "parse", value: 12.5, unit: "ms"}, {name: "draw", value: 4, unit: "s"}, {name: "new", value: 1, delta: "x"})
      expect(text).to include("`12.5 ms (+25.0%)`", "`4.0 s`", "`1.0 (x)`")
      expect(JSON.parse(File.read(history)).map { |point| point["benchmarks"].length }).to eq([2, 1, 3])
      File.write(history, '[{"benchmarks":{"parse":["a","ms"]}},{"benchmarks":3}]')
      expect(run.call({name: "parse", value: 1, unit: "ms"})).to include("`1.0 ms`")
    end
  end

  it "shows where failed tests are" do
    Dir.mktmpdir do |dir|
      rspec = file(dir, "rspec.json", JSON.generate(examples: [{full_description: "a", status: "failed", file_path: "./spec/a_spec.rb", line_number: 12,
        exception: {message: "no"}}]))
      junit = file(dir, "junit.xml", '<testsuite><testcase name="b" file="test/b.rb" line="3"><failure/></testcase><testcase name="c"><failure/></testcase></testsuite>')
      expect(build(dir, "--tests", rspec, "--tests", junit)[1]).to include("- `a` (`spec/a_spec.rb:12`): `no`", "- `b` (`test/b.rb:3`)\n", "- `c`\n")
    end
  end

  it "compares coverage with the last history point" do
    Dir.mktmpdir do |dir|
      history = file(dir, "history.json", '[{"coverage":95.0},{"coverage":"bad"},{"commit":"x"}]')
      coverage = file(dir, "c.json", '{"result":{"line":93.5}}')
      arguments = ["--coverage", coverage, "--fail-on", "coverage-drop"]
      expect(build(dir, *arguments, "--history", history)).to match([1, /93\.50% \(-1\.50%\)/, /coverage dropped/])
      expect(JSON.parse(File.read(history)).last["coverage"]).to eq(93.5)
      expect(build(dir, *arguments, "--history", history).first).to eq(0)
      expect(build(dir, *arguments)).to match([1, anything, /requires --base-coverage or --history/])
    end
  end

  it "reads long escaped failure messages" do
    Dir.mktmpdir do |dir|
      text = "expected &lt;a&gt;\n#{"&lt;" * 11_000}"
      attribute = "&quot;" * 11_000
      path = file(dir, "long.xml", %(<t><testcase name="body"><failure>#{text}</failure></testcase><testcase name="attribute"><error message="#{attribute}"/></testcase></t>))
      result = Nashira::JUnit.parse([path])
      expect(result.warnings).to be_empty
      expect(result.value.messages).to eq(["expected <a>", "#{'"' * 200}…"])
    end
  end

  it "keeps expansion limits for entities that a report declares" do
    Dir.mktmpdir do |dir|
      entities = (1..9).map { |level| %(<!ENTITY e#{level} "#{"&e#{level - 1};" * 10}">) }.join
      bomb = %(<!DOCTYPE t [<!ENTITY e0 "0123456789">#{entities}]><t><testcase name="a"><failure>&e9;</failure></testcase><testcase name="b"/>#{" " * 100_000}</t>)
      code, summary, err = build(dir, "--junit", file(dir, "bomb.xml", bomb))
      expect(code).to eq(0)
      expect(summary).to include("2 (1 failed, 0 skipped)")
      expect(err).to match(/bomb\.xml: no message for a: .*expansion/)

      named = bomb.sub('name="a"', 'name="&e9;"')
      expect(Nashira::JUnit.parse([file(dir, "name.xml", named)])).to have_attributes(complete: false, warnings: [/expansion/])
    end
  end

  it "keeps a malformed history file" do
    Dir.mktmpdir do |dir|
      history = file(dir, "history.json", '[{"coverage":95.0}')
      expect(build(dir, "--history", history)).to match([0, anything, /not a history file/])
      expect(File.read("#{history}.invalid")).to eq('[{"coverage":95.0}')
      expect(JSON.parse(File.read(history)).length).to eq(1)
    end
  end

  it "reports unwritable output without a backtrace" do
    Dir.mktmpdir do |dir|
      blocked = file(dir, "file", "")
      err = StringIO.new
      expect(Nashira::CLI.run(["--out", File.join(blocked, "card.png"), "--summary", File.join(dir, "s.md")], err: err)).to eq(1)
      expect(err.string).to start_with("nashira: ")
    end
  end
end
