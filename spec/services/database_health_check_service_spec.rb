# frozen_string_literal: true

require "rails_helper"

RSpec.describe DatabaseHealthCheckService do
  include ActiveSupport::Testing::TimeHelpers

  subject(:service) { described_class.new }

  describe "#call" do
    it "verifies connectivity and writes a health_check record to ar_internal_metadata" do
      freeze_time do
        service.call

        value = ApplicationRecord.connection_pool.with_connection do |connection|
          connection.select_value(
            "SELECT value FROM ar_internal_metadata WHERE key = #{connection.quote(described_class::HEALTH_CHECK_KEY)}"
          )
        end

        expect(value).to eq(Time.current.utc.iso8601(6))
      end
    end

    it "updates the existing health_check row in place across repeated calls" do
      first_time = Time.utc(2026, 12, 5, 10, 0, 0)
      second_time = Time.utc(2026, 12, 5, 10, 1, 0)

      travel_to(first_time) { service.call }
      travel_to(second_time) { service.call }

      rows = ApplicationRecord.connection_pool.with_connection do |connection|
        connection.select_values(
          "SELECT value FROM ar_internal_metadata WHERE key = #{connection.quote(described_class::HEALTH_CHECK_KEY)}"
        )
      end

      expect(rows).to eq([second_time.iso8601(6)])
    end

    context "when Solid Queue is configured on a separate database" do
      let(:queue_connection) { instance_double(ActiveRecord::ConnectionAdapters::SQLite3Adapter) }
      let(:queue_pool) do
        instance_double(
          ActiveRecord::ConnectionAdapters::ConnectionPool,
          db_config: instance_double(ActiveRecord::DatabaseConfigurations::DatabaseConfig, name: "queue")
        )
      end

      before do
        # Eagerly autoload SolidQueue::Record before stubbing SolidQueue.connects_to,
        # since its class body runs `connects_to(**SolidQueue.connects_to)` on load.
        allow(SolidQueue::Record).to receive(:connection_pool).and_return(queue_pool)
        allow(SolidQueue).to receive(:connects_to).and_return({database: {writing: :queue}})
        allow(queue_pool).to receive(:with_connection).and_yield(queue_connection)
        allow(queue_connection).to receive(:quote_table_name) { |name| %("#{name}") }
        allow(queue_connection).to receive(:quote_column_name) { |name| %("#{name}") }
        allow(queue_connection).to receive(:quote) { |val| "'#{val}'" }
        allow(queue_connection).to receive(:select_value).with("SELECT 1").and_return(1)
        allow(queue_connection).to receive(:exec_update).and_return(1)
      end

      it "verifies both primary and queue databases" do
        service.call

        expect(queue_connection).to have_received(:select_value).with("SELECT 1")
        expect(queue_connection).to have_received(:exec_update).with(
          a_string_including("INSERT INTO \"ar_internal_metadata\""),
          "Health Check Write"
        )
      end

      it "raises CheckError naming the queue database when a queue write fails" do
        allow(queue_connection).to receive(:exec_update)
          .and_raise(ActiveRecord::StatementInvalid, "SQLite3::FullException: database or disk is full")

        expect { service.call }.to raise_error(
          described_class::CheckError,
          /Database health check failed for queue.*database or disk is full/
        )
      end
    end

    context "when Solid Cache is active" do
      let(:cache_connection) { instance_double(ActiveRecord::ConnectionAdapters::SQLite3Adapter) }
      let(:cache_pool) do
        instance_double(
          ActiveRecord::ConnectionAdapters::ConnectionPool,
          db_config: instance_double(ActiveRecord::DatabaseConfigurations::DatabaseConfig, name: "cache")
        )
      end
      let(:solid_cache_store) { instance_double(SolidCache::Store) }

      before do
        allow(Rails).to receive(:cache).and_return(solid_cache_store)
        allow(solid_cache_store).to receive(:is_a?).with(SolidCache::Store).and_return(true)
        allow(SolidCache::Record).to receive(:each_shard).and_yield
        allow(SolidCache::Record).to receive(:connection_pool).and_return(cache_pool)
        allow(cache_pool).to receive(:with_connection).and_yield(cache_connection)
        allow(cache_connection).to receive(:quote_table_name) { |name| %("#{name}") }
        allow(cache_connection).to receive(:quote_column_name) { |name| %("#{name}") }
        allow(cache_connection).to receive(:quote) { |val| "'#{val}'" }
        allow(cache_connection).to receive(:select_value).with("SELECT 1").and_return(1)
        allow(cache_connection).to receive(:exec_update).and_return(1)
      end

      it "verifies the Solid Cache database" do
        service.call

        expect(cache_connection).to have_received(:select_value).with("SELECT 1")
        expect(cache_connection).to have_received(:exec_update).with(
          a_string_including("INSERT INTO \"ar_internal_metadata\""),
          "Health Check Write"
        )
      end

      it "raises CheckError naming the cache database when a cache write fails" do
        allow(cache_connection).to receive(:exec_update)
          .and_raise(ActiveRecord::StatementInvalid, "PG::DiskFull: ERROR: could not extend file: No space left on device")

        expect { service.call }.to raise_error(
          described_class::CheckError,
          /Database health check failed for cache.*No space left on device/
        )
      end
    end

    context "when Solid Cache is not active" do
      it "does not touch SolidCache::Record" do
        expect(SolidCache::Record).not_to receive(:each_shard)

        service.call
      end
    end

    context "when the primary database is unreachable" do
      before do
        allow(ApplicationRecord.connection_pool).to receive(:with_connection)
          .and_raise(ActiveRecord::ConnectionNotEstablished, "connection refused")
      end

      it "raises CheckError naming the primary database" do
        expect { service.call }.to raise_error(
          described_class::CheckError,
          /Database health check failed for primary.*connection refused/
        )
      end
    end

    context "when the primary database cannot accept writes" do
      before do
        connection = ApplicationRecord.connection_pool.lease_connection
        allow(connection).to receive(:exec_update)
          .and_raise(ActiveRecord::StatementInvalid, "PG::DiskFull: ERROR: No space left on device")
      end

      it "raises CheckError naming the primary database" do
        expect { service.call }.to raise_error(
          described_class::CheckError,
          /Database health check failed for primary.*No space left on device/
        )
      end
    end
  end
end
