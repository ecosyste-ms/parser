require "tempfile"

class DownloadFile
  MEMORY_DIR = "/dev/shm"
  MEMORY_LIMIT = 96 * 1024 * 1024

  def self.open(memory:)
    Dir.mktmpdir do |dir|
      download = new(File.join(dir, "download"), memory: memory)
      yield download, dir
    ensure
      download&.close
    end
  end

  def initialize(disk_path, memory:)
    @disk_path = disk_path
    @size = 0
    @file = memory_file if memory
    @file ||= File.open(disk_path, "wb")
  end

  def memory_file
    Tempfile.new("parser-", MEMORY_DIR, binmode: true).tap { |file| file.sync = true }
  rescue Errno::ENOENT, Errno::EACCES, Errno::EROFS, Errno::ENOSPC, Errno::EDQUOT
    nil
  end

  def write(chunk)
    spill if @file.is_a?(Tempfile) && @size + chunk.bytesize > MEMORY_LIMIT
    begin
      @file.write(chunk)
    rescue Errno::ENOSPC, Errno::EDQUOT
      raise unless @file.is_a?(Tempfile)
      spill
      retry
    end
    @size += chunk.bytesize
  end

  def spill
    # A full tmpfs can accept part of the chunk before raising.
    IO.copy_stream(@file.path, @disk_path, @size)
    @file.close!
    @file = File.open(@disk_path, "ab")
  end

  def path
    @file.flush
    @file.path
  end

  def close
    @file.is_a?(Tempfile) ? @file.close! : @file.close
  end
end
