# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

# Cross-pattern shadowing: a rule under a directory another rule ignores.
#
# Git never descends into an ignored directory (gitignore(5): “It is not
# possible to re-include a file if a parent directory of that file is
# excluded”), so a pattern for a path below it can never match. This check
# runs only for gitignore-semantics formats; `.dockerignore`, `.npmignore`
# and `.helmignore` have their own drivers and matchers.
require "../issue"
require "../pattern"

module Ignorelint
  module Checks
    # Reports rules made unreachable by another rule ignoring a parent directory.
    module Shadowed
      extend self

      # Reports one finding per shadowed rule, naming the nearest covering rule's line.
      #
      # Silent for the whole file when any pattern is negated: a negation
      # re-includes and order decides the match, as with the sort check.
      def check(patterns : Array(Pattern), issues : Array(Issue)) : Nil
        active = patterns.reject(&.blank?).reject(&.comment?)
        return if active.any?(&.negated?)
        covering = covering_rules(active)
        return if covering.empty?
        active.each do |pat|
          rule = covering_rule(covering, pat)
          next if rule.nil?
          issues << Issue.new(pat.line,
            "Rule is covered by line #{rule.line}: \"#{rule.raw}\"", :info, :shadowed_rule)
        end
      end

      # Directory prefix to its first rule, indexed once so each pattern costs its depth, not the file.
      private def covering_rules(active : Array(Pattern)) : Hash(String, Pattern)
        covering = {} of String => Pattern
        active.each do |rule|
          next unless shadowing_directory?(rule)
          covering[rule.body.strip('/')] ||= rule
        end
        covering
      end

      # The nearest rule ignoring a parent directory of `pat`, in either order, or nil.
      private def covering_rule(covering : Hash(String, Pattern), pat : Pattern) : Pattern?
        segments = pat.body.split('/')
        (segments.size - 1).downto(1) do |depth|
          rule = covering[segments[0, depth].join('/')]?
          return rule if rule
        end
        nil
      end

      # True when `rule` names a concrete directory with no glob characters.
      private def shadowing_directory?(rule : Pattern) : Bool
        return false unless rule.directory_only?
        return false unless rule.literal?
        prefix = rule.body.strip('/')
        return false if prefix.empty? || prefix.split('/').includes?("..")
        # `literal?` judges the raw line, so an escaped metacharacter survives into the body.
        !prefix.matches?(/[*?\[]/)
      end
    end
  end
end
