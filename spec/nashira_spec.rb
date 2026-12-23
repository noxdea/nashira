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
