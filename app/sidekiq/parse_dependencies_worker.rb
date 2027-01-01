class ParseDependenciesWorker
  include Sidekiq::Worker
  include Sidekiq::Status::Worker

  def perform(job_id, repository_id = nil)
    Job.find_by_id(job_id)&.perform_dependency_parsing(repository_id: repository_id)
  end
end
