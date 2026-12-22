# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

require "spec"
require "../src/pattern"

describe Ignorelint::Pattern do
  describe "classification" do
    it "detects negation" do
      pat = Ignorelint::Pattern.new("!keep.me", 1)
      pat.negated?.should be_true
      pat.body.should eq("keep.me")
    end

    it "detects directory-only" do
      pat = Ignorelint::Pattern.new("build/", 1)
      pat.directory_only?.should be_true
      pat.body.should eq("build")
    end

    it "detects rooted" do
      pat = Ignorelint::Pattern.new("/rooted", 1)
      pat.rooted?.should be_true
      pat.body.should eq("rooted")
    end

    it "detects negated + rooted" do
      pat = Ignorelint::Pattern.new("!/keep", 1)
      pat.negated?.should be_true
      pat.rooted?.should be_true
    end

    it "detects blank lines" do
      Ignorelint::Pattern.new("", 1).blank?.should be_true
      Ignorelint::Pattern.new("   ", 1).blank?.should be_true
      Ignorelint::Pattern.new("\t", 1).blank?.should be_true
    end

    it "detects comments" do
      Ignorelint::Pattern.new("# comment", 1).comment?.should be_true
      Ignorelint::Pattern.new("  # indented comment", 1).comment?.should be_true
      Ignorelint::Pattern.new("not#comment", 1).comment?.should be_false
    end

    it "strips escape backslashes in body" do
      pat = Ignorelint::Pattern.new("\\#notacomment", 1)
      pat.comment?.should be_false
      pat.body.should eq("#notacomment")
    end

    it "keeps a trailing lone backslash" do
      Ignorelint::Pattern.new("foo\\", 1).body.should eq("foo\\")
    end
  end

  describe "trailing whitespace" do
    it "detects trailing spaces" do
      Ignorelint::Pattern.new("foo  ", 1).has_trailing_whitespace?.should be_true
    end

    it "detects trailing tabs" do
      Ignorelint::Pattern.new("foo\t", 1).has_trailing_whitespace?.should be_true
    end

    it "allows escaped trailing space" do
      Ignorelint::Pattern.new("foo\\ ", 1).has_trailing_whitespace?.should be_false
    end

    it "still detects a real space after an escaped one" do
      Ignorelint::Pattern.new("foo\\  ", 1).has_trailing_whitespace?.should be_true
    end
  end

  describe "double negation" do
    it "detects !!" do
      Ignorelint::Pattern.new("!!foo", 1).double_negation?.should be_true
    end

    it "single ! is not double negation" do
      Ignorelint::Pattern.new("!foo", 1).double_negation?.should be_false
    end

    it "detects !! after leading whitespace" do
      Ignorelint::Pattern.new(" !!foo", 1).double_negation?.should be_true
    end
  end

  describe "empty pattern" do
    it "detects bare !" do
      Ignorelint::Pattern.new("!", 1).empty_pattern?.should be_true
    end

    it "detects !/" do
      Ignorelint::Pattern.new("!/", 1).empty_pattern?.should be_true
    end

    it "detects lone /" do
      Ignorelint::Pattern.new("/", 1).empty_pattern?.should be_true
    end
  end

  describe "consecutive asterisks" do
    it "detects ***" do
      Ignorelint::Pattern.new("***", 1).consecutive_asterisks?.should be_true
    end

    it "allows **" do
      Ignorelint::Pattern.new("**", 1).consecutive_asterisks?.should be_false
    end

    it "allows *" do
      Ignorelint::Pattern.new("*.log", 1).consecutive_asterisks?.should be_false
    end
  end

  describe "malformed brackets" do
    it "detects unclosed [" do
      Ignorelint::Pattern.new("[abc", 1).malformed_brackets?.should be_true
    end

    it "detects empty []" do
      Ignorelint::Pattern.new("[]", 1).malformed_brackets?.should be_true
    end

    it "treats [ inside a class as a literal member" do
      Ignorelint::Pattern.new("[[a]]", 1).malformed_brackets?.should be_false
    end

    it "treats ] first in a class as a literal member" do
      Ignorelint::Pattern.new("[]]", 1).malformed_brackets?.should be_false
      Ignorelint::Pattern.new("[!]]", 1).malformed_brackets?.should be_false
    end

    it "allows valid brackets" do
      Ignorelint::Pattern.new("[abc]", 1).malformed_brackets?.should be_false
    end

    it "allows negation brackets" do
      Ignorelint::Pattern.new("[!abc]", 1).malformed_brackets?.should be_false
    end

    it "ignores escaped brackets" do
      Ignorelint::Pattern.new("\\[abc", 1).malformed_brackets?.should be_false
    end
  end

  describe "invalid doublestar" do
    it "allows **/ prefix" do
      Ignorelint::Pattern.new("**/foo", 1).invalid_doublestar?.should be_false
    end

    it "allows /**/ suffix" do
      Ignorelint::Pattern.new("foo/**", 1).invalid_doublestar?.should be_false
    end

    it "allows /**/ in middle" do
      Ignorelint::Pattern.new("foo/**/bar", 1).invalid_doublestar?.should be_false
    end

    it "rejects a**b (not a full segment)" do
      Ignorelint::Pattern.new("a**b", 1).invalid_doublestar?.should be_true
    end

    it "rejects ** mixed with text" do
      Ignorelint::Pattern.new("**foo", 1).invalid_doublestar?.should be_true
    end

    it "leaves *** to the consecutive-star check" do
      Ignorelint::Pattern.new("***", 1).invalid_doublestar?.should be_false
    end
  end

  describe "gitignore-specific" do
    it "detects rooted shallow pattern" do
      Ignorelint::Pattern.new("/build", 1).rooted_shallow?.should be_true
    end

    it "rooted with subdirs is not shallow" do
      Ignorelint::Pattern.new("/src/build/", 1).rooted_shallow?.should be_false
    end
  end

  describe "conflict detection" do
    it "detects matching ignore/negation pair" do
      pat = Ignorelint::Pattern.new("*.log", 1)
      neg = Ignorelint::Pattern.new("!important.log", 2)
      # These don't conflict because *.log != important.log
      pat.conflicts_with?(neg).should be_false
    end

    it "detects identical ignore/negation pair" do
      pat = Ignorelint::Pattern.new("foo", 1)
      neg = Ignorelint::Pattern.new("!foo", 2)
      pat.conflicts_with?(neg).should be_true
    end

    it "ignores rooted vs unrooted pairs" do
      pat = Ignorelint::Pattern.new("/build", 1)
      neg = Ignorelint::Pattern.new("!build", 2)
      pat.conflicts_with?(neg).should be_false
    end

    it "ignores directory-only vs plain pairs" do
      pat = Ignorelint::Pattern.new("build/", 1)
      neg = Ignorelint::Pattern.new("!build", 2)
      pat.conflicts_with?(neg).should be_false
    end

    it "is case-sensitive" do
      pat = Ignorelint::Pattern.new("Build", 1)
      neg = Ignorelint::Pattern.new("!build", 2)
      pat.conflicts_with?(neg).should be_false
    end
  end

  describe "literal detection" do
    it "treats escaped stars as literal" do
      Ignorelint::Pattern.new("\\*.log", 1).literal?.should be_true
    end

    it "treats real stars as globs" do
      Ignorelint::Pattern.new("*.log", 1).literal?.should be_false
    end

    it "rejects other glob forms, negations and empty bodies" do
      Ignorelint::Pattern.new("a?b", 1).literal?.should be_false
      Ignorelint::Pattern.new("a[b]", 1).literal?.should be_false
      Ignorelint::Pattern.new("!foo", 1).literal?.should be_false
      Ignorelint::Pattern.new("", 1).literal?.should be_false
    end
  end

  describe "normalized" do
    it "trims the body for conflict comparison" do
      Ignorelint::Pattern.new(" build/ ", 1).normalized.should eq("build/")
    end
  end

  describe "leading whitespace" do
    it "detects leading spaces" do
      Ignorelint::Pattern.new(" foo", 1).has_leading_whitespace?.should be_true
    end

    it "detects leading tabs" do
      Ignorelint::Pattern.new("\tfoo", 1).has_leading_whitespace?.should be_true
    end

    it "allows no leading whitespace" do
      Ignorelint::Pattern.new("foo", 1).has_leading_whitespace?.should be_false
    end

    it "does not flag comments" do
      Ignorelint::Pattern.new("  # comment", 1).has_leading_whitespace?.should be_false
    end

    it "does not flag blank lines" do
      Ignorelint::Pattern.new("  ", 1).has_leading_whitespace?.should be_false
    end
  end

  describe "double slash" do
    it "detects //" do
      Ignorelint::Pattern.new("foo//bar", 1).has_double_slash?.should be_true
    end

    it "allows single /" do
      Ignorelint::Pattern.new("foo/bar", 1).has_double_slash?.should be_false
    end

    it "does not flag comments" do
      Ignorelint::Pattern.new("# foo//bar", 1).has_double_slash?.should be_false
    end

    it "does not flag blank lines" do
      Ignorelint::Pattern.new("", 1).has_double_slash?.should be_false
    end
  end
end
