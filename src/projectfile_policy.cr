# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

# Projectfile-native policy: lint settings from the `org.ignorelint` subtree.
require "json"

module Ignorelint
  # Policy values read from a projectfile document; nil means unset.
  struct PolicySettings
    property fail_on : Severity?
    property no_fail : Bool?
    property format : OutputFormat?
    property output : String?
    property fix : Bool?
    property recursive : Bool?
    property verbose : Bool?
    property disable_ignore_pragma : Bool?
    property disabled : Set(String)?
    property override_error : Set(String)?
    property override_warning : Set(String)?
    property override_info : Set(String)?

    def initialize(@fail_on = nil, @format = nil, @output = nil, @fix = nil,
                   @recursive = nil, @verbose = nil, @disabled = nil,
                   @override_error = nil, @override_warning = nil, @override_info = nil)
    end

    def empty? : Bool
      @fail_on.nil? && @no_fail.nil? && @format.nil? && @output.nil? && @fix.nil? &&
        @recursive.nil? && @verbose.nil? && @disable_ignore_pragma.nil? && @disabled.nil? &&
        @override_error.nil? && @override_warning.nil? && @override_info.nil?
    end
  end

  # Reads lint policy by delegating document parsing to pf-cli.
  module ProjectfilePolicy
    # Address of the policy subtree inside the document.
    POLICY_PATH = "org.ignorelint"

    # Env var holding the pf-cli deadline in whole seconds.
    TIMEOUT_ENV = "IGNORELINT_PF_CLI_TIMEOUT"

    # Deadline applied when the env var is unset or unusable.
    DEFAULT_TIMEOUT = 30

    # Seconds a terminated pf-cli gets to exit before it is killed.
    KILL_GRACE = 2.seconds

    # Candidate filenames for working-directory discovery, in probe order.
    DISCOVER_NAMES = {"projectfile.yaml", "projectfile.toml", "projectfile.json"}

    # First candidate projectfile present in the working directory, if any.
    def self.discover : String?
      DISCOVER_NAMES.each do |name|
        return name if File.file?(name)
      end
      nil
    end

    # Fetches the policy subtree via `pf-cli get --file document org.ignorelint`.
    #
    # Never raises: an absent pf-cli yields an info notice plus empty settings,
    # an absent subtree is silently empty, and an unreadable document returns
    # nil after reporting (exit 2 for explicit files, warning for discovered).
    def self.fetch(document : String, err : IO, explicit : Bool, quiet : Bool = false) : PolicySettings?
      fetched = IO::Memory.new
      capture = IO::Memory.new
      seconds = timeout_seconds(err)
      status = run_pf_cli(document, fetched, capture, seconds)
      if status == :timeout
        err << "warning: pf-cli timed out after #{seconds}s, skipping projectfile policy\n" unless quiet
        return PolicySettings.new
      end
      if status.nil?
        err << "info: pf-cli not found, skipping projectfile policy\n" unless quiet
        return PolicySettings.new
      end
      status = status.as(Process::Status)
      if status.success?
        err << capture.to_s unless capture.empty?
        return extract_json(fetched.to_s, document, err)
      end
      return PolicySettings.new if fetched.to_s.strip == "null"
      report_unusable(document, capture.to_s, err, explicit)
      explicit ? nil : PolicySettings.new
    end

    # Reads the deadline from the env; a non-positive or non-integer value warns and uses the default.
    def self.timeout_seconds(err : IO) : Int32
      raw = ENV[TIMEOUT_ENV]?.presence
      return DEFAULT_TIMEOUT if raw.nil?
      seconds = raw.to_i?
      return seconds if seconds && seconds > 0
      err << "warning: ignoring #{TIMEOUT_ENV}=#{raw} (expected a positive integer of seconds)\n"
      DEFAULT_TIMEOUT
    end

    # Runs pf-cli under a deadline; nil when the binary is not on PATH, :timeout when it ran out of time.
    private def self.run_pf_cli(document : String, fetched : IO, capture : IO, seconds : Int32) : (Process::Status | Symbol)?
      process = Process.new("pf-cli", {"get", "--file", document, POLICY_PATH, "--format", "json"},
        output: fetched, error: capture)
      done = Channel(Process::Status).new(1)
      spawn { done.send(process.wait) }
      select
      when status = done.receive
        status
      when timeout(seconds.seconds)
        stop(process, done)
        :timeout
      end
    rescue File::NotFoundError
      nil
    end

    # Terminates a stuck pf-cli, killing it when it ignores the request.
    #
    # Both waits are bounded: a grandchild can hold the pipes open after the
    # direct child dies, so the reaped status may never arrive.
    private def self.stop(process : Process, done : Channel(Process::Status)) : Nil
      terminate(process)
      select
      when done.receive
      when timeout(KILL_GRACE)
        terminate(process, graceful: false)
        select
        when done.receive
        when timeout(KILL_GRACE)
        end
      end
    end

    # Sends a terminate request, ignoring a child that was already reaped.
    private def self.terminate(process : Process, graceful : Bool = true) : Nil
      process.terminate(graceful: graceful)
    rescue RuntimeError
    end

    # Parses the fetched JSON value into settings.
    private def self.extract_json(raw : String, document : String, err : IO) : PolicySettings
      node = JSON.parse(raw)
      return PolicySettings.new if node.raw.nil?
      unless hash = node.as_h?
        err << "warning: #{document}: ignoring org.ignorelint: expected a mapping\n"
        return PolicySettings.new
      end
      extract(hash, document, err)
    rescue JSON::ParseException
      err << "warning: #{document}: ignoring org.ignorelint: pf-cli returned invalid JSON\n"
      PolicySettings.new
    end

    # Reads known keys out of the subtree; unknown keys warn, bad values are skipped.
    private def self.extract(node : Hash(String, JSON::Any), document : String, err : IO) : PolicySettings
      settings = PolicySettings.new
      node.each do |name, value|
        case name.tr("_", "-")
        when "fail-on"
          if value.as_s?.try(&.downcase) == "none"
            settings.no_fail = true
          else
            settings.fail_on = parse_severity(value, document, err)
          end
        when "format"    then settings.format = parse_format(value, document, err)
        when "output"    then settings.output = parse_output(value, document, err)
        when "fix"       then settings.fix = parse_bool(value, document, err, name)
        when "recursive" then settings.recursive = parse_bool(value, document, err, name)
        when "verbose"   then settings.verbose = parse_bool(value, document, err, name)
        when "disable-ignore-pragma"
          settings.disable_ignore_pragma = parse_bool(value, document, err, name)
        when "disabled-rules" then settings.disabled = parse_disabled(value, document, err)
        when "override"
          error, warning, info = parse_override(value, document, err)
          settings.override_error = error
          settings.override_warning = warning
          settings.override_info = info
        else
          err << "warning: #{document}: unknown ignorelint policy key: #{name}\n"
        end
      end
      settings
    end

    # Maps error|warn|warning|info to Severity; anything else warns and yields nil.
    private def self.parse_severity(value : JSON::Any, document : String, err : IO) : Severity?
      case value.as_s?.try(&.downcase)
      when "error"           then Severity::Error
      when "warn", "warning" then Severity::Warn
      when "info"            then Severity::Info
      else
        err << "warning: #{document}: ignoring fail-on value (expected: error|warn|info|none)\n"
        nil
      end
    end

    # Maps a format name via OutputFormat; unknown names warn and yield nil.
    private def self.parse_format(value : JSON::Any, document : String, err : IO) : OutputFormat?
      parsed = value.as_s?.try { |name| OutputFormat.parse?(name) }
      if parsed.nil?
        err << "warning: #{document}: ignoring format value (expected: #{OutputFormat.valid_values})\n"
      end
      parsed
    end

    # Accepts a non-empty report path; anything else warns and yields nil.
    private def self.parse_output(value : JSON::Any, document : String, err : IO) : String?
      path = value.as_s?
      return path if path && !path.empty?
      err << "warning: #{document}: ignoring output value (expected a file path)\n"
      nil
    end

    # Accepts bools plus common spellings; anything else warns and yields nil.
    private def self.parse_bool(value : JSON::Any, document : String, err : IO, name : String) : Bool?
      raw = value.as_bool?
      return raw unless raw.nil?
      case value.as_s?.try(&.strip.downcase)
      when "1", "true", "yes", "y", "on"  then true
      when "0", "false", "no", "n", "off" then false
      else
        err << "warning: #{document}: ignoring #{name} value (expected a boolean)\n"
        nil
      end
    end

    # Accepts a sequence of tags or one comma/space separated string.
    private def self.parse_disabled(value : JSON::Any, document : String, err : IO) : Set(String)?
      if list = value.as_a?
        tags = list.map { |entry| entry.as_s? || entry.to_s }
        return tags.map(&.strip.upcase).reject(&.empty?).to_set
      end
      if str = value.as_s?
        return str.split(/[\s,]+/).map(&.strip.upcase).reject(&.empty?).to_set
      end
      err << "warning: #{document}: ignoring disabled-rules value (expected a list of tags)\n"
      nil
    end

    # Reads the override map into the three severity buckets.
    private def self.parse_override(value : JSON::Any, document : String, err : IO) : {Set(String)?, Set(String)?, Set(String)?}
      error = nil
      warning = nil
      info = nil
      unless hash = value.as_h?
        err << "warning: #{document}: ignoring override value (expected a mapping)\n"
        return {error, warning, info}
      end
      hash.each do |name, entries|
        case name.tr("_", "-").downcase
        when "error"
          error = parse_override_list(entries, document, err, name)
        when "warning", "warn"
          warning = parse_override_list(entries, document, err, name)
        when "info"
          info = parse_override_list(entries, document, err, name)
        else
          err << "warning: #{document}: unknown override severity: #{name}\n"
        end
      end
      {error, warning, info}
    end

    # Accepts a tag list or comma/space separated string; unknown tags warn.
    private def self.parse_override_list(value : JSON::Any, document : String, err : IO, name : String) : Set(String)?
      tags = if list = value.as_a?
               list.map { |entry| entry.as_s? || entry.to_s }
             elsif str = value.as_s?
               str.split(/[\s,]+/)
             else
               err << "warning: #{document}: ignoring override.#{name} value (expected a list of tags)\n"
               return
             end
      known = tags.map(&.strip.upcase).reject(&.empty?)
      unknown = known.reject { |tag| VALID_TAGS.includes?(tag) }
      unknown.each { |tag| err << "warning: #{document}: unknown override code: #{tag}\n" }
      (known - unknown).to_set
    end

    # Reports an unreadable document; explicit files fail closed, discovered warn.
    private def self.report_unusable(document : String, detail : String, err : IO, explicit : Bool) : Nil
      if explicit
        err << "error: cannot read policy from #{document}\n"
      else
        err << "warning: ignoring #{document}: policy unreadable\n"
      end
      err << detail unless detail.empty?
    end
  end
end
