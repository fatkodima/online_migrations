# frozen_string_literal: true

module OnlineMigrations
  module BackgroundDataMigrations
    # @private
    class BackfillColumn < DataMigration
      attr_reader :table_name, :updates, :model

      def initialize(table_name, updates, model_name = nil)
        @table_name = table_name
        @updates = updates

        @model =
          if model_name
            Object.const_get(model_name, false)
          else
            Utils.define_model(table_name)
          end
      end

      def collection
        conditions = updates.map do |column, value|
          arel_column = model.arel_table[column]

          if value.nil?
            arel_column.not_eq(nil)
          else
            # `WHERE column != value` ignores rows with NULLs in the column,
            # so we need to also manually check for NULLs.
            arel_column.not_eq(value).or(arel_column.eq(nil))
          end
        end

        relation = model.unscoped.where(conditions.inject(:or))
        relation.in_batches(of: 100, use_ranges: true)
      end

      def process(relation)
        relation.update_all(updates)
      end

      def count
        # Exact counts are expensive on large tables, since PostgreSQL
        # needs to do a full scan. An estimated count should give a pretty decent
        # approximation of rows count in this case.
        Utils.estimated_count(model.connection, table_name)
      end
    end
  end
end
