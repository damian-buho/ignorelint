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

      # Reports one finding per shadowed rule, naming the covering rule's line.
      #
      # Silent for the whole file when any pattern is negated: a negation
      # re-includes and order decides the match, as with the sort check.
      def check(patterns : Array(Pattern), issues : Array(Issue)) : Nil
        active = patterns.reject(&.blank?).reject(&.comment?)
        return if active.any?(&.negated?)
        active.each_with_index do |pat, index|
          covering = covering_rule(active, index)
          next if covering.nil?
          issues << Issue.new(pat.line,
            "Rule is covered by line #{covering.line}: \"#{covering.raw}\"", :info, :shadowed_rule)
        end
      end

      # The first rule ignoring a parent directory of `active[index]`, in either order.
      private def covering_rule(active : Array(Pattern), index : Int32) : Pattern?
        pat = active[index]
        active.each_with_index do |rule, rule_index|
          next if rule_index == index
          next unless shadowing_directory?(rule)
          prefix = rule.body.strip('/')
          next unless pat.body.starts_with?("#{prefix}/")
          return rule
        end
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
