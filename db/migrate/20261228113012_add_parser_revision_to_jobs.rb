class AddParserRevisionToJobs < ActiveRecord::Migration[8.1]
  def change
    add_column :jobs, :parser_revision, :string
  end
end
