require "test_helper"

class ParseDependenciesWorkerTest < ActiveSupport::TestCase
  test 'rejects an oversized Content-Length before receiving the body' do
    job = download_response("Content-Length: #{Job::MAX_DOWNLOAD_SIZE + 1}")

    assert_equal 'error', job.status
    assert_match 'download larger than', job.results['error']
    assert_nil job.sha256
  end

  test 'rejects a truncated HTTP 200 response even when the archive parses' do
    body = file_fixture('main.zip').binread
    job = download_response("Content-Length: #{body.bytesize + 1}", body)

    assert_equal 'error', job.status
    assert_match 'incomplete download', job.results['error']
    assert_nil job.sha256
  end

  test 'rejects a chunked response missing the terminating chunk' do
    body = file_fixture('main.zip').binread
    chunk = "#{body.bytesize.to_s(16)}\r\n#{body}\r\n"
    job = download_response('Transfer-Encoding: chunked', chunk)

    assert_equal 'error', job.status
    assert_match 'incomplete download', job.results['error']
    assert_nil job.sha256
  end

  def download_response(header, body = '')
    WebMock.disable_net_connect!(allow_localhost: true)
    server = TCPServer.new('127.0.0.1', 0)
    job = Job.create!(url: "http://127.0.0.1:#{server.addr[1]}/main.zip")
    Job.any_instance.stubs(:public_addresses).returns(nil)
    sender = Thread.new do
      client = server.accept
      client.gets("\r\n\r\n")
      client.write("HTTP/1.1 200 OK\r\n#{header}\r\n\r\n", body)
    ensure
      client&.close
    end

    ParseDependenciesWorker.new.perform(job.id)
    job.reload
  ensure
    sender&.kill
    server&.close
    WebMock.disable_net_connect!
  end

  test 'perform' do
    @job = Job.create(url: 'https://github.com/ecosyste-ms/digest/archive/refs/heads/main.zip')
    @job.expects(:perform_dependency_parsing).returns(true)
    Job.expects(:find_by_id).with(@job.id).returns(@job)
    job = ParseDependenciesWorker.new
    job.perform(@job.id)
  end
end
