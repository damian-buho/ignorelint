# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

require "spec"
require "file_utils"
require "../src/linter"

private def with_repo(files : Array(String), & : String -> T) : T forall T
  dir = File.join("/tmp", "ignorelint-fs-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    files.each { |name| File.write(File.join(dir, name), "x\n") }
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

private def git_in(dir : String, *args : String) : Nil
  env = {"PATH" => ENV["PATH"], "HOME" => dir, "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@t",
         "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@t"}
  Process.run("git", ["-C", dir] + args.to_a, clear_env: true, env: env)
end

# A repo whose history added then deleted `deleted`, leaving `live` on disk.
private def with_history(live : Array(String), deleted : Array(String), & : String -> T) : T forall T
  with_repo(live) do |dir|
    deleted.each do |name|
      Dir.mkdir_p(File.dirname(File.join(dir, name)))
      File.write(File.join(dir, name), "x\n")
    end
    git_in(dir, "init", "--quiet")
    git_in(dir, "add", "--all")
    git_in(dir, "commit", "--quiet", "--message", "seed")
    deleted.each { |name| FileUtils.rm_rf(File.join(dir, name.split('/').first)) }
    git_in(dir, "add", "--all")
    git_in(dir, "commit", "--quiet", "--message", "prune")
    yield dir
  end
end

describe Ignorelint::Linter do
  # -- Universal rules ----------------------------------------------------

  describe "universal: trailing whitespace" do
    it "reports trailing spaces" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo  \n")
      result.issues.any?(&.message.includes?("Trailing whitespace")).should be_true
    end
  end

  describe "universal: NUL byte" do
    it "does not raise when a pattern carries a NUL" do
      ["foo\0bar\n", "*\0\n"].each do |content|
        Ignorelint::Linter.lint(".gitignore", content).path.should eq(".gitignore")
      end
    end
  end

  describe "universal: duplicates" do
    it "reports duplicate patterns" do
      result = Ignorelint::Linter.lint("test.gitignore", "*.log\n*.log\n")
      result.issues.any?(&.message.includes?("Duplicate")).should be_true
    end
  end

  describe "universal: double negation" do
    it "reports !! in gitignore as a literal re-include" do
      result = Ignorelint::Linter.lint("test.gitignore", "!!foo\n")
      result.issues.any?(&.message.includes?("re-includes a file literally named \"!foo\"")).should be_true
    end

    it "reports !! in npmignore as cancelling out" do
      result = Ignorelint::Linter.lint(".npmignore", "!!foo\n")
      result.issues.any?(&.message.includes?("cancels out")).should be_true
    end
  end

  describe "universal: empty pattern" do
    it "reports lone /" do
      result = Ignorelint::Linter.lint("test.gitignore", "/\n")
      result.issues.any?(&.message.includes?("Empty pattern")).should be_true
    end

    it "reports bare !" do
      result = Ignorelint::Linter.lint("test.gitignore", "!\n")
      result.issues.any?(&.message.includes?("Empty pattern")).should be_true
    end
  end

  describe "universal: malformed brackets" do
    it "reports unclosed [" do
      result = Ignorelint::Linter.lint("test.gitignore", "[abc\n")
      result.issues.any?(&.message.includes?("Malformed bracket")).should be_true
    end

    it "reports empty []" do
      result = Ignorelint::Linter.lint("test.gitignore", "[]\n")
      result.issues.any?(&.message.includes?("Malformed bracket")).should be_true
    end
  end

  describe "universal: literal #" do
    it "accepts # mid-pattern, escaped or not" do
      result = Ignorelint::Linter.lint("test.gitignore", "\\#*#\n.~lock.*#\nlock.odg#\nfile\\#name\n")
      result.issues.reject(&.severity.info?).should be_empty
    end

    it "skips a leading UTF-8 BOM" do
      result = Ignorelint::Linter.lint("test.gitignore", "\uFEFF*.log\n*.log\n")
      result.issues.reject(&.severity.info?).map(&.code).should eq([Ignorelint::Code::DuplicateRule])
    end
  end

  describe "universal: comments and blank lines" do
    it "ignores comments" do
      result = Ignorelint::Linter.lint("test.gitignore", "# this is fine\n")
      result.issues.should be_empty
    end

    it "ignores blank lines" do
      result = Ignorelint::Linter.lint("test.gitignore", "\n\n  \n")
      result.issues.should be_empty
    end
  end

  describe "universal: consecutive asterisks" do
    it "reports ***" do
      result = Ignorelint::Linter.lint("test.gitignore", "***\n")
      result.issues.any?(&.message.includes?("Consecutive")).should be_true
    end
  end

  describe "universal: double slash" do
    it "reports //" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo//bar\n")
      result.issues.any?(&.message.includes?("Double slash")).should be_true
    end

    it "allows single /" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo/bar\n")
      result.issues.any?(&.message.includes?("Double slash")).should be_false
    end
  end

  describe "universal: space in pattern" do
    it "reports a space before # as an attempted inline comment" do
      result = Ignorelint::Linter.lint(".gitignore", "!*.svg # keep vector files\n")
      result.issues.count(&.code.space_in_pattern?).should eq(1)
    end

    it "allows a literal space in a name" do
      result = Ignorelint::Linter.lint(".gitignore", "Network Trash Folder\n*- [Bb]ackup.rdl\n")
      result.issues.none?(&.code.space_in_pattern?).should be_true
    end

    it "skips dockerignore" do
      result = Ignorelint::Linter.lint(".dockerignore", "foo # note\n")
      result.issues.none?(&.code.space_in_pattern?).should be_true
    end
  end

  describe "universal: leading whitespace" do
    it "reports leading spaces" do
      result = Ignorelint::Linter.lint("test.gitignore", " foo\n")
      result.issues.any?(&.message.includes?("Leading whitespace")).should be_true
    end

    it "reports leading tabs" do
      result = Ignorelint::Linter.lint("test.gitignore", "\tfoo\n")
      result.issues.any?(&.message.includes?("Leading whitespace")).should be_true
    end

    it "allows patterns without leading whitespace" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo\n")
      result.issues.any?(&.message.includes?("Leading whitespace")).should be_false
    end
  end

  describe "universal: unsorted rules" do
    it "reports unsorted rules" do
      result = Ignorelint::Linter.lint("test.gitignore", "zoo\nbar\nfoo\n")
      result.issues.any?(&.message.includes?("Unsorted")).should be_true
    end

    it "does not report sorted rules" do
      result = Ignorelint::Linter.lint("test.gitignore", "bar\nfoo\nzoo\n")
      result.issues.any?(&.message.includes?("Unsorted")).should be_false
    end

    it "ignores comments and blanks for sorting" do
      content = <<-GITIGNORE
        # header
        bar

        foo
        GITIGNORE
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.any?(&.message.includes?("Unsorted")).should be_false
    end

    it "skips the sort check when a negation is present" do
      result = Ignorelint::Linter.lint("test.gitignore", "zoo\n!keep.log\nbar\n")
      result.issues.select(&.code.unsorted_rule?).should be_empty
    end
  end

  describe "filesystem: dead-rule detection" do
    it "matches hidden files with a glob, as git does" do
      with_history([] of String, [".foo.log"]) do |dir|
        File.write(File.join(dir, ".gitignore"), "*.log\n")
        File.write(File.join(dir, ".foo.log"), "x\n")
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "*.log\n")
        result.issues.none?(&.code.dead_glob_rule?).should be_true
      end
    end

    it "flags a missing literal path deleted from history but not an existing one" do
      with_history(["exists.txt"], ["missing.txt"]) do |dir|
        content = "*.nomatch-xyz\n*.txt\nexists.txt\nmissing.txt\n"
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), content)
        found = result.issues.select(&.code.path_not_found?)
        found.any?(&.message.includes?("missing.txt")).should be_true
        found.first.message.should contain("deleted from git history")
        found.any?(&.message.includes?("exists.txt")).should be_false
      end
    end

    it "flags a glob whose files were deleted from history but not a glob matching files" do
      with_history(["exists.txt"], ["old.nomatch-xyz"]) do |dir|
        content = "*.nomatch-xyz\n*.txt\nexists.txt\nmissing.txt\n"
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), content)
        found = result.issues.select(&.code.dead_glob_rule?)
        found.any?(&.message.includes?("*.nomatch-xyz")).should be_true
        found.any?(&.message.includes?("*.txt")).should be_false
      end
    end

    it "anchors a glob with a slash in the middle to the ignore file's directory" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "nested", "src"))
        File.write(File.join(dir, "nested", "src", "a.txt"), "x\n")
        {".gitignore", ".helmignore"}.each do |name|
          found = Ignorelint::Linter.lint(File.join(dir, name), "src/*.txt\n*.txt\n").issues.select(&.code.dead_glob_rule?)
          found.map(&.line).should eq([1])
        end
      end
    end

    it "finds an unanchored literal at any depth, but not in a dockerignore" do
      with_history([] of String, ["data/old.txt", "data.txt/old.txt"]) do |dir|
        Dir.mkdir_p(File.join(dir, "nested", "data"))
        gitignore = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "data\n/data\ndata.txt/\n").issues
        gitignore.select(&.code.path_not_found?).map(&.line).should eq([2, 3])
        dockerignore = Ignorelint::Linter.lint(File.join(dir, ".dockerignore"), "data\n").issues
        dockerignore.count(&.code.path_not_found?).should eq(1)
      end
    end

    it "anchors every dockerignore glob to the context root" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "nested"))
        File.write(File.join(dir, "nested", "a.txt"), "x\n")
        found = Ignorelint::Linter.lint(File.join(dir, ".dockerignore"), "*.txt\n**/*.txt\n").issues.select(&.code.dead_glob_rule?)
        found.map(&.line).should eq([1])
        found.first.message.should contain("\"**/*.txt\" would match at any depth")
      end
    end

    it "keeps a rule whose path is a dangling symlink" do
      with_history(["exists.txt"], ["missing.txt"]) do |dir|
        File.symlink("nowhere-target", File.join(dir, "dangling"))
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "dangling\nmissing.txt\n")
        found = result.issues.select(&.code.path_not_found?)
        found.any?(&.message.includes?("dangling")).should be_false
        found.any?(&.message.includes?("missing.txt")).should be_true
      end
    end
  end

  describe "filesystem: case mismatch" do
    it "warns IG-025 when only the case differs" do
      with_repo(["README.md"]) do |dir|
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "Readme.md\n")
        found = result.issues.select(&.code.case_mismatch?)
        found.size.should eq(1)
        found.first.severity.info?.should be_true
        found.first.code.tag.should eq("IG-025")
        found.first.message.should contain("Readme.md")
        found.first.message.should contain("README.md")
        result.issues.select(&.code.path_not_found?).should be_empty
      end
    end

    it "stays silent on exact matches" do
      with_repo(["README.md"]) do |dir|
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "README.md\n")
        result.issues.select(&.code.case_mismatch?).should be_empty
      end
    end

    it "stays silent when nothing hints at the missing path" do
      with_repo(["other.txt"]) do |dir|
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "missing.txt\n*.suo\nnode_modules/\n")
        result.issues.select(&.code.case_mismatch?).should be_empty
        result.issues.select(&.code.path_not_found?).should be_empty
        result.issues.select(&.code.dead_glob_rule?).should be_empty
      end
    end

    it "corrects every mismatched segment of nested paths" do
      dir = File.join("/tmp", "ignorelint-case-spec-#{Process.pid}-#{Random.rand(1_000_000)}")
      Dir.mkdir_p(File.join(dir, "src"))
      begin
        File.write(File.join(dir, "src", "app.js"), "x\n")
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "SRC/App.JS\n")
        found = result.issues.select(&.code.case_mismatch?)
        found.size.should eq(1)
        found.first.message.should contain("src/app.js")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "uses Directory wording for directory-only patterns" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "build"))
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "Build/\n")
        found = result.issues.select(&.code.case_mismatch?)
        found.size.should eq(1)
        found.first.message.should contain("Directory")
        found.first.message.should contain("build")
      end
    end

    it "stays silent when a directory-only pattern differs in case from a file" do
      with_repo(["BUILD"]) do |dir|
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "build/\n")
        result.issues.select(&.code.case_mismatch?).should be_empty
        result.issues.select(&.code.path_not_found?).should be_empty
      end
    end
  end

  describe "filesystem: clue-only dead rules" do
    it "suggests a closely spelled sibling and honours the length thresholds" do
      # {pattern, sibling, suggested}; 4 chars is too short, 9 allows one edit, 10 allows two
      cases = [
        {"dist", "disk", false}, {"dists", "dist", true}, {"abcdefghi", "abcdefgxx", false},
        {"abcdefghi", "abcdefghx", true}, {"abcdefghij", "abcdefghxx", true}, {"abcdefghij", "abcdefgxxx", false},
      ]
      cases.each do |pattern, sibling, suggested|
        with_repo([sibling]) do |dir|
          found = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "#{pattern}\n").issues.select(&.code.path_not_found?)
          found.size.should eq(suggested ? 1 : 0)
          found.first.message.should contain("did you mean \"#{sibling}\"?") if suggested
        end
      end
    end

    it "swaps only the first missing segment of a nested path" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "guide"))
        File.write(File.join(dir, "guide", "index.md"), "x\n")
        found = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "guides/index.md\n").issues.select(&.code.path_not_found?)
        found.first.message.should contain("did you mean \"guide/index.md\"?")
      end
    end

    it "skips a sibling the file already names itself" do
      with_repo(["builds"]) do |dir|
        found = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "build\nbuilds\n").issues.select(&.code.path_not_found?)
        found.should be_empty
      end
    end

    it "treats a path the history never held as healthy, as on a fresh clone" do
      with_history([] of String, ["old.txt"]) do |dir|
        found = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "old.txt\nnode_modules/\n.env\n").issues.select(&.code.path_not_found?)
        found.map(&.message).should eq(["Path \"old.txt\" does not exist; it was deleted from git history"])
      end
    end
  end

  describe "suppressions: disable-next-line" do
    it "suppresses the listed code on the next pattern" do
      content = "# ignorelint: disable-next-line IG-001\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).should be_empty
    end

    it "suppresses multiple codes" do
      content = "# ignorelint: disable-next-line IG-001, IG-020\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).should be_empty
      result.issues.select(&.code.path_not_found?).should be_empty
    end

    it "leaves other codes on the same line alone" do
      content = "# ignorelint: disable-next-line IG-020\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.count(&.code.trailing_whitespace?).should eq(1)
    end

    it "does not leak to later lines" do
      content = "# ignorelint: disable-next-line IG-001\nfoo  \nbar  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      trailing = result.issues.select(&.code.trailing_whitespace?)
      trailing.map(&.line).should eq([3])
    end

    it "skips blanks and comments between directive and pattern" do
      content = "# ignorelint: disable-next-line IG-001\n\n# note\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).should be_empty
    end

    it "fails safe on unknown codes" do
      content = "# ignorelint: disable-next-line IG-999\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.count(&.code.trailing_whitespace?).should eq(1)
    end

    it "ignores a trailing directive with no pattern after it" do
      content = "foo  \n# ignorelint: disable-next-line IG-001\n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.count(&.code.trailing_whitespace?).should eq(1)
    end
  end

  describe "suppressions: global disable" do
    it "suppresses listed codes on every pattern and keeps unlisted ones" do
      content = "# ignorelint: global disable=IG-001, IG-020\nfoo  \nbar  \n!!baz\n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).should be_empty
      result.issues.select(&.code.path_not_found?).should be_empty
      result.issues.count(&.code.double_negation?).should eq(1)
    end

    it "applies from below the patterns too" do
      content = "foo  \nbar  \n# ignorelint: global disable=IG-001\n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).should be_empty
    end

    it "accepts a space instead of = and any case" do
      content = "# IGNORELINT: Global Disable ig-001\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).should be_empty
    end

    it "combines with disable-next-line and fails safe on unknown codes" do
      content = "# ignorelint: global disable=IG-999\n# ignorelint: disable-next-line IG-001\nfoo  \nbar  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      result.issues.select(&.code.trailing_whitespace?).map(&.line).should eq([4])
    end

    it "keeps suppressed issues away from autofix" do
      content = "# ignorelint: global disable=IG-001\nfoo  \n"
      result = Ignorelint::Linter.lint("test.gitignore", content)
      fixes, _ = result.collect_fixes(content.lines(chomp: false))
      fixes.select { |fix| fix.line_number == 2 }.should be_empty
    end
  end

  describe "suppressions: IG-026 audit and --disable-ignore-pragma" do
    content = "# ignorelint: global disable=IG-003\n# ignorelint: disable-next-line IG-001\nfoo  \n!!bar\n"

    it "reports each directive as info while its suppressions hold" do
      result = Ignorelint::Linter.lint("test.gitignore", content)
      audit = result.issues.select(&.code.suppression_directive?)
      audit.map(&.line).should eq([1, 2])
      audit.all?(&.severity.info?).should be_true
      result.issues.select(&.code.trailing_whitespace?).should be_empty
      result.issues.select(&.code.double_negation?).should be_empty
    end

    it "resurfaces suppressed issues and keeps the audit when pragmas are off" do
      result = Ignorelint::Linter.lint("test.gitignore", content, honor_pragmas: false)
      result.issues.count(&.code.suppression_directive?).should eq(2)
      result.issues.count(&.code.trailing_whitespace?).should eq(1)
      result.issues.count(&.code.double_negation?).should eq(1)
    end

    it "cannot be silenced by a directive naming IG-026" do
      result = Ignorelint::Linter.lint("test.gitignore", "# ignorelint: global disable=IG-026\nfoo\n")
      result.issues.count(&.code.suppression_directive?).should eq(1)
    end

    it "is not autofixable, so --fix never deletes a directive" do
      Ignorelint::Fixer.fixable?(Ignorelint::Code::SuppressionDirective).should be_false
    end
  end

  # -- .gitignore-specific rules ------------------------------------------

  describe "gitignore: consecutive stars" do
    it "warns, since git collapses a run of stars" do
      result = Ignorelint::Linter.lint(".gitignore", "****/node_modules\n")
      result.issues.select(&.code.consecutive_star?).map(&.severity).should eq [Ignorelint::Severity::Warn]
    end

    it "stays an error in .eslintignore, where node-ignore reads ****/ as */" do
      result = Ignorelint::Linter.lint(".eslintignore", "****/node_modules\n")
      result.issues.select(&.code.consecutive_star?).map(&.severity).should eq [Ignorelint::Severity::Error]
    end
  end

  describe "gitignore: invalid **" do
    it "reports a**b" do
      result = Ignorelint::Linter.lint(".gitignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
      result.issues.select(&.code.invalid_doublestar?).all?(&.severity.warn?).should be_true
    end

    it "allows foo/**/bar" do
      result = Ignorelint::Linter.lint(".gitignore", "foo/**/bar\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_false
    end
  end

  describe "gitignore: rooted shallow" do
    it "reports /build when an unignored build exists below the root, naming it" do
      with_history([] of String, [] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "packages", "a", "build"))
        File.write(File.join(dir, "packages", "a", "build", "x.js"), "x\n")
        found = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "/build\n").issues.select(&.code.rooted_shallow?)
        found.size.should eq(1)
        found.first.message.should contain("\"packages/a/build\" is not ignored")
      end
    end

    it "stays silent for /build when nothing of that name sits below the root" do
      with_history([] of String, [] of String) do |dir|
        File.write(File.join(dir, "build"), "x\n")
        Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "/build\n/dist\n").issues.select(&.code.rooted_shallow?).should be_empty
      end
    end

    it "stays silent when the nested entry is already ignored on disk" do
      with_history([] of String, [] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "packages", "a", "build"))
        File.write(File.join(dir, "packages", "a", "build", "x.js"), "x\n")
        File.write(File.join(dir, ".gitignore"), "packages/a/build/\n")
        Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "/build\n").issues.select(&.code.rooted_shallow?).should be_empty
      end
    end

    it "matches a directory-only pattern against directories and a glob against basenames" do
      with_history([] of String, [] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "a", "build"))
        File.write(File.join(dir, "a", "build", "x.js"), "x\n")
        File.write(File.join(dir, "a", "cache.tmp"), "x\n")
        found = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "/build/\n/*.tmp\n").issues.select(&.code.rooted_shallow?)
        found.map(&.line).should eq([1, 2])
      end
    end

    it "stays silent outside a git work tree" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "a", "build"))
        Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "/build\n").issues.select(&.code.rooted_shallow?).should be_empty
      end
    end

    it "allows /src/build/ (has subdirs)" do
      result = Ignorelint::Linter.lint(".gitignore", "/src/build/\n")
      result.issues.any?(&.message.includes?("Rooted pattern")).should be_false
    end
  end

  describe "gitignore: redundant ignore/negation pair" do
    it "reports immediate cancel pair" do
      result = Ignorelint::Linter.lint(".gitignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports reversed pair (dead negation first)" do
      result = Ignorelint::Linter.lint(".gitignore", "!foo\nfoo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "does not flag separated ignore/negation" do
      result = Ignorelint::Linter.lint(".gitignore", "*.log\n!important.log\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_false
    end
  end

  describe "gitignore: shadowed rule" do
    it "reports a rule under an ignored directory, in either order" do
      [
        ".cursor/worktrees/\n.cursor/worktrees/**/.cursor/rules/\n",
        ".cursor/worktrees/**/.cursor/rules/\n.cursor/worktrees/\n",
      ].each do |content|
        {".gitignore", ".cursorignore"}.each do |name|
          issues = Ignorelint::Linter.lint(name, content).issues.select(&.code.shadowed_rule?)
          issues.size.should eq(1)
          issues.first.message.should contain("\".cursor/worktrees/\"")
        end
      end
    end

    it "reports a nested directory and an anchored prefix" do
      Ignorelint::Linter.lint(".gitignore", "a/\na/b/\n").issues.any?(&.code.shadowed_rule?).should be_true
      Ignorelint::Linter.lint(".gitignore", "/a/\na/**/c\n").issues.any?(&.code.shadowed_rule?).should be_true
    end

    it "stays silent without an exact prefix, for a glob directory or with a negation" do
      [
        "a/\nb/a/x\n",
        "*.log\nx.log\n",
        "a/\n!a/\n",
        "a/\na/\n",
        "a\\*/\na*/b\n",
        "build\nbuild/x\n",
        "a/../b/\na/../b/c\n",
      ].each do |content|
        Ignorelint::Linter.lint(".gitignore", content).issues.none?(&.code.shadowed_rule?).should be_true
      end
    end

    it "reports through comments and blanks, and once per chained rule" do
      Ignorelint::Linter.lint(".gitignore", "a/\n\n# note\na/b/\n")
        .issues.count(&.code.shadowed_rule?).should eq(1)
      Ignorelint::Linter.lint(".gitignore", "a/\na/b/\na/b/c/\n")
        .issues.count(&.code.shadowed_rule?).should eq(2)
    end

    it "skips dockerignore, whose driver differs" do
      Ignorelint::Linter.lint(".dockerignore", "a/\na/b/\n").issues.none?(&.code.shadowed_rule?).should be_true
    end

    it "is deleted by --fix" do
      content = "a/\na/b/\n"
      result = Ignorelint::Linter.lint(".gitignore", content)
      fixes, sort_fix = result.collect_fixes(content.lines(chomp: false))
      Ignorelint::Fixer.apply_fixes(content.lines(chomp: false), fixes, sort_fix).should eq("a/\n")
    end
  end

  # -- Clean file (no issues) ---------------------------------------------

  describe "clean files" do
    it "passes a valid .gitignore" do
      content = <<-GITIGNORE
        *.log
        *.o
        .DS_Store
        Thumbs.db
        build/
        dist/
        node_modules/
        vendor/
        GITIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.gitignore", content)
      result.issues.should be_empty
    end
  end

  # -- .dockerignore-specific rules ------------------------------------------

  describe "dockerignore: invalid **" do
    it "reports a**b" do
      result = Ignorelint::Linter.lint(".dockerignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
      result.issues.select(&.code.invalid_doublestar?).all?(&.severity.error?).should be_true
    end

    it "reports consecutive stars and malformed brackets once" do
      result = Ignorelint::Linter.lint(".dockerignore", "a***\nb[c\n")
      result.issues.count { |i| i.code.consecutive_star? || i.code.malformed_brackets? }.should eq 2
    end

    it "warns on a trailing a**, which Moby compiles to a.*" do
      result = Ignorelint::Linter.lint(".dockerignore", ".terraform**\nfoo**bar**\n")
      result.issues.select(&.code.invalid_doublestar?).map { |i| {i.line, i.severity.to_s} }.should eq [{1, "Warn"}, {2, "Error"}]
    end

    it "allows foo/**/bar" do
      result = Ignorelint::Linter.lint(".dockerignore", "foo/**/bar\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_false
    end
  end

  describe "dockerignore: rooted shallow" do
    it "does not report Rooted pattern (dockerignore strips slashes)" do
      result = Ignorelint::Linter.lint(".dockerignore", "/build\n")
      result.issues.any?(&.message.includes?("Rooted pattern")).should be_false
    end

    it "reports that leading / has no effect in dockerignore" do
      result = Ignorelint::Linter.lint(".dockerignore", "/build\n")
      result.issues.any?(&.message.includes?("has no effect")).should be_true
    end

    it "reports that trailing / has no effect in dockerignore" do
      result = Ignorelint::Linter.lint(".dockerignore", "build/\n")
      result.issues.any?(&.message.includes?("has no effect")).should be_true
    end

    it "does not report slash warning for multi-segment paths" do
      result = Ignorelint::Linter.lint(".dockerignore", "/src/build/\n")
      result.issues.any?(&.message.includes?("has no effect")).should be_false
    end

    it "reports doubled outer slashes" do
      result = Ignorelint::Linter.lint(".dockerignore", "//src/build//\n")
      result.issues.any?(&.message.includes?("has no effect")).should be_true
    end
  end

  describe "dockerignore: path traversal" do
    it "reports ../ in pattern" do
      result = Ignorelint::Linter.lint(".dockerignore", "../secrets\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_true
    end

    it "reports bare .." do
      result = Ignorelint::Linter.lint(".dockerignore", "..\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_true
    end

    it "reports trailing .." do
      result = Ignorelint::Linter.lint(".dockerignore", "foo/..\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_true
    end

    it "allows normal patterns" do
      result = Ignorelint::Linter.lint(".dockerignore", "secrets\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_false
    end
  end

  describe "dockerignore: redundant ignore/negation pair" do
    it "reports immediate cancel pair" do
      result = Ignorelint::Linter.lint(".dockerignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "does not flag separated ignore/negation" do
      result = Ignorelint::Linter.lint(".dockerignore", "*.log\n!important.log\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_false
    end
  end

  describe "dockerignore: negated rooted" do
    it "does not report !/ pattern (anchoring IS meaningful in dockerignore)" do
      result = Ignorelint::Linter.lint(".dockerignore", "!/keep\n")
      result.issues.any?(&.message.includes?("anchoring has no effect")).should be_false
    end
  end

  describe "dockerignore: clean file" do
    it "passes a valid .dockerignore (no single-segment slash patterns)" do
      content = <<-DOCKERIGNORE
        # Build artifacts
        *.o
        .git
        build
        dist

        # Dependencies
        node_modules
        vendor
        DOCKERIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.dockerignore", content)
      result.issues.should be_empty
    end
  end

  # -- .npmignore (gitignore-style rules) ------------------------------------

  describe "npmignore: gitignore-style rules" do
    it "reports negated rooted pattern" do
      result = Ignorelint::Linter.lint(".npmignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports redundant ignore/negation pair" do
      result = Ignorelint::Linter.lint(".npmignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports invalid **" do
      result = Ignorelint::Linter.lint(".npmignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
    end

    it "warns on redundant built-in exclude (.git)" do
      result = Ignorelint::Linter.lint(".npmignore", ".git\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "warns on redundant built-in exclude (node_modules)" do
      result = Ignorelint::Linter.lint(".npmignore", "node_modules\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "warns on negation of built-in include (package.json)" do
      result = Ignorelint::Linter.lint(".npmignore", "!package.json\n")
      result.issues.any?(&.message.includes?("can never be excluded")).should be_true
    end

    it "warns on negation of built-in include (README*)" do
      result = Ignorelint::Linter.lint(".npmignore", "!README.md\n")
      result.issues.any?(&.message.includes?("can never be excluded")).should be_true
    end

    it "warns on negation of built-in include in any case and extension" do
      result = Ignorelint::Linter.lint(".npmignore", "!readme\n!License.md\n!COPYING.txt\n")
      result.issues.count(&.code.builtin_include_protected?).should eq 3
    end

    it "accepts a changelog re-include, which npm no longer packs by default" do
      result = Ignorelint::Linter.lint(".npmignore", "!CHANGELOG.md\n!docs/README.md\n")
      result.issues.none?(&.code.builtin_include_protected?).should be_true
    end

    it "warns on long AppleDouble files (._*)" do
      result = Ignorelint::Linter.lint(".npmignore", "._longname\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "warns on swap files (foo.swp)" do
      result = Ignorelint::Linter.lint(".npmignore", "foo.swp\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "passes a clean file" do
      content = <<-NPMIGNORE
        # Build output
        *.tgz
        build/
        dist/

        # Custom excludes
        secrets/
        NPMIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.npmignore", content)
      result.issues.should be_empty
    end
  end

  # -- .claudeignore (gitignore-style rules) ---------------------------------

  describe "claudeignore: gitignore-style rules" do
    it "reports negated rooted pattern" do
      result = Ignorelint::Linter.lint(".claudeignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports redundant ignore/negation pair" do
      result = Ignorelint::Linter.lint(".claudeignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports invalid **" do
      result = Ignorelint::Linter.lint(".claudeignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
    end
  end

  # -- .containerignore (dockerignore-style rules) ---------------------------

  describe "containerignore:" do
    it "reports path traversal ../" do
      result = Ignorelint::Linter.lint(".containerignore", "../secrets\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_true
    end

    it "allows normal patterns" do
      result = Ignorelint::Linter.lint(".containerignore", "secrets\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_false
    end

    it "does not report negated rooted (anchoring IS meaningful)" do
      result = Ignorelint::Linter.lint(".containerignore", "!/keep\n")
      result.issues.any?(&.message.includes?("anchoring has no effect")).should be_false
    end

    it "clean file" do
      content = <<-CONTAINERIGNORE
        # Build artifacts
        *.o
        .git
        build
        dist

        # Dependencies
        node_modules
        vendor
        CONTAINERIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.containerignore", content)
      result.issues.should be_empty
    end
  end

  # -- .slugignore (slugignore-style rules) ----------------------------------

  describe "slugignore:" do
    it "reports ! negation" do
      result = Ignorelint::Linter.lint(".slugignore", "!keep\n")
      result.issues.any?(&.message.includes?("Negation not supported")).should be_true
    end

    it "allows normal patterns" do
      result = Ignorelint::Linter.lint(".slugignore", "build/\n")
      result.issues.any?(&.message.includes?("Negation")).should be_false
    end

    it "reports invalid **" do
      result = Ignorelint::Linter.lint(".slugignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
    end

    it "does not report redundant pair (no conflict detection)" do
      result = Ignorelint::Linter.lint(".slugignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_false
    end

    it "clean file" do
      content = <<-SLUGIGNORE
        # Build artifacts
        *.o
        build/
        dist/

        # Dependencies
        node_modules/
        SLUGIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.slugignore", content)
      result.issues.should be_empty
    end
  end

  # -- .eslintignore (gitignore-style rules) ---------------------------------

  describe "eslintignore:" do
    it "reports negated rooted pattern" do
      result = Ignorelint::Linter.lint(".eslintignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports invalid **" do
      result = Ignorelint::Linter.lint(".eslintignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
    end

    it "accepts an unrooted pattern: it is recursive, as in gitignore" do
      result = Ignorelint::Linter.lint(".eslintignore", ".config\n")
      result.issues.reject(&.severity.info?).should be_empty
    end

    it "clean file" do
      content = <<-ESLINTIGNORE
        # Build output
        /build/
        /coverage/
        /dist/

        # Dependencies
        /node_modules/
        ESLINTIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.eslintignore", content)
      result.issues.select(&.code.unsorted_rule?).should be_empty
    end
  end

  # -- .prettierignore (gitignore-style rules) -------------------------------

  describe "prettierignore:" do
    it "reports negated rooted pattern" do
      result = Ignorelint::Linter.lint(".prettierignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "reports invalid **" do
      result = Ignorelint::Linter.lint(".prettierignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
    end

    it "warns on redundant built-in exclude (node_modules)" do
      result = Ignorelint::Linter.lint(".prettierignore", "node_modules\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "warns on redundant built-in exclude (.git)" do
      result = Ignorelint::Linter.lint(".prettierignore", ".git\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "clean file" do
      content = <<-PRETTIERIGNORE
        # Build output
        build/
        coverage/
        dist/

        # Custom
        generated/
        PRETTIERIGNORE
      result = Ignorelint::Linter.lint("/nonexistent/.prettierignore", content)
      result.issues.should be_empty
    end
  end

  # -- Other gitignore-style formats (batch) ---------------------------------

  describe "other gitignore-style formats" do
    it "applies gitignore rules to .stylelintignore" do
      result = Ignorelint::Linter.lint(".stylelintignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .yarnignore" do
      result = Ignorelint::Linter.lint(".yarnignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies helmignore-specific rules to .helmignore (reports ** as rejected)" do
      result = Ignorelint::Linter.lint(".helmignore", "foo/**/bar\n")
      found = result.issues.select(&.code.doublestar_unsupported?)
      found.size.should eq(1)
      found.first.severity.error?.should be_true
      found.first.message.should contain("Helm rejects")
    end

    it "does not report negated rooted for .helmignore (uses helmignore-specific rules)" do
      result = Ignorelint::Linter.lint(".helmignore", "!/keep\n")
      result.issues.any?(&.message.includes?("anchoring")).should be_false
    end

    it "applies gitignore rules to .gcloudignore" do
      result = Ignorelint::Linter.lint(".gcloudignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .vercelignore" do
      result = Ignorelint::Linter.lint(".vercelignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies cfignore-specific rules (redundant built-in exclude)" do
      result = Ignorelint::Linter.lint(".cfignore", ".git\n")
      result.issues.any?(&.message.includes?("already excluded by default")).should be_true
    end

    it "applies gitignore rules to .cfignore for basic patterns" do
      result = Ignorelint::Linter.lint(".cfignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .cursorignore" do
      result = Ignorelint::Linter.lint(".cursorignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .aiderignore" do
      result = Ignorelint::Linter.lint(".aiderignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .aiexclude" do
      result = Ignorelint::Linter.lint(".aiexclude", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .codeiumignore" do
      result = Ignorelint::Linter.lint(".codeiumignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .ignore" do
      result = Ignorelint::Linter.lint(".ignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .rgignore" do
      result = Ignorelint::Linter.lint(".rgignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .fdignore" do
      result = Ignorelint::Linter.lint(".fdignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .eleventyignore" do
      result = Ignorelint::Linter.lint(".eleventyignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .tfignore" do
      result = Ignorelint::Linter.lint(".tfignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .ebignore" do
      result = Ignorelint::Linter.lint(".ebignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore rules to .openapi-generator-ignore" do
      result = Ignorelint::Linter.lint(".openapi-generator-ignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end
  end

  # -- File type detection in lint ----------------------------------------

  describe "file type detection" do
    it "applies gitignore rules to .gitignore" do
      result = Ignorelint::Linter.lint(".gitignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies dockerignore rules to .dockerignore" do
      result = Ignorelint::Linter.lint(".dockerignore", "a**b\n")
      result.issues.any?(&.message.includes?("Invalid **")).should be_true
    end

    it "does not apply format-specific rules to unknown types" do
      result = Ignorelint::Linter.lint(".unknownfile", "!/keep\n")
      result.issues.any?(&.message.includes?("anchoring")).should be_false
    end

    it "does not apply gitignore-only rules to .dockerignore" do
      result = Ignorelint::Linter.lint(".dockerignore", "!/keep\n")
      result.issues.any?(&.message.includes?("anchoring has no effect")).should be_false
    end

    it "applies gitignore-style rules to .npmignore" do
      result = Ignorelint::Linter.lint(".npmignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies gitignore-style rules to .claudeignore" do
      result = Ignorelint::Linter.lint(".claudeignore", "foo\n!foo\n")
      result.issues.any?(&.message.includes?("Redundant pair")).should be_true
    end

    it "applies dockerignore-style rules to .containerignore" do
      result = Ignorelint::Linter.lint(".containerignore", "../secrets\n")
      result.issues.any?(&.message.includes?("Path traversal")).should be_true
    end

    it "applies slugignore-style rules to .slugignore" do
      result = Ignorelint::Linter.lint(".slugignore", "!keep\n")
      result.issues.any?(&.message.includes?("Negation not supported")).should be_true
    end
  end

  # -- Error codes --------------------------------------------------------

  describe "error codes" do
    it "assigns IG-001 to trailing whitespace" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo  \n")
      issue = result.issues.find(&.code.trailing_whitespace?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-001")
    end

    it "assigns IG-003 to double negation" do
      result = Ignorelint::Linter.lint("test.gitignore", "!!foo\n")
      issue = result.issues.find(&.code.double_negation?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-003")
    end

    it "assigns IG-008 to duplicate rule" do
      result = Ignorelint::Linter.lint("test.gitignore", "*.log\n*.log\n")
      issue = result.issues.find(&.code.duplicate_rule?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-008")
    end

    it "keeps a duplicate that re-excludes after a negation" do
      result = Ignorelint::Linter.lint("test.gitignore", "*.log\n!keep.log\n*.log\n!a\n*.tmp\n!a\n")
      result.issues.any?(&.code.duplicate_rule?).should be_false
    end

    it "reports a duplicate with only same-polarity lines between" do
      result = Ignorelint::Linter.lint("test.gitignore", "*.log\n*.tmp\n*.log\n")
      result.issues.count(&.code.duplicate_rule?).should eq(1)
    end

    it "assigns IG-014 to path traversal (dockerignore)" do
      result = Ignorelint::Linter.lint(".dockerignore", "../secrets\n")
      issue = result.issues.find(&.code.path_traversal?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-014")
    end

    it "assigns IG-022 to double slash" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo//bar\n")
      issue = result.issues.find(&.code.double_slash?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-022")
    end

    it "assigns IG-023 to unsorted rule" do
      result = Ignorelint::Linter.lint("test.gitignore", "zoo\nbar\n")
      issue = result.issues.find(&.code.unsorted_rule?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-023")
    end

    it "assigns IG-024 to leading whitespace" do
      result = Ignorelint::Linter.lint("test.gitignore", " foo\n")
      issue = result.issues.find(&.code.leading_whitespace?).as(Ignorelint::Issue)
      issue.code.tag.should eq("IG-024")
    end
  end

  # -- Severity levels ----------------------------------------------------

  describe "severity levels" do
    it "assigns error to structural issues" do
      result = Ignorelint::Linter.lint("test.gitignore", "!!foo\n")
      issue = result.issues.find(&.message.includes?("Double negation")).as(Ignorelint::Issue)
      issue.severity.should eq(Ignorelint::Severity::Error)
    end

    it "assigns warning to style issues" do
      result = Ignorelint::Linter.lint("test.gitignore", "foo  \n")
      issue = result.issues.find(&.message.includes?("Trailing whitespace")).as(Ignorelint::Issue)
      issue.severity.should eq(Ignorelint::Severity::Warn)
    end

    it "assigns info to non-existent path checks" do
      with_history([] of String, ["nonexistent_dir/old.txt"]) do |dir|
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "nonexistent_dir/\n")
        issue = result.issues.find(&.message.includes?("does not exist")).as(Ignorelint::Issue)
        issue.severity.should eq(Ignorelint::Severity::Info)
      end
    end
  end

  describe "filesystem: hints come from git, not a disk walk" do
    it "hints an untracked match, skips a tracked one and a non-repo directory" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "vendors"))
        File.write(File.join(dir, "vendors", "lib.txt"), "x\n")
        env = {"PATH" => ENV["PATH"], "HOME" => dir}
        git = ->(args : Array(String)) { Process.run("git", ["-C", dir] + args, clear_env: true, env: env) }
        hint = -> { Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "# none\n").issues.select(&.code.hint?).map(&.message) }

        hint.call.should be_empty
        git.call(["init", "--quiet"])
        hint.call.any?(&.includes?("\"/vendors/*\"")).should be_true
        git.call(["add", "vendors/lib.txt"])
        hint.call.any?(&.includes?("\"/vendors/*\"")).should be_false
      end
    end

    it "stays silent when a pattern already ignores the untracked match" do
      with_repo([] of String) do |dir|
        Dir.mkdir_p(File.join(dir, "vendors"))
        File.write(File.join(dir, "vendors", "lib.txt"), "x\n")
        env = {"PATH" => ENV["PATH"], "HOME" => dir}
        Process.run("git", ["-C", dir, "init", "--quiet"], clear_env: true, env: env)
        result = Ignorelint::Linter.lint(File.join(dir, ".gitignore"), "/vendors/*\n")
        result.issues.select(&.code.hint?).any?(&.message.includes?("\"/vendors/*\"")).should be_false
      end
    end
  end
end
