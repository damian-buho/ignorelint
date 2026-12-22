# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

# The `Linter` module: core linting engine that orchestrates all checks.
#
# This is the heart of ignorelint. `Linter.lint` takes a file path and its
# content, runs all applicable checks, and returns a `LintResult` containing
# every issue found and every pattern parsed.
#
# ## Check pipeline
#
# The linter runs checks in four phases:
#
#   1. **Universal checks** — apply to all ignore file formats (trailing
#      whitespace, duplicate rules, unsorted rules, etc.)
#
#   2. **Format-specific checks** — delegate to a `FormatLinter` adapter
#      based on the file type (e.g. dockerignore gets path-traversal checks,
#      npmignore gets redundant-built-in checks)
#
#   3. **Filesystem checks** — detect dead rules by checking whether literal
#      paths exist and whether glob patterns match any files on disk
#
#   4. **Sort** — issues are sorted by line number for deterministic output
#
# Suppression directives (`# ignorelint: disable-next-line IG-020`, and the
# file-wide `# ignorelint: global disable=IG-020`) are applied after all
# phases: matching issues never reach the result.
#
# ## Crystal note: `module` with `extend self`
#
# The `Linter` module uses `extend self` so its methods can be called without
# instantiation: `Linter.lint(path, content)`. This is Crystal's idiomatic way
# to create a stateless service — no object is needed because there is no
# mutable state to track.
require "./fix"
require "./fixer"
require "./issue"
require "./format_linter"
require "./parser"
require "levenshtein"
require "yaml"

module Ignorelint
  # The result of linting one file.
  #
  # Contains both the discovered `issues` and the parsed `patterns`. The
  # patterns are kept so the `CLI` can use them for auto-fixing (fixes need
  # access to the `Pattern` structs, not just the issues).
  #
  # This is a `struct` (value type) because it is created once per file and
  # never mutated after construction.
  struct LintResult
    # All issues found during linting, sorted by line number.
    getter issues : Array(Issue)

    # All patterns parsed from the file (including blanks and comments).
    getter patterns : Array(Pattern)

    # Path of the linted file; selects format-specific fixes.
    getter path : String

    def initialize(@issues : Array(Issue) = [] of Issue,
                   @patterns : Array(Pattern) = [] of Pattern,
                   @path : String = "")
    end

    # True when no issues were found (the file is clean).
    def ok? : Bool
      @issues.empty?
    end

    # Convenience: delegate fix collection to `Fixer`.
    #
    # The CLI calls this when `--fix` is active. It bridges the lint result
    # to the fixer without the CLI needing to pass `issues` and `patterns`
    # separately.
    def collect_fixes(content_lines : Array(String)) : {Array(Fix), Fixer::SortFix?}
      Fixer.collect_fixes(@issues, @patterns, content_lines, Linter.negation_toggles?(@path))
    end
  end

  # The main linting module. Stateless — all data flows through parameters.
  # Loads the deleted-path index on first use and shares it across one lint run.
  class History
    @index : {Array(String), Set(String)}?

    def initialize(&@loader : -> {Array(String), Set(String)})
    end

    def get : {Array(String), Set(String)}
      if cached = @index
        return cached
      end
      loaded = @loader.call
      @index = loaded
      loaded
    end
  end

  module Linter
    extend self

    # Shortest segment compared for a close spelling; shorter names collide (`.env` vs `.venv`).
    NEAR_MISS_MIN_SIZE = 5

    # Longest segment allowed one edit; longer names allow two.
    NEAR_MISS_SHORT_SIZE = 9

    # Most recent commits scanned for deleted paths.
    HISTORY_DEPTH = 2000

    # Patterns loaded from the knowledge base at compile time.
    HINT_PATTERNS = YAML.parse({{ read_file("knowledge/patterns.yaml") }})["patterns"].as_a.map(&.as_s)

    # Lint a single ignore file and return all found issues.
    #
    # Parameters:
    #   - `path`: file path (used for format detection and error messages)
    #   - `content`: the full file content as a string
    #
    # Returns a `LintResult` with all issues sorted by line number and all
    # parsed patterns.
    #
    # The method never raises — all errors are represented as `Issue` values
    # with appropriate severity levels.
    def lint(path : String, content : String, honor_pragmas : Bool = true) : LintResult
      # Phase 0: Parse the file into Pattern structs
      patterns = Parser.parse(content)
      file_type = Ignorelint.file_type_from_path(path)
      issues = [] of Issue

      # Phase 1: Universal checks (apply to ALL ignore file formats)
      # These catch problems that are wrong regardless of the tool consuming
      # the ignore file: trailing whitespace, duplicate rules, malformed globs.
      seen = {} of String => Int32
      patterns.each do |pat|
        next if pat.blank? || pat.comment?
        issues.concat(check_universal(pat, path))
        check_duplicate(pat, seen, issues)
      end

      check_unsorted(patterns, issues)

      # Phase 2: Format-specific checks (via the adapter pattern)
      # Each ignore format has its own semantics. For example, dockerignore
      # strips slashes before matching, so leading/trailing `/` is meaningless.
      # The FormatLinter adapter for each file type knows these quirks.
      format_linter = FormatLinterRegistry.for(file_type)
      format_linter.check_patterns(patterns, issues)
      patterns.each do |pat|
        next if pat.blank? || pat.comment?
        issues.concat(format_linter.check_pattern(pat))
      end

      # Phase 3: Filesystem checks (dead-rule detection)
      # These check whether the patterns actually match anything on disk.
      # A rule that matches no files is likely stale (e.g., ignoring a
      # directory that was deleted months ago).
      base_dir = File.dirname(File.expand_path(path))
      settle_rooted_shallow(issues, patterns, base_dir)
      if Dir.exists?(base_dir)
        history = History.new { path_index(git_deleted_files(base_dir)) }
        named = patterns.select(&.literal?).map(&.body.strip('/')).to_set
        patterns.each do |pat|
          next if pat.blank? || pat.comment?
          next if pat.negated? # Negated patterns re-include, not ignore — skip dead-rule check
          check_path_exists(pat, base_dir, issues, format_linter, history, named)
          check_glob_matches(pat, base_dir, issues, format_linter, history)
        end
        check_hints(path, patterns, base_dir, issues)
      end

      # Sort issues by line number for deterministic, editor-friendly output
      issues = apply_suppressions(patterns, issues, honor_pragmas)
      LintResult.new(issues: issues.sort_by(&.line), patterns: patterns, path: path)
    end

    # -- Universal checks (all ignore formats) ----------------------------
    #
    # These checks are format-agnostic. They catch structural problems that
    # are wrong no matter which tool reads the ignore file.

    # Run all universal checks on a single pattern.
    #
    # Returns an array of issues (may be empty if the pattern is clean).
    private def check_universal(pat : Pattern, path : String) : Array(Issue)
      issues = [] of Issue

      check_structural(pat, path, issues)
      check_whitespace_and_format(pat, path, issues)

      issues
    end

    private def check_structural(pat : Pattern, path : String, issues : Array(Issue)) : Nil
      if pat.has_trailing_whitespace?
        issues << Issue.new(pat.line, "Trailing whitespace in \"#{pat.raw}\"", :warn,
          :trailing_whitespace)
      end

      if pat.double_negation?
        issues << Issue.new(pat.line, double_negation_message(pat, path), :error, :double_negation)
      end

      if pat.empty_pattern?
        issues << Issue.new(pat.line, "Empty pattern \"#{pat.raw}\"", :error,
          :empty_pattern)
      end

      if pat.consecutive_asterisks?
        # Git's wildmatch collapses a run of stars; other matchers do not.
        issues << if Ignorelint.file_type_from_path(path).gitignore?
          Issue.new(pat.line, "Consecutive *** in \"#{pat.body}\": git reads a run of stars as \"**\" between slashes and as \"*\" inside a name", :warn, :consecutive_star)
        else
          Issue.new(pat.line, "Consecutive *** in \"#{pat.body}\"", :error, :consecutive_star)
        end
      end

      if pat.malformed_brackets?
        issues << Issue.new(pat.line, "Malformed bracket expression in \"#{pat.body}\"", :error,
          :malformed_brackets)
      end
    end

    private def check_whitespace_and_format(pat : Pattern, path : String, issues : Array(Issue)) : Nil
      # IG-007: a space before `#` marks an attempted inline comment.
      if !dockerignore?(path) && pat.body.matches?(/\s#/)
        issues << Issue.new(pat.line, "Space before # in \"#{pat.raw.strip}\": # starts a comment only at the beginning of a line, so the whole line is one pattern", :warn,
          :space_in_pattern)
      end

      if pat.has_leading_whitespace?
        issues << Issue.new(pat.line, "Leading whitespace in \"#{pat.raw}\"", :warn,
          :leading_whitespace)
      end

      if pat.has_double_slash?
        issues << Issue.new(pat.line, "Double slash in \"#{pat.raw}\"", :warn,
          :double_slash)
      end
    end

    # IG-008: Detect duplicate patterns.
    #
    # Uses a `seen` hash to track which raw patterns have already appeared
    # and on which line. When the same raw text appears again, a duplicate
    # warning is emitted pointing to the original line.
    private def check_duplicate(pat : Pattern, seen : Hash(String, Int32), issues : Array(Issue)) : Nil
      key = pat.raw.strip
      # A line of the opposite polarity in between makes the repeat meaningful again.
      seen.reject! { |prior, _| prior.starts_with?('!') != key.starts_with?('!') }
      if prev = seen[key]?
        issues << Issue.new(pat.line, "Duplicate of line #{prev}: \"#{pat.raw}\"", :warn,
          :duplicate_rule)
      else
        seen[key] = pat.line
      end
    end

    # IG-023: Check that all active (non-blank, non-comment) patterns are
    # sorted alphabetically (case-sensitive).
    #
    # Skipped when any active pattern is negated: negation order is semantic
    # (last match wins), so sorting would change what the file ignores.
    #
    # Only reports the first unsorted line to avoid flooding the output.
    # The `--fix` flag will sort all active lines at once.
    private def check_unsorted(patterns : Array(Pattern), issues : Array(Issue)) : Nil
      active = patterns.reject(&.blank?).reject(&.comment?)
      return if active.any?(&.negated?)
      sorted = active.map(&.raw.strip).sort!
      active.each_with_index do |pat, i|
        if pat.raw.strip != sorted[i]
          issues << Issue.new(pat.line, "Unsorted rule \"#{pat.raw.strip}\"", :info,
            :unsorted_rule)
          return # Report only the first unsorted rule
        end
      end
    end

    # -- Filesystem checks ---------------------------------------------------
    #
    # These checks look at the actual filesystem to detect dead rules —
    # patterns that don't match any existing files or directories.

    # IG-020: Check whether a literal pattern matches an existing path.
    #
    # For patterns without glob metacharacters (e.g. `"build"`, `"dist/"`),
    # we check `File.exists?` / `Dir.exists?` directly. If the target does
    # not exist, the rule is likely stale.
    #
    # A missing target that exists under a different case also names that near match (IG-025).
    private def check_path_exists(pat : Pattern, base_dir : String, issues : Array(Issue),
                                  format_linter : FormatLinter, history : History, named : Set(String)) : Nil
      return unless pat.literal?
      return if pat.body.split('/').includes?("..")
      # A NUL byte is legal in the file but not in a path Crystal can join.
      return if pat.body.includes?('\0')

      target = File.join(base_dir, pat.body)
      # A dangling symlink still occupies the path, so its rule is not dead.
      return if File.exists?(target, follow_symlinks: false) || Dir.exists?(target)
      return if exists_deeper?(pat, target, format_linter.build_glob(pat, base_dir))

      kind = pat.directory_only? ? "Directory" : "Path"
      return if report_case_mismatch(pat, base_dir, issues, kind)

      reason = stale_reason(pat, base_dir, history, named)
      return unless reason
      issues << Issue.new(pat.line, "#{kind} \"#{pat.body}\" does not exist; #{reason}", :info, :path_not_found)
    end

    # Reports a missing literal that exists under another case; true when it did.
    private def report_case_mismatch(pat : Pattern, base_dir : String, issues : Array(Issue), kind : String) : Bool
      corrected = case_corrected_path(base_dir, pat.body)
      # A directory-only pattern cannot have meant a file (`build/` vs Bazel `BUILD`).
      corrected = nil if corrected && pat.directory_only? && !Dir.exists?(File.join(base_dir, corrected))
      return false if corrected.nil?
      issues << Issue.new(pat.line, "#{kind} \"#{pat.body}\" does not exist; \"#{corrected}\" differs only in case", :info,
        :case_mismatch)
      true
    end

    # The clue that a missing literal went stale, or nil when its absence is unremarkable.
    private def stale_reason(pat : Pattern, base_dir : String, history : History, named : Set(String)) : String?
      if near = near_miss(base_dir, pat.body, named)
        return "did you mean \"#{near}\"?"
      end
      files, dirs = history.get
      "it was deleted from git history" if indexed_match?(candidate_name(pat), files, dirs)
    end

    # The pattern as written, so matching keeps its anchoring and directory-only meaning.
    private def candidate_name(pat : Pattern) : String
      "#{pat.rooted? ? "/" : ""}#{pat.body}#{pat.directory_only? ? "/" : ""}"
    end

    # The path with its first missing segment swapped for a closely spelled sibling, or nil.
    private def near_miss(base_dir : String, body : String, named : Set(String)) : String?
      segments = body.split('/').reject(&.empty?)
      current = base_dir
      segments.each_with_index do |segment, depth|
        entries = Dir.children(current) rescue (return)
        if entries.includes?(segment)
          current = File.join(current, segment)
          next
        end
        return if segment.size < NEAR_MISS_MIN_SIZE
        tolerance = segment.size <= NEAR_MISS_SHORT_SIZE ? 1 : 2
        found = Levenshtein.find(segment, entries.reject { |entry| named.includes?(entry) }, tolerance)
        return unless found
        return (segments[0, depth] + [found] + segments[depth + 1..]).join('/')
      end
    end

    # True when an unanchored name the format matches at any depth sits below the root.
    private def exists_deeper?(pat : Pattern, target : String, glob : String) : Bool
      return false if glob == target || pat.body.matches?(/[*?\[\]{}\\]/)
      glob_any?(glob, pat) == true
    end

    # True when the glob matches an entry (a directory when directory-only), stopping at the first hit; nil for an invalid glob.
    #
    # Dotfiles count: gitignore `*` matches a leading dot, so the glob must too.
    private def glob_any?(glob : String, pat : Pattern) : Bool?
      match = File::MatchOptions.glob_default | File::MatchOptions::DotFiles
      Dir.glob(glob, match: match) do |entry|
        return true if !pat.directory_only? || Dir.exists?(entry)
      end
      false
    rescue File::BadPatternError
      nil
    end

    # IG-025: Walk each path segment for a case-only difference on disk.
    #
    # Returns the corrected relative path when some segment matches
    # case-insensitively but not exactly, or nil when everything matches
    # exactly or some segment is genuinely absent.
    private def case_corrected_path(base_dir : String, body : String) : String?
      corrected = [] of String
      differs = false
      current = base_dir
      body.split('/').each do |segment|
        next if segment.empty?
        entries = begin
          Dir.children(current)
        rescue
          return
        end
        if entries.includes?(segment)
          corrected << segment
          current = File.join(current, segment)
        elsif match = entries.find { |entry| entry.downcase == segment.downcase }
          corrected << match
          current = File.join(current, match)
          differs = true
        else
          return
        end
      end
      differs ? corrected.join('/') : nil
    end

    # IG-021: Check whether a glob pattern matches any files on disk.
    #
    # For patterns with glob metacharacters (e.g. `"*.log"`, `"src/**/test"`),
    # we expand the glob against the filesystem. If no matches are found,
    # the rule is dead.
    #
    # The `format_linter` provides the glob expression via `build_glob`,
    # because different ignore formats have different matching semantics
    # (e.g. dockerignore anchors every pattern to the context root).
    private def check_glob_matches(pat : Pattern, base_dir : String, issues : Array(Issue),
                                   format_linter : FormatLinter, history : History) : Nil
      return if pat.literal?
      return if pat.body.split('/').includes?("..")
      return if pat.body.includes?('\0')

      glob = format_linter.build_glob(pat, base_dir)
      found = glob_any?(glob, pat)
      return if found.nil? || found

      label = pat.directory_only? ? "directory" : "file"
      deep = File.join(base_dir, "**", pat.body)
      hint = !pat.rooted? && deep != glob && glob_any?(deep, pat) == true ? "; \"**/#{pat.body}\" would match at any depth" : ""
      if hint.empty?
        files, dirs = history.get
        return unless indexed_match?(candidate_name(pat), files, dirs)
        hint = "; matching files were deleted from git history"
      end
      issues << Issue.new(pat.line, "Glob \"#{pat.body}\" matches no #{label}s (dead rule)#{hint}", :info,
        :dead_glob_rule)
    end

    # IG-010 stays only when an unignored entry of the same name sits below the root, and names it.
    private def settle_rooted_shallow(issues : Array(Issue), patterns : Array(Pattern), base_dir : String) : Nil
      candidates = issues.select(&.code.rooted_shallow?)
      return if candidates.empty?
      issues.reject!(&.code.rooted_shallow?)
      files, dirs = path_index(git_untracked_files(base_dir))
      candidates.each do |issue|
        next unless pat = patterns.find { |candidate| candidate.line == issue.line }
        next unless witness = nested_witness(pat, files, dirs)
        issues << Issue.new(issue.line, "#{issue.message}; \"#{witness}\" is not ignored", :info, :rooted_shallow)
      end
    end

    # An untracked, non-ignored entry below the root that the unrooted form of the pattern would match.
    private def nested_witness(pat : Pattern, files : Array(String), dirs : Set(String)) : String?
      matches = ->(entry : String) { entry.includes?('/') && (File.match?(pat.body, File.basename(entry)) rescue false) }
      (pat.directory_only? ? nil : files.find(&matches)) || dirs.find(&matches)
    end

    # Hint: known paths that clutter context/publish but are not ignored.
    private def check_hints(path : String, patterns : Array(Pattern), base_dir : String,
                            issues : Array(Issue)) : Nil
      basename = File.basename(path)
      candidates = hint_candidates(basename)
      return if candidates.empty?

      files, dirs = path_index(git_untracked_files(base_dir))
      candidates.each do |name|
        next unless indexed_match?(name, files, dirs)
        next if ignored_by_patterns?(patterns, name)
        issues << Issue.new(1, "Hint: \"#{name}\" exists but is not ignored", :info, :hint)
      end
    end

    # Splits paths into files and their parent directories, built once per run.
    private def path_index(untracked : Array(String)) : {Array(String), Set(String)}
      dirs = Set(String).new
      untracked.each do |file|
        parts = file.split('/')
        (1...parts.size).each { |depth| dirs << parts[0, depth].join('/') }
      end
      {untracked, dirs}
    end

    # True when an indexed file or directory matches the candidate as an ignore rule would; no disk walk.
    private def indexed_match?(name : String, files : Array(String), dirs : Set(String)) : Bool
      norm = name.strip('/')
      anchored = name.starts_with?('/') || norm.includes?('/')
      entries = name.ends_with?('/') ? dirs.to_a : files + dirs.to_a
      entries.any? do |entry|
        (File.match?(norm, anchored ? entry : File.basename(entry)) rescue false)
      end
    end

    # Known clutter paths, seeded from the project knowledge base (YAML).
    private def hint_candidates(basename : String) : Array(String)
      HINT_PATTERNS
    end

    # Run a git subcommand safely; returns {success, stdout}.
    private def run_git(base_dir : String, args : Array(String)) : {Bool, String}
      exe = Process.find_executable("git")
      return {false, ""} if exe.nil?
      begin
        output = IO::Memory.new
        err = IO::Memory.new
        status = Process.run(exe, ["-C", base_dir] + args, output: output, error: err)
        {status.success?, output.to_s}
      rescue
        {false, ""}
      end
    end

    # Paths deleted in the last HISTORY_DEPTH commits, relative to `base_dir`; empty outside a git work tree.
    private def git_deleted_files(base_dir : String) : Array(String)
      return [] of String unless Dir.exists?(base_dir)
      ok, _ = run_git(base_dir, ["rev-parse", "--is-inside-work-tree"])
      return [] of String unless ok
      ok2, listing = run_git(base_dir, ["log", "--diff-filter=D", "--no-renames", "--name-only", "--pretty=format:",
                                        "--relative", "--max-count=#{HISTORY_DEPTH}", "--", "."])
      return [] of String unless ok2
      listing.split('\n').reject(&.empty?)
    end

    # Untracked files git does not ignore in `base_dir` (paths relative to base_dir).
    # Returns an empty array when base_dir is not inside a git work tree.
    private def git_untracked_files(base_dir : String) : Array(String)
      return [] of String unless Dir.exists?(base_dir)
      ok, _ = run_git(base_dir, ["rev-parse", "--is-inside-work-tree"])
      return [] of String unless ok
      ok2, listing = run_git(base_dir, ["ls-files", "-z", "--others", "--exclude-standard", "--", "."])
      return [] of String unless ok2
      listing.split('\u0000').reject(&.empty?)
    end

    # True when some pattern already ignores `name`.
    private def ignored_by_patterns?(patterns : Array(Pattern), name : String) : Bool
      norm = name.strip('/').downcase
      sample = name.gsub('*', 'x').gsub('?', 'x').strip('/').downcase
      patterns.any? { |pat| pattern_ignores?(pat, norm, sample) }
    end

    private def pattern_ignores?(pat : Pattern, norm : String, sample : String) : Bool
      return false if pat.blank? || pat.comment? || pat.negated?
      body = pat.body.strip('/').downcase
      return true if [norm, sample, "*", "**", "**/*", "**/#{norm}"].includes?(body)
      (File.match?(pat.body, sample) rescue false) || (File.match?(pat.body, "#{sample}/") rescue false)
    end

    # -- Suppressions --------------------------------------------------------
    #
    # A comment line `# ignorelint: disable-next-line IG-020, IG-021`
    # suppresses matching codes on the next pattern line (blanks and other
    # comments in between are skipped). Unknown codes match nothing, so a
    # typo fails safe: the issue is still reported. Runs after every check,
    # so any code — universal, format-specific, or filesystem — is covered.
    # A `# ignorelint: global disable=IG-020` comment anywhere suppresses its codes file-wide.
    # Every directive is reported as IG-026 after filtering, so no directive can hide that audit.
    private def apply_suppressions(patterns : Array(Pattern), issues : Array(Issue), honor_pragmas : Bool) : Array(Issue)
      pending = [] of String
      global = Set(String).new
      suppressed = {} of Int32 => Set(String)
      audit = [] of Issue
      patterns.each do |pat|
        if pat.blank?
          next
        elsif pat.comment?
          next_line = parse_suppression(pat.raw, NEXT_LINE_DIRECTIVE)
          file_wide = parse_suppression(pat.raw, GLOBAL_DIRECTIVE)
          pending.concat(next_line)
          global.concat(file_wide)
          audit << directive_issue(pat.line, next_line + file_wide) unless next_line.empty? && file_wide.empty?
        elsif !pending.empty?
          suppressed[pat.line] = Set(String).new(pending)
          pending = [] of String
        end
      end
      return issues + audit unless honor_pragmas
      kept = issues.reject do |issue|
        global.includes?(issue.code.tag) || suppressed[issue.line]?.try(&.includes?(issue.code.tag)) || false
      end
      kept + audit
    end

    # Builds the IG-026 audit finding for one directive line.
    private def directive_issue(line : Int32, codes : Array(String)) : Issue
      Issue.new(line, "Suppression directive disables #{codes.join(", ")}", :info, :suppression_directive)
    end

    # Directive suppressing the next pattern line.
    private NEXT_LINE_DIRECTIVE = /#\s*ignorelint:\s*disable-next-line\s+(.+)/i

    # Directive suppressing the whole file; `=` after `disable` is optional.
    private GLOBAL_DIRECTIVE = /#\s*ignorelint:\s*global\s+disable\s*[=\s]\s*(.+)/i

    # Parse suppression codes from a comment line (empty when not that directive).
    private def parse_suppression(raw : String, directive : Regex) : Array(String)
      match = raw.match(directive)
      return [] of String unless match
      match[1].split(/[\s,]+/).map(&.strip.upcase).reject(&.empty?)
    end

    # -- Helpers -----------------------------------------------------------

    # True for formats whose matcher (minimatch) flips negation on every leading `!`.
    def negation_toggles?(path : String) : Bool
      Ignorelint.file_type_from_path(path).npmignore?
    end

    # Names what `!!` really does: cancels out under minimatch, re-includes a literal `!` name elsewhere.
    private def double_negation_message(pat : Pattern, path : String) : String
      return "Double negation \"#{pat.raw}\" cancels out" if negation_toggles?(path)
      literal = pat.raw.strip.lchop('!')
      "Double negation \"#{pat.raw}\" re-includes a file literally named \"#{literal}\"; write \"!\\#{literal}\" if that is intended"
    end

    # Check whether the given path is a dockerignore file.
    #
    # Dockerignore has unique semantics: it allows spaces in patterns
    # (they delimit multiple patterns on one line) and strips leading/trailing
    # slashes before matching.
    private def dockerignore?(path : String) : Bool
      basename = File.basename(path)
      basename == ".dockerignore" || basename == "dockerignore" ||
        basename == ".containerignore" || basename == "containerignore"
    end
  end
end
