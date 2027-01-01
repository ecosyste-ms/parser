class GithubTreeEntries
  MAX_FILES = 25
  ARCHIVE = %r{\Ahttps://codeload\.github\.com/([\w.-]+/[\w.-]+)/tar\.gz/refs/heads/.+\z}

  def self.repository_id(header, url)
    secret = ENV["PARSER_TREE_SECRET"].presence
    return unless secret && header.present? && ARCHIVE.match?(url)

    id, timestamp, signature = header.split(":", 3)
    return if (Time.now.to_i - timestamp.to_i).abs > 5.minutes
    return unless id&.match?(/\A\d+\z/)

    expected = OpenSSL::HMAC.hexdigest("SHA256", secret, "job:#{id}:#{timestamp}:#{url}")
    id.to_i if ActiveSupport::SecurityUtils.secure_compare(expected, signature.to_s)
  end

  def initialize(job, repository_id)
    @job = job
    @repository_id = repository_id
    @count = @bytes = 0
  end

  def each
    tree = fetch_tree
    files = tree.fetch("tree")
    paths = files.pluck("path")
    raise Job::DownloadError, "duplicate paths" unless paths.uniq.size == paths.size
    raise Job::DownloadLimitError, "too many manifests" if Bibliothecary.identify_manifests(paths).size > MAX_FILES

    files.each do |file|
      yield file.fetch("path"), -> { download(file, tree.fetch("commit")) }
    end
  end

  def fetch_tree
    secret = ENV["PARSER_TREE_SECRET"].presence
    raise Job::DownloadError, "tree fallback disabled" unless secret

    response = Faraday.get("https://repos.ecosyste.ms/internal/github_trees/#{@repository_id}") do |req|
      timestamp = Time.now.to_i
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, "tree:#{@repository_id}:#{timestamp}")
      req.headers["X-Tree-Signature"] = "#{timestamp}:#{signature}"
      req.options.timeout = 20
    end
    raise Job::DownloadError, "tree unavailable" unless response.status == 200

    data = JSON.parse(response.body)
    unless data["complete"] == true && data["url"] == @job.url &&
           data.fetch("commit").match?(/\A[0-9a-f]{40}\z/) && data["tree"].is_a?(Array)
      raise Job::DownloadError, "unexpected tree"
    end
    data
  end

  def download(file, commit)
    size = file.fetch("size")
    @count += 1
    @bytes += size
    if @count > MAX_FILES || size > Job::INLINE_MAX_SIZE || @bytes > Job::MAX_DOWNLOAD_SIZE
      raise Job::DownloadLimitError, "manifest download limit exceeded"
    end

    repo = ARCHIVE.match(@job.url)[1]
    path = file.fetch("path").split("/").map { |part| CGI.escapeURIComponent(part) }.join("/")
    url = "https://raw.githubusercontent.com/#{repo}/#{commit}/#{path}"
    contents = StringIO.new("".b)
    digest = Digest::SHA1.new.update("blob #{size}\0")
    response = @job.fetch(url, contents, digest: digest, timeout: Job::DOWNLOAD_TIMEOUT, max_size: [size, 1].max)
    unless response.code == 200 && response.return_code == :ok && contents.size == size && digest.hexdigest == file.fetch("sha")
      raise Job::DownloadError, "incomplete GitHub blob"
    end
    contents.string
  end
end
