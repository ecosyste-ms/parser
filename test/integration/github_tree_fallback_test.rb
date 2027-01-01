require "test_helper"

class GithubTreeFallbackTest < ActionDispatch::IntegrationTest
  setup do
    freeze_time
    @now = Time.now.to_i
    @old_secret = ENV["PARSER_TREE_SECRET"]
    ENV["PARSER_TREE_SECRET"] = "test-key"
    @url = "https://codeload.github.com/example/project/tar.gz/refs/heads/main"
    @commit = "a" * 40
    @body = '{"dependencies":{"react":"18"}}'
    @tree_url = "https://repos.ecosyste.ms/internal/github_trees/42"
    @raw = "https://raw.githubusercontent.com/example/project/#{@commit}"
    stub_request(:get, @url).to_timeout
  end

  teardown { ENV["PARSER_TREE_SECRET"] = @old_secret }

  def sign(message)
    OpenSSL::HMAC.hexdigest("SHA256", "test-key", message)
  end

  def submit(signature = sign("job:42:#{@now}:#{@url}"))
    Sidekiq::Testing.inline! do
      post api_v1_jobs_path, params: { url: @url }, headers: { "X-Repository-Tree" => "42:#{@now}:#{signature}" }
    end
    assert_response :found
    follow_redirect!
    response.parsed_body
  end

  def stub_tree(paths, complete: true)
    tree = paths.map do |path|
      { path: path, size: @body.bytesize, sha: Digest::SHA1.hexdigest("blob #{@body.bytesize}\0#{@body}") }
    end
    stub_request(:get, @tree_url).with(headers: { "X-Tree-Signature" => "#{@now}:#{sign("tree:42:#{@now}")}" })
      .to_return(body: { url: @url, commit: @commit, complete: complete, tree: tree }.to_json)
  end

  test "a timed out archive retains distinct nested manifests at one commit" do
    stub_tree(["web app/package.json", "lib/package.json", "README.md"])
    stub_request(:get, "#{@raw}/web%20app/package.json").to_return(body: @body)
    stub_request(:get, "#{@raw}/lib/package.json").to_return(body: @body)
    job = submit
    assert_equal "complete", job["status"], job["results"].inspect
    assert_nil job["sha256"]
    assert_equal ["lib/package.json", "web app/package.json"], job.dig("results", "manifests").pluck("path")
  end

  test "a corrupt blob cannot produce partial results" do
    stub_tree(["a/package.json", "b/package.json"])
    stub_request(:get, "#{@raw}/a/package.json").to_return(body: @body)
    stub_request(:get, "#{@raw}/b/package.json").to_return(body: @body.sub("18", "19"))
    job = submit
    assert_equal "error", job["status"]
    assert_match "incomplete GitHub blob", job.dig("results", "error")
    assert_nil job.dig("results", "manifests")
  end

  test "an oversized manifest set stops before fetching files" do
    stub_tree(26.times.map { |n| "#{n}/package.json" })
    assert_match "too many manifests", submit.dig("results", "error")
  end

  test "enforces the fetch limit even when discovery misses manifests" do
    Bibliothecary.stubs(:identify_manifests).returns([])
    stub_tree(26.times.map { |n| "#{n}/package.json" })
    raw = stub_request(:get, %r{\Ahttps://raw\.githubusercontent\.com/}).to_return(body: @body)
    assert_match "manifest download limit exceeded", submit.dig("results", "error")
    assert_requested raw, times: 25
  end

  test "a size rejection can recover without an archive digest" do
    Job.any_instance.stubs(:download_file).raises(Job::DownloadLimitError, "download larger than limit")
    stub_tree(["package.json"])
    stub_request(:get, "#{@raw}/package.json").to_return(body: @body)
    job = submit
    assert_equal "complete", job["status"]
    assert_nil job["sha256"]
  end

  test "an unavailable tree produces no replacement manifest list" do
    stub_request(:get, @tree_url).to_return(status: 422)
    job = submit
    assert_equal "error", job["status"]
    assert_nil job.dig("results", "manifests")
  end

  test "a signature for another URL cannot trigger the fallback" do
    assert_equal "error", submit(sign("job:42:#{@now}:other"))["status"]
    assert_not_requested :get, @tree_url
  end

  test "a signed branch named like a manifest bypasses inline parsing" do
    @url = @url.sub(/main$/, "deps/package.json")
    archive = stub_request(:get, @url).to_timeout
    stub_tree(["README.md"])
    job = submit
    assert_equal "complete", job["status"]
    assert_equal [], job.dig("results", "manifests")
    assert_requested archive, times: 1
  end

  test "an incomplete tree cannot signal deletion of all manifests" do
    stub_tree([], complete: false)
    job = submit
    assert_equal "error", job["status"]
    assert_nil job.dig("results", "manifests")
  end

  test "expired and disabled signatures fall back to normal archive handling" do
    travel 6.minutes do
      assert_equal "error", submit["status"]
    end
    ENV.delete("PARSER_TREE_SECRET")
    assert_equal "error", submit["status"]
    assert_not_requested :get, @tree_url
  end

  test "a missing branch does not trigger the fallback" do
    stub_request(:get, @url).to_return(status: 404)
    assert_equal "error", submit["status"]
    assert_not_requested :get, @tree_url
  end
end
