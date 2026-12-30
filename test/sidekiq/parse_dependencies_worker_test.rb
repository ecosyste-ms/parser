require "test_helper"

class ParseDependenciesWorkerTest < ActiveSupport::TestCase
  test 'rejects an oversized Content-Length before receiving the body' do
    WebMock.disable_net_connect!(allow_localhost: true)
    server = TCPServer.new('127.0.0.1', 0)
    job = Job.create!(url: "http://127.0.0.1:#{server.addr[1]}/main.tar.gz")
    Job.any_instance.stubs(:public_addresses).returns(nil)
    sender = Thread.new do
      client = server.accept
      client.gets("\r\n\r\n")
      client.write("HTTP/1.1 200 OK\r\nContent-Length: #{51.megabytes}\r\n\r\n")
    ensure
      client&.close
    end

    ParseDependenciesWorker.new.perform(job.id)

    assert_equal 'error', job.reload.status
    assert_match 'download larger than', job.results['error']
    assert_nil job.sha256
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
