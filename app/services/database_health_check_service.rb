# frozen_string_literal: true

class DatabaseHealthCheckService
  HEALTH_CHECK_KEY = "health_check"

  class CheckError < StandardError
    attr_reader :database

    def initialize(database, cause_error)
      @database = database
      super("Database health check failed for #{database} (#{cause_error.class}: #{cause_error.message})")
    end
  end

  def call
    active_connection_pools.each do |pool|
      verify_pool(pool)
    end
  end

  private

  def active_connection_pools
    pools = [ApplicationRecord.connection_pool]

    if solid_queue_active?
      pools << SolidQueue::Record.connection_pool
    end

    if solid_cache_active?
      SolidCache::Record.each_shard do
        pools << SolidCache::Record.connection_pool
      end
    end

    pools.uniq
  end

  def solid_queue_active?
    defined?(SolidQueue) &&
      (ActiveJob::Base.queue_adapter.is_a?(ActiveJob::QueueAdapters::SolidQueueAdapter) ||
        SolidQueue.connects_to.present?)
  end

  def solid_cache_active?
    defined?(SolidCache::Store) && Rails.cache.is_a?(SolidCache::Store)
  end

  def verify_pool(pool)
    pool.with_connection do |connection|
      connection.select_value("SELECT 1")
      write_health_check(connection)
    end
  rescue => e
    raise CheckError.new(pool.db_config.name, e)
  end

  def write_health_check(connection)
    table = connection.quote_table_name(ActiveRecord::Base.internal_metadata_table_name)
    key_col = connection.quote_column_name("key")
    value_col = connection.quote_column_name("value")
    created_at_col = connection.quote_column_name("created_at")
    updated_at_col = connection.quote_column_name("updated_at")

    now = Time.current.utc
    quoted_key = connection.quote(HEALTH_CHECK_KEY)
    quoted_value = connection.quote(now.iso8601(6))
    quoted_now = connection.quote(now)

    sql = <<~SQL.squish
      INSERT INTO #{table} (#{key_col}, #{value_col}, #{created_at_col}, #{updated_at_col})
      VALUES (#{quoted_key}, #{quoted_value}, #{quoted_now}, #{quoted_now})
      ON CONFLICT (#{key_col}) DO UPDATE
      SET #{value_col} = excluded.#{value_col}, #{updated_at_col} = excluded.#{updated_at_col}
    SQL

    connection.exec_update(sql, "Health Check Write")
  end
end
