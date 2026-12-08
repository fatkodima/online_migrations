# frozen_string_literal: true

module OnlineMigrations
  module BackgroundSchemaMigrations
    # Class representing background schema migration.
    #
    # @note The records of this class should not be created manually, but via
    #   `enqueue_background_schema_migration` helper inside migrations.
    #
    class Migration < ApplicationRecord
      include ShardAware

      STATUSES = [
        "pending",     # The migration has been created by the user.
        "running",     # The migration is being performed by a migration executor.
        "errored",     # The migration raised an error during last run.
        "failed",      # The migration raises an error when running and retry attempts exceeded.
        "succeeded",   # The migration finished without error.
        "cancelled",   # The migration was cancelled by the user.
        "delayed",     # The migration was created, but waiting approval from the user to start running.
      ]

      MAX_IDENTIFIER_LENGTH = 63

      self.table_name = :background_schema_migrations
      self.ignored_columns += ["parent_id", "composite"]

      scope :queue_order, -> { order(created_at: :asc) }
      scope :active, -> { where(status: [:pending, :running, :errored]) }

      alias_attribute :name, :migration_name

      enum :status, STATUSES.index_with(&:to_s)

      validates :table_name, presence: true, length: { maximum: MAX_IDENTIFIER_LENGTH }
      validates :definition, presence: true
      validates :migration_name, presence: true, uniqueness: {
        scope: [:table_name, :connection_class_name, :shard],
        message: ->(object, data) do
          message = "(#{data[:value]}) has already been taken."
          if object.index_addition?
            message += " Consider enqueuing index creation with a different index name via a `:name` option."
          end
          message
        end,
      }

      validate :validate_table_exists
      validates_with MigrationStatusValidator, on: :update

      before_validation :set_defaults

      # Returns whether the migration is completed, which is defined as
      # having a status of succeeded, failed, or cancelled.
      #
      # @return [Boolean] whether the migration is completed.
      #
      def completed?
        succeeded? || failed? || cancelled?
      end

      # Returns whether the migration is active, which is defined as
      # having a status of pending, or running.
      #
      # @return [Boolean] whether the migration is active.
      #
      def active?
        pending? || running?
      end

      # Returns whether this migration is pausable.
      #
      def pausable?
        false
      end

      # Dummy method to support the same interface as background data migrations.
      #
      # @return [nil]
      #
      def progress
      end

      # Whether the migration is considered stuck.
      #
      def stuck?
        index_addition? && running? && !index_build_in_progress?
      end

      # Mark this migration as ready to be processed again.
      #
      # This is used to manually retrying failed migrations.
      #
      def retry
        if failed?
          update!(
            status: :pending,
            attempts: 0,
            started_at: nil,
            finished_at: nil,
            error_class: nil,
            error_message: nil,
            backtrace: nil
          )

          true
        else
          false
        end
      end

      # Enqueue this data migration. No-op if migration is not delayed.
      #
      # @return [Boolean] whether this data migration was enqueued.
      #
      def enqueue
        if delayed?
          pending!
          true
        else
          false
        end
      end

      # Cancel this schema migration. No-op if migration is completed.
      #
      # @return [Boolean] whether this schema migration was cancelled.
      #
      def cancel
        if completed?
          false
        elsif pending? || errored? || delayed? || stuck?
          cancelled!
          true
        end
      end

      # Force restart this schema migration.
      #
      def force_restart
        update_columns(
          status: :pending,
          started_at: nil,
          finished_at: nil,
          attempts: 0,
          error_class: nil,
          error_message: nil,
          backtrace: nil
        )
      end

      def index_addition?
        definition.match?(/create (unique )?index/i)
      end

      # @private
      def attempts_exceeded?
        attempts >= max_attempts
      end

      # @private
      def run
        statement_timeout = self.statement_timeout || OnlineMigrations.config.statement_timeout

        on_shard_if_present do
          with_connection do |connection|
            with_statement_timeout(connection, statement_timeout) do
              connection.with_lock_retries do
                if index_addition?
                  index = connection.indexes(table_name).find { |i| name.match?(/\b#{i.name}\b/) }
                  if index
                    if index.valid?
                      return
                    else
                      connection.remove_index(table_name, name: index.name, algorithm: :concurrently)
                    end
                  end
                end

                connection.execute(definition)

                # Outdated statistics + a new index can hurt performance of existing queries.
                if index_addition? && OnlineMigrations.config.auto_analyze
                  connection.execute("ANALYZE #{table_name}")
                end
              end
            end
          end
        end
      end

      private
        def validate_table_exists
          # Skip this validation if we have invalid connection class name.
          return if errors.include?(:connection_class_name)

          on_shard_if_present do
            if !connection_class.connection.table_exists?(table_name)
              errors.add(:table_name, "'#{table_name}' does not exist")
            end
          end
        end

        def set_defaults
          config = ::OnlineMigrations.config.background_schema_migrations
          self.max_attempts ||= config.max_attempts
          self.statement_timeout ||= config.statement_timeout
        end

        def index_build_in_progress?
          indexes_in_progress = connection_class.connection.select_values(<<~SQL)
            SELECT index_relid::regclass::text
            FROM pg_stat_progress_create_index
          SQL

          indexes_in_progress.include?(name)
        end

        # Extension point, do not remove this method.
        def with_connection(&block)
          # https://github.com/rails/rails/pull/51083
          connection_class.with_connection(&block)
        end

        def with_statement_timeout(connection, timeout)
          return yield if timeout.nil?

          prev_value = connection.select_value("SHOW statement_timeout")
          connection.execute("SET statement_timeout TO #{connection.quote(timeout.in_milliseconds)}")
          yield
        ensure
          connection.execute("SET statement_timeout TO #{connection.quote(prev_value)}")
        end
    end
  end
end
