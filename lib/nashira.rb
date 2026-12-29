# frozen_string_literal: true

require "json"
require "fileutils"
require "optparse"
require "rexml/document"
require "rexml/parsers/pullparser"
require "time"
require "zlib"
require "zaniah"
require "zaniah/ui"
require_relative "nashira/version"

module Nashira
  class Error < StandardError; end
  # Messages and locations line up with failures; either may be empty.
  Tests = Data.define(:total, :failed, :skipped, :duration, :slowest, :failures, :messages, :locations) do
    def initialize(messages: [], locations: [], **values) = super
  end
  CoverageData = Data.define(:percent, :covered, :total, :delta)
  Bench = Data.define(:name, :value, :unit, :delta)
  # benchmarks maps each name to its value and unit.
  HistoryPoint = Data.define(:commit, :coverage, :tests, :at, :benchmarks) do
    def initialize(benchmarks: {}, **values) = super
  end
  Report = Data.define(:status, :repository, :branch, :commit, :run_url, :finished_at,
    :duration, :tests, :coverage, :benchmarks, :history) do
    def self.build(tests: nil, coverage: nil, benchmarks: [], history: [], **metadata)
      status = tests&.failed.to_i.positive? ? :fail : :pass
      new(status: status, repository: metadata[:repository], branch: metadata[:branch],
        commit: metadata[:commit], run_url: metadata[:run_url], finished_at: metadata[:finished_at],
        duration: tests&.duration, tests: tests, coverage: coverage,
        benchmarks: benchmarks || [], history: history || [])
    end
  end
  # Incomplete results lack the content of at least one report file.
  ParseResult = Data.define(:value, :warnings, :complete) do
    def initialize(complete: true, **values) = super
  end

  module Input
    module_function

    def json(path) = JSON.parse(File.read(path, encoding: "UTF-8").delete_prefix("\uFEFF"))

    def number(value)
      number = Float(value)
      raise ArgumentError, "number is out of range: #{value}" unless number.finite?
      number
    end
  end

  module JUnit
    MESSAGE_LIMIT = 200
    module_function

    def parse(paths, top: 5)
      warnings = []
      cases = []
      complete = true
      files = Array(paths).flat_map do |path|
        Dir[path.to_s].select { |match| File.file?(match) }.tap { |matches| warnings << "no JUnit files match #{path}" if matches.empty? }
      end
      files.uniq.sort.each do |path|
        source = File.binread(path)
        if source.match?(/\A(?:\xEF\xBB\xBF)?\s*\{/n)
          examples, broken = rspec(Input.json(path), path)
          cases.concat(examples)
          next unless broken.positive?
          complete = false
          warnings << "#{path}: errors outside of examples: #{broken}"
          next
        end
        root = document(source).root
        raise REXML::ParseException, "missing root" unless root
        root.each_element(".//testcase") do |testcase|
          name = [testcase.attributes["classname"], testcase.attributes["name"]].compact.join("#").split.join(" ")
          name = "unknown" if name.empty?
          children = testcase.children.grep(REXML::Element)
          result = %w[failure error skipped].filter_map { |kind| children.find { |child| child.name == kind } }.first
          cases << [name, seconds(testcase.attributes["time"]) { warnings << "#{path}: invalid time for #{name}" },
            result ? result.name.to_sym : :pass, result, path, location(testcase.attributes["file"], testcase.attributes["line"])]
        end
      rescue StandardError => error
        complete = false
        warnings << "#{path}: #{error.message.lines.first.to_s.strip}"
      end
      failures = cases.select { |_, _, kind| %i[failure error].include?(kind) }
      result = Tests.new(total: cases.length, failed: failures.length,
        skipped: cases.count { |_, _, kind| kind == :skipped }, duration: cases.sum { |_, time| time },
        slowest: cases.sort_by { |_, time| -time }.first(top).map { |name, time| [name, time] },
        failures: failures.first(8).map(&:first), messages: failures.first(8).map do |name, _, _, element, path|
          message(element)
        rescue RuntimeError => error
          warnings << "#{path}: no message for #{name}: #{error.message}"
          ""
        end, locations: failures.first(8).map(&:last))
      ParseResult.new(value: result, warnings: warnings, complete: complete && cases.any?)
    end

    # The output of rspec --format json, which needs no extra gem.
    def rspec(data, path)
      raise Error, "no RSpec examples found" unless data["examples"].is_a?(Array)
      cases = data["examples"].map do |example|
        name = example["full_description"].to_s.split.join(" ")
        kind = {"failed" => :failure, "pending" => :skipped}.fetch(example["status"], :pass)
        time = example["run_time"]
        [name.empty? ? "unknown" : name, time.is_a?(Numeric) ? time.to_f : 0.0, kind, example.dig("exception", "message").to_s, path,
          location(example["file_path"], example["line_number"])]
      end
      [cases, data.dig("summary", "errors_outside_of_examples_count").to_i]
    end

    def location(file, line)
      file = file.to_s.delete_prefix("./")
      file.empty? || line.to_s.empty? ? file : "#{file}:#{line}"
    end

    # REXML refuses text whose references expand to more than 10 KB, as in a long
    # backtrace or diff. Without a document type, no reference is longer expanded than
    # written, so the size of the file is a safe limit. Declared entities keep the default.
    def document(source)
      document = REXML::Document.new(source)
      if document.doctype.nil? && document.respond_to?(:entity_expansion_text_limit=)
        document.entity_expansion_text_limit = source.bytesize
      end
      document
    end

    # Some reporters write thousands separators.
    def seconds(value)
      value.to_s.strip.empty? ? 0.0 : Input.number(value.delete(","))
    rescue ArgumentError
      yield
      0.0
    end

    def message(element)
      texts = element.is_a?(String) ? [element] : [element.attributes["message"], element.texts.map(&:value).join]
      text = texts.compact.map(&:strip).find { |value| !value.empty? }.to_s
      line = text.lines.first.to_s.strip
      line.length > MESSAGE_LIMIT ? "#{line[0, MESSAGE_LIMIT]}…" : line
    end
    private_class_method :rspec, :location, :document, :seconds, :message
  end

  module CoverageParser
    module_function

    def parse(path, base: nil)
      return ParseResult.new(value: nil, warnings: []) unless path
      data = data(path)
      data = {} unless data.is_a?(Hash)
      section = [data["result"], data["metrics"], data["total"], data["totals"], data].grep(Hash).first
      lines = section["line"] || section["lines"] || data["lines"] || section
      lines = {"percent" => lines} unless lines.is_a?(Hash)
      percent = [lines, section, data].filter_map { |values| values["percent"] || values["covered_percent"] }.first
      covered = lines["covered"] || lines["covered_lines"] || data["covered"]
      total = lines["total"] || lines["num_statements"] || data["total"]
      total = nil unless total.is_a?(Numeric)
      percent ||= covered.to_f * 100 / total if covered && total&.positive?
      raise Error, "no line coverage found" unless percent
      percent = Input.number(percent)
      ParseResult.new(value: CoverageData.new(percent: percent, covered: covered, total: total,
        delta: base.nil? ? nil : percent - base.to_f), warnings: [])
    # REXML reports malformed XML and excessive entity expansion as a RuntimeError.
    rescue JSON::ParserError, SystemCallError, ArgumentError, TypeError, NoMethodError, RuntimeError, Error => error
      ParseResult.new(value: nil, warnings: ["#{path}: #{error.message.lines.first.to_s.strip}"], complete: false)
    end

    def data(path)
      source = File.binread(path)
      return xml(source) if source.match?(/\A(?:\xEF\xBB\xBF)?\s*</n)
      return lcov(source) if source.match?(/^(?:TN|SF):/n)
      Input.json(path)
    end

    # LCOV may list a file once for each test. A line counts once, and any hit covers it.
    def lcov(source)
      hits = Hash.new { |files, name| files[name] = {} }
      name = nil
      source.each_line do |line|
        case line
        when /\ASF:(.+)/n then name = $1.strip
        when /\ADA:(\d+),(-?\d+)/n then hits[name][$1] ||= $2.to_i.positive? if name
        end
      end
      lines = hits.each_value.flat_map(&:values)
      {"covered" => lines.count(true), "total" => lines.length}
    end

    # Reads the totals of Cobertura, Clover, and JaCoCo reports.
    def xml(source)
      parser = REXML::Parsers::PullParser.new(source)
      path = []
      while parser.has_next?
        event = parser.pull
        path.pop if event.end_element?
        next unless event.start_element?
        attributes = event[1]
        case path.push(event[0])
        when %w[coverage]
          covered, total = attributes.values_at("lines-covered", "lines-valid")
          return {"covered" => Integer(covered), "total" => Integer(total)} if covered && total.to_i.positive?
          return {"percent" => Input.number(attributes["line-rate"]) * 100} if attributes["line-rate"]
        when %w[coverage project metrics]
          return {"covered" => Integer(attributes["coveredstatements"]), "total" => Integer(attributes["statements"])}
        when %w[report counter]
          next unless attributes["type"] == "LINE"
          covered = Integer(attributes["covered"])
          return {"covered" => covered, "total" => covered + Integer(attributes["missed"])}
        end
      end
      {}
    end
    private_class_method :data, :lcov, :xml
  end

  module Benchmarks
    module_function

    def parse(path)
      return ParseResult.new(value: [], warnings: []) unless path
      value = Input.json(path)
      values = value.is_a?(Array) ? value : value["benchmarks"] || value["results"]
      raise Error, "no benchmarks found" unless values.is_a?(Array)
      warnings = []
      values = values.each_with_index.filter_map do |entry, index|
        entry = {"value" => entry} unless entry.is_a?(Hash)
        name = (entry["name"] || entry["label"] || entry["command"] || "bench-#{index}").to_s
        value, unit = reading(entry)
        Bench.new(name: name, value: value, unit: unit, delta: entry["delta"])
      rescue ArgumentError, TypeError
        warnings << "#{path}: #{name} has no numeric value"
        nil
      end
      ParseResult.new(value: values, warnings: warnings, complete: warnings.empty?)
    rescue JSON::ParserError, SystemCallError, TypeError, NoMethodError, Error => error
      ParseResult.new(value: [], warnings: ["#{path}: #{error.message}"], complete: false)
    end

    # The value and unit of an entry: Nashira's own format, benchmark-ips, Google Benchmark, pytest-benchmark, or hyperfine.
    def reading(entry)
      return [Input.number(entry["value"]), entry["unit"].to_s] if entry.key?("value")
      return scaled(entry["ips"], "i/s", 0..3) if entry["ips"]
      return [Input.number(entry["real_time"]), entry["time_unit"].to_s] if entry["real_time"]
      scaled(entry["stats"].is_a?(Hash) ? entry["stats"]["mean"] : entry["mean"], "s", -3..0)
    end

    # 12897615.56 i/s reads as 12.9 M i/s, and 0.0021 s as 2.1 ms.
    def scaled(value, unit, powers)
      value = Input.number(value)
      power = value.zero? ? 0 : (Math.log10(value.abs) / 3).floor.clamp(powers)
      prefix = {-3 => "n", -2 => "µ", -1 => "m", 1 => "k ", 2 => "M ", 3 => "G "}[power]
      [(value / 1000.0**power).round(2), "#{prefix}#{unit}"]
    end

    # Adds the change since the last point of the history that has the benchmark in the same unit.
    def compare(benchmarks, history)
      benchmarks.map do |bench|
        next bench if bench.delta
        last = history.reverse_each.filter_map { |point| point.benchmarks[bench.name] }.first
        next bench unless last && last[1] == bench.unit && last[0].nonzero?
        bench.with(delta: format("%+.1f%%", (bench.value - last[0]) * 100.0 / last[0].abs))
      end
    end
    private_class_method :reading, :scaled
  end

  module History
    MAX = 50
    module_function

    def load(path)
      read(path) || []
    end

    # Returns nil for a file that exists but does not hold a history.
    def read(path)
      return [] unless path && File.file?(path)
      values = Input.json(path)
      return unless values.is_a?(Array)
      values.filter_map do |entry|
        next unless entry.is_a?(Hash)
        coverage = entry["coverage"]
        benchmarks = entry["benchmarks"].is_a?(Hash) ? entry["benchmarks"].select { |_, reading| reading in [Numeric, String] } : {}
        HistoryPoint.new(commit: entry["commit"], coverage: coverage.is_a?(Numeric) ? coverage : nil, tests: entry["tests"],
          at: entry["at"], benchmarks: benchmarks)
      end
    rescue JSON::ParserError
      nil
    end

    def append(path, point)
      current = read(path)
      File.rename(path, "#{path}.invalid") unless current
      values = [*current, point].last(MAX)
      FileUtils.mkdir_p(File.dirname(path))
      # An interrupted build must not leave half a file behind.
      File.write("#{path}.tmp", JSON.pretty_generate(values.map { |value| value.to_h.reject { |key, item| key == :benchmarks && item.empty? } }) + "\n")
      File.rename("#{path}.tmp", path)
      values
    end
  end

  RUN_URL = %r{\Ahttps?://[^\s<>|\\]+\z}

  module Summary
    module_function

    def markdown(report, image: nil, warnings: [])
      lines = ["## Nashira: #{report.status.to_s.upcase}", ""]
      lines << "![CI report](#{destination(image)})" << "" if image
      lines << "| Metric | Value |" << "| --- | --- |"
      {"Report" => report.repository, "Branch" => report.branch, "Commit" => report.commit}.each do |label, value|
        lines << "| #{label} | #{code(value, table: true)} |" unless value.to_s.strip.empty?
      end
      lines << "| Run | [View run](<#{report.run_url}>) |" if report.run_url&.match?(RUN_URL)
      if report.tests
        lines << "| Tests | #{report.tests.total} (#{report.tests.failed} failed, #{report.tests.skipped} skipped) |"
      end
      if report.coverage
        delta = report.coverage.delta ? format(" (%+.2f%%)", report.coverage.delta) : ""
        lines << "| Coverage | #{format("%.2f", report.coverage.percent)}%#{delta} |"
      end
      report.benchmarks.each { |bench| lines << "| #{code(bench.name, table: true)} | #{code(Nashira.measure(bench), table: true)} |" }
      if report.status != :fail && report.history.length > 1
        trend = report.history.last(20).filter_map(&:coverage).map { |value| format("%.2f", value) }.join(" → ")
        lines << "| Coverage trend | #{trend} |" unless trend.empty?
      end
      if report.tests&.slowest&.any?
        lines.concat(["", "### Slowest tests", *report.tests.slowest.map { |name, seconds| "- #{code(name)} (#{format("%.3f", seconds)}s)" }])
      end
      if report.tests&.failures&.any?
        if report.status == :fail
          rest = report.tests.failed - report.tests.failures.length
          lines.concat(["", "### Failed tests"], report.tests.failures.zip(report.tests.messages, report.tests.locations).map do |name, message, location|
            entry = location.to_s.empty? ? "- #{code(name)}" : "- #{code(name)} (#{code(location)})"
            message.to_s.empty? ? entry : "#{entry}: #{code(message)}"
          end)
          lines << "- and #{rest} more" if rest.positive?
        end
      end
      lines.concat(["", "### Warnings", *warnings.map { |warning| "- #{code(warning)}" }]) if warnings.any?
      lines.join("\n") + "\n"
    end

    # Report files are untrusted. Inside a code span, GitHub ignores markup, links, and mentions.
    def code(value, table: false)
      text = value.to_s.gsub(/[[:cntrl:][:space:]]+/, " ").strip
      # A backslash directly before an escaped pipe would undo the escape.
      text = text.gsub("\\|", "\\ |").gsub("|") { "\\|" } if table
      fence = "`" * (text.scan(/`+/).map(&:length).max.to_i + 1)
      padding = text.start_with?("`") || text.end_with?("`") ? " " : ""
      "#{fence}#{padding}#{text}#{padding}#{fence}"
    end

    def destination(path) = path.to_s.gsub(%r{[^\w./~+:@-]}) { |character| character.bytes.map { |byte| format("%%%02X", byte) }.join }
    private_class_method :code, :destination
  end

  module View
    module_function

    def call(report, theme: Zaniah::Theme.dark)
      title = "[#{report.status.to_s.upcase}] #{report.repository || "CI report"}"
      status = report.status == :pass ? :success : :danger
      header = Zaniah::UI::Card.new(
        Zaniah::UI::Label.new(title, size: :xl),
        Zaniah::Div.new.flex_row.items_center.gap(12).child(Zaniah::UI::Badge.new(report.status.to_s.upcase, variant: status))
          .child(line([report.branch, report.commit, report.finished_at].compact.join(" · "), theme))
      )
      metrics = Zaniah::Div.new.flex_row.gap(12).children([
        metric("Tests", report.tests && "#{report.tests.total} (#{report.tests.failed} failed)", theme),
        metric("Coverage", report.coverage && format("%.2f%%", report.coverage.percent), theme),
        *report.benchmarks.first(3).map { |bench| metric(bench.name, Nashira.measure(bench), theme) }
      ].compact)
      trend = if report.status != :fail && report.history.length > 1
        values = report.history.last(20).filter_map(&:coverage)
        Zaniah::UI::Card.new(Zaniah::UI::Label.new("Coverage trend", size: :md), Zaniah::UI::Sparkline.new(values, width: 640, height: 120)) unless values.empty?
      elsif report.tests&.failures&.any?
        Zaniah::UI::Card.new(Zaniah::UI::Label.new("Failed tests", size: :md),
          *report.tests.failures.first(8).map { |name| line(name, theme) })
      end
      slow = if report.tests&.slowest&.any?
        report.tests.slowest.map do |name, seconds|
          Zaniah::Div.new.flex_row.gap(12).child(Zaniah::Div.new.w(80).child(Zaniah::UI::Label.new(format("%.3fs", seconds), size: :sm)))
            .child(line(name, theme))
        end
      end
      root = Zaniah::Div.new.flex_col.p(48).gap(18).bg(theme.colors.background).child(header).child(metrics)
      root.child(trend) if trend
      root.child(Zaniah::UI::Card.new(Zaniah::UI::Label.new("Slowest tests", size: :md), *slow)) if slow
      root
    end

    def line(text, theme)
      text = Zaniah::Text.new(text.to_s, size: theme.typography.size_sm, color: theme.colors.text_muted, ellipsis: true)
      Zaniah::Div.new.flex_col.flex_1.style(min_width: 0).child(text)
    end

    def metric(label, value, _theme)
      return unless value
      Zaniah::UI::Card.new(Zaniah::UI::Label.new(label, tone: :muted, size: :xs), Zaniah::UI::Label.new(value, size: :lg))
    end
  end

  class Renderer
    def initialize(theme: Zaniah::Theme.dark, width: 1200, height: 800)
      @theme, @width, @height = theme, width, height
      @font = Zaniah::TextSystem::FontDB.new(paths: []).find(family: theme.typography.font_sans)
      # Installed fonts only supply the characters that the bundled font lacks.
      @font_db = Zaniah::TextSystem::FontDB.new
      @text_system = Zaniah::TextSystem::Renderer.new(font: @font, font_db: @font_db)
    rescue StandardError
      @font_db = @font = @text_system = nil
    end

    def render(report)
      app = Zaniah::App.new
      window = app.open_window(backend: :headless, width: @width, height: @height)
      app.global(:theme, @theme)
      window.text_system = @text_system if @text_system
      window.draw { View.call(report, theme: @theme) }
      window.tick
      device = window.device
      Zaniah::PNG.encode(device.width.to_i, device.height.to_i, device.pixels)
    ensure
      window&.close
    end
  end

  module_function

  def theme(value)
    return value if value.respond_to?(:colors)
    return Zaniah::Theme.public_send(value) if %w[dark light high_contrast].include?(value.to_s)
    begin
      require "auva"
    rescue LoadError
      raise Error, File.file?(value.to_s) ? "theme files need the auva gem: #{value}" : "unknown theme: #{value}"
    end
    File.file?(value.to_s) ? Auva.load(value) : Auva.builtin(value)
  rescue Error
    raise
  rescue StandardError => error
    raise Error, "invalid theme #{value}: #{error.message}"
  end

  def measure(bench)
    delta = bench.delta.is_a?(Numeric) ? format("%+g", bench.delta) : bench.delta.to_s
    text = "#{bench.value} #{bench.unit}".strip
    delta.empty? ? text : "#{text} (#{delta})"
  end

  class CLI
    def self.run(argv, out: $stdout, err: $stderr)
      options = {junit: [], coverage: nil, bench: nil, history: nil, out: "card.png", summary: "summary.md", base: nil, now: Time.now.utc.iso8601, title: nil, theme: :dark, branch: nil, commit: nil, run_url: nil, fail_on: []}
      rest = OptionParser.new do |opts|
        opts.banner = "Usage: nashira build [options]"
        opts.on("--tests GLOB", "--junit GLOB", "JUnit XML or RSpec JSON files; quote the glob, repeat for more") { |v| options[:junit] += [v] }
        opts.on("--coverage PATH", "SimpleCov, Istanbul, or coverage.py JSON, LCOV, or Cobertura, Clover, or JaCoCo XML") { |v| options[:coverage] = v }
        opts.on("--bench PATH", "benchmark JSON") { |v| options[:bench] = v }
        opts.on("--history PATH", "read and extend this history file") { |v| options[:history] = v }
        opts.on("--base-coverage VALUE", Float, "compare coverage with this instead of the history") { |v| options[:base] = v }
        opts.on("--now TIME", "time to record (default: now)") { |v| options[:now] = v }
        opts.on("--out PATH", "PNG path (default: card.png)") { |v| options[:out] = v }
        opts.on("--summary PATH", "Markdown path (default: summary.md)") { |v| options[:summary] = v }
        opts.on("--title TITLE", "report title") { |v| options[:title] = v }
        opts.on("--theme NAME", "dark, light, high_contrast, or a token file") { |v| options[:theme] = v }
        opts.on("--branch NAME", "branch to show") { |v| options[:branch] = v }
        opts.on("--commit SHA", "commit to show and record") { |v| options[:commit] = v }
        opts.on("--run-url URL", RUN_URL, "link to the CI run") { |v| options[:run_url] = v }
        opts.on("--fail-on NAME", %w[tests coverage-drop], "exit 1 on: tests, coverage-drop; repeat for both") { |v| options[:fail_on] += [v] }
      end.parse(argv.drop(argv.first == "build" ? 1 : 0))
      raise Error, "unexpected argument: #{rest.first}; quote globs so that the shell does not expand them" if rest.any?
      policies = options[:fail_on]
      raise Error, "--fail-on coverage-drop requires --base-coverage or --history" if policies.include?("coverage-drop") && !options[:base] && !options[:history]

      history = History.read(options[:history])
      base = options[:base] || history&.filter_map(&:coverage)&.last
      tests_result = JUnit.parse(options[:junit])
      coverage_result = CoverageParser.parse(options[:coverage], base: base)
      benchmarks_result = Benchmarks.parse(options[:bench])
      tests = tests_result.value if options[:junit].any?
      coverage = coverage_result.value
      warnings = tests_result.warnings + coverage_result.warnings + benchmarks_result.warnings
      warnings += ["#{options[:history]} is not a history file; moved it to #{options[:history]}.invalid"] unless history
      warnings += ["nothing to report; pass --junit, --coverage, or --bench"] unless tests || options[:coverage] || options[:bench]
      point = options[:history] && HistoryPoint.new(commit: options[:commit], coverage: coverage&.percent,
        tests: tests&.total, at: options[:now], benchmarks: benchmarks_result.value.to_h { |bench| [bench.name, [bench.value, bench.unit]] })
      report = Report.build(tests: tests, coverage: coverage, benchmarks: Benchmarks.compare(benchmarks_result.value, history || []),
        history: [*history, *point],
        repository: options[:title], branch: options[:branch], commit: options[:commit], run_url: options[:run_url], finished_at: options[:now])
      png = Renderer.new(theme: Nashira.theme(options[:theme])).render(report)
      FileUtils.mkdir_p([File.dirname(options[:out]), File.dirname(options[:summary])])
      File.binwrite(options[:out], png)
      File.write(options[:summary], Summary.markdown(report, image: options[:out], warnings: warnings))
      History.append(options[:history], point) if point
      warnings.each { |warning| err.puts "nashira: warning: #{warning}" }

      # A gate that cannot read its report must not pass.
      failures = []
      failures << "tests failed" if policies.include?("tests") && tests&.failed.to_i.positive?
      failures << "test results are missing or incomplete" if policies.include?("tests") && !(tests && tests_result.complete)
      failures << "coverage dropped" if policies.include?("coverage-drop") && coverage&.delta.to_f.negative?
      failures << "coverage is missing" if policies.include?("coverage-drop") && !coverage
      failures.each { |failure| err.puts "nashira: #{failure}" }
      failures.any? ? 1 : 0
    rescue OptionParser::ParseError, SystemCallError, Error => error
      err.puts "nashira: #{error.message}"
      1
    end
  end
end
