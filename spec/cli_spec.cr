# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

require "spec"
require "file_utils"
require "../src/cli"

private def with_ignore_file(content : String, name : String = ".gitignore", siblings : Array(String) = [] of String, & : String -> T) : T forall T
  dir = File.join("/tmp", "ignorelint-cli-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    siblings.each { |sibling| Dir.mkdir_p(File.join(dir, sibling)) }
    path = File.join(dir, name)
    File.write(path, content)
    yield path
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def with_env(key : String, value : String?, & : -> T) : T forall T
  old = ENV[key]?
  if value.nil?
    ENV.delete(key)
  else
    ENV[key] = value
  end
  begin
    yield
  ensure
    if old.nil?
      ENV.delete(key)
    else
      ENV[key] = old
    end
  end
end

# Clears every color-deciding variable, then sets one; the block sees only that.
private def with_color_env(key : String? = nil, value : String? = nil, & : -> T) : T forall T
  with_env("FORCE_COLOR", nil) do
    with_env("NO_COLOR", nil) do
      with_env("TERM", "xterm") do
        key.nil? ? yield : with_env(key, value) { yield }
      end
    end
  end
end

# Runs an example without inherited ignorelint knobs; a spec that needs one sets it itself.
private def with_isolated_env(& : -> T) : T forall T
  keys = ENV.keys.select { |key| key.starts_with?("IGNORELINT_") || key == "SHELL_VERBOSITY" }
  saved = keys.map { |key| {key, ENV[key]} }
  keys.each { |key| ENV.delete(key) }
  begin
    yield
  ensure
    saved.each { |key, value| ENV[key] = value }
  end
end

private def run_cli(args : Array(String), input : String = "") : {Int32, String, String}
  io = IO::Memory.new
  err = IO::Memory.new
  code = Ignorelint::CLI.new(io, err, IO::Memory.new(input)).main(args)
  {code, io.to_s, err.to_s}
end

# A temp dir holding a projectfile.yaml plus a .gitignore; runs the block there.
private def with_policy_dir(ignore_content : String, siblings : Array(String) = [] of String, & : -> T) : T forall T
  dir = File.join("/tmp", "ignorelint-policy-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    siblings.each { |sibling| Dir.mkdir_p(File.join(dir, sibling)) }
    File.write(File.join(dir, "projectfile.yaml"), "$schema: https://projectfile.org/schema/v1.json\n")
    File.write(File.join(dir, ".gitignore"), ignore_content)
    old = Dir.current
    begin
      Dir.cd(dir)
      yield
    ensure
      Dir.cd(old)
    end
  ensure
    FileUtils.rm_rf(dir)
  end
end

# A bare projectfile.yaml at an arbitrary path for --config tests.
private def with_config_file(& : String -> T) : T forall T
  dir = File.join("/tmp", "ignorelint-config-file-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    path = File.join(dir, "projectfile.yaml")
    File.write(path, "$schema: https://projectfile.org/schema/v1.json\n")
    yield path
  ensure
    FileUtils.rm_rf(dir)
  end
end

# A fake pf-cli on a private PATH; the body answers every invocation.
private def with_fake_cli(body : String, & : -> T) : T forall T
  dir = File.join("/tmp", "ignorelint-fakecli-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    path = File.join(dir, "pf-cli")
    File.write(path, "#!/bin/sh\n#{body}\n")
    File.chmod(path, 0o755)
    old = ENV["PATH"]?
    ENV["PATH"] = "#{dir}:#{old}"
    begin
      yield
    ensure
      if old.nil?
        ENV.delete("PATH")
      else
        ENV["PATH"] = old
      end
    end
  ensure
    FileUtils.rm_rf(dir)
  end
end

# True when pf-cli resolves on PATH; stderr assertions depend on it.
private def pf_cli_available? : Bool
  !Process.find_executable("pf-cli").nil?
end

# A PATH with no binaries at all, so pf-cli resolves as missing.
private def without_any_cli(& : -> T) : T forall T
  dir = File.join("/tmp", "ignorelint-nocli-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    old = ENV["PATH"]?
    ENV["PATH"] = dir
    begin
      yield
    ensure
      if old.nil?
        ENV.delete("PATH")
      else
        ENV["PATH"] = old
      end
    end
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Ignorelint::CLI do
  around_each do |example|
    with_isolated_env { example.run }
  end

  describe "--fail-on vs IGNORELINT_FAIL_ON precedence" do
    it "defaults to fail on error" do
      with_ignore_file("foo  \n") do |path|
        with_env("IGNORELINT_FAIL_ON", nil) do
          code, _, _ = run_cli([path] of String)
          code.should eq(0)
        end
      end
    end

    it "fails on info when the env requests it" do
      with_ignore_file("foo  \n") do |path|
        with_env("IGNORELINT_FAIL_ON", "info") do
          code, _, _ = run_cli([path] of String)
          code.should eq(1)
        end
      end
    end

    it "prefers the explicit flag over the env" do
      with_ignore_file("foo  \n") do |path|
        with_env("IGNORELINT_FAIL_ON", "info") do
          code, _, _ = run_cli(["--fail-on=error", path] of String)
          code.should eq(0)
        end
      end
    end

    it "fails on info when the flag requests it" do
      with_ignore_file("foo  \n") do |path|
        with_env("IGNORELINT_FAIL_ON", nil) do
          code, _, _ = run_cli(["--fail-on=info", path] of String)
          code.should eq(1)
        end
      end
    end
  end

  describe "diagnostic streams" do
    it "sends file-not-found to stderr, keeping json stdout clean" do
      code, out, err = run_cli(["--format=json", "/nonexistent/.gitignore"] of String)
      code.should eq(1)
      out.should_not contain("error")
      err.should contain("file not found")
    end

    it "names directories instead of claiming file not found" do
      code, _, err = run_cli(["/tmp"] of String)
      code.should eq(1)
      err.should contain("is a directory")
    end

    it "reports only progress and timing on stderr for a clean human run" do
      with_ignore_file("# just a comment\n") do |path|
        code, _, err = run_cli([path] of String)
        code.should eq(0)
        err.should contain("linting 1 file…")
        err.should match(/checked 1 file in \d+ms \(0 fixes, \d+ pf-cli calls?\)/)
        err.should_not contain("warning")
        err.should_not contain("error")
      end
    end

    it "keeps progress and timing off stderr under --quiet" do
      with_ignore_file("# just a comment\n") do |path|
        code, _, err = run_cli([path, "--quiet"] of String)
        code.should eq(0)
        err.should_not contain("linting")
        err.should_not contain("checked")
      end
    end

    it "names the scanned directory on a bare run" do
      with_policy_dir("# clean\n") do
        _, _, err = run_cli([] of String)
        err.should contain("scanning #{Dir.current}")
      end
    end

    it "keeps the scan notice off stderr under --quiet" do
      with_policy_dir("# clean\n") do
        _, _, err = run_cli(["--quiet"] of String)
        err.should_not contain("scanning")
      end
    end

    it "counts applied fixes in the timing line" do
      with_ignore_file("foo  \n") do |path|
        _, _, err = run_cli([path, "--fix"] of String)
        err.should match(/\(1 fix, /)
      end
    end
  end

  describe "--fix file handling" do
    it "writes fixes atomically with no temp file left behind" do
      with_ignore_file("foo  \n") do |path|
        code, _, _ = run_cli(["--fix", path] of String)
        code.should eq(0)
        File.read(path).should eq("foo\n")
        Dir.glob("#{path}.ignorelint-*.tmp").should be_empty
      end
    end

    it "labels only the issues its fix resolved" do
      with_ignore_file("!!foo  \n") do |path|
        _, out, _ = run_cli(["--fix", path] of String)
        out.should match(/fixed: #{Regex.escape(path)}:1 \[IG-001\]/)
        out.should_not match(/fixed: .*\[IG-003\]/)
        File.read(path).should eq("!!foo\n")
      end
    end

    it "does not label a fix that changed nothing" do
      with_ignore_file("a\\/\\/b\n") do |path|
        _, out, _ = run_cli(["--fix", path] of String)
        out.should_not match(/fixed: .*\[IG-022\]/)
        File.read(path).should eq("a\\/\\/b\n")
      end
    end

    it "summarises fixed issues and changed files" do
      with_ignore_file("foo  \n") do |first|
        with_ignore_file("bar  \n") do |second|
          code, _, err = run_cli(["--fix", first, second] of String)
          code.should eq(0)
          err.should contain("Fixed 2 issues across 2 files")
        end
      end
    end

    it "uses singular forms for one issue in one file" do
      with_ignore_file("foo  \n") do |path|
        _, _, err = run_cli(["--fix", path] of String)
        err.should contain("Fixed 1 issue across 1 file")
      end
    end

    it "names the discovered projectfile in the summary" do
      with_fake_cli(%q(echo '{"fix": true}')) do
        with_policy_dir("foo  \n") do
          code, _, err = run_cli([] of String)
          code.should eq(0)
          err.should contain("Fixed 1 issue across 1 file (policy: projectfile.yaml)")
          File.read(".gitignore").should eq("foo\n")
        end
      end
    end

    it "stays quiet about fixes under --quiet" do
      with_ignore_file("foo  \n") do |path|
        code, _, err = run_cli(["--fix", "--quiet", path] of String)
        code.should eq(0)
        err.should_not contain("Fixed")
        File.read(path).should eq("foo\n")
      end
    end

    it "refuses --fix on a symlink and leaves the target untouched" do
      dir = File.join("/tmp", "ignorelint-symlink-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
      Dir.mkdir_p(dir)
      begin
        target = File.join(dir, "target")
        File.write(target, "foo  \n")
        link = File.join(dir, ".gitignore")
        File.symlink(target, link)
        code, _, err = run_cli(["--fix", link] of String)
        code.should eq(0)
        err.should contain("symlink")
        File.read(target).should eq("foo  \n")
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "--diff preview" do
    it "lists replacements on stderr, writes nothing, exits per unfixed issues" do
      with_ignore_file("!!foo\n", ".npmignore") do |path|
        code, _, err = run_cli(["--diff", path] of String)
        code.should eq(1)
        err.should contain("would fix #{path}:")
        err.should contain("line 1: \"!!foo\" → \"foo\"")
        File.read(path).should eq("!!foo\n")
      end
    end

    it "proposes no rewrite for !! where git reads it as a literal" do
      with_ignore_file("!!foo\n") do |path|
        code, _, err = run_cli(["--diff", path] of String)
        code.should eq(1)
        err.should_not contain("would fix")
      end
    end

    it "lists deletions" do
      with_ignore_file("*.log\n*.log\n") do |path|
        code, _, err = run_cli(["--diff", path] of String)
        code.should eq(0)
        err.should contain("would fix #{path}:")
        err.should contain("line 2: delete \"*.log\"")
        File.read(path).should eq("*.log\n*.log\n")
      end
    end

    it "reports the reorder count for unsorted files" do
      with_ignore_file("zebra\nalpha\n") do |path|
        code, _, err = run_cli(["--diff", path] of String)
        code.should eq(0)
        err.should contain("would fix #{path}:")
        err.should contain("would reorder 2 lines")
        File.read(path).should eq("zebra\nalpha\n")
      end
    end

    it "treats --dry-run as an alias of --diff" do
      with_ignore_file("!!foo\n", ".npmignore") do |path|
        diff_code, diff_out, diff_err = run_cli(["--diff", path] of String)
        dry_code, dry_out, dry_err = run_cli(["--dry-run", path] of String)
        mask = ->(text : String) { text.gsub(/\d+ms/, "Xms") } # Per-run elapsed time in the summary line.
        {dry_code, mask.call(dry_out), mask.call(dry_err)}.should eq({diff_code, mask.call(diff_out), mask.call(diff_err)})
        File.read(path).should eq("!!foo\n")
      end
    end

    it "keeps the preview out of a machine-readable --output report" do
      with_ignore_file("!!foo\n", ".npmignore") do |path|
        report = File.join(File.dirname(path), "report.json")
        code, out, err = run_cli(["--dry-run", "--format=json", "--output", report, path] of String)
        code.should eq(1)
        out.should be_empty
        err.should contain("would fix #{path}:")
        JSON.parse(File.read(report))
        File.read(path).should eq("!!foo\n")
      end
    end

    it "rejects --fix --diff together" do
      with_ignore_file("!!foo\n") do |path|
        code, _, err = run_cli(["--fix", "--diff", path] of String)
        code.should eq(2)
        err.should contain("--fix cannot combine with --diff or --dry-run")
        File.read(path).should eq("!!foo\n")
      end
    end

    it "rejects --fix --dry-run together" do
      with_ignore_file("!!foo\n") do |path|
        code, _, err = run_cli(["--fix", "--dry-run", path] of String)
        code.should eq(2)
        err.should contain("--fix cannot combine with --diff or --dry-run")
        File.read(path).should eq("!!foo\n")
      end
    end

    it "rejects a fix enabled by the projectfile when previewing" do
      with_fake_cli(%q(echo '{"fix": true}')) do
        with_policy_dir("!!foo\n") do
          code, _, err = run_cli(["--diff", ".gitignore"] of String)
          code.should eq(2)
          err.should contain("cannot combine")
        end
      end
    end

    it "rejects a fix enabled by the environment when previewing" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_FIX", "1") do
          code, _, err = run_cli(["--diff", path] of String)
          code.should eq(2)
          err.should contain("cannot combine")
        end
      end
    end

    it "prints no listing for clean files" do
      with_ignore_file("# just a comment\n") do |path|
        code, _, err = run_cli(["--diff", path] of String)
        code.should eq(0)
        err.should_not contain("would fix")
      end
    end
  end

  describe "--stdin mode" do
    it "previews fixes with --diff without writing" do
      code, _, err = run_cli(["--stdin", "--file=.npmignore", "--diff"] of String, "!!foo\n")
      code.should eq(1)
      err.should contain("would fix .npmignore:")
      err.should contain("line 1: \"!!foo\" → \"foo\"")
    end

    it "keeps the stdin preview out of --output" do
      report = File.tempfile("ignorelint-stdin-report")
      report_path = report.path
      report.close
      begin
        code, out, err = run_cli(["--stdin", "--file=.npmignore", "--diff", "--output", report_path] of String, "!!foo\n")
        code.should eq(1)
        out.should be_empty
        err.should contain("would fix .npmignore:")
        File.read(report_path).should_not contain("would fix")
      ensure
        File.delete(report_path) if File.exists?(report_path)
      end
    end

    it "summarises fixes on stderr with --fix" do
      code, out, err = run_cli(["--stdin", "--file=.gitignore", "--fix"] of String, "foo  \n")
      code.should eq(0)
      out.should eq("foo\n")
      err.should contain("Fixed 1 issue")
    end

    it "lints piped content under the given name" do
      code, out, err = run_cli(["--stdin", "--file=.gitignore"] of String, "!!foo\n")
      code.should eq(1)
      out.should contain(".gitignore:1")
      out.should contain("Double negation")
      if pf_cli_available?
        err.should be_empty
      else
        (err.empty? || err.includes?("pf-cli not found")).should be_true
      end
    end

    it "reports clean piped content as valid" do
      code, out, _ = run_cli(["--stdin", "--file=.gitignore"] of String, "# just a comment\n")
      code.should eq(0)
      out.should contain(".gitignore is valid")
    end

    it "prints fixed content to stdout with the report on stderr" do
      code, out, err = run_cli(["--stdin", "--file=.npmignore", "--fix"] of String, "!!foo\n")
      code.should eq(0)
      out.should eq("foo\n")
      err.should contain("fixed:")
    end

    it "leaves a gitignore !! untouched with --fix" do
      code, out, _ = run_cli(["--stdin", "--file=.gitignore", "--fix"] of String, "!!foo\n")
      code.should eq(1)
      out.should eq("!!foo\n")
    end

    it "passes clean content through stdout with --fix" do
      code, out, err = run_cli(["--stdin", "--file=.gitignore", "--fix"] of String, "# just a comment\n")
      code.should eq(0)
      out.should eq("# just a comment\n")
      err.should contain("is valid")
    end

    it "exits 2 with one error line on an unknown option or a stray value" do
      {["--bogus"], ["--fix=yes"]}.each do |args|
        code, out, err = run_cli(args)
        code.should eq(2)
        out.should be_empty
        err.lines.first.should start_with("error: ")
        err.should contain("usage: ignorelint")
      end
    end

    it "requires --file with --stdin" do
      code, _, err = run_cli(["--stdin"] of String, "!!foo\n")
      code.should eq(2)
      err.should contain("--file")
    end

    it "rejects PATH arguments with --stdin" do
      with_ignore_file("!!foo\n") do |path|
        code, _, err = run_cli(["--stdin", "--file=.gitignore", path] of String, "!!foo\n")
        code.should eq(2)
        err.should contain("PATH")
      end
    end

    it "treats a lone - PATH as --stdin" do
      dash = run_cli(["-", "--file=.gitignore"] of String, "!!foo\n")
      flag = run_cli(["--stdin", "--file=.gitignore"] of String, "!!foo\n")
      dash.should eq(flag)
    end

    it "requires --file with -" do
      code, _, err = run_cli(["-"] of String, "!!foo\n")
      code.should eq(2)
      err.should contain("--file")
    end

    it "rejects - mixed with PATH arguments" do
      with_ignore_file("!!foo\n") do |path|
        code, _, err = run_cli(["-", "--file=.gitignore", path] of String, "!!foo\n")
        code.should eq(2)
        err.should contain("PATH")
      end
    end
  end

  describe "--no-fail and --fail-on=none" do
    it "exits 0 with byte-identical stdout" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_NOFAIL", nil) do
          failing = run_cli([path] of String)
          passing = run_cli(["--no-fail", path] of String)
          failing[0].should eq(1)
          passing[0].should eq(0)
          passing[1].should eq(failing[1])
        end
      end
    end

    it "beats an explicit --fail-on" do
      with_ignore_file("!!foo\n") do |path|
        code, _, _ = run_cli(["--fail-on=info", "--no-fail", path] of String)
        code.should eq(0)
      end
    end

    it "honors IGNORELINT_NOFAIL" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_NOFAIL", "1") do
          code, _, _ = run_cli([path] of String)
          code.should eq(0)
        end
      end
    end

    it "accepts none as a threshold, from flag and env" do
      with_ignore_file("!!foo\n") do |path|
        run_cli(["--fail-on=none", path] of String)[0].should eq(0)
        with_env("IGNORELINT_FAIL_ON", "none") do
          run_cli([path] of String)[0].should eq(0)
        end
      end
    end

    it "accepts warning as a spelling of warn" do
      with_ignore_file("foo  \n") do |path|
        run_cli(["--fail-on=warning", path] of String)[0].should eq(run_cli(["--fail-on=warn", path] of String)[0])
      end
    end
  end

  describe "--file-path-in-report" do
    it "rewrites the path in json and checkstyle, never in human output" do
      args = ["--stdin", "--file=.gitignore", "--file-path-in-report=sub/dir/.gitignore"]
      run_cli(args + ["--format=json"], "!!foo\n")[1].should contain(%("file": "sub/dir/.gitignore"))
      run_cli(args + ["--format=checkstyle"], "!!foo\n")[1].should contain(%(name="sub/dir/.gitignore"))
      human = run_cli(args, "!!foo\n")[1]
      human.should contain(".gitignore:1")
      human.should_not contain("sub/dir")
    end

    it "honors IGNORELINT_FILE_PATH_IN_REPORT below the flag" do
      with_env("IGNORELINT_FILE_PATH_IN_REPORT", "env/.gitignore") do
        run_cli(["--stdin", "--file=.gitignore", "--format=json"] of String, "!!foo\n")[1].should contain("env/.gitignore")
        flagged = run_cli(["--stdin", "--file=.gitignore", "--format=json", "--file-path-in-report=flag/.gitignore"] of String, "!!foo\n")[1]
        flagged.should contain("flag/.gitignore")
        flagged.should_not contain("env/.gitignore")
      end
    end
  end

  describe "--plain and --quiet" do
    it "prints one undecorated record per issue with --plain" do
      with_color_env do
        with_ignore_file("!!foo\n") do |path|
          _, report, _ = run_cli(["--plain", "--ansi", path] of String)
          report.should_not contain("\e[")
          report.should_not contain("✔")
          report.should eq(report.lines.map { |line| "#{line}\n" }.join)
          report.should match(/\A#{Regex.escape(path)}:1 \[IG-\d{3}\] error: /)
        end
      end
    end

    it "prints nothing for a clean file with --quiet" do
      with_ignore_file("# clean\n") do |path|
        code, report, _ = run_cli(["--quiet", path] of String)
        code.should eq(0)
        report.should be_empty
      end
    end

    it "keeps issue lines and drops the pf-cli notice with --quiet" do
      with_policy_dir("!!foo\n") do
        without_any_cli do
          code, report, err = run_cli(["--quiet", ".gitignore"] of String)
          code.should eq(1)
          report.should contain(".gitignore:1")
          err.should be_empty
        end
      end
    end

    it "lets --quiet beat --verbose" do
      with_ignore_file("# clean\n") do |path|
        code, report, err = run_cli(["--verbose", "--quiet", path] of String)
        code.should eq(0)
        report.should be_empty
        err.should be_empty
      end
    end
  end

  describe "--disable-ignore-pragma" do
    fixture = "# ignorelint: disable-next-line IG-003\n!!foo\n# ignorelint: disable-next-line IG-003\n!!bar\n"

    it "is clean but for two IG-026 findings by default" do
      code, report, _ = run_cli(["--stdin", "--file=.gitignore", "--format=json"] of String, fixture)
      code.should eq(0)
      JSON.parse(report)["issues"].as_a.map(&.["code"].as_s).should eq(["IG-026", "IG-026"])
    end

    it "resurfaces the suppressed issues from flag, env and projectfile" do
      run_cli(["--stdin", "--file=.gitignore", "--disable-ignore-pragma"] of String, fixture)[0].should eq(1)
      with_env("IGNORELINT_DISABLE_IGNORE_PRAGMA", "1") do
        run_cli(["--stdin", "--file=.gitignore"] of String, fixture)[0].should eq(1)
      end
      with_policy_dir(fixture) do
        with_fake_cli(%q(echo '{"disable-ignore-pragma": true}')) do
          run_cli([".gitignore"] of String)[0].should eq(1)
        end
      end
    end

    it "is fully clean with --disabled-rules=IG-026" do
      code, report, _ = run_cli(["--stdin", "--file=.gitignore", "--format=json", "--disabled-rules=IG-026"] of String, fixture)
      code.should eq(0)
      JSON.parse(report)["issues"].as_a.should be_empty
    end
  end

  describe "--verbose stream contract" do
    it "keeps --format=json stdout parseable" do
      with_policy_dir("!!foo\n") do
        _, report, err = run_cli(["--format=json", "--verbose"] of String)
        JSON.parse(report)
        err.should contain(".gitignore found")
      end
    end
  end

  describe "--disabled-rules" do
    it "drops matching issues entirely" do
      with_ignore_file("!!foo\n") do |path|
        code, out, _ = run_cli(["--disabled-rules=IG-003", path] of String)
        code.should eq(0)
        out.should contain("is valid")
      end
    end

    it "takes comma-separated tags case-insensitively" do
      with_ignore_file("!!foo\nfoo  \nbar # note\n") do |path|
        code, out, _ = run_cli(["--disabled-rules=ig-001,IG-003", path] of String)
        code.should eq(0)
        out.should_not contain("Double negation")
        out.should_not contain("Trailing whitespace")
        out.should contain("Space before #")
      end
    end

    it "reads IGNORELINT_DISABLED_RULES" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_DISABLED_RULES", "IG-003") do
          code, out, _ = run_cli([path] of String)
          code.should eq(0)
          out.should contain("is valid")
        end
      end
    end

    it "prefers the explicit flag over the env" do
      with_ignore_file("!!foo\nfoo  \n") do |path|
        with_env("IGNORELINT_DISABLED_RULES", "IG-003") do
          code, out, _ = run_cli(["--disabled-rules=IG-001", path] of String)
          code.should eq(1)
          out.should contain("Double negation")
          out.should_not contain("Trailing whitespace")
        end
      end
    end

    it "ignores unknown codes safely" do
      with_ignore_file("!!foo\n") do |path|
        code, out, _ = run_cli(["--disabled-rules=BOGUS", path] of String)
        code.should eq(1)
        out.should contain("Double negation")
      end
    end

    it "keeps disabled issues out of --fix" do
      with_ignore_file("foo  \n") do |path|
        code, _, err = run_cli(["--fix", "--disabled-rules=IG-001", path] of String)
        code.should eq(0)
        File.read(path).should eq("foo  \n")
        err.should_not contain("Fixed")
      end
    end
  end

  describe "SHELL_VERBOSITY" do
    it "shows discovery only from 1 up" do
      dir = File.join("/tmp", "ignorelint-verbose-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
      Dir.mkdir_p(dir)
      begin
        File.write(File.join(dir, ".gitignore"), "# clean\n")
        old = Dir.current
        begin
          Dir.cd(dir)
          {"-1", "0"}.each do |value|
            with_env("SHELL_VERBOSITY", value) do
              code, out, err = run_cli([] of String)
              code.should eq(0)
              err.should_not contain(".gitignore found")
              out.should_not contain("found")
            end
          end
          {"no", ""}.each do |value|
            with_env("SHELL_VERBOSITY", value) do
              code, _, err = run_cli([] of String)
              code.should eq(0)
              err.should_not contain("SHELL_VERBOSITY")
              err.should_not contain(".gitignore found")
            end
          end
          with_env("SHELL_VERBOSITY", "1") do
            code, out, err = run_cli([] of String)
            code.should eq(0)
            err.should contain(".gitignore found")
            out.should_not contain("found")
          end
        ensure
          Dir.cd(old)
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "--recursive discovery" do
    it "finds nested files, skipping .git, node_modules and symlinks" do
      dir = File.join("/tmp", "ignorelint-recursive-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
      Dir.mkdir_p(File.join(dir, "sub", "nested"))
      Dir.mkdir_p(File.join(dir, ".git"))
      Dir.mkdir_p(File.join(dir, "node_modules"))
      begin
        File.write(File.join(dir, "sub", ".gitignore"), "foo  \n")
        File.write(File.join(dir, "sub", "nested", ".dockerignore"), "# clean\n")
        File.write(File.join(dir, ".git", ".gitignore"), "evil  \n")
        File.write(File.join(dir, "node_modules", ".gitignore"), "evil2  \n")
        File.symlink(dir, File.join(dir, "loop"))
        old = Dir.current
        begin
          Dir.cd(dir)
          code, out, _ = run_cli(["--recursive"] of String)
          code.should eq(0)
          out.should contain("sub/.gitignore")
          out.should contain("sub/nested/.dockerignore")
          out.should_not contain(".git/.gitignore")
          out.should_not contain("node_modules")
          out.should_not contain("loop")
        ensure
          Dir.cd(old)
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "stays in the top directory without the flag" do
      dir = File.join("/tmp", "ignorelint-nonrecursive-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
      Dir.mkdir_p(File.join(dir, "sub"))
      begin
        File.write(File.join(dir, "sub", ".gitignore"), "foo  \n")
        old = Dir.current
        begin
          Dir.cd(dir)
          code, out, _ = run_cli([] of String)
          code.should eq(0)
          out.should be_empty
        ensure
          Dir.cd(old)
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "honours IGNORELINT_RECURSIVE" do
      dir = File.join("/tmp", "ignorelint-recursive-env-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
      Dir.mkdir_p(File.join(dir, "sub"))
      begin
        File.write(File.join(dir, "sub", ".gitignore"), "foo  \n")
        old = Dir.current
        begin
          Dir.cd(dir)
          with_env("IGNORELINT_RECURSIVE", "1") do
            code, out, _ = run_cli([] of String)
            code.should eq(0)
            out.should contain("sub/.gitignore")
          end
        ensure
          Dir.cd(old)
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "projectfile policy via pf-cli (org.ignorelint)" do
    it "applies fail-on from the discovered projectfile" do
      with_fake_cli(%q(echo '{"fail-on": "info"}')) do
        with_policy_dir("foo  \n") do
          code, _, _ = run_cli([".gitignore"] of String)
          code.should eq(1)
        end
      end
    end

    it "falls back to defaults when the subtree is absent" do
      with_fake_cli(%q(echo 'null'; exit 1)) do
        with_policy_dir("foo  \n") do
          code, _, err = run_cli([".gitignore"] of String)
          code.should eq(0)
          err.should_not contain("warning")
          err.should_not contain("error")
        end
      end
    end

    it "prefers the explicit flag over the projectfile" do
      with_fake_cli(%q(echo '{"fail-on": "info"}')) do
        with_policy_dir("foo  \n") do
          code, _, _ = run_cli(["--fail-on=error", ".gitignore"] of String)
          code.should eq(0)
        end
      end
    end

    it "prefers the env over the projectfile" do
      with_fake_cli(%q(echo '{"fail-on": "error"}')) do
        with_policy_dir("foo  \n") do
          with_env("IGNORELINT_FAIL_ON", "info") do
            code, _, _ = run_cli([".gitignore"] of String)
            code.should eq(1)
          end
        end
      end
    end

    it "writes the report to the projectfile output path" do
      with_fake_cli(%q(echo '{"fail-on": "info", "output": "file-report.json"}')) do
        with_policy_dir("foo  \n") do
          code, out, _ = run_cli([".gitignore"] of String)
          code.should eq(1)
          out.should be_empty
          File.read("file-report.json").should contain("IG-")
        end
      end
    end

    it "prefers IGNORELINT_OUTPUT over the projectfile output" do
      with_fake_cli(%q(echo '{"fail-on": "info", "output": "file-report.json"}')) do
        with_policy_dir("foo  \n") do
          with_env("IGNORELINT_OUTPUT", "env-report.json") do
            code, _, _ = run_cli([".gitignore"] of String)
            code.should eq(1)
            File.exists?("env-report.json").should be_true
            File.exists?("file-report.json").should be_false
          end
        end
      end
    end

    it "prefers --output over IGNORELINT_OUTPUT and the projectfile output" do
      with_fake_cli(%q(echo '{"fail-on": "info", "output": "file-report.json"}')) do
        with_policy_dir("foo  \n") do
          with_env("IGNORELINT_OUTPUT", "env-report.json") do
            code, _, _ = run_cli(["--output=flag-report.json", ".gitignore"] of String)
            code.should eq(1)
            File.exists?("flag-report.json").should be_true
            File.exists?("env-report.json").should be_false
            File.exists?("file-report.json").should be_false
          end
        end
      end
    end

    it "applies disabled-rules from the projectfile" do
      with_fake_cli(%q(echo '{"disabled-rules": ["IG-003"]}')) do
        with_policy_dir("!!foo\n") do
          code, out, _ = run_cli([".gitignore"] of String)
          code.should eq(0)
          out.should contain("is valid")
        end
      end
    end

    it "reads an explicit --config outside the working directory" do
      with_fake_cli(%q(echo '{"fail-on": "info"}')) do
        with_config_file do |config|
          with_ignore_file("foo  \n") do |path|
            code, _, _ = run_cli(["--config=#{config}", path] of String)
            code.should eq(1)
          end
        end
      end
    end

    it "exits 2 for a missing --config file" do
      with_ignore_file("foo  \n") do |path|
        code, _, err = run_cli(["--config=/nonexistent/pf.yaml", path] of String)
        code.should eq(2)
        err.should contain("not found")
      end
    end

    it "exits 2 for an unreadable explicit document" do
      with_fake_cli(%q(echo 'Error: parse boom' >&2; exit 1)) do
        with_config_file do |config|
          with_ignore_file("foo  \n") do |path|
            code, _, err = run_cli(["--config=#{config}", path] of String)
            code.should eq(2)
            err.should contain("cannot read policy")
          end
        end
      end
    end

    it "warns and continues for an unreadable discovered document" do
      with_fake_cli(%q(echo 'Error: parse boom' >&2; exit 1)) do
        with_policy_dir("!!foo\n") do
          code, out, err = run_cli([".gitignore"] of String)
          code.should eq(1)
          err.should contain("policy unreadable")
          out.should contain("Double negation")
        end
      end
    end

    it "honours IGNORELINT_CONFIG" do
      with_fake_cli(%q(echo '{"fail-on": "info"}')) do
        with_config_file do |config|
          with_ignore_file("foo  \n") do |path|
            with_env("IGNORELINT_CONFIG", config) do
              code, _, _ = run_cli([path] of String)
              code.should eq(1)
            end
          end
        end
      end
    end

    it "honours IGNORELINT_FORMAT" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_FORMAT", "json") do
          code, out, _ = run_cli([path] of String)
          code.should eq(1)
          out.should contain("\"IG-003\"")
        end
      end
    end

    it "exits 2 for an invalid IGNORELINT_FORMAT" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_FORMAT", "bogus") do
          code, _, err = run_cli([path] of String)
          code.should eq(2)
          err.should contain("invalid IGNORELINT_FORMAT")
        end
      end
    end

    it "honours IGNORELINT_FIX" do
      with_ignore_file("foo  \n") do |path|
        with_env("IGNORELINT_FIX", "1") do
          code, _, _ = run_cli([path] of String)
          code.should eq(0)
          File.read(path).should eq("foo\n")
        end
      end
    end

    it "reads every falsy spelling of IGNORELINT_FIX as off" do
      ["0", "false", "no", "n", "off", ""].each do |value|
        with_ignore_file("foo  \n") do |path|
          with_env("IGNORELINT_FIX", value) do
            run_cli([path] of String)
            File.read(path).should eq("foo  \n"), "#{value.inspect} should not fix"
          end
        end
      end
    end

    it "informs and keeps going when pf-cli is missing" do
      without_any_cli do
        with_policy_dir("foo  \n") do
          code, _, err = run_cli(["--fail-on=error", ".gitignore"] of String)
          code.should eq(0)
          err.should contain("pf-cli not found")
        end
      end
    end

    it "warns on unknown policy keys but still lints" do
      with_fake_cli(%q(echo '{"future-key": true}')) do
        with_policy_dir("!!foo\n") do
          code, out, err = run_cli([".gitignore"] of String)
          code.should eq(1)
          err.should contain("unknown ignorelint policy key")
          out.should contain("Double negation")
        end
      end
    end
  end

  describe "--error/--warning/--info severity overrides" do
    it "promotes IG-020 to error so the default fail-on exits 1" do
      with_ignore_file("nonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        code, out, _ = run_cli(["--error=IG-020", path] of String)
        code.should eq(1)
        out.should contain("error:")
        out.should contain("[IG-020]")
      end
    end

    it "demotes IG-003 to info: still reported but exits 0" do
      with_ignore_file("!!foo\n") do |path|
        code, out, _ = run_cli(["--info=IG-003", path] of String)
        code.should eq(0)
        out.should contain("info:")
        out.should contain("Double negation")
      end
    end

    it "applies error, then warning, then info, whatever the flag order" do
      with_ignore_file("nonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        code, out, _ = run_cli(["--error=IG-020", "--warning=IG-020", path] of String)
        code.should eq(0)
        out.should contain("warn:")
        code, out, _ = run_cli(["--warning=IG-020", "--error=IG-020", path] of String)
        code.should eq(0)
        out.should contain("warn:")
      end
    end

    it "takes comma/space separated tags case-insensitively and repeatably" do
      with_ignore_file("!!foo\nnonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        code, out, _ = run_cli(["--error=ig-020 ig-003", path] of String)
        code.should eq(1)
        out.should contain("[IG-020]")
        out.should contain("[IG-003]")
        code, _, _ = run_cli(["--error=IG-020", "--error=IG-003", path] of String)
        code.should eq(1)
      end
    end

    it "warns on unknown codes without exiting 2" do
      with_ignore_file("!!foo\n") do |path|
        code, out, err = run_cli(["--error=BOGUS", path] of String)
        code.should eq(1)
        err.should contain("unknown severity override code: BOGUS")
        out.should contain("Double negation")
      end
    end

    it "reads IGNORELINT_OVERRIDE_ERROR" do
      with_ignore_file("nonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        with_env("IGNORELINT_OVERRIDE_ERROR", "IG-020") do
          code, out, _ = run_cli([path] of String)
          code.should eq(1)
          out.should contain("error:")
        end
      end
    end

    it "reads IGNORELINT_OVERRIDE_WARNING and IGNORELINT_OVERRIDE_INFO" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_OVERRIDE_WARNING", "IG-003") do
          code, out, _ = run_cli([path] of String)
          code.should eq(0)
          out.should contain("warn:")
        end
        with_env("IGNORELINT_OVERRIDE_INFO", "ig-003") do
          code, out, _ = run_cli([path] of String)
          code.should eq(0)
          out.should contain("info:")
        end
      end
    end

    it "prefers the flag over the environment per code" do
      with_ignore_file("nonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        with_env("IGNORELINT_OVERRIDE_ERROR", "IG-020") do
          code, out, _ = run_cli(["--info=IG-020", path] of String)
          code.should eq(0)
          out.should contain("info:")
        end
      end
    end

    it "warns on unknown env codes without exiting 2" do
      with_ignore_file("!!foo\n") do |path|
        with_env("IGNORELINT_OVERRIDE_ERROR", "BOGUS") do
          code, out, err = run_cli([path] of String)
          code.should eq(1)
          err.should contain("unknown severity override code: BOGUS")
          out.should contain("Double negation")
        end
      end
    end

    it "applies the projectfile override map" do
      with_fake_cli(%q(echo '{"override": {"error": ["IG-020"]}}')) do
        with_policy_dir("nonexistent-dir-xyz/\n", ["nonexistent-dir-xya"]) do
          code, out, _ = run_cli([".gitignore"] of String)
          code.should eq(1)
          out.should contain("error:")
        end
      end
    end

    it "prefers the env over the projectfile per code" do
      with_fake_cli(%q(echo '{"override": {"error": ["IG-020"]}}')) do
        with_policy_dir("nonexistent-dir-xyz/\n", ["nonexistent-dir-xya"]) do
          with_env("IGNORELINT_OVERRIDE_INFO", "IG-020") do
            code, out, _ = run_cli([".gitignore"] of String)
            code.should eq(0)
            out.should contain("info:")
          end
        end
      end
    end

    it "prefers the flag over the projectfile" do
      with_fake_cli(%q(echo '{"override": {"error": ["IG-020"]}}')) do
        with_policy_dir("nonexistent-dir-xyz/\n", ["nonexistent-dir-xya"]) do
          code, out, _ = run_cli(["--info=IG-020", ".gitignore"] of String)
          code.should eq(0)
          out.should contain("info:")
        end
      end
    end

    it "renders the overridden severity in every output format" do
      with_ignore_file("nonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        _, out, _ = run_cli(["--error=IG-020", "--format=json", path] of String)
        out.should contain("\"severity\": \"error\"")
        _, out, _ = run_cli(["--error=IG-020", "--format=checkstyle", path] of String)
        out.should contain("severity=\"error\"")
        _, out, _ = run_cli(["--error=IG-020", "--format=sarif", path] of String)
        out.should contain("\"level\": \"error\"")
      end
      with_ignore_file("!!foo\n") do |path|
        _, out, _ = run_cli(["--info=IG-003", "--format=json", path] of String)
        out.should contain("\"severity\": \"info\"")
        _, out, _ = run_cli(["--info=IG-003", "--format=checkstyle", path] of String)
        out.should contain("severity=\"info\"")
        _, out, _ = run_cli(["--info=IG-003", "--format=sarif", path] of String)
        out.should contain("\"level\": \"note\"")
      end
    end

    it "renders the overridden severity in human output" do
      with_ignore_file("nonexistent-dir-xyz/\n", siblings: ["nonexistent-dir-xya"]) do |path|
        _, out, _ = run_cli(["--error=IG-020", path] of String)
        out.should contain("error:")
        out.should contain("[IG-020]")
      end
    end
  end

  describe "--ansi and --no-ansi" do
    it "colors piped output with --ansi" do
      with_color_env do
        with_ignore_file("!!foo\n") do |path|
          run_cli(["--ansi", path] of String)[1].should contain("\e[")
        end
      end
    end

    it "lets --no-ansi beat FORCE_COLOR" do
      with_color_env("FORCE_COLOR", "1") do
        with_ignore_file("!!foo\n") do |path|
          run_cli(["--no-ansi", path] of String)[1].should_not contain("\e[")
        end
      end
    end

    it "honours FORCE_COLOR on a pipe and NO_COLOR over it" do
      with_ignore_file("!!foo\n") do |path|
        with_color_env("FORCE_COLOR", "1") do
          run_cli([path] of String)[1].should contain("\e[")
          with_env("NO_COLOR", "1") { run_cli([path] of String)[1].should_not contain("\e[") }
        end
      end
    end

    it "leaves the report plain on a pipe when no flag or variable asks for colour" do
      with_color_env do
        with_ignore_file("!!foo\n") do |path|
          report = run_cli([path] of String)[1]
          report.should_not contain("\e[")
          report.should contain("error:")
        end
      end
    end
  end

  describe "--version" do
    it "stays plain when stdout is a pipe" do
      with_color_env do
        _, out, _ = run_cli(["--version"] of String)
        out.should_not contain("\e[")
        out.should contain("ignorelint ")
      end
    end

    it "colors with --ansi even on a pipe" do
      with_color_env do
        run_cli(["--version", "--ansi"] of String)[1].should contain("\e[")
      end
    end
  end

  describe "--output" do
    it "writes the report to a new private file, keeps stdout empty and the exit code" do
      with_ignore_file("foo  \n") do |path|
        report = File.join(File.dirname(path), "report.json")
        with_env("IGNORELINT_OUTPUT", nil) do
          code, out, _ = run_cli(["--fail-on=info", "--format=json", "--output", report, path] of String)
          code.should eq(1)
          out.should be_empty
          File.read(report).should start_with("{\n")
          (File.info(report).permissions.value & 0o077).should eq(0)
        end
      end
    end

    it "writes to stdout for -" do
      with_ignore_file("foo  \n") do |path|
        code, out, _ = run_cli(["--format=json", "--output", "-", path] of String)
        code.should eq(0)
        out.should start_with("{\n")
        File.exists?(File.join(Dir.current, "-")).should be_false
        run_cli(["--format=json", "--", "--output", "-"] of String)[0].should eq(2)
      end
    end

    it "replaces an existing file, keeping its mode" do
      with_ignore_file("foo  \n") do |path|
        report = File.join(File.dirname(path), "report.json")
        File.write(report, "stale", perm: 0o644)
        File.chmod(report, 0o644)
        run_cli(["--format=json", "--output", report, path] of String)[0].should eq(0)
        File.read(report).should start_with("{\n")
        (File.info(report).permissions.value & 0o777).should eq(0o644)
      end
    end

    it "exits 7 naming mkdir when the directory is missing" do
      with_ignore_file("foo  \n") do |path|
        missing = File.join(File.dirname(path), "absent")
        code, _, err = run_cli(["--quiet", "--output", File.join(missing, "report.txt"), path] of String)
        code.should eq(7)
        err.should eq("error: Can’t write report.txt into #{missing}: it does not exist. Run mkdir -p #{missing}, or pick another path.\n")
      end
    end

    it "exits 7 naming the kernel file system" do
      with_ignore_file("foo  \n") do |path|
        code, _, err = run_cli(["--quiet", "--output", "/proc/report.txt", path] of String)
        code.should eq(7)
        err.should contain("it is on proc, a kernel file system")
      end
    end

    it "takes IGNORELINT_OUTPUT, which the flag beats" do
      with_ignore_file("foo  \n") do |path|
        dir = File.dirname(path)
        by_env, by_flag = File.join(dir, "env.json"), File.join(dir, "flag.json")
        with_env("IGNORELINT_OUTPUT", by_env) do
          run_cli(["--format=json", path] of String)[1].should be_empty
          File.exists?(by_env).should be_true
          File.delete(by_env)
          run_cli(["--format=json", "--output", by_flag, path] of String)
          File.exists?(by_flag).should be_true
          File.exists?(by_env).should be_false
        end
      end
    end

    it "writes the stdin report to the file and the fixed text to stdout" do
      with_ignore_file("") do |path|
        report = File.join(File.dirname(path), "report.json")
        code, out, _ = run_cli(["--fix", "--format=json", "--output", report, "--file=.gitignore", "-"] of String, "foo  \n")
        code.should eq(0)
        out.should eq("foo\n")
        File.read(report).should start_with("{\n")
      end
    end
  end
end
