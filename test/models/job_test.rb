require "test_helper"
require "rubygems/package"

class JobTest < ActiveSupport::TestCase
  context 'validations' do
    should validate_presence_of(:url)
  end

  setup do
    @job = Job.create(url: 'https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip', sidekiq_id: '123', ip: '123.456.78.9')
  end

  test 'clean_up deletes finished jobs older than a week in oldest-first batches' do
    freeze_time do
      Job.insert_all!(Array.new(1_000) { { url: @job.url, status: 'complete', created_at: 9.days.ago } })
      failed = Job.create!(url: @job.url, status: 'error', created_at: 8.days.ago)
      working = Job.create!(url: @job.url, status: 'working', created_at: 9.days.ago)
      boundary = Job.create!(url: @job.url, status: 'complete', created_at: 1.week.ago)

      remaining = []
      observer = lambda do |*args|
        if args.last[:sql].start_with?('DELETE FROM "jobs"')
          remaining << Job.where('created_at < ?', 1.week.ago).pluck(:id).sort
        end
      end
      ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { Job.clean_up }

      assert_equal [[failed.id, working.id].sort, [working.id]], remaining
      assert Job.exists?(boundary.id)
    end
  end

  test 'clean_up preserves a job that resumes work after selection' do
    @job.update!(status: 'error', created_at: 8.days.ago)
    observer = lambda do |*args|
      if args.last[:sql].start_with?('SELECT "jobs"."id"')
        @job.update_columns(status: 'working')
      end
    end

    ActiveSupport::Notifications.subscribed(observer, 'sql.active_record') { Job.clean_up }

    assert_equal 'working', @job.reload.status
  end

  test 'check_statuses updates changed jobs without reloading each job' do
    @job.update!(status: 'queued')
    working = Job.create!(url: 'https://example.com/b.zip', status: 'working', sidekiq_id: '456')
    Sidekiq::Status.expects(:status).with('123').returns(:working)
    Sidekiq::Status.expects(:status).with('456').returns(:working)

    Job.where(id: [@job.id, working.id]).scoping do
      assert_no_queries_match(/SELECT .*"jobs"\.(\*|"results") FROM "jobs"/i) do
        assert_queries_match(/SELECT .* FROM "jobs"/i, count: 1) { Job.check_statuses }
      end
    end
    assert_equal 'working', @job.reload.status
    assert_equal working.updated_at, working.reload.updated_at
  end

  test 'check_status' do
    Sidekiq::Status.expects(:status).with(@job.sidekiq_id).returns(:queued)
    @job.check_status
    assert_equal @job.status, "queued"
  end

  test 'check_status does not replace a status the worker wrote after the record was loaded' do
    stale = Job.find(@job.id)
    Job.where(id: @job.id).update_all(status: 'error')
    Sidekiq::Status.stubs(:status).returns(:complete)

    stale.check_status
    assert_equal 'error', stale.status
    assert_equal 'error', @job.reload.status
  end

  test 'a submission reaches the worker only after the outer commit' do
    job = Job.new(url: @job.url, status: 'pending')
    assert_difference -> { ParseDependenciesWorker.jobs.size }, 1 do
      Job.transaction do
        assert job.submit
        refute ParseDependenciesWorker.jobs.any? { |item| item['jid'] == job.sidekiq_id }
      end
    end
    assert_equal job.sidekiq_id, ParseDependenciesWorker.jobs.last.fetch('jid')
  end

  test 'a rolled back submission never reaches the worker' do
    assert_no_difference -> { ParseDependenciesWorker.jobs.size } do
      Job.transaction do
        Job.new(url: @job.url, status: 'pending').submit
        raise ActiveRecord::Rollback
      end
    end
  end

  test 'parse_dependencies' do
    Dir.mktmpdir do |dir|
      @job.expects(:extract_archive).never
      results = @job.parse_dependencies(file_fixture('main.zip').to_s, dir)

      assert_equal results[:manifests], [
        {
          :ecosystem=>"docker",
          :path=>"Dockerfile",
          :dependencies=>
            [{:name=>"node", :requirement=>"18.0.0-alpine", :type=>"build"}],
          :kind=>"manifest",
          :success=>true,
          :related_paths=>[]
        },
        {
          :ecosystem=>"npm",
          :path=>"package-lock.json",
          :dependencies=>
          [{:name=>"abort-controller", :requirement=>"3.0.0", :type=>"runtime", :local=>false},
            {:name=>"event-target-shim", :requirement=>"5.0.1", :type=>"runtime", :local=>false},
            {:name=>"node-fetch", :requirement=>"2.6.7", :type=>"runtime", :local=>false},
            {:name=>"tr46", :requirement=>"0.0.3", :type=>"runtime", :local=>false},
            {:name=>"webidl-conversions", :requirement=>"3.0.1", :type=>"runtime", :local=>false},
            {:name=>"whatwg-url", :requirement=>"5.0.0", :type=>"runtime", :local=>false}],
          :kind=>"lockfile",
          :success=>true,
          :related_paths=>["package.json"]
        },
        {
          :ecosystem=>"npm",
          :path=>"package.json",
          :dependencies=>
          [{:name=>"abort-controller", :requirement=>"^3.0.0", :type=>"runtime", :local=>false},
            {:name=>"node-fetch", :requirement=>"^2.6.7", :type=>"runtime", :local=>false}],
          :kind=>"manifest",
          :success=>true,
          :related_paths=>["package-lock.json"]
        }
      ]
    end
  end

  test 'works on jar files' do
    @job = Job.create(url: 'https://repo.clojars.org/vald-client-clj/vald-client-clj/v1.5.6/vald-client-clj-v1.5.6.jar', sidekiq_id: '123', ip: '123.456.78.9')

    Dir.mktmpdir do |dir|
      results = @job.parse_dependencies(file_fixture('vald-client-clj-v1.5.6.jar').to_s, dir)
      
      assert_equal results[:manifests][1], {:ecosystem=>"maven",
        :path=>"maven/vald-client-clj/vald-client-clj/pom.xml",
        :dependencies=>
         [{:name=>"org.clojure:clojure", :requirement=>"1.11.1", :type=>"runtime"},
          {:name=>"io.grpc:grpc-api", :requirement=>"1.47.0", :type=>"runtime"},
          {:name=>"io.grpc:grpc-core", :requirement=>"1.47.0", :type=>"runtime"},
          {:name=>"io.grpc:grpc-protobuf", :requirement=>"1.47.0", :type=>"runtime"},
          {:name=>"io.grpc:grpc-stub", :requirement=>"1.47.0", :type=>"runtime"},
          {:name=>"io.envoyproxy.protoc-gen-validate:pgv-java-stub", :requirement=>"0.6.7", :type=>"runtime"},
          {:name=>"org.vdaas.vald:vald-client-java", :requirement=>"1.5.6", :type=>"runtime"}],
        :kind=>"manifest",
        :success=>true,
        :related_paths=>[]}
    end
  end

  test 'worker computes the digest during the download' do
    memory = Tempfile.new('download', binmode: true)
    path = memory.path
    Tempfile.expects(:new).with('parser-', '/dev/shm', binmode: true).returns(memory)
    stub_request(:get, "https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip")
      .to_return({ status: 200, body: file_fixture('main.zip') })

    Digest::SHA256.expects(:file).never
    ParseDependenciesWorker.new.perform(@job.id)
    refute File.exist?(path)
    assert_equal '826d05d1869c3aa66dce47e6f79fc6800f72d34b706adba1eecd0d2d5e98e17b', @job.reload.sha256
  end

  test 'worker parses a spilled archive without downloading it again' do
    memory = Tempfile.new('download', binmode: true)
    path = memory.path
    Tempfile.expects(:new).with('parser-', '/dev/shm', binmode: true).returns(memory)
    memory.expects(:write).raises(Errno::ENOSPC)
    archive = file_fixture('main.zip').binread
    request = stub_request(:get, @job.url).to_return(body: archive)

    ParseDependenciesWorker.new.perform(@job.id)

    assert_requested request, times: 1
    refute File.exist?(path)
    assert_equal Digest::SHA256.hexdigest(archive), @job.reload.sha256
    assert_includes @job.results.fetch('manifests').pluck('path'), 'package.json'
  end

  test 'a failed spill cleans up both files and records a worker error' do
    memory = Tempfile.new('download', binmode: true)
    path = memory.path
    Tempfile.expects(:new).with('parser-', '/dev/shm', binmode: true).returns(memory)
    memory.expects(:write).raises(Errno::ENOSPC)
    disk = nil
    IO.expects(:copy_stream).with do |source, destination, _|
      disk = destination
      File.write(disk, 'partial')
      source == path
    end.raises(Errno::ENOSPC)
    stub_request(:get, @job.url).to_return(body: file_fixture('main.zip').binread)

    ParseDependenciesWorker.new.perform(@job.id)

    assert_equal 'error', @job.reload.status
    assert_includes @job.results.fetch('error'), 'ENOSPC'
    refute File.exist?(path)
    refute File.exist?(disk)
  end

  context 'download restrictions' do
    should 'refuse loopback, private and metadata addresses' do
      %w[http://127.0.0.1/a.zip http://10.0.0.5/a.zip http://169.254.169.254/latest http://[::1]/a.zip http://[::ffff:127.0.0.1]/a.zip].each do |url|
        job = Job.create(url: url)
        job.perform_dependency_parsing
        assert_equal 'error', job.status, url
        assert_match 'address not allowed', job.results['error'], url
      end
      assert_not_requested :get, /.*/
    end

    should 'refuse hostnames that resolve to a private address' do
      @job.stubs(:resolve_host).returns(['93.184.216.34', '192.168.1.1'])
      @job.perform_dependency_parsing
      assert_equal 'error', @job.status
      assert_not_requested :get, /.*/
    end

    should 'refuse non-http urls' do
      job = Job.create(url: 'file:///etc/passwd')
      job.perform_dependency_parsing
      assert_equal 'error', job.status
      assert_match 'unsupported url', job.results['error']
    end

    should 'refuse a redirect to a private address' do
      stub_request(:get, @job.url).to_return(status: 302, headers: { 'Location' => 'http://169.254.169.254/latest/meta-data' })
      @job.perform_dependency_parsing
      assert_equal 'error', @job.status
      assert_match 'address not allowed', @job.results['error']
      assert_not_requested :get, /169\.254/
    end

    should 'follow a redirect to a public address' do
      stub_request(:get, @job.url).to_return(status: 302, headers: { 'Location' => '/mirror/main.zip' }, body: 'Redirecting')
      stub_request(:get, 'https://github.com/mirror/main.zip').to_return(status: 200, body: file_fixture('main.zip'))
      @job.perform_dependency_parsing
      assert_equal 'complete', @job.status
      assert_equal '826d05d1869c3aa66dce47e6f79fc6800f72d34b706adba1eecd0d2d5e98e17b', @job.sha256
    end

    should 'stop after too many redirects' do
      stub_request(:get, @job.url).to_return(status: 302, headers: { 'Location' => @job.url })
      @job.perform_dependency_parsing
      assert_equal 'error', @job.status
      assert_match 'too many redirects', @job.results['error']
    end

    should 'refuse downloads over the size limit' do
      stub_request(:get, @job.url).to_return(status: 200, body: 'a' * 2048)
      with_limit(:MAX_DOWNLOAD_SIZE, 1024) { @job.perform_dependency_parsing }
      assert_equal 'error', @job.status
      assert_match 'download larger than', @job.results['error']
    end
  end

  test 'inline parsing checks the MIME type once' do
    job = Job.create!(url: 'https://example.com/package.json')
    stub_request(:get, job.url).to_return(body: '{"dependencies":{"left-pad":"1.0.0"}}')
    job.expects(:mime_type).once.returns('application/json')

    job.perform_dependency_parsing(inline: true)

    assert_equal 'complete', job.status
    assert_equal ['package.json'], job.results['manifests'].pluck('path')
  end

  context 'result reuse' do
    should 'not reuse single file results across filenames' do
      body = '{"dependencies":{"left-pad":"1.0.0"}}'
      stub_request(:get, 'https://example.com/notes.txt').to_return(status: 200, body: body)
      stub_request(:get, 'https://example.com/package.json').to_return(status: 200, body: body)

      first = Job.create(url: 'https://example.com/notes.txt')
      first.perform_dependency_parsing
      assert_equal [], first.results['manifests']

      second = Job.create(url: 'https://example.com/package.json')
      second.perform_dependency_parsing
      assert_equal first.sha256, second.sha256
      assert_equal ['left-pad'], second.results['manifests'].first['dependencies'].map { |d| d['name'] }
    end

    should 'mark failed downloads as errors' do
      stub_request(:get, @job.url).to_return(status: 404)
      @job.perform_dependency_parsing
      assert_equal 'error', @job.status
      assert_match 'unexpected response 404', @job.results['error']
      assert_nil @job.sha256
    end

    should 'mark timed out downloads as errors' do
      stub_request(:get, @job.url).to_timeout
      @job.perform_dependency_parsing
      assert_equal 'error', @job.status
      assert_match 'timed out', @job.results['error']
    end
  end

  context 'extraction limit' do
    should 'count trailing tar padding and accept the exact limit' do
      path = file_fixture('main.zip')
      size = IO.popen(['bsdtar', '-cf', '-', "@#{path}"], 'rb') { |io| io.read.bytesize }
      stub_request(:get, @job.url).to_return(body: path.binread)
      @job.expects(:extract_archive).never

      with_limit(:MAX_EXTRACTED_SIZE, size - 1) { @job.perform_dependency_parsing }
      assert_equal 'error', @job.status
      assert_match 'Job::ExtractError', @job.results['error']
      with_limit(:MAX_EXTRACTED_SIZE, size) { @job.perform_dependency_parsing }
      assert_equal 'complete', @job.status
    end

    should 'count skipped dependencies towards the extraction limit' do
      body = tar_with('pkg/node_modules/lib/data' => 'x' * 64.kilobytes)
      stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))

      with_limit(:MAX_EXTRACTED_SIZE, 20.kilobytes) { @job.perform_dependency_parsing }
      assert_equal 'error', @job.status
      assert_match 'Job::ExtractError', @job.results['error']
    end

    should 'count ignored files towards the limit after a symlink forces extraction' do
      io = StringIO.new
      Gem::Package::TarWriter.new(io) do |tar|
        tar.add_symlink('pkg/link', 'file', 0777)
        tar.add_file_simple('pkg/node_modules/lib/data', 0644, 64.kilobytes) { |f| f.write('x' * 64.kilobytes) }
      end
      stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(io.string))

      with_limit(:MAX_EXTRACTED_SIZE, 20.kilobytes) { @job.perform_dependency_parsing }
      assert_equal 'error', @job.status
      assert_match 'Job::ExtractError', @job.results['error']
    end

    should 'refuse archives that unpack past the limit' do
      [file_fixture('main.zip').binread, ActiveSupport::Gzip.compress(tar_with('pkg/package.json' => '{}', 'pkg/big' => "\0" * 5.megabytes))].each do |body|
        job = Job.create(url: 'https://example.com/archive')
        stub_request(:get, job.url).to_return(status: 200, body: body)
        with_limit(:MAX_EXTRACTED_SIZE, 20.kilobytes) { job.perform_dependency_parsing }
        assert_equal 'error', job.status
        assert_match 'Job::ExtractError', job.results['error']
      end
    end

    should 'extract gzipped tarballs under the limit' do
      job = Job.create(url: 'https://example.com/pkg.tgz')
      stub_request(:get, job.url).to_return(status: 200, body: ActiveSupport::Gzip.compress(tar_with('pkg/package.json' => '{"dependencies":{"left-pad":"1.0.0"}}')))
      job.perform_dependency_parsing
      assert_equal 'complete', job.status
      assert_equal ['package.json'], job.results['manifests'].map { |m| m['path'] }
    end
  end

  test 'includes candidate metadata paths without requiring a manifest' do
    body = tar_with('pkg/README.md' => 'docs', 'pkg/.github/SECURITY.md' => 'policy',
                    'pkg/docs/help.md' => 'help', 'pkg/lib/code.rb' => 'code')
    stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))
    @job.perform_dependency_parsing

    assert_equal [], @job.reload.results.fetch('manifests')
    assert_equal %w[.github/SECURITY.md README.md docs/help.md], @job.results.fetch('metadata_paths')
  end

  test 'omits oversized path lists without losing manifests' do
    body = tar_with('pkg/package.json' => '{}', 'pkg/a"b' => 'docs')
    stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))
    stub_const(ArchiveEntries, :MAX_METADATA_BYTES, 22) { @job.perform_dependency_parsing }

    assert_equal ['package.json'], @job.reload.results.fetch('manifests').pluck('path')
    refute @job.results.key?('metadata_paths')
  end

  test 'streams past unrelated files and associates a lockfile before its manifest' do
    body = tar_with(
      'pkg/z/package.json' => '{}',
      'pkg/app/package-lock.json' => '{"lockfileVersion":3,"packages":{}}',
      'pkg/assets/blob' => 'x' * 150_001,
      'pkg/app/package.json' => '{"dependencies":{"debug":"^4"}}',
      'package.json' => '{}'
    )
    stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))
    @job.expects(:extract_archive).never

    @job.perform_dependency_parsing

    assert_equal 'complete', @job.status
    manifests = @job.reload.results.fetch('manifests')
    assert_equal %w[app/package-lock.json app/package.json z/package.json], manifests.pluck('path')
    assert_equal extracted_paths(ActiveSupport::Gzip.compress(body)), manifests.pluck('path')
    assert_equal ['app/package-lock.json'], manifests[1]['related_paths']
    assert_equal ['debug'], manifests[1]['dependencies'].pluck('name')
  end

  test 'file and directory collisions after root stripping match disk extraction' do
    files = { 'a/package.json/README' => 'text', 'b/package.json' => '{}' }
    [files, files.to_a.reverse.to_h].each do |entries|
      body = ActiveSupport::Gzip.compress(tar_with(entries))
      stub_request(:get, @job.url).to_return(body: body)
      @job.perform_dependency_parsing
      assert_equal 'complete', @job.status
      assert_equal extracted_paths(body), @job.reload.results.fetch('manifests').pluck('path')
    end
  end

  test 'an explicit directory colliding with a file requires extraction' do
    io = StringIO.new
    Gem::Package::TarWriter.new(io) do |tar|
      tar.add_file_simple('a/package.json', 0644, 2) { |f| f.write('{}') }
      tar.mkdir('b/package.json/', 0755)
    end
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'download')
      File.binwrite(path, ActiveSupport::Gzip.compress(io.string))
      assert_raises(ArchiveEntries::NeedsExtraction) do
        ArchiveEntries.new(path, Job::MAX_EXTRACTED_SIZE).each { |_, _| }
      end
    end
  end

  test 'repeated files after root stripping still stream with the last contents' do
    body = tar_with('a/package.json' => '{}', 'b/package.json' => '{"dependencies":{"debug":"^4"}}')
    stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))
    @job.expects(:extract_archive).never
    @job.perform_dependency_parsing
    manifests = @job.reload.results.fetch('manifests')
    assert_equal ['package.json'], manifests.pluck('path')
    assert_equal ['debug'], manifests.first['dependencies'].pluck('name')
  end

  def extracted_paths(body)
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'download')
      File.binwrite(path, body)
      destination = File.join(dir, 'archive')
      Job.new.extract_archive(path, destination)
      Bibliothecary.analyse(destination).pluck(:path)
    end
  end

  test 'streams a manifest with a split ustar path after a full block' do
    path = "#{'a' * 96}/package.json"
    body = tar_with('pkg/assets/data' => 'x' * 512, "pkg/#{path}" => '{}')
    stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))
    @job.expects(:extract_archive).never

    @job.perform_dependency_parsing

    assert_equal 'complete', @job.status
    assert_equal [path], @job.reload.results.fetch('manifests').pluck('path')
  end

  test 'a space at the end of an archive name does not turn it into a manifest' do
    body = tar_with('pkg/package.json ' => '{}', 'pkg/sub/package.json' => '{}')
    stub_request(:get, @job.url).to_return(body: ActiveSupport::Gzip.compress(body))
    @job.expects(:extract_archive).never
    @job.perform_dependency_parsing
    assert_equal 'complete', @job.status
    assert_equal ['sub/package.json'], @job.reload.results.fetch('manifests').pluck('path')
  end

  test 'retains long manifest paths stored in extended archive headers' do
    path = "#{'a' * 120}/#{'b' * 120}/package.json"
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'pkg', path)
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, '{}')
      body = IO.popen(['bsdtar', '--format', 'pax', '-czf', '-', '-C', dir, "pkg/#{path}"], 'rb', &:read)
      stub_request(:get, @job.url).to_return(body: body)
      @job.perform_dependency_parsing
      assert_equal 'complete', @job.status
      assert_equal [path], @job.reload.results.fetch('manifests').pluck('path')
    end
  end

  test 'extraction skips dependency files below the stripped archive root' do
    files = %w[package.json node_modules/lib/index.js app/bower_components/lib/index.js].to_h do |path|
      ["node_modules/#{path}", '{}']
    end
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'download')
      File.binwrite(path, ActiveSupport::Gzip.compress(tar_with(files)))
      destination = File.join(dir, 'archive')
      @job.extract_archive(path, destination)

      assert File.file?(File.join(destination, 'package.json'))
      assert_empty Dir.glob('**/index.js', base: destination)
    end
  end

  test 'parses a project manifest hardlinked to an ignored dependency' do
    Dir.mktmpdir do |dir|
      target = 'pkg/node_modules/lib/package.json'
      FileUtils.mkdir_p(File.dirname(File.join(dir, target)))
      File.write(File.join(dir, target), '{"dependencies":{"debug":"^4"}}')
      File.link(File.join(dir, target), File.join(dir, 'pkg/package.json'))
      body = IO.popen(['bsdtar', '-czf', '-', '-C', dir, target, 'pkg/package.json'], 'rb', &:read)
      stub_request(:get, @job.url).to_return(body: body)

      @job.perform_dependency_parsing
      assert_equal 'complete', @job.status
      assert_equal ['package.json'], @job.results['manifests'].pluck('path')
      assert_equal ['debug'], @job.results['manifests'].first['dependencies'].pluck('name')
    end
  end

  test 'archive parsing skips nested dependency directories but keeps project manifests' do
    files = %w[
      frontend/package.json
      frontend/node_modules/debug/package.json
      app/ui/bower_components/jquery/package.json
      my_node_modules/package.json
      test/fixtures/package.json
    ].to_h { |path| ["pkg/#{path}", '{"dependencies":{"debug":"^4"}}'] }
    stub_request(:get, @job.url).to_return(status: 200, body: ActiveSupport::Gzip.compress(tar_with(files)))

    @job.perform_dependency_parsing

    assert_equal 'complete', @job.status
    assert_equal %w[frontend/package.json my_node_modules/package.json test/fixtures/package.json],
      @job.reload.results['manifests'].pluck('path').sort
  end

  should 'not parse through symlinks in an archive' do
    Tempfile.create(['outside', '.json']) do |outside|
      outside.write('{"dependencies":{"outside-secret":"1.0.0"}}')
      outside.flush

      io = StringIO.new
      Gem::Package::TarWriter.new(io) do |tar|
        tar.add_symlink('pkg/package.json', outside.path, 0644)
        tar.add_symlink('pkg/linked', File.dirname(outside.path), 0755)
        tar.add_file_simple('pkg/docs/README.md', 0644, 4) { |f| f.write('docs') }
        tar.add_file_simple('pkg/.github/SECURITY.md', 0644, 4) { |f| f.write('help') }
        tar.add_file_simple('pkg/Gemfile', 0644, 10) { |f| f.write("gem 'rake'") }
      end

      job = Job.create(url: 'https://example.com/pkg.tgz')
      stub_request(:get, job.url).to_return(status: 200, body: ActiveSupport::Gzip.compress(io.string))
      job.perform_dependency_parsing

      assert_equal 'complete', job.status
      assert_equal ['Gemfile'], job.results['manifests'].map { |m| m['path'] }
      assert_equal %w[.github/SECURITY.md Gemfile docs/README.md], job.results.fetch('metadata_paths')
    end
  end

  def tar_with(files)
    io = StringIO.new
    Gem::Package::TarWriter.new(io) do |tar|
      files.each { |name, content| tar.add_file_simple(name, 0644, content.bytesize) { |f| f.write(content) } }
    end
    io.string
  end

  def with_limit(name, bytes)
    original = Job.const_get(name)
    Job.send(:remove_const, name)
    Job.const_set(name, bytes)
    yield
  ensure
    Job.send(:remove_const, name)
    Job.const_set(name, original)
  end

  context 'fast_parse?' do
    should 'quickly parse a json file' do
      @job.url = 'https://raw.githubusercontent.com/ecosyste-ms/digest/main/package.json'
      assert @job.fast_parse?
    end
  
    should 'quickly parse a Gemfile' do
      @job.url = 'https://raw.githubusercontent.com/ecosyste-ms/parser/main/Gemfile'
      assert @job.fast_parse?
    end

    should 'not quickly parse a zip file' do
      @job.url = 'https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip'
      refute @job.fast_parse?
    end
  end

  context 'existing results' do
    [nil, 'a' * 40].each do |revision|
      should "reparse archives with #{revision ? 'a different' : 'no'} parser revision" do
        chart = "apiVersion: v2\nname: demo\nversion: 0.1.0\ndependencies:\n  - name: redis\n    version: 1.2.3\n"
        archive = ActiveSupport::Gzip.compress(tar_with('app/Chart.yaml' => chart))
        stub_request(:get, @job.url).to_return(status: 200, body: archive)
        Job.create!(url: @job.url, sha256: Digest::SHA256.hexdigest(archive), status: 'complete',
                    parser_revision: revision, results: { manifests: [] })

        ParseDependenciesWorker.new.perform(@job.id)

        assert_equal ['Chart.yaml'], @job.reload.results.fetch('manifests').pluck('path')
        assert_equal Job::PARSER_REVISION, @job.parser_revision
      end
    end

    should 'reuse existing results' do
      @existing_job = Job.create(
        parser_revision: Job::PARSER_REVISION,
        url: 'https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip',
        sidekiq_id: '123',
        ip: '123.456.78.9',
        sha256: '826d05d1869c3aa66dce47e6f79fc6800f72d34b706adba1eecd0d2d5e98e17b',
        status: 'complete')
      
      stub_request(:get, "https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip")
        .to_return({ status: 200, body: file_fixture('main.zip') })

      @job.expects(:parse_dependencies).never

      @job.perform_dependency_parsing
      assert_equal @job.results, @existing_job.results
      assert_equal Job::PARSER_REVISION, @job.reload.parser_revision
    end

    should 'not reuse existing results that errored' do
      @existing_job = Job.create(
        parser_revision: Job::PARSER_REVISION,
        url: 'https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip',
        sidekiq_id: '123',
        ip: '123.456.78.9',
        sha256: '826d05d1869c3aa66dce47e6f79fc6800f72d34b706adba1eecd0d2d5e98e17b',
        status: 'error')
      
      stub_request(:get, "https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip")
        .to_return({ status: 200, body: file_fixture('main.zip') })

      @job.expects(:parse_dependencies).once

      @job.perform_dependency_parsing
    end
  end
end
