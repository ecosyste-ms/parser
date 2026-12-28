class AddCreatedAtIndexToJobs < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :jobs, :created_at, algorithm: :concurrently
  end

  def down
    remove_index :jobs, :created_at, algorithm: :concurrently
  end
end
