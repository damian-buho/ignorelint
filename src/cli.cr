# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

# The CLI: command-line interface, option parsing, and main orchestration loop.
#
# This is the top-level coordinator that ties together all subsystems:
#
#   1. Parse command-line flags (`--format`, `--fail-on`, `--fix`, `--verbose`)
#   2. Load policy from the projectfile subtree via pf-cli, then env overrides (`IGNORELINT_*`)
#   3. Build the appropriate output `Formatter`
#   4. Discover ignore files (or use explicitly provided paths)
#   5. Lint each file via `Linter.lint`
#   6. Optionally auto-fix issues via `Fixer.apply_fixes`
#   7. Format and emit results
#   8. Return the appropriate exit code (0 = clean, 1 = issues found, 2 = usage error, 7 = --output unwritable)
require "athena-console"

require "./file_type"
require "./fix"
require "./fixer"
require "./formatter"
require "./linter"
require "./output_format"
require "./parser"
require "./projectfile_policy"
require "./report_file"
require "./rule_pages"
require "./version"

module Ignorelint
  # Single-command console application; reports usage errors as `error:` lines with exit 2.
  class Application < ACON::Application
    # Athena maps a caught exception to exit 1; usage errors keep ignorelint's exit 2.
    protected def do_run(input : ACON::Input::Interface, output : ACON::Output::Interface) : ACON::Command::Status
      super
    rescue ex : ACON::Exception
      raise ex unless ex.code.zero?
      raise ACON::Exception::InvalidArgument.new(ex.message.to_s, code: ACON::Command::Status::INVALID.value)
    end

    # Prints one plain `error:` line plus the synopsis instead of Athena’s banner block.
    protected def render_exception(ex : ::Exception, output : ACON::Output::Interface) : Nil
      output = output.error_output if output.is_a?(ACON::Output::ConsoleOutputInterface)
      output.puts "error: #{ex.message.to_s.strip}", :quiet, :raw
      output.puts "usage: #{get(name).synopsis(short: true)} (see --help)", :quiet, :raw
    end
  end

  # The lint command: one instance per invocation, holding the parsed options as mutable state.
  #
  # Exit codes: `0` clean, `1` issues at or above `--fail-on`, `2` invalid arguments, `7` `--output` can’t be written.
  class CLI < ACON::Command
    # Width of the severity label column in human output (e.g. "error:" is 6 chars).
    private SEVERITY_WIDTH = 6

    # Process entry point: runs `args` and exits with the resulting code.
    def self.run(args : Array(String)) : Nil
      Process.on_terminate do |reason|
        STDERR << "interrupted, cleaning up…\n"
        exit(reason.interrupted? ? 130 : 143)
      end
      code = new.main(args)
      exit(code) if code != 0
    end

    # Output stream for lint results (must stay machine-clean for json output).
    @io : IO

    # Output stream for diagnostics: errors, usage, file-not-found reports.
    @err : IO

    # Piped input read by `--stdin`.
    @input : IO

    # Whether human output is colored, as decided by `color_support?` plus Athena's `--ansi`/`--no-ansi`.
    @color : Bool = false

    # Explicitly provided file paths (from positional CLI arguments).
    @paths = [] of String

    # Minimum severity level that triggers a non-zero exit code.
    # Default: `:error` — only errors cause failure. Use `--fail-on=warn`
    # to fail on warnings too, or `--fail-on=info` to fail on anything.
    # Nil means `none`: findings are reported but never fail the run.
    @fail_on : Severity? = :error

    # True once `--fail-on` was passed explicitly (env must not override it).
    @fail_on_set : Bool = false

    # Whether `--no-fail` was requested; beats every `--fail-on` source.
    @no_fail : Bool = false

    # True once `--no-fail` was passed explicitly (env must not override it).
    @no_fail_set : Bool = false

    # Whether `--plain` was requested (undecorated one-record-per-line human output).
    @plain : Bool = false

    # Whether `--quiet` was requested (issues only, no notices or valid-file lines).
    @quiet : Bool = false

    # Path recorded in machine-readable reports instead of the linted one.
    @report_path : String? = nil

    # File the report is written to instead of stdout, from `--output`, `IGNORELINT_OUTPUT` or the projectfile; nil or `-` is stdout.
    @output : String? = nil

    # True once `--output` was passed explicitly (env and file must not override it).
    @output_set : Bool = false

    # Whether `--disable-ignore-pragma` was requested (directives parsed, never applied).
    @no_pragmas : Bool = false

    # True once `--disable-ignore-pragma` was passed explicitly (env and file must not override it).
    @no_pragmas_set : Bool = false

    # Output format selector. Determines which `Formatter` subclass to use.
    @format : OutputFormat = :human

    # True once `--format` was passed explicitly (env and file must not override it).
    @format_set : Bool = false

    # Whether `--fix` was requested (auto-fix deterministically fixable issues).
    @fix : Bool

    # True once `--fix` was passed explicitly (env and file must not override it).
    @fix_set : Bool = false

    # Whether `--diff` was requested (preview fixes without writing).
    @diff : Bool

    # Whether `--stdin` was requested (lint piped content instead of files).
    @stdin : Bool

    # The display filename for `--stdin` mode (drives format detection).
    @stdin_file : String?

    # Disabled rule tags (e.g. IG-001); these issues never surface.
    @disabled : Set(String)

    # True once `--disabled-rules` was passed explicitly (env must not override it).
    @disabled_set : Bool = false

    # Per-code severity set via flags; merged last so flags beat env and file.
    @flag_overrides : Hash(String, Severity)

    # Effective per-code severity after merging file, env, then flags.
    @overrides : Hash(String, Severity)

    # Whether `-v` was requested (show file discovery output).
    @verbose : Bool

    # True once `-v` or `SHELL_VERBOSITY` raised verbosity (the projectfile must not override it).
    @verbose_set : Bool = false

    # Whether to search subdirectories for ignore files (vs cwd only).
    @recursive : Bool

    # True once `--recursive` was passed explicitly (env and file must not override it).
    @recursive_set : Bool = false

    # Number of pf-cli invocations made while loading policy, for the timing line.
    @pf_cli_calls = 0

    # Explicit projectfile path from `--config` (empty means undiscovered).
    @config_path : String?

    # Discovered projectfile that supplied policy; named in the --fix summary.
    @policy_source : String? = nil

    # Streams are injectable so specs can capture them; option defaults resolve in `execute`.
    def initialize(@io : IO = STDOUT, @err : IO = STDERR, @input : IO = STDIN)
      @verbose = false
      @recursive = false
      @fix = false
      @diff = false
      @stdin = false
      @stdin_file = nil
      @config_path = nil
      @disabled = Set(String).new
      @flag_overrides = {} of String => Severity
      @overrides = {} of String => Severity
      super("ignorelint")
    end

    # Runs `args` through a single-command Athena application and returns the exit code.
    def main(args : Array(String)) : Int32
      app = Application.new("ignorelint", VERSION)
      app.add(self)
      app.default_command(name, true)
      app.auto_exit = false
      output = ACON::Output::ConsoleOutput.new(decorated: self.class.color_support?(@io))
      output.io = @io
      output.error_output = ACON::Output::IO.new(@err, decorated: output.decorated?)
      app.run(ACON::Input::ARGV.new(self.class.join_dash(args)), output).value
    end

    # `args` with `--output -` as `--output=-`, since Athena takes no separate value starting with `-`.
    def self.join_dash(args : Array(String)) : Array(String)
      ended = false
      args.each_with_object([] of String) do |arg, joined|
        if !ended && arg == "-" && joined.last? == "--output"
          joined[-1] = "--output=-"
        else
          ended ||= arg == "--"
          joined << arg
        end
      end
    end

    # Colour decision for `io`: `FORCE_COLOR` forces, `NO_COLOR`/`TERM=dumb` cancels, else TTY only — Athena's heuristic ignores the stream and would decorate a pipe.
    def self.color_support?(io : IO) : Bool
      return false if ENV["NO_COLOR"]?.presence
      return true if ENV["FORCE_COLOR"]?.presence
      io.tty? && ENV["TERM"]? != "dumb"
    end

    protected def configure : Nil
      description("Linter for *ignore files (.gitignore, .dockerignore, .eslintignore, etc.)")
        .argument("paths", :is_array, "Files to lint; none discovers them in the current directory, a lone - reads stdin")
        .option("fail-on", value_mode: :required, description: "Exit non-zero at this severity or worse (error|warn|info|none, default: error)")
        .option("no-fail", description: "Report every finding but always exit 0 (beats --fail-on)")
        .option("plain", description: "Human output as one undecorated path:line [CODE] severity: message record per line; a clean file prints \"<path> is valid\"")
        .option("file-path-in-report", value_mode: :required, description: "Record this path instead of the linted one in machine-readable reports")
        .option("format", value_mode: :required, description: "Output format (#{OutputFormat.valid_values}, default: human)")
        .option("recursive", "r", description: "Search subdirectories for *ignore files (skips hidden dirs, node_modules, symlinks)")
        .option("fix", description: "Auto-fix deterministically fixable issues (#{Fixer.fixable_tags})")
        .option("diff", description: "Preview auto-fix changes on stderr without writing (cannot combine with --fix)")
        .option("dry-run", description: "Alias of --diff")
        .option("stdin", description: "Lint piped content instead of files (requires --file; a lone - path does the same)")
        .option("file", value_mode: :required, description: "Filename for --stdin input (drives format detection)")
        .option("disabled-rules", value_mode: ACON::Input::Option::Value[:required, :is_array], description: "Skip rules entirely (comma-separated tags, e.g. IG-001,IG-020)")
        .option("error", value_mode: ACON::Input::Option::Value[:required, :is_array], description: "Promote rules to error severity (comma-separated tags, e.g. IG-020)")
        .option("warning", value_mode: ACON::Input::Option::Value[:required, :is_array], description: "Set rules to warning severity (comma-separated tags)")
        .option("info", value_mode: ACON::Input::Option::Value[:required, :is_array], description: "Demote rules to info severity (comma-separated tags; applied last)")
        .option("disable-ignore-pragma", description: "Parse suppression directives but apply none; IG-026 still lists them")
        .option("config", value_mode: :required, description: "Projectfile read via pf-cli for the org.ignorelint policy subtree (default: ./projectfile.*)")
        .option("rules", description: "Lint nothing: print the rule catalog with --format yaml, or write one page per rule with --format markdown --output DIR")
        .option("lang", value_mode: :required, description: "Language of the --rules pages, a BCP 47 tag (rule texts are English in every language today)")
        .option("output", value_mode: :required, description: "Write the report to this file atomically instead of stdout, - for stdout; a new file is mode 0600, a replaced one keeps its mode; with --rules --format markdown, the directory for the pages")
        .help(HELP)
    end

    # Help epilogue: stream contract and environment variables.
    private HELP = <<-TEXT
      When no path is given, discovers supported *ignore files in the current directory.
      Discovery and diagnostics go to stderr; stdout carries only the report.

      Environment variables:
        SHELL_VERBOSITY=1          Same as -v (-1 same as -q)
        IGNORELINT_FAIL_ON=LEVEL   Same as --fail-on (error|warn|info|none)
        IGNORELINT_NOFAIL=1        Same as --no-fail
        IGNORELINT_FORMAT=FORMAT   Same as --format
        IGNORELINT_OUTPUT=PATH     Same as --output
        IGNORELINT_FIX=1           Same as --fix
        IGNORELINT_RECURSIVE=1     Same as --recursive
        IGNORELINT_DISABLED_RULES=CODES Same as --disabled-rules
        IGNORELINT_OVERRIDE_ERROR=CODES Same as --error
        IGNORELINT_OVERRIDE_WARNING=CODES Same as --warning
        IGNORELINT_OVERRIDE_INFO=CODES Same as --info
        IGNORELINT_CONFIG=PATH     Same as --config
        IGNORELINT_PF_CLI_TIMEOUT=SECONDS Give pf-cli this long to answer (default 30)
        IGNORELINT_DISABLE_IGNORE_PRAGMA=1 Same as --disable-ignore-pragma
        IGNORELINT_FILE_PATH_IN_REPORT=PATH Same as --file-path-in-report
        NO_COLOR=1                 Disable colored output (also TERM=dumb)
        FORCE_COLOR=1              Color even when piped (--ansi and --no-ansi beat both)

      Exit codes: 0 clean, 1 findings at --fail-on, 2 bad arguments, 7 --output can’t be written.
      TEXT

    # Reads the options Athena parsed, then lints with flags beating env beating the projectfile.
    protected def execute(input : ACON::Input::Interface, output : ACON::Output::Interface) : ACON::Command::Status
      return ACON::Command::Status.new(rule_pages(input)) if input.option("rules", Bool)
      read_options(input, output)
      ACON::Command::Status.new(lint_all)
    end

    # Prints the rule catalog or writes the rule pages; 2 on a usage error.
    private def rule_pages(input : ACON::Input::Interface) : Int32
      format = input.option("format") || "yaml"
      dir = input.option("output")
      @err << "rules format=#{format} lang=#{input.option("lang") || "en"} output=#{dir || "-"}\n" if @verbose
      unless RulePages::FORMATS.includes?(format)
        @err << "error: --rules --format #{format}: expected #{RulePages::FORMATS.join(" or ")}\n"
        return 2
      end
      return emit(RulePages.catalog, dir, 0o644) if format == "yaml"
      if dir.nil? || dir == "-"
        @err << "error: --rules --format markdown writes one page per rule into a directory: name it with --output DIR\n"
        return 2
      end
      @io << plural(RulePages.write_all(dir), "page") << " written to " << dir << '\n'
      0
    end

    # Lints stdin, the given paths or the discovered files; returns the exit code.
    private def lint_all : Int32
      return 2 unless claim_stdin_dash

      policy = load_policy
      return 2 if policy.nil?
      apply_file_settings(policy)
      env_code = apply_env_overrides
      return env_code if env_code != 0

      # --fix writes while --diff/--dry-run only previews; combining them is a usage error.
      if @fix && @diff
        @err << "error: --fix cannot combine with --diff or --dry-run\n"
        return 2
      end

      name = stdin_name if @stdin
      return 2 if @stdin && name.nil?
      formatter = build_formatter
      report = to_file? ? IO::Memory.new : @io
      code = name ? lint_stdin(@input, formatter, name, report) : lint_paths(formatter, report)
      to_file? ? emit(report.to_s, @output, 0o600, code) : code
    end

    # Lints the given paths or the discovered files into `report`; returns the exit code.
    private def lint_paths(formatter : Formatter, report : IO) : Int32
      if @paths.empty?
        @err << "scanning #{Dir.current}…\n" unless @quiet
        paths = find_ignore_files
      else
        paths = @paths
      end
      exit_code = 0
      started = Time.instant
      fixes = 0
      changed_files = 0
      @err << "linting #{plural(paths.size, "file")}…\n" unless @quiet

      # Three-phase formatter lifecycle: start → format each file → finish
      formatter.start(report)

      paths.each do |path|
        code, result = lint_file(path)
        exit_code |= code # Bitwise OR: any non-zero code makes the final code non-zero
        fixed = result.issues.count(&.severity.fixed?)
        fixes += fixed
        changed_files += 1 if fixed > 0
        formatter.format_file(for_report(result, formatter), report)
      end

      formatter.finish(report)
      elapsed = (Time.instant - started).total_milliseconds.to_i
      @err << "checked #{plural(paths.size, "file")} in #{elapsed}ms (#{plural(fixes, "fix", "fixes")}, #{plural(@pf_cli_calls, "pf-cli call")})\n" unless @quiet
      report_fix_summary(fixes, changed_files) if @fix

      exit_code
    end

    # State-change summary after --fix; `files` is nil for stdin, which has none.
    private def report_fix_summary(fixes : Int32, files : Int32? = nil) : Nil
      return if @quiet || fixes == 0
      summary = "Fixed #{plural(fixes, "issue")}"
      summary += " across #{plural(files, "file")}" if files
      summary += " (policy: #{@policy_source})" if @policy_source
      @err << summary << '\n'
    end

    # A count with its noun: "1 issue", "2 issues"; pass the plural form when adding s is wrong.
    private def plural(count : Int32, singular : String, plural_form : String? = nil) : String
      "#{count} #{count == 1 ? singular : (plural_form || "#{singular}s")}"
    end

    # Whether the report goes to a file rather than stdout.
    private def to_file? : Bool
      out = @output
      !out.nil? && out != "-"
    end

    # Writes `text` to stdout for nil or `-`, else atomically to `path`; `code` on success, 7 after one error line.
    private def emit(text : String, path : String?, mode : Int32, code : Int32 = 0) : Int32
      if path.nil? || path == "-"
        @io << text
        return code
      end
      error = ReportFile.write(path, text, mode, @verbose ? @err : nil)
      return code if error.nil?
      @err << "error: " << error << '\n'
      7
    end

    # Turns a lone `-` path into stdin mode; false (after reporting) when mixed with paths.
    private def claim_stdin_dash : Bool
      return true unless @paths.includes?("-")
      if @paths.size > 1
        @err << "error: - (stdin) cannot be combined with PATH arguments\n"
        return false
      end
      @paths.clear
      @stdin = true
    end

    # Resolve lint policy: an explicitly named projectfile, else cwd discovery.
    #
    # Returns nil (after reporting) when an explicitly named file cannot be used.
    # A discovered file is best-effort: problems warn and fall back to defaults.
    private def load_policy : PolicySettings?
      explicit = @config_path
      if explicit.nil?
        explicit = ENV["IGNORELINT_CONFIG"]?.presence
      end
      unless explicit.nil?
        unless File.file?(explicit)
          @err << "error: config file not found: #{explicit}\n"
          return
        end
        @pf_cli_calls += 1
        return ProjectfilePolicy.fetch(explicit, @err, explicit: true, quiet: @quiet)
      end
      if found = ProjectfilePolicy.discover
        @pf_cli_calls += 1
        settings = ProjectfilePolicy.fetch(found, @err, explicit: false, quiet: @quiet)
        @policy_source = found if settings && !settings.empty?
        return settings
      end
      PolicySettings.new
    end

    # Apply projectfile-subtree values for options no explicit flag set.
    #
    # Environment overrides these later in `apply_env_overrides`, so the final
    # precedence is flags, then environment, then the projectfile subtree.
    private def apply_file_settings(policy : PolicySettings) : Nil
      adopt_unset(@fail_on_set, policy.fail_on) { |fail_on| @fail_on = fail_on }
      adopt_unset(@fail_on_set, policy.no_fail) { |no_fail| @fail_on = nil if no_fail }
      adopt_unset(@format_set, policy.format) { |format| @format = format }
      adopt_unset(@output_set, policy.output) { |path| @output = path }
      adopt_unset(@fix_set, policy.fix) { |fix| @fix = fix }
      adopt_unset(@recursive_set, policy.recursive) { |recursive| @recursive = recursive }
      adopt_unset(@verbose_set, policy.verbose) { |verbose| @verbose = verbose }
      adopt_unset(@no_pragmas_set, policy.disable_ignore_pragma) { |off| @no_pragmas = off }
      adopt_unset(@disabled_set, policy.disabled) { |disabled| @disabled = disabled }
      apply_config_overrides(policy)
    end

    # Assigns a projectfile value to an option no explicit flag claimed.
    private def adopt_unset(was_set : Bool, value : T?, & : T -> Nil) : Nil forall T
      yield value unless was_set || value.nil?
    end

    # Merges the config override buckets; info applied last wins on duplicates.
    private def apply_config_overrides(policy : PolicySettings) : Nil
      if tags = policy.override_error
        tags.each { |tag| @overrides[tag] = Severity::Error }
      end
      if tags = policy.override_warning
        tags.each { |tag| @overrides[tag] = Severity::Warn }
      end
      if tags = policy.override_info
        tags.each { |tag| @overrides[tag] = Severity::Info }
      end
    end

    # Apply environment variable overrides for options not set via CLI flags.
    #
    # Environment variables are lower priority than explicit CLI flags — they
    # only take effect if the flag was not already set. This allows CI systems
    # to set defaults via env vars while still overriding on the command line.
    #
    # Returns 0 on success, 2 when an env value is invalid (reported on stderr).
    private def apply_env_overrides : Int32
      apply_env_switch("IGNORELINT_RECURSIVE", @recursive_set) { |v| @recursive = v }
      apply_env_switch("IGNORELINT_FIX", @fix_set) { |v| @fix = v }
      apply_env_switch("IGNORELINT_NOFAIL", @no_fail_set) { |v| @no_fail = v }
      apply_env_switch("IGNORELINT_DISABLE_IGNORE_PRAGMA", @no_pragmas_set) { |v| @no_pragmas = v }

      if !@format_set && (env_val = ENV["IGNORELINT_FORMAT"]?.presence)
        parsed = OutputFormat.parse?(env_val)
        unless parsed
          @err << "error: invalid IGNORELINT_FORMAT value: #{env_val} (expected: #{OutputFormat.valid_values})\n"
          return 2
        end
        @format = parsed
      end

      if env_val = ENV["IGNORELINT_FAIL_ON"]?.presence
        @fail_on = parse_severity(env_val) unless @fail_on_set
      end

      if env_val = ENV["IGNORELINT_DISABLED_RULES"]?.presence
        @disabled = parse_disabled_rules(env_val) unless @disabled_set
      end
      apply_env_override("IGNORELINT_OVERRIDE_ERROR", Severity::Error)
      apply_env_override("IGNORELINT_OVERRIDE_WARNING", Severity::Warn)
      apply_env_override("IGNORELINT_OVERRIDE_INFO", Severity::Info)
      @report_path ||= ENV["IGNORELINT_FILE_PATH_IN_REPORT"]?.presence
      apply_env_output
      @err << "report to #{@output || "-"}\n" if @verbose
      @verbose = false if @quiet
      @overrides.merge!(@flag_overrides)
      0
    end

    # Applies the environment report path unless a flag claimed the option; the projectfile path stays when it is unset.
    private def apply_env_output : Nil
      env_output = ENV["IGNORELINT_OUTPUT"]?.presence
      @output = env_output if env_output && !@output_set
    end

    # Applies a boolean env switch unless a flag claimed the option.
    private def apply_env_switch(key : String, was_set : Bool, & : Bool -> Nil) : Nil
      if !was_set && (raw = ENV[key]?.presence)
        yield self.class.env_bool?(raw)
      end
    end

    # Splits comma/space-separated rule tags, normalized for comparison.
    private def parse_disabled_rules(value : String) : Set(String)
      split_tags(value).to_set
    end

    # Splits comma/space-separated tags into normalized upper-case codes.
    private def split_tags(value : String) : Array(String)
      value.split(/[\s,]+/).map(&.strip.upcase).reject(&.empty?)
    end

    # Records one env override bucket; unknown codes warn and match nothing.
    private def apply_env_override(key : String, severity : Severity) : Nil
      raw = ENV[key]?.presence
      return if raw.nil?
      split_tags(raw).each do |tag|
        unless VALID_TAGS.includes?(tag)
          @err << "warning: unknown severity override code: #{tag}\n"
          next
        end
        @overrides[tag] = severity
      end
    end

    # Records one flag override bucket; last mention of a code wins.
    private def assign_flag_override(value : String, severity : Severity) : Nil
      split_tags(value).each do |tag|
        unless VALID_TAGS.includes?(tag)
          @err << "warning: unknown severity override code: #{tag}\n"
          next
        end
        @flag_overrides[tag] = severity
      end
    end

    # Rewrites issue severities from the merged override map.
    private def with_overrides(result : LintResult) : LintResult
      return result if @overrides.empty?
      issues = result.issues.map do |issue|
        if severity = @overrides[issue.code.tag]?
          Issue.new(issue.line, issue.message, severity, issue.code)
        else
          issue
        end
      end
      LintResult.new(issues: issues, patterns: result.patterns, path: result.path)
    end

    # Drops disabled-rule issues; patterns are kept for downstream fixing.
    private def without_disabled(result : LintResult) : LintResult
      return result if @disabled.empty?
      kept = result.issues.reject { |issue| @disabled.includes?(issue.code.tag) }
      LintResult.new(issues: kept, patterns: result.patterns, path: result.path)
    end

    # Copies the options Athena parsed into the CLI state; `_set` marks values env and file must not override.
    private def read_options(input : ACON::Input::Interface, output : ACON::Output::Interface) : Nil
      @paths = input.argument("paths", Array(String))
      @quiet = output.verbosity.value < 0
      @verbose = @verbose_set = output.verbosity.value > 0
      @color = output.decorated?
      if level = input.option("fail-on")
        @fail_on = parse_severity(level)
        @fail_on_set = true
      end
      @no_fail = @no_fail_set = input.option("no-fail", Bool)
      @plain = input.option("plain", Bool)
      @report_path = input.option("file-path-in-report")
      @output = input.option("output")
      @output_set = !@output.nil?
      if value = input.option("format")
        @format = OutputFormat.parse?(value) || raise ACON::Exception::InvalidOption.new("invalid --format value: #{value} (expected: #{OutputFormat.valid_values})")
        @format_set = true
      end
      @recursive = @recursive_set = input.option("recursive", Bool)
      @fix = @fix_set = input.option("fix", Bool)
      @diff = input.option("diff", Bool) || input.option("dry-run", Bool)
      @stdin = input.option("stdin", Bool)
      @stdin_file = input.option("file")
      input.option("disabled-rules", Array(String)).each { |codes| @disabled.concat(parse_disabled_rules(codes)) }
      @disabled_set = !@disabled.empty?
      input.option("error", Array(String)).each { |codes| assign_flag_override(codes, Severity::Error) }
      input.option("warning", Array(String)).each { |codes| assign_flag_override(codes, Severity::Warn) }
      input.option("info", Array(String)).each { |codes| assign_flag_override(codes, Severity::Info) }
      @no_pragmas = @no_pragmas_set = input.option("disable-ignore-pragma", Bool)
      @config_path = input.option("config")
    end

    # Parses a severity level; an invalid value raises a usage error (exit 2).
    private def parse_severity(value : String) : Severity?
      case value.downcase
      when "error"
        Severity::Error
      when "warn", "warning"
        Severity::Warn
      when "info"
        Severity::Info
      when "none"
        nil
      else
        raise ACON::Exception::InvalidOption.new("invalid --fail-on value: #{value} (expected: error|warn|info|none)")
      end
    end

    # Builds the formatter for the selected output format.
    private def build_formatter : Formatter
      color = @color && !to_file?

      case @format
      when .human?
        HumanFormatter.new(color, @plain, @quiet)
      when .gnu?
        GnuFormatter.new
      when .json?
        JsonFormatter.new
      when .checkstyle?
        CheckstyleFormatter.new
      when .junit?
        JunitFormatter.new
      when .gitlab_codeclimate?
        GitlabCodeclimateFormatter.new
      when .codacy?
        CodacyFormatter.new
      when .sonarqube?
        SonarqubeFormatter.new
      when .sarif?
        SarifFormatter.new
      else
        HumanFormatter.new(color, @plain, @quiet)
      end
    end

    # Swaps in `--file-path-in-report` for every machine-readable format; human output keeps the real path.
    private def for_report(result : FileResult, formatter : Formatter) : FileResult
      path = @report_path
      return result if path.nil? || formatter.is_a?(HumanFormatter)
      FileResult.new(path, result.issues)
    end

    # Validates --stdin usage; reports and returns nil on conflict.
    private def stdin_name : String?
      file = @stdin_file
      if file.nil?
        @err << "error: stdin input (--stdin or -) requires --file=NAME (e.g. --file=.gitignore)\n"
        return
      end
      if !@paths.empty?
        @err << "error: --stdin cannot be combined with PATH arguments\n"
        return
      end
      file
    end

    # Lints piped content under the --file name; discovery is skipped.
    private def lint_stdin(input : IO, formatter : Formatter, name : String, report : IO) : Int32
      content = read_input(input)
      result = Linter.lint(name, content, honor_pragmas: !@no_pragmas)
      result = without_disabled(result)
      result = with_overrides(result)
      output = to_file? ? report : (@fix ? @err : @io)
      result = fix_stdin(content, name, result) if @fix || @diff
      formatter.start(output)
      formatter.format_file(for_report(FileResult.new(name, result.issues), formatter), output)
      formatter.finish(output)
      report_fix_summary(result.issues.count(&.severity.fixed?)) if @fix
      should_fail?(result) ? 1 : 0
    end

    # Applies fixes to piped content, or previews them with --diff on stderr; returns the relabelled result.
    private def fix_stdin(content : String, name : String, result : LintResult) : LintResult
      content_lines = content.lines(chomp: false)
      fixes, sort_fix = result.collect_fixes(content_lines)
      if @diff
        print_diff_preview(name, fixes, sort_fix) unless fixes.empty? && sort_fix.nil?
        return result
      end
      @io << Fixer.apply_fixes(content_lines, fixes, sort_fix)
      return result if fixes.empty? && sort_fix.nil?
      mark_fixed(result, fixes, sort_fix)
    end

    # Reads piped input fully; the parameter is a seam for specs.
    private def read_input(input : IO) : String
      input.gets_to_end
    end

    # Lint a single file and optionally auto-fix issues.
    #
    # Returns a tuple of `{exit_code, FileResult}`:
    #   - `exit_code`: 1 if issues at or above `@fail_on` severity, 0 otherwise
    #   - `FileResult`: the path and all issues found (including fixed ones)
    #
    # When `--fix` is active:
    #   1. Read the file content and split into lines
    #   2. Collect all applicable fixes from the lint result
    #   3. Apply fixes and write the new content back to disk
    #   4. Re-label fixed issues with severity `:fixed`
    private def lint_file(path : String) : {Int32, FileResult}
      found = [] of Issue
      if Dir.exists?(path)
        return {1, failed_result(path, "is a directory")}
      end

      unless File.file?(path)
        return {1, failed_result(path, "file not found")}
      end

      content = File.read(path)
      result = Linter.lint(path, content, honor_pragmas: !@no_pragmas)
      result = without_disabled(result)
      result = with_overrides(result)
      found = result.issues
      result = handle_fixes(path, content, result) if @fix || @diff

      {should_fail?(result) ? 1 : 0, FileResult.new(path, result.issues)}
    rescue ex : Exception
      # Keep what was found and never let the formatter render the file as clean.
      {1, failed_result(path, ex.message || ex.class.name, found || [] of Issue)}
    end

    # Records a file that could not be checked, with any issues found before the failure.
    private def failed_result(path : String, error : String, issues : Array(Issue) = [] of Issue) : FileResult
      @err << "error: " << path << ": " << error << '\n'
      FileResult.new(path, issues, error)
    end

    # Collects fixes once; writes them with --fix, previews them with --diff on stderr.
    private def handle_fixes(path : String, content : String, result : LintResult) : LintResult
      # Never rewrite through a symlink (target may live outside the repo).
      if @fix && File.symlink?(path)
        @err << "error: " << path << ": refusing --fix on symlink\n"
        return result
      end
      content_lines = content.lines(chomp: false)
      fixes, sort_fix = result.collect_fixes(content_lines)
      return result if fixes.empty? && sort_fix.nil?
      if @diff
        print_diff_preview(path, fixes, sort_fix)
        result
      else
        new_content = Fixer.apply_fixes(content_lines, fixes, sort_fix)
        atomic_write(path, new_content)
        mark_fixed(result, fixes, sort_fix)
      end
    end

    # Prints collected fixes to stderr as a reviewable listing; writes nothing, keeps reports parseable.
    private def print_diff_preview(path : String, fixes : Array(Fix), sort_fix : Fixer::SortFix?) : Nil
      @err << "would fix " << path << ":\n"
      fixes.each do |fix|
        @err << "line " << fix.line_number << ": " << preview_fix(fix) << '\n'
      end
      @err << "would reorder " << plural(sort_fix.sorted_values.size, "line") << '\n' if sort_fix
    end

    # Renders one fix as `"old" → "new"`, or `delete "old"` for deletions.
    private def preview_fix(fix : Fix) : String
      old_text = preview_text(fix.original)
      return "delete \"#{old_text}\"" if fix.deletion?
      "\"#{old_text}\" → \"#{preview_text(fix.replacement)}\""
    end

    # Strips control characters so preview lines stay one-per-line and injection-free.
    private def preview_text(text : String) : String
      text.gsub(/[\x00-\x1F\x7F]/, "")
    end

    # Write fixed content atomically: temp file in the same directory plus
    # rename, so a crash never leaves a truncated ignore file behind.
    private def atomic_write(path : String, content : String) : Nil
      perms = File.info(path).permissions
      tmp_path = "#{path}.ignorelint-#{Process.pid}.tmp"
      begin
        File.write(tmp_path, content)
        File.chmod(tmp_path, perms)
        File.rename(tmp_path, path)
      rescue ex
        File.delete(tmp_path) if File.exists?(tmp_path)
        raise ex
      end
    end

    # Re-label issues that were auto-fixed with severity `:fixed`.
    #
    # Creates new `Issue` instances (does not mutate the originals) for every
    # issue whose line and code a fix resolved. Matching on the code keeps a
    # same-line issue with no applied fix out of the fixed set.
    # SortFixes are bulk operations — when present, all `UnsortedRule` issues
    # are marked as fixed (the SortFix reorders all active lines at once).
    private def mark_fixed(result : LintResult, fixes : Array(Fix),
                           sort_fix : Fixer::SortFix?) : LintResult
      fixed = fixes.reject { |fix| fix.replacement == fix.original }.map { |fix| {fix.line_number, fix.code} }.to_set
      has_sort_fix = !sort_fix.nil?

      issues = result.issues.map do |issue|
        if fixed.includes?({issue.line, issue.code}) || (has_sort_fix && issue.code.unsorted_rule?)
          Issue.new(issue.line, issue.message, :fixed, issue.code)
        else
          issue
        end
      end
      LintResult.new(issues: issues, patterns: result.patterns, path: result.path)
    end

    # Determine whether the lint result should cause a non-zero exit.
    #
    # True when any issue's severity is at or above the `@fail_on` threshold.
    # The comparison uses the enum's integer values: `Error` (0) is more severe
    # than `Warn` (1), which is more severe than `Info` (2). So
    # `severity.value <= @fail_on.value` means "this issue is at least as bad
    # as the threshold."
    #
    # Fixed issues are excluded from this check — they were already corrected.
    private def should_fail?(result : LintResult) : Bool
      threshold = @fail_on
      return false if @no_fail || threshold.nil?
      result.issues.any? do |issue|
        next false if issue.severity.fixed?
        issue.severity.value <= threshold.value
      end
    end

    # Auto-discover supported *ignore files in the current directory.
    #
    # Checks each filename in `KNOWN_FILES` for existence. Returns all found
    # files as absolute or relative paths. With `--verbose`, prints a discovery
    # list to stderr showing which files were found and which were not.
    private def find_ignore_files : Array(String)
      return find_ignore_files_recursive if @recursive
      found = [] of String

      Ignorelint::KNOWN_FILES.each_key do |name|
        if File.file?(name)
          found << name
        end
      end

      print_discovery_list(found) if @verbose

      found
    end

    # Walk the directory tree collecting known *ignore files as cwd-relative
    # paths, sorted for deterministic output. Hidden directories (`.git`),
    # `node_modules`, and symlinks are skipped: the first two are not user
    # code, the last avoids cycles and double-linting linked files.
    private def find_ignore_files_recursive : Array(String)
      found = [] of String
      collect_ignore_files(Dir.current, Dir.current, found)
      found.sort!

      if @verbose
        if found.empty?
          @err << info_label << " no *ignore files found\n\n"
        else
          found.each { |path| @err << info_label << ' ' << path << " found\n" }
          @err << '\n'
        end
      end

      found
    end

    # Recursively collect known files under `dir`, recording paths relative
    # to `root`. Unreadable directories yield no children, never fatal.
    private def collect_ignore_files(root : String, dir : String, found : Array(String)) : Nil
      children = begin
        Dir.children(dir)
      rescue Exception
        [] of String
      end
      children.each do |entry|
        full = File.join(dir, entry)
        next if File.symlink?(full)
        if Dir.exists?(full)
          next if entry.starts_with?('.') || entry == "node_modules"
          collect_ignore_files(root, full, found)
        elsif File.file?(full) && Ignorelint::KNOWN_FILES.has_key?(entry)
          found << Path[full].relative_to(root).to_s
        end
      end
    end

    # Print a verbose discovery report showing which *ignore files were found.
    #
    # Only called when `--verbose` is active; writes to stderr in every format.
    # Each known filename is listed as either "found" or "not found".
    private def print_discovery_list(found : Array(String)) : Nil
      Ignorelint::KNOWN_FILES.each_key do |name|
        if found.includes?(name)
          @err << info_label << ' ' << name << " found\n"
        else
          @err << info_label << ' ' << name << " not found\n"
        end
      end
      @err << '\n'
    end

    # Format the "info:" label for discovery output.
    #
    # Left-aligned to `SEVERITY_WIDTH` characters so it lines up with
    # the severity labels in human output.
    private def info_label : String
      "%-#{SEVERITY_WIDTH}s" % "info:"
    end

    # Check whether an environment value is truthy.
    #
    # Falsy: empty, or `"0"`, `"false"`, `"no"`, `"n"`, `"off"`
    # (case-insensitive, surrounding whitespace ignored).
    def self.env_bool?(value : String) : Bool
      !{"", "0", "false", "no", "n", "off"}.includes?(value.strip.downcase)
    end
  end
end
