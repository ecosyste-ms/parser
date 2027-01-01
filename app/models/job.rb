class Job < ApplicationRecord
  class DownloadError < StandardError; end

  class DownloadLimitError < DownloadError; end

  class ExtractError < StandardError; end

  FINISHED_STATUSES = ["complete", "error"]
  PARSER_REVISION = Bundler.locked_gems.dependencies.fetch("ecosystems-bibliothecary").source.revision
  ARCHIVE_MIME_TYPES = ["application/zip", "application/java-archive", "application/gzip"]
  DOWNLOAD_TIMEOUT = 20
  INLINE_TIMEOUT = 10
  INLINE_MAX_SIZE = 10.megabytes
  MAX_DOWNLOAD_SIZE = 90.megabytes
  MAX_EXTRACTED_SIZE = 1.gigabyte
  MAX_REDIRECTS = 5
  REDIRECT_CODES = [301, 302, 303, 307, 308]
  DENIED_RANGES = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
    192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4
    ::/128 ::1/128 64:ff9b::/96 fc00::/7 fe80::/10 ff00::/8
  ].map { |range| IPAddr.new(range) }

  validates_presence_of :url

  scope :status, ->(status) { where(status: status) }

  def self.clean_up
    expired = status(FINISHED_STATUSES).where('created_at < ?', 1.week.ago)
    loop do
      ids = expired.order(:created_at).limit(1_000).pluck(:id)
      break if ids.empty?

      expired.where(id: ids).delete_all
    end
  end

  def self.check_statuses
    Job.where(status: ["queued", "working"]).select(:id, :status, :sidekiq_id).find_each do |job|
      job.check_status(refresh: false)
    end
  end

  def check_status(refresh: true)
    return if sidekiq_id.blank?
    return if finished?
    current_status = fetch_status.to_s
    if current_status != status
      Job.where(id: id, status: status).update_all(status: current_status, updated_at: Time.current)
    end
    # The worker may have finished before Sidekiq reports the change.
    reload if refresh
  end

  def fetch_status
    Sidekiq::Status.status(sidekiq_id).presence || 'error'
  end

  def finished?
    FINISHED_STATUSES.include?(status)
  end

  def submit(repository_id: nil)
    inline = repository_id.nil? && url.present? && fast_parse?
    self.sidekiq_id = SecureRandom.hex(12) unless inline
    return false unless save

    Job.current_transaction.after_commit do
      inline ? perform_dependency_parsing(inline: true) : parse_dependencies_async(repository_id)
    end
    true
  end

  def parse_dependencies_async(repository_id = nil)
    update!(sidekiq_id: SecureRandom.hex(12)) if sidekiq_id.blank?
    jid = ParseDependenciesWorker.set(jid: sidekiq_id).perform_async(*[id, repository_id].compact)
  ensure
    # A worker may already have finished when the Redis acknowledgement is lost.
    if !jid && sidekiq_id
      Job.where(id: id, status: 'pending', sidekiq_id: sidekiq_id).update_all(sidekiq_id: nil)
    end
  end

  def fast_parse?
    # TODO check size (head request)
    return true if single_parsable_file? 
  end

  # inline runs inside the web request, so anything slow, large or archived
  # is handed to the worker instead.
  def perform_dependency_parsing(inline: false, repository_id: nil)
    sha256, results = DownloadFile.open(memory: !inline) do |file, dir|
      limits = inline ? { timeout: INLINE_TIMEOUT, max_size: INLINE_MAX_SIZE } : {}
      begin
        sha256 = download_file(file, **limits)
      rescue DownloadLimitError
        raise unless repository_id && !inline

        file.close
        break [nil, parse_github_tree(repository_id)]
      end
      path = file.path
      content_type = mime_type(path)
      archive = ARCHIVE_MIME_TYPES.include?(content_type)
      return parse_dependencies_async if inline && archive

      # Single file results depend on the URL's filename.
      if archive && (existing_job = Job.find_by(sha256: sha256, status: 'complete', parser_revision: PARSER_REVISION))
        results = existing_job.results
      else
        results = Timeout.timeout(5.minutes) { parse_dependencies(path, dir, content_type) }
      end
      [sha256, results]
    end
    update!(results: results, status: 'complete', sha256: sha256, parser_revision: PARSER_REVISION)
  rescue => e
    return parse_dependencies_async if inline && e.is_a?(DownloadLimitError)
    update(results: {error: e.inspect}, status: 'error')
  end

  def parse_github_tree(repository_id)
    entries = GithubTreeEntries.new(self, repository_id)
    manifests = Timeout.timeout(5.minutes) { Bibliothecary.analyse_entries(entries) }
    files = manifests.map { |manifest| normalize_manifest(manifest) }
    if files.any? { |file| file[:success] == false || !file[:dependencies].is_a?(Array) }
      raise DownloadError, "incomplete manifest parse"
    end
    { manifests: files }
  end

  def parse_dependencies(path, dir, content_type = mime_type(path))
    case content_type
    when *ARCHIVE_MIME_TYPES
      results, metadata_paths = analyse_archive(path, File.join(dir, 'archive'))
    when "text/plain", "application/json" # TODO there will be other mime types that need to be supported here
      results = Bibliothecary.analyse_file(basename, File.read(path))
    else
      results = []
    end

    { manifests: results.map{|m| normalize_manifest(m) }, metadata_paths: metadata_paths }.compact
  end

  def analyse_archive(path, destination)
    entries = ArchiveEntries.new(path, MAX_EXTRACTED_SIZE)
    manifests = Bibliothecary.analyse_entries(entries)
    [manifests, entries.metadata_paths]
  rescue ArchiveEntries::NeedsExtraction
    metadata_paths = extract_archive(path, destination)
    [Bibliothecary.analyse(destination), metadata_paths]
  end

  def extract_archive(path, destination)
    exclusions = Bibliothecary.configuration.ignored_dir_names.flat_map { |name| ["--exclude", "*/#{name}/*"] }
    unless unpack_archive(path, destination, exclusions)
      # A kept hardlink can refer to an excluded file.
      FileUtils.remove_entry(destination)
      unpack_archive(path, destination, [])
    end

    # symlinks could point the parser at files outside the archive
    files = Dir.glob("**/*", File::FNM_DOTMATCH, base: destination)
    files.select! do |entry|
      full_path = File.join(destination, entry)
      stat = File.lstat(full_path)
      File.delete(full_path) if stat.symlink?
      stat.file?
    end
    ArchiveEntries.metadata_paths(files)
  end

  # Count the full tar stream before filtering. rlimit_fsize covers sparse entries.
  def unpack_archive(path, destination, exclusions)
    FileUtils.mkdir(destination)

    IO.popen(["bsdtar", "-cf", "-", "@#{path}"], "rb", err: File::NULL) do |source|
      command = ["bsdtar", *exclusions, "--strip-components=1", "-xf", "-", "-C", destination]
      IO.popen(command, "wb", err: File::NULL, rlimit_fsize: MAX_EXTRACTED_SIZE) do |sink|
        copied = IO.copy_stream(source, sink, MAX_EXTRACTED_SIZE)
        if copied == MAX_EXTRACTED_SIZE && !source.eof?
          raise ExtractError, "archive unpacks to more than #{MAX_EXTRACTED_SIZE} bytes"
        end
      rescue Errno::EPIPE
        # extractor exited early; its exit status is checked below
      end
      raise ExtractError, "archive contains a file larger than #{MAX_EXTRACTED_SIZE} bytes" if $?.signaled?
      $?.success?
    end
  end

  def normalize_manifest(manifest)
    manifest_hash = manifest.is_a?(Hash) ? manifest.dup : manifest.to_h
    manifest_hash.transform_keys!{ |key| key == :platform ? :ecosystem : key }

    dependencies = manifest_hash[:dependencies]
    if dependencies.is_a?(Array)
      dependencies = dependencies.map do |dep|
        if dep.is_a?(Bibliothecary::Dependency)
          dependency_to_hash(dep)
        else
          dep
        end
      end
    end

    {
      ecosystem: manifest_hash[:ecosystem],
      path: manifest_hash[:path],
      dependencies: dependencies,
      kind: manifest_hash[:kind],
      success: manifest_hash[:success],
      related_paths: manifest_hash[:related_paths]
    }
  end

  def dependency_to_hash(dep)
    hash = {
      name: dep.name,
      requirement: dep.requirement,
      type: dep.type || "runtime"
    }

    hash[:local] = dep.local unless dep.local.nil?

    hash
  end

  def download_file(file, timeout: DOWNLOAD_TIMEOUT, max_size: MAX_DOWNLOAD_SIZE)
    target = url
    response = nil
    digest = Digest::SHA256.new
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout

    (MAX_REDIRECTS + 1).times do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise DownloadLimitError, "download timed out" if remaining <= 0
      response = fetch(target, file, digest: digest, timeout: remaining, max_size: max_size)
      raise DownloadLimitError, "download timed out" if response.timed_out?
      break unless REDIRECT_CODES.include?(response.code)
      location = response.headers && response.headers["Location"]
      raise DownloadError, "redirect without a location" if location.blank?
      target = URI.join(target, Array(location).last).to_s
    end

    raise DownloadError, "too many redirects" if REDIRECT_CODES.include?(response.code)
    raise DownloadError, "unexpected response #{response.code}" unless response.code == 200
    raise DownloadError, "incomplete download: #{response.return_code}" unless response.return_code == :ok

    digest.hexdigest
  end

  # Redirects are followed by the caller so every hop gets the same checks.
  def fetch(target, file, digest:, timeout:, max_size:)
    uri = URI.parse(target)
    raise DownloadError, "unsupported url" unless uri.is_a?(URI::HTTP) && uri.hostname.present?

    options = { followlocation: false, timeout_ms: (timeout * 1000).ceil, maxfilesize: max_size }
    pinned = public_addresses(uri.hostname)
    # pin the checked addresses so curl cannot re-resolve to a different one
    resolve_list = Ethon::Curl.slist_append(nil, "#{uri.hostname}:#{uri.port}:#{pinned.join(',')}") if pinned
    options[:resolve] = resolve_list if resolve_list

    size = 0
    request = Typhoeus::Request.new(uri.to_s, options)
    request.on_body do |chunk, streamed|
      next unless streamed.code == 200
      size += chunk.bytesize
      next :abort if size > max_size
      digest.update(chunk)
      file.write(chunk)
    end
    response = request.run

    if size > max_size || (response.code == 200 && response.return_code == :filesize_exceeded)
      raise DownloadLimitError, "download larger than #{max_size} bytes"
    end
    response
  ensure
    Ethon::Curl.slist_free_all(resolve_list) if resolve_list
  end

  # Returns the addresses to pin for a hostname, nil for an IP literal.
  def public_addresses(host)
    literal = begin
      IPAddr.new(host)
    rescue IPAddr::InvalidAddressError
      nil
    end

    addresses = literal ? [literal.to_s] : resolve_host(host)
    raise DownloadError, "could not resolve #{host}" if addresses.empty?
    raise DownloadError, "address not allowed" if addresses.any? { |address| denied_address?(address) }

    return nil if literal
    addresses.map { |address| address.include?(":") ? "[#{address}]" : address }
  end

  def resolve_host(host)
    Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
  end

  def denied_address?(address)
    ip = IPAddr.new(address.split("%").first)
    ip = ip.native if ip.ipv4_mapped?
    DENIED_RANGES.any? { |range| range.include?(ip) }
  end

  def mime_type(path)
    IO.popen(
      ["file", "--brief", "--mime-type", path],
      in: :close, err: :close
    ) { |io| io.read.chomp }
  end

  def single_parsable_file?
    Bibliothecary.identify_manifests([basename]).any?
  end

  def basename
    File.basename(url)
  end

  def self.formats
    {
      actions: [
        "action.yml",
        "action.yaml",
        ".github/workflows/*.yml",
        ".github/workflows/*.yaml",
        ".github/workflows/actions.lock",
      ],
      asdf: [
        ".tool-versions"
      ],
      bentoml: [
        "bentofile.yaml"
      ],
      bower: [
        "bower.json"
      ],
      buf: [
        "buf.yaml",
        "buf.lock"
      ],
      cargo: [
        "Cargo.toml",
        "Cargo.lock"
      ],
      carthage: [
        "Cartfile",
        "Cartfile.private",
        "Cartfile.resolved"
      ],
      clojars: [
        "project.clj"
      ],
      cocoapods: [
        "Podfile",
        "Podfile.lock",
        "*.podspec",
        "*.podspec.json"
      ],
      cog: [
        "cog.yaml"
      ],
      conan: [
        "conanfile.txt",
        "conanfile.py",
        "conan.lock"
      ],
      conda: [
        "environment.yml",
        "environment.yaml",
        "conda-lock.yml",
      ],
      cpan: [
        "META.json",
        "META.yml"
      ],
      cran: [
        "DESCRIPTION",
        "renv.lock"
      ],
      cyclonedx: [
        "cyclonedx.xml",
        "cyclonedx.json",
        "*.cdx.xml",
        "*.cdx.json"
      ],
      docker: [
        "Dockerfile",
        "docker-compose*.yml",
        "docker-compose*.yaml",
        "compose.yml",
        "compose.yaml",
        "Dockerfile.*",
      ],
      dub: [
        "dub.json",
        "dub.sdl"
      ],
      dvc: [
        "dvc.yaml"
      ],
      elm: [
        "elm-package.json",
        "elm_dependencies.json",
        "elm-stuff/exact-dependencies.json",
        "elm.json"
      ],
      git: [
        ".gitmodules"
      ],
      go: [
        "glide.yaml",
        "glide.lock",
        "Godeps",
        "Godeps/Godeps.json",
        "vendor/manifest",
        "vendor/vendor.json",
        "Gopkg.toml",
        "Gopkg.lock",
        "go.mod",
        "go.sum",
        "go-resolved-dependencies.json"
      ],
      hackage: [
        "*.cabal",
        "cabal.config",
        "stack.yaml.lock"
      ],
      haxelib: [
        "haxelib.json"
      ],
      helm: [
        "Chart.yaml",
        "Chart.lock",
        "requirements.yaml",
        "requirements.lock"
      ],
      hex: [
        "mix.exs",
        "mix.lock"
      ],
      homebrew: [
        "Brewfile",
        "Brewfile.lock.json"
      ],
      julia: [
        "REQUIRE"
      ],
      luarocks: [
        "*.rockspec"
      ],
      maven: [
        "pom.xml",
        "ivy.xml",
        "build.gradle",
        "build.gradle.kts",
        "gradle-dependencies-q.txt",
        "maven-resolved-dependencies.txt",
        "sbt-update-full.txt",
        "maven-dependency-tree.txt",
        "maven-dependency-tree.dot",
        "gradle.lockfile",
        "verification-metadata.xml"
      ],
      meteor: [
        "versions.json"
      ],
      mlflow: [
        "MLmodel"
      ],
      nimble: [
        "*.nimble"
      ],
      npm: [
        "package.json",
        "package-lock.json",
        "npm-shrinkwrap.json",
        "yarn.lock",
        "bun.lock",
        "npm-ls.json",
        "pnpm-lock.yaml"
      ],
      nuget: [
        "packages.config",
        "packages.lock.json",
        "Project.json",
        "Project.lock.json",
        "*.nuspec",
        "paket.lock",
        "*.csproj",
        "project.assets.json",
        "*.deps.json",
        "*.vbproj",
        "*.fsproj",
        "Directory.Packages.props"
      ],
      ollama: [
        "Modelfile"
      ],
      packagist: [
        "composer.json",
        "composer.lock"
      ],
      "pre-commit": [
        ".pre-commit-config.yaml",
        "prek.toml"
      ],
      pub: [
        "pubspec.yaml",
        "pubspec.lock"
      ],
      pypi: [
        "setup.py",
        "req*.txt",
        "req*.pip",
        "requirements/*.txt",
        "requirements/*.pip",
        "requirements.frozen",
        "pip-resolved-dependencies.txt",
        "pip-dependency-graph.json",
        "Pipfile",
        "Pipfile.lock",
        "pyproject.toml",
        "poetry.lock",
        "pylock*.toml",
        "pdm.lock",
        "uv.lock",
        "requirements.yaml",
        "requirements.lock"
      ],
      rubygems: [
        "Gemfile",
        "Gemfile.lock",
        "gems.rb",
        "gems.locked",
        "*.gemspec"
      ],
      shards: [
        "shard.yml",
        "shard.lock"
      ],
      swiftpm: [
        "Package.swift",
        "Package.resolved"
      ],
      vcpkg: [
        "vcpkg.json",
        "_generated-vcpkg-list.json"
      ],
    }
  end
end
