require "test_helper"

class DownloadFileTest < ActiveSupport::TestCase
  test "a download spills when it exceeds its own memory budget" do
    memory = Tempfile.new("download", binmode: true)
    Tempfile.expects(:new).with("parser-", "/dev/shm", binmode: true).returns(memory)
    stub_const(DownloadFile, :MEMORY_LIMIT, 4) do
      DownloadFile.open(memory: true) do |file, dir|
        file.write("1234")
        assert_equal memory.path, file.path
        file.write("5")
        assert_equal dir, File.dirname(file.path)
        assert_equal "12345", File.binread(file.path)
      end
    end
  end

  test "a partial write to a full memory mount continues on disk without duplicating bytes" do
    memory = Tempfile.new("download", binmode: true)
    memory_path = memory.path
    Tempfile.expects(:new).with("parser-", "/dev/shm", binmode: true).returns(memory)
    disk_path = DownloadFile.open(memory: true) do |file, dir|
      file.write("first")
      assert_equal memory_path, file.path
      def memory.write(chunk)
        super(chunk.byteslice(0, 2))
        raise Errno::ENOSPC
      end

      file.write("second")
      file.write("third")
      assert_equal dir, File.dirname(file.path)
      assert_equal "firstsecondthird", File.binread(file.path)
      refute File.exist?(memory_path)
      file.path
    end
    refute File.exist?(disk_path)
  end

  test "an unavailable memory mount falls back to disk" do
    Tempfile.expects(:new).with("parser-", "/dev/shm", binmode: true).raises(Errno::ENOENT)
    DownloadFile.open(memory: true) do |file, dir|
      file.write("contents")
      assert_equal dir, File.dirname(file.path)
      assert_equal "contents", File.binread(file.path)
    end
  end
end
