# frozen_string_literal: true

require 'rubygems/package'

class ArchiveEntries
  class NeedsExtraction < StandardError; end

  BLOCK_SIZE = 512
  MAX_METADATA_BYTES = 16.kilobytes
  attr_reader :metadata_paths

  # Offsets in the ustar headers emitted by bsdtar.
  HEADER_FIELDS = "Z100@124A12@156a1@345Z155"
  Header = Struct.new(:name, :size, :typeflag, :prefix) do
    def full_name
      prefix.empty? ? name : File.join(prefix, name)
    end
  end

  def initialize(path, limit)
    @path = path
    @limit = limit
  end

  def self.metadata_paths(files)
    candidates = []
    budget = MAX_METADATA_BYTES - 1
    files.each do |path|
      return unless path.valid_encoding?
      next if path.include?('/') && !path.match?(%r{\A(?:docs|\.github|\.gitlab|\.cursor)/}i)

      budget -= path.to_json.bytesize + 1
      return if budget.negative?
      candidates << path
    end
    candidates.sort!
  end

  def each
    IO.popen(["bsdtar", "-cf", "-", "@#{@path}"], "rb", err: File::NULL) do |source|
      remaining = @limit
      buffer = ''.b
      paths = {}
      loop do
        block = source.read(BLOCK_SIZE)
        raise NeedsExtraction unless block&.bytesize == BLOCK_SIZE
        remaining -= BLOCK_SIZE
        raise_limit if remaining.negative?
        break if block == Gem::Package::TarHeader::EMPTY_HEADER

        header = parse_header(block)
        unread = header.size + (-header.size % BLOCK_SIZE)
        remaining -= unread
        raise_limit if remaining.negative?

        path = relative_path(header)
        record_path(paths, path, header.typeflag == "5" ? :directory : :file) if path
        if path && header.typeflag == "0"
          reader = lambda do
            data = source.read(header.size)
            raise NeedsExtraction unless data&.bytesize == header.size
            unread -= header.size
            data
          end
          yield path, reader
        end

        while unread.positive?
          chunk = source.read([unread, 64.kilobytes].min, buffer)
          raise NeedsExtraction unless chunk
          unread -= chunk.bytesize
        end
      end

      # Count the padding after the end marker just as extraction does.
      IO.copy_stream(source, File::NULL, remaining)
      raise_limit unless source.eof?
      @metadata_paths = self.class.metadata_paths(paths.lazy.filter_map { |path, kind| path if kind == :file })
    end
    raise NeedsExtraction unless $?.success?
  end

  def record_path(paths, path, kind)
    loop do
      previous = paths[path]
      return if previous == kind
      raise NeedsExtraction if previous

      paths[path.freeze] = kind
      # Archives can omit directory entries.
      return unless path.include?("/")
      path = File.dirname(path)
      kind = :directory
    end
  end

  def parse_header(block)
    name, size, typeflag, prefix = block.unpack(HEADER_FIELDS)
    # Let bsdtar resolve links and extended metadata.
    raise NeedsExtraction unless typeflag == "0" || typeflag == "5"
    Header.new(name, Gem::Package::TarHeader.strict_oct(size), typeflag, prefix)
  rescue ArgumentError
    raise NeedsExtraction
  end

  def relative_path(header)
    path = header.full_name.force_encoding(Encoding::UTF_8)
    raise NeedsExtraction unless path.valid_encoding?
    root, _, relative = path.partition("/")
    raise NeedsExtraction if root.empty? || root == "." || root == ".."
    relative.delete_suffix!("/") if header.typeflag == "5"
    return if relative.empty?
    raise NeedsExtraction unless Bibliothecary.runner.normalized_entry_path?(relative)
    relative
  end

  def raise_limit
    raise Job::ExtractError, "archive unpacks to more than #{@limit} bytes"
  end
end
