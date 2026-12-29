# frozen_string_literal: true

require "test_helper"

module SchemaStatements
  class ChangingColumnTypeTest < Minitest::Test
    class User < ActiveRecord::Base
      has_many :projects
    end

    class Project < ActiveRecord::Base
      belongs_to :user
    end

    def setup
      @connection = ActiveRecord::Base.connection

      @connection.create_table(:users, id: :serial, force: :cascade)

      @connection.create_table(:projects, id: :serial, force: :cascade) do |t|
        t.text :name, default: "My project", null: false, comment: "Project's name"
        t.string :long_name
        t.string :description, null: false
        t.text :settings
        t.bigint :star_count
        t.integer :user_id
        t.string :company_id
        t.string :score
        t.timestamp :start_at
        t.timestamp :end_at

        t.index :name
        t.index :long_name
        t.index "lower(name)"
        t.index "lower(long_name)"
        t.index :user_id, where: "user_id IS NOT NULL"

        t.foreign_key :users
        t.check_constraint "star_count >= 0"

        t.exclusion_constraint "tsrange(start_at, end_at) WITH &&", name: "original_e_constraint", using: :gist, deferrable: :deferred
      end

      User.reset_column_information
      Project.reset_column_information
    end

    def teardown
      OnlineMigrations::BackgroundDataMigrations::Migration.delete_all
      @connection.drop_table(:projects, force: :cascade)
      @connection.drop_table(:users, force: :cascade)
    end

    def test_initialize_column_type_change_creates_new_column
      @connection.initialize_column_type_change(:projects, :name, :string, limit: 100)

      column = column_for(:projects, :name_for_type_change)
      assert_equal :string, column.type
      assert_equal 100, column.limit
      assert_not column.null
      assert_equal "My project", column.default
      assert_equal "Project's name", column.comment
    end

    def test_initialize_column_type_change_type_cast_function_as_literal
      @connection.initialize_column_type_change(:projects, :score, :integer, type_cast_function: Arel.sql("score::decimal::integer"))
      clear_caches
      p = Project.create!(description: "Required description", score: "123.4")
      assert_equal 123, @connection.select_value("SELECT score_for_type_change FROM projects WHERE id = #{p.id}")
    end

    def test_initialize_column_type_change_type_cast_function
      @connection.initialize_column_type_change(:projects, :score, :integer, type_cast_function: "score::decimal::integer")
      clear_caches
      p = Project.create!(description: "Required description", score: "123.4")
      assert_equal 123, @connection.select_value("SELECT score_for_type_change FROM projects WHERE id = #{p.id}")
    end

    def test_initialize_column_type_change_type_cast_function_containing_column_name
      @connection.add_column(:projects, :date, :string)
      @connection.initialize_column_type_change(:projects, :date, :date, type_cast_function: "to_date(date, 'YYYY-MM-DD')")
      clear_caches
      p = Project.create!(description: "Required description", date: "2026-12-25")
      assert_equal "2026-12-25", @connection.select_value("SELECT date_for_type_change FROM projects WHERE id = #{p.id}")
    end

    def test_initialize_columns_type_change_raises_for_incorrect_column_and_type_format
      assert_raises_with_message(ArgumentError, "columns_and_types must be an array of arrays") do
        @connection.initialize_columns_type_change(:projects, [:name, :string])
      end
    end

    def test_initialize_columns_type_change_raises_for_incorrect_options_keys
      assert_raises_with_message(ArgumentError, "Options has unknown keys: :not_a_column. Can contain only column names: :name, :user_id.") do
        @connection.initialize_columns_type_change(:projects, [[:name, :string], [:user_id, :bigint]],
            name: { limit: 100 }, not_a_column: { something: 42 })
      end
    end

    def test_ignores_new_column_in_schema_cache
      @connection.initialize_column_type_change(:projects, :name, :string)
      schema_cache = @connection.schema_cache
      schema_cache.clear!
      assert(schema_cache.columns(:projects).none? { |column| column.name == "name_for_type_change" })
    end

    def test_initialize_column_type_change_for_primary_key
      @connection.initialize_column_type_change(:projects, :id, :bigint)

      column = column_for(:projects, :id_for_type_change)
      assert_equal "bigint", column.sql_type
      assert_equal 0, Integer(column.default)
      assert_not column.null
    end

    def test_initialize_column_type_change_copies_not_null_constraint
      @connection.initialize_column_type_change(:projects, :description, :text)

      # We need to remove copy triggers to be able to test NOT NULL constraints
      @connection.finalize_column_type_change(:projects, :description)
      @connection.cleanup_column_type_change(:projects, :description)

      assert_raises(ActiveRecord::StatementInvalid) do
        @connection.execute("INSERT INTO projects (description) VALUES (NULL)")
      end
    end

    def test_initialize_column_type_change_copies_default_function
      @connection.add_column(:projects, :added_at, :timestamp, default: -> { "now()" }, null: false)
      change_column_type(:projects, :added_at, :timestamptz)

      Project.reset_column_information
      p = Project.create!(description: "Description")
      assert_not_nil p.reload.added_at
    end

    def test_initialize_column_type_change_does_not_override_passed_default
      @connection.add_column(:projects, :added_at, :timestamp, default: -> { "now()" })
      @connection.initialize_column_type_change(:projects, :added_at, :timestamptz, default: nil)

      assert_nil column_for(:projects, :added_at_for_type_change).default_function
    end

    def test_initialize_column_type_change_ignores_default_function_of_serial_and_generated_columns
      @connection.add_column(:projects, :position, :serial)
      @connection.add_column(:projects, :upper_name, :virtual, type: :text, as: "upper(name)", stored: true)
      @connection.initialize_columns_type_change(:projects, [[:position, :bigint], [:upper_name, :string]])

      assert_nil column_for(:projects, :position_for_type_change).default_function
      assert_nil column_for(:projects, :upper_name_for_type_change).default_function
    end

    def test_initialize_column_type_change_creates_copy_triggers
      @connection.initialize_column_type_change(:projects, :name, :string)
      clear_caches

      p = Project.create!(name: "rails", description: "MVC framework")
      assert_equal "rails", @connection.select_value("SELECT name_for_type_change FROM projects WHERE id = #{p.id}")
    end

    def test_revert_initialize_column_type_change
      @connection.initialize_column_type_change(:projects, :name, :string)
      assert @connection.column_exists?(:projects, :name_for_type_change)

      @connection.revert_initialize_column_type_change(:projects, :name)
      assert_not @connection.column_exists?(:projects, :name_for_type_change)
    end

    def test_revert_initialize_columns_type_change
      @connection.initialize_columns_type_change(:projects, [[:name, :string], [:user_id, :bigint]])
      assert @connection.column_exists?(:projects, :name_for_type_change)
      assert @connection.column_exists?(:projects, :user_id_for_type_change)

      @connection.revert_initialize_columns_type_change(:projects, [[:name, :string], [:user_id, :bigint]])
      assert_not @connection.column_exists?(:projects, :name_for_type_change)
      assert_not @connection.column_exists?(:projects, :user_id_for_type_change)
    end

    def test_backfill_column_for_type_change_updates_existing_data
      clear_caches
      p = Project.create!(name: "rails", description: "MVC framework")

      @connection.initialize_column_type_change(:projects, :name, :string)
      @connection.backfill_column_for_type_change(:projects, :name)
      assert_equal "rails", @connection.select_value("SELECT name_for_type_change FROM projects WHERE id = #{p.id}")
    end

    def test_backfill_columns_for_type_change_updates_existing_data
      clear_caches
      u = User.create!
      p = Project.create!(name: "rails", description: "MVC framework", user: u)

      @connection.initialize_columns_type_change(:projects, [[:name, :string], [:user_id, :bigint]])
      @connection.backfill_columns_for_type_change(:projects, :name, :user_id)

      result = @connection.select_rows("SELECT name_for_type_change, user_id_for_type_change FROM projects WHERE id = #{p.id}").first
      assert_equal ["rails", u.id], result
    end

    def test_backfill_column_for_type_change_type_cast_function
      clear_caches
      p = Project.create!(description: "Required description", settings: '{"key":"value"}')

      change_column_type(:projects, :settings, :jsonb, type_cast_function: "jsonb")
      Project.reset_column_information
      assert_equal "value", p.reload.settings["key"]
    end

    def test_backfill_column_for_type_change_type_cast_function_as_literal
      clear_caches
      p = Project.create!(description: "Required description", company_id: "1")

      change_column_type(:projects, :company_id, :integer, type_cast_function: Arel.sql("company_id::integer"))
      Project.reset_column_information
      assert_equal 1, p.reload.company_id
    end

    def test_backfill_column_for_type_change_raises_for_invalid_type_cast_function
      assert_raises_with_message(ArgumentError, /is not a valid function name/) do
        change_column_type(:projects, :settings, :jsonb, type_cast_function: "settings; drop table users")
      end
    end

    def test_backfill_column_for_type_change_in_background
      @connection.initialize_column_type_change(:projects, :name, :string)
      @connection.backfill_column_for_type_change_in_background(
        :projects, :name, model_name: Project, type_cast_function: "jsonb"
      )

      m = OnlineMigrations::BackgroundDataMigrations::Migration.last
      assert_equal "CopyColumn", m.migration_name
      assert_equal ["projects", ["name"], ["name_for_type_change"], "SchemaStatements::ChangingColumnTypeTest::Project", { "name" => "jsonb" }], m.arguments
    end

    def test_backfill_columns_for_type_change_in_background
      @connection.initialize_columns_type_change(:projects, [[:name, :string], [:description, :text]])
      @connection.backfill_columns_for_type_change_in_background(
        :projects, :name, :description, model_name: Project, type_cast_functions: { "name" => "jsonb" }
      )

      m = OnlineMigrations::BackgroundDataMigrations::Migration.last
      assert_equal "CopyColumn", m.migration_name
      assert_equal(["projects", ["name", "description"], ["name_for_type_change", "description_for_type_change"],
                    "SchemaStatements::ChangingColumnTypeTest::Project", { "name" => "jsonb" }], m.arguments)
    end

    def test_backfill_columns_for_type_change_in_background_raises_for_multiple_dbs_when_no_model_name
      error = assert_raises(ArgumentError) do
        @connection.backfill_columns_for_type_change_in_background(:projects, :name, :description)
      end
      assert_match(/must pass a :model_name/i, error.message)
    end

    def test_finalize_column_type_change_raises_in_transaction
      assert_raises_in_transaction do
        @connection.finalize_column_type_change(:projects, :name)
      end
    end

    def test_finalize_column_type_change_copies_indexes
      @connection.initialize_column_type_change(:projects, :name, :string)
      @connection.finalize_column_type_change(:projects, :name)

      assert_equal(2, @connection.indexes(:projects).count { |index| index.columns.include?("name_for_type_change") })
    end

    def test_finalize_column_type_change_copies_indexes_with_where_clause
      @connection.initialize_column_type_change(:projects, :user_id, :bigint)
      @connection.finalize_column_type_change(:projects, :user_id)

      indexes = @connection.indexes(:projects)
      assert_equal(1, indexes.count { |index| index.where && index.where.include?("user_id_for_type_change IS NOT NULL") })
      assert_equal(1, indexes.count { |index| index.where && index.where.include?("user_id IS NOT NULL") })
    end

    def test_changing_column_type_keeps_partial_indexes_on_other_columns
      @connection.add_column(:projects, :deleted_at, :datetime)
      @connection.add_index(:projects, :company_id, unique: true, where: "deleted_at IS NULL")

      change_column_type(:projects, :deleted_at, :timestamptz)

      index = index_on(:projects, :company_id)
      assert index.unique
      assert_equal "(deleted_at IS NULL)", index.where
    end

    def test_changing_column_type_ignores_partial_indexes_not_using_column
      @connection.add_column(:projects, :date, :datetime)
      @connection.add_index(:projects, :company_id, where: "start_at > '2026-01-01'::date")

      change_column_type(:projects, :date, :timestamptz)
      assert_equal "index_projects_on_company_id", index_on(:projects, :company_id).name
    end

    def test_changing_column_type_keeps_included_columns_of_indexes
      @connection.add_index(:projects, :company_id, include: [:score])

      change_column_type(:projects, :score, :text)
      assert_equal ["score"], index_on(:projects, :company_id).include

      change_column_type(:projects, :company_id, :text)
      assert_equal ["score"], index_on(:projects, :company_id).include
    end

    def test_finalize_column_type_change_copies_indexes_with_long_names
      long_column_name = "a" * (@connection.max_identifier_length - "index_projects_on_".length)

      @connection.change_table(:projects) do |t|
        t.text long_column_name
        t.index long_column_name, name: "index_projects_on_#{long_column_name}"
      end

      @connection.initialize_column_type_change(:projects, long_column_name.to_sym, :string)
      @connection.finalize_column_type_change(:projects, long_column_name)

      assert_equal(1, @connection.indexes(:projects).count { |index| index.columns.include?("#{long_column_name}_for_type_change") })
    end

    def test_finalize_column_type_change_copies_indexes_with_same_columns
      assert @connection.index_exists?(:projects, :name)

      # Need to add index with the same columns as existing (partial in this case).
      # Rails' 'defined_for?' does not consider ':where' option, so without care the index
      # considered as duplicate by idempotency check and will not be copied when copying indexes.
      @connection.add_index(:projects, :name, where: "star_count > 0", name: "partial_index")
      assert_equal 7, @connection.indexes(:projects).count

      @connection.initialize_column_type_change(:projects, :name, :string)
      @connection.finalize_column_type_change(:projects, :name)

      assert_equal 10, @connection.indexes(:projects).count # 6 for 'name' and its duplicate column, 3 others
    end

    def test_finalize_column_type_change_copies_index_options
      @connection.add_index(:projects, [:score, :star_count], order: { star_count: :desc }, comment: "Popular first")
      @connection.add_index(:projects, :star_count, order: :desc)
      @connection.initialize_column_type_change(:projects, :star_count, :integer)
      @connection.finalize_column_type_change(:projects, :star_count)

      indexes = @connection.indexes(:projects)
      index = indexes.find { |i| i.columns == ["score", "star_count"] }
      assert_equal({ "star_count" => :desc }, index.orders)
      assert_equal "Popular first", index.comment

      index = indexes.find { |i| i.columns == ["star_count"] }
      assert_equal :desc, index.orders

      if @connection.database_version >= 15_00_00
        @connection.add_index(:projects, :company_id, unique: true, nulls_not_distinct: true)
        @connection.initialize_column_type_change(:projects, :company_id, :text)
        @connection.finalize_column_type_change(:projects, :company_id)

        index = @connection.indexes(:projects).find { |i| i.columns == ["company_id"] }
        assert index.nulls_not_distinct
      end
    end

    def test_finalize_column_type_change_copies_foreign_key
      @connection.initialize_column_type_change(:projects, :user_id, :bigint)
      @connection.finalize_column_type_change(:projects, :user_id)
      assert @connection.foreign_key_exists?(:projects, to_table: :users, column: :user_id_for_type_change)
    end

    def test_finalize_column_type_change_copies_deferrable_foreign_key
      @connection.remove_foreign_key(:projects, :users)
      @connection.add_foreign_key(:projects, :users, deferrable: :deferred)

      @connection.initialize_column_type_change(:projects, :user_id, :bigint)
      @connection.finalize_column_type_change(:projects, :user_id)

      foreign_key = @connection.foreign_keys(:projects).find { |fk| fk.column == "user_id" }
      assert_equal :deferred, foreign_key.deferrable
    end

    def test_finalize_column_type_change_copies_check_constraints
      # Need to add a check constraint on a similarly named column to test
      # that it correctly detects check constraints which include the needed column.
      @connection.add_column(:projects, :external_star_count, :integer)
      @connection.add_check_constraint(:projects, "external_star_count >= 0")

      @connection.initialize_column_type_change(:projects, :star_count, :integer)
      @connection.finalize_column_type_change(:projects, :star_count)

      user = User.create!

      assert_raises(ActiveRecord::StatementInvalid) do
        @connection.execute(<<~SQL)
          INSERT INTO projects (description, user_id, star_count)
          VALUES ('Description', #{user.id}, -1)
        SQL
      end
    end

    def test_finalize_column_type_change_copies_exclusion_constraints
      @connection.initialize_column_type_change(:projects, :start_at, :timestamp, limit: 4)
      @connection.finalize_column_type_change(:projects, :start_at)

      constraints = @connection.exclusion_constraints(:projects)
      assert_equal 2, constraints.size

      constraint = constraints.find { |con| con.name != "original_e_constraint" }
      assert_equal :gist, constraint.using
      assert_equal :deferred, constraint.deferrable
      assert_includes constraint.expression, "start_at"
    end

    def test_finalize_column_type_change_ignores_exclusion_constraints_on_similarly_named_columns
      @connection.add_exclusion_constraint(:projects, "long_name WITH =", using: :btree, name: "long_name_e_constraint")
      @connection.initialize_column_type_change(:projects, :name, :string)
      @connection.finalize_column_type_change(:projects, :name)

      expressions = @connection.exclusion_constraints(:projects).map(&:expression)
      assert_equal 1, expressions.count("long_name WITH =")
    end

    def test_finalize_column_type_change_preserves_not_null_without_default
      @connection.initialize_column_type_change(:projects, :description, :text)

      refute_sql("UPDATE pg_catalog.pg_attribute") do
        @connection.finalize_column_type_change(:projects, :description)
      end

      assert_equal false, column_for(:projects, :description).null
    end

    def test_finalize_column_type_change_keeps_columns_in_sync
      @connection.initialize_column_type_change(:projects, :id, :bigint)
      @connection.finalize_column_type_change(:projects, :id)

      project = Project.create!(description: "Description")
      # We need to perform a direct SQL, since `_for_type_change` columns are ignored by SchemaCache.
      old_id = @connection.select_value("SELECT id_for_type_change FROM projects WHERE id = #{project.id}").to_i
      assert_equal project.id, old_id
    end

    def test_finalize_column_type_change_does_not_recreate_existing_index
      # assert_not @connection.index_exists?(:projects, :company_id)
      @connection.add_index(:projects, :company_id)

      @connection.initialize_column_type_change(:projects, :company_id, :bigint)
      # Lets imagine, that the index was added before, manually, to the column.
      @connection.add_index(:projects, :company_id_for_type_change)

      refute_sql("CREATE INDEX") do
        @connection.finalize_column_type_change(:projects, :company_id)
        assert @connection.index_exists?(:projects, :company_id)
        assert @connection.index_exists?(:projects, :company_id_for_type_change)
      end
    end

    def test_finalize_columns_type_change
      @connection.initialize_columns_type_change(:projects, [[:id, :bigint], [:name, :string]])
      @connection.finalize_columns_type_change(:projects, :id, :name)

      id_column = column_for(:projects, :id)
      assert_equal "bigint", id_column.sql_type

      name_column = column_for(:projects, :name)
      assert_equal :string, name_column.type
    end

    def test_finalize_column_type_change_for_primary_key
      user1 = User.create!

      @connection.initialize_column_type_change(:users, :id, :bigint)
      @connection.finalize_column_type_change(:users, :id)

      assert_equal "id", @connection.primary_key(:users)
      id_column = column_for(:users, :id)
      assert_equal "bigint", id_column.sql_type

      old_id_column = column_for(:users, :id_for_type_change)
      assert_equal :integer, old_id_column.type

      # sequence is assigned to the new column
      user2 = User.create!
      assert_equal user1.id + 1, user2.id
    end

    def test_finalize_column_type_change_for_primary_key_changes_referencing_foreign_keys
      @connection.initialize_column_type_change(:users, :id, :bigint)
      @connection.finalize_column_type_change(:users, :id)

      foreign_key = @connection.foreign_keys(:projects).find do |fk|
        fk.to_table == "users" && fk.primary_key == "id"
      end

      assert foreign_key
    end

    def test_finalize_column_type_change_for_primary_key_recreates_views
      Project.create!(name: "rails", description: "MVC framework")

      @connection.execute(<<~SQL)
        CREATE VIEW projects_view AS
        SELECT name FROM projects
        GROUP BY id
      SQL

      assert_equal 1, @connection.select_value("SELECT COUNT(*) FROM projects_view")

      @connection.initialize_column_type_change(:projects, :id, :bigint)
      @connection.finalize_column_type_change(:projects, :id)

      assert_equal 1, @connection.select_value("SELECT COUNT(*) FROM projects_view")
    end

    def test_revert_finalize_column_type_change_raises_in_transaction
      assert_raises_in_transaction do
        @connection.revert_finalize_column_type_change(:projects, :name)
      end
    end

    def test_revert_finalize_column_type_change
      @connection.initialize_column_type_change(:projects, :name, :string)
      @connection.finalize_column_type_change(:projects, :name)

      assert @connection.index_exists?(:projects, :name_for_type_change)

      @connection.revert_finalize_column_type_change(:projects, :name)
      assert @connection.index_exists?(:projects, :name_for_type_change)
    end

    def test_revert_finalize_column_type_change_when_primary_key
      user1 = User.create!

      @connection.initialize_column_type_change(:users, :id, :bigint)
      @connection.finalize_column_type_change(:users, :id)
      @connection.revert_finalize_column_type_change(:users, :id)

      assert_equal "id", @connection.primary_key(:users)
      id_column = column_for(:users, :id)
      assert_equal "integer", id_column.sql_type

      old_id_column = column_for(:users, :id_for_type_change)
      assert_equal "bigint", old_id_column.sql_type

      # sequence is reassigned to the old column
      user2 = User.create!
      assert_equal user1.id + 1, user2.id
    end

    def test_cleanup_column_type_change_raises_in_transaction
      assert_raises_in_transaction do
        @connection.cleanup_column_type_change(:projects, :name)
      end
    end

    def test_cleanup_column_type_change
      change_column_type(:projects, :name, :string)
      assert_not @connection.column_exists?(:projects, :name_for_type_change)

      column = column_for(:projects, :name)
      assert_equal :string, column.type
    end

    def test_cleanup_column_type_change_with_unique_and_exclusion_constraints
      @connection.add_unique_constraint(:projects, [:user_id, :start_at], name: "unique_start_at")
      change_column_type(:projects, :start_at, :timestamp)

      assert_not @connection.column_exists?(:projects, :start_at_for_type_change)
      assert @connection.index_exists?(:projects, [:user_id, :start_at], unique: true)
      assert_equal 1, @connection.exclusion_constraints(:projects).size
    end

    private
      def index_on(table_name, column_name)
        @connection.indexes(table_name).find { |index| index.columns == [column_name.to_s] }
      end

      def column_for(table_name, column_name)
        @connection.columns(table_name).find { |c| c.name == column_name.to_s }
      end

      def clear_caches
        Project.reset_column_information
        @connection.schema_cache.clear!
      end

      def change_column_type(table_name, column_name, type, **options)
        @connection.initialize_column_type_change(table_name, column_name, type, **options.except(:type_cast_function))
        @connection.backfill_column_for_type_change(table_name, column_name, **options)
        @connection.finalize_column_type_change(table_name, column_name)
        @connection.cleanup_column_type_change(table_name, column_name)
      end
  end
end
