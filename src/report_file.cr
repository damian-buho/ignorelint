# SPDX-FileCopyrightText: 2026 Damián Búho <damian.buho@proton.me>
#
# SPDX-License-Identifier: MIT

module Ignorelint
  # Writes one document to a file through a temporary sibling and a rename, so a reader never sees half of it.
  module ReportFile
    # Kernel file systems that hold no ordinary files, by mount point.
    KERNEL = {"/proc" => "proc", "/sys" => "sysfs"}

    # Writes `text` to `path`; a new file gets `mode`, a replaced one keeps its own. Nil, or the one-line error naming the directory and the fix.
    def self.write(path : String, text : String, mode : Int32 = 0o600, log : IO? = nil) : String?
      name = File.basename(path)
      dir = File.dirname(path)
      kept = File.info?(path).try { |info| info.permissions.value & 0o777 if info.file? }
      temporary = File.join(dir, ".#{name}.#{Process.pid}.tmp")
      log.try &.<<("output #{path} mode #{(kept || mode).to_s(8)}, kept from the replaced file: #{!kept.nil?}\n")
      begin
        File.open(temporary, "w", perm: File::Permissions.new(mode)) do |file|
          file.chmod(kept) if kept
          file.print(text)
          file.fsync
        end
        File.rename(temporary, path)
        nil
      rescue ex : File::Error | IO::Error
        File.delete?(temporary)
        explain(name, dir, ex)
      end
    end

    # `Can’t write NAME into DIR: what.` and the fix for the common kinds, as systemlint words it.
    private def self.explain(name : String, dir : String, ex : Exception) : String
      real = File.realpath(dir) rescue dir
      if kind = KERNEL.find { |mount, _| real == mount || real.starts_with?("#{mount}/") }.try(&.[1])
        return "Can’t write #{name} into #{dir}: it is on #{kind}, a kernel file system that holds no ordinary files. Pick a directory on a regular file system."
      end
      errno = ex.is_a?(File::Error) ? ex.os_error : nil
      what, fix = case
                  when ex.is_a?(File::NotFoundError) && !Dir.exists?(dir)
                    {"it does not exist", "Run mkdir -p #{dir}, or pick another path."}
                  when ex.is_a?(File::AccessDeniedError)
                    {"permission denied", "Pick a directory you can write, or run with sudo."}
                  when errno == Errno::EROFS
                    {"the file system is read-only", "Pick a path on a writable file system."}
                  when errno == Errno::EISDIR
                    {"#{name} is a directory", "Name a file, or - for stdout."}
                  else
                    {ex.message.to_s, nil}
                  end
      "Can’t write #{name} into #{dir}: #{what}.#{fix ? " #{fix}" : ""}"
    end
  end
end
