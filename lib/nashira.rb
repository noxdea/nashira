# frozen_string_literal: true

require "json"
require "fileutils"
require "optparse"
require "rexml/document"
require "time"
require "zlib"
require "zaniah"
require "zaniah/ui"
begin
  require "auva"
rescue LoadError
end
require_relative "nashira/version"

module Nashira
  class Error < StandardError; end
  # Messages line up with failures; either may be empty.
  Tests = Data.define(:total, :failed, :skipped, :duration, :slowest, :failures, :messages) do
    def initialize(messages: [], **values) = super
  end
  CoverageData = Data.define(:percent, :covered, :total, :delta)
  Bench = Data.define(:name, :value, :unit, :delta)
  HistoryPoint = Data.define(:commit, :coverage, :tests, :at)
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
        root = REXML::Document.new(File.binread(path)).root
        raise REXML::ParseException, "missing root" unless root
        root.each_element(".//testcase") do |testcase|
          name = [testcase.attributes["classname"], testcase.attributes["name"]].compact.join("#").split.join(" ")
          name = "unknown" if name.empty?
          children = testcase.children.grep(REXML::Element)
          result = %w[failure error skipped].filter_map { |kind| children.find { |child| child.name == kind } }.first
          cases << [name, seconds(testcase.attributes["time"]) { warnings << "#{path}: invalid time for #{name}" },
            result ? result.name.to_sym : :pass, result]
        end
      rescue StandardError => error
        complete = false
        warnings << "#{path}: #{error.message.lines.first.to_s.strip}"
      end
      failures = cases.select { |_, _, kind, _| %i[failure error].include?(kind) }
      result = Tests.new(total: cases.length, failed: failures.length,
        skipped: cases.count { |_, _, kind, _| kind == :skipped }, duration: cases.sum { |_, time, _, _| time },
        slowest: cases.sort_by { |_, time, _, _| -time }.first(top).map { |name, time, _, _| [name, time] },
        failures: failures.first(8).map(&:first), messages: failures.first(8).map { |_, _, _, element| message(element) })
      ParseResult.new(value: result, warnings: warnings, complete: complete && cases.any?)
    end

    # Some reporters write thousands separators.
    def seconds(value)
      value.to_s.strip.empty? ? 0.0 : Input.number(value.delete(","))
    rescue ArgumentError
      yield
      0.0
    end

    def message(element)
      text = [element.attributes["message"], element.texts.map(&:value).join].compact.map(&:strip).find { |value| !value.empty? }.to_s
      line = text.lines.first.to_s.strip
      line.length > MESSAGE_LIMIT ? "#{line[0, MESSAGE_LIMIT]}…" : line
    end
    private_class_method :seconds, :message
  end

  module CoverageParser
    module_function

    def parse(path, base: nil)
      return ParseResult.new(value: nil, warnings: []) unless path
      data = Input.json(path)
      data = {} unless data.is_a?(Hash)
      section = [data["result"], data["metrics"], data["total"], data].grep(Hash).first
      lines = section["line"] || section["lines"] || data["lines"] || section
      lines = {"percent" => lines} unless lines.is_a?(Hash)
      percent = [lines, section, data].filter_map { |values| values["percent"] || values["covered_percent"] }.first
      covered, total = lines["covered"] || data["covered"], lines["total"] || data["total"]
      total = nil unless total.is_a?(Numeric)
      percent ||= covered.to_f * 100 / total if covered && total&.positive?
      raise Error, "no line coverage found" unless percent
      percent = Input.number(percent)
      ParseResult.new(value: CoverageData.new(percent: percent, covered: covered, total: total,
        delta: base.nil? ? nil : percent - base.to_f), warnings: [])
    rescue JSON::ParserError, SystemCallError, ArgumentError, TypeError, NoMethodError, Error => error
      ParseResult.new(value: nil, warnings: ["#{path}: #{error.message}"], complete: false)
    end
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
        name = (entry["name"] || entry["label"] || "bench-#{index}").to_s
        Bench.new(name: name, value: Input.number(entry["value"]), unit: entry["unit"].to_s, delta: entry["delta"])
      rescue ArgumentError, TypeError
        warnings << "#{path}: #{name} has no numeric value"
        nil
      end
      ParseResult.new(value: values, warnings: warnings, complete: warnings.empty?)
    rescue JSON::ParserError, SystemCallError, TypeError, NoMethodError, Error => error
      ParseResult.new(value: [], warnings: ["#{path}: #{error.message}"], complete: false)
    end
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
        HistoryPoint.new(commit: entry["commit"], coverage: coverage.is_a?(Numeric) ? coverage : nil, tests: entry["tests"], at: entry["at"])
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
      File.write("#{path}.tmp", JSON.pretty_generate(values.map(&:to_h)) + "\n")
      File.rename("#{path}.tmp", path)
      values
    end
  end

  module Summary
    module_function

    def markdown(report, image: nil)
      lines = ["## Nashira: #{report.status.to_s.upcase}", ""]
      lines << "![CI report](#{image})" if image
      lines << "| Metric | Value |" << "| --- | --- |"
      if report.tests
        lines << "| Tests | #{report.tests.total} (#{report.tests.failed} failed, #{report.tests.skipped} skipped) |"
      end
      if report.coverage
        delta = report.coverage.delta ? format(" (%+.2f%%)", report.coverage.delta) : ""
        lines << "| Coverage | #{format("%.2f", report.coverage.percent)}%#{delta} |"
      end
      report.benchmarks.each { |bench| lines << "| #{bench.name} | #{bench.value} #{bench.unit} |" }
      if report.status != :fail && report.history.length > 1
        trend = report.history.last(20).filter_map(&:coverage).map { |value| format("%.2f", value) }.join(" → ")
        lines << "| Coverage trend | #{trend} |"
      end
      if report.tests&.slowest&.any?
        lines.concat(["", "### Slowest tests", *report.tests.slowest.map { |name, seconds| "- `#{name}` (#{format("%.3f", seconds)}s)" }])
      end
      if report.tests&.failures&.any?
        lines.concat(["", "### Failed tests", *report.tests.failures.map { |name| "- `#{name}`" }]) if report.status == :fail
      end
      lines.join("\n") + "\n"
    end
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
        *report.benchmarks.first(3).map { |bench| metric(bench.name, "#{bench.value} #{bench.unit}", theme) }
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
    return Auva.load(value) if defined?(Auva) && File.file?(value.to_s)
    return Auva.builtin(value) if defined?(Auva)
    Zaniah::Theme.public_send(value.to_s)
  rescue StandardError
    raise Error, "unknown theme: #{value}"
  end

  class CLI
    def self.run(argv, out: $stdout, err: $stderr)
      options = {junit: [], coverage: nil, bench: nil, history: nil, out: "card.png", summary: "summary.md", base: nil, now: Time.now.utc.iso8601, title: nil, theme: :dark, branch: nil, commit: nil, run_url: nil, fail_on: nil}
      OptionParser.new do |opts|
        opts.banner = "Usage: nashira build [options]"
        opts.on("--junit GLOB") { |v| options[:junit] << v }
        opts.on("--coverage PATH") { |v| options[:coverage] = v }
        opts.on("--bench PATH") { |v| options[:bench] = v }
        opts.on("--history PATH") { |v| options[:history] = v }
        opts.on("--base-coverage VALUE", Float) { |v| options[:base] = v }
        opts.on("--now TIME") { |v| options[:now] = v }
        opts.on("--out PATH") { |v| options[:out] = v }
        opts.on("--summary PATH") { |v| options[:summary] = v }
        opts.on("--title TITLE") { |v| options[:title] = v }
        opts.on("--theme NAME") { |v| options[:theme] = v }
        opts.on("--branch NAME") { |v| options[:branch] = v }
        opts.on("--commit SHA") { |v| options[:commit] = v }
        opts.on("--run-url URL") { |v| options[:run_url] = v }
        opts.on("--fail-on NAME") { |v| options[:fail_on] = v }
      end.parse!(argv.drop(argv.first == "build" ? 1 : 0))
      tests_result = JUnit.parse(options[:junit])
      coverage_result = CoverageParser.parse(options[:coverage], base: options[:base])
      benchmarks_result = Benchmarks.parse(options[:bench])
      tests = tests_result.value
      coverage = coverage_result.value
      benchmarks = benchmarks_result.value
      warnings = tests_result.warnings + coverage_result.warnings + benchmarks_result.warnings
      history = History.load(options[:history])
      point = options[:history] && HistoryPoint.new(commit: options[:commit], coverage: coverage&.percent,
        tests: tests&.total, at: options[:now])
      report = Report.build(tests: tests, coverage: coverage, benchmarks: benchmarks,
        history: point ? history + [point] : history,
        repository: options[:title], branch: options[:branch], commit: options[:commit], run_url: options[:run_url], finished_at: options[:now])
      FileUtils.mkdir_p(File.dirname(options[:out]))
      FileUtils.mkdir_p(File.dirname(options[:summary]))
      File.binwrite(options[:out], Renderer.new(theme: Nashira.theme(options[:theme])).render(report))
      File.write(options[:summary], Summary.markdown(report, image: options[:out]))
      History.append(options[:history], point) if point
      warnings.each { |warning| err.puts "nashira: warning: #{warning}" }
      (options[:fail_on] == "coverage-drop" && coverage&.delta.to_f.negative?) || (options[:fail_on] == "tests" && tests&.failed.to_i.positive?) ? 1 : 0
    rescue OptionParser::ParseError, KeyError, Error => error
      err.puts "nashira: #{error.message}"
      1
    end
  end
end
