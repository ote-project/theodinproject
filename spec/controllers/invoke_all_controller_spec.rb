require 'rails_helper'

require 'jruby/dse/extensions/equality'
require "jruby/dse/transcript_proto/expr_pb"
require 'database_cleaner/active_record'

module DseHelpers
  def self.included(base)
    base.instance_eval do
      render_views

      self.use_transactional_tests = false
      self.fixture_table_names = []  # Don't load fixtures.
    end
  end

  def run_test(action, sym_params, get_kwargs = {})
    if Dse::invocation_id == 0
      DatabaseCleaner.clean_with(:truncation)  # Clear the database before the first run.
    end

    conn = ActiveRecord::Base.connection
    conn.begin_transaction joinable: false

    conn.disable_referential_integrity do
      Dse::get_db_setup_stmts.each do |sql|
        conn.execute(sql)
      end
    end

    dr = make_dse_recorder
    swap_in_params(sym_params) do
      dr.start do
        suppress_and_print(ActiveRecord::RecordNotFound, ActiveRecord::SerializationTypeMismatch) do
          user = User.find_by(id: Dse::get_input_int("user_id"))
          # Sign in symbolic user if found in the database; otherwise, treat the user as logged-out.
          # This scheme for treating logged-out users works well with the current policy generation
          # scheme---the fact that the `SELECT * FROM users` query returns nothing will simply not
          # show up in the conditioned query.
          sign_in(user, scope: :user) unless user.nil?

          get_kwargs[:params] = sym_params
          get action, **get_kwargs
        end
      end
    end
    Dse::write_transcript(dr)
  ensure
    conn.rollback_transaction if conn.transaction_open?
  end

  def swap_in_params(sym_params)
    sym_params = sym_params.transform_values(&:to_s).freeze  # Convert values to strings, since params are strings.

    klass = ActionController::Parameters
    klass.class_eval do
      # Avoid alias_method because it adds a layer of indirection when the alias is invoked.
      define_method :orig_hash_access, instance_method(:[])
      define_method :[] do |key|
        sym_params.fetch(key) { |k| orig_hash_access k }
      end
    end

    yield
  ensure
    klass.class_eval do
      define_method :[], instance_method(:orig_hash_access)
      undef_method :orig_hash_access
    end
  end

  # Makes the user object's ID field return a symbolic variable.
  # Call this function on the user currently logged in.
  def make_user_id_symbolic(user, id_var_name)
    user.define_singleton_method(:id) do
      res = super()
      raise "User ID is not an integer" unless res.is_a?(Integer)
      res.to_symbolic_var(id_var_name)
    end
  end

  def make_dse_recorder
    dr = Dse::Recorder.new
    dr.ignore_sql_matching(/^(?i)SELECT\s+[A-Za-z0-9_]+\s+FROM\s+information_schema/)

    dr.model ActiveModel::Type::Integer, :deserialize, "RAILS_DESERIALIZE_INTEGER"
    dr.model ActiveModel::Type::Integer, :serialize, "RAILS_SERIALIZE_INTEGER"

    dr.model ActiveModel::Type::Boolean, :deserialize, "RAILS_DESERIALIZE_BOOLEAN"
    dr.model ActiveModel::Type::Boolean, :serialize, "RAILS_SERIALIZE_BOOLEAN"

    dr.model ActiveRecord::Type::Text, :deserialize, "RAILS_DESERIALIZE_STRING"
    dr.model ActiveRecord::Type::Text, :serialize, "RAILS_SERIALIZE_STRING"

    dr.model ActiveRecord::Type::Date, :deserialize, "RAILS_DESERIALIZE_DATE"
    dr.model ActiveRecord::Type::Date, :serialize, "RAILS_SERIALIZE_DATE"

    dr.model ActiveRecord::ConnectionAdapters::AbstractMysqlAdapter::MysqlString, :deserialize,
             "RAILS_DESERIALIZE_STRING"
    dr.model ActiveRecord::ConnectionAdapters::AbstractMysqlAdapter::MysqlString, :serialize,
             "RAILS_SERIALIZE_STRING"

    dr.model ActiveRecord::AttributeMethods::TimeZoneConversion::TimeZoneConverter, :deserialize,
              "RAILS_DESERIALIZE_TIME"
    dr.model ActiveRecord::AttributeMethods::TimeZoneConversion::TimeZoneConverter, :serialize,
             "RAILS_SERIALIZE_TIME"

    # `RAILS_CAST_SUM` returns the value if it is non-nil, and returns 0 otherwise.
    dr.model ActiveRecord::Calculations, :type_cast_calculated_value, "RAILS_CAST_SUM",
             filter: -> (_value, type, operation = nil) {
               operation == "sum" && type.instance_of?(ActiveModel::Type::Integer)
             }

    dr
  end

  def suppress_and_print(*exception_classes)
    yield
  rescue *exception_classes => e
    puts "Ignored Exception: #{e.class}: #{e.message}"
  end
end

#region Redefinitions of Ruby and Rails methods
# FIXME(zhangwen): put these somewhere else?
class ActiveSupport::TimeWithZone
  include Dse::SymbolicEquality

  def with_sym_ast(ast)
    dup.set_sym_ast ast
  end
end

module ActiveRecord
  module AttributeMethods::Query
    def query_attribute(attr_name)
      value = self[attr_name]
      res = Dse::Recorder.ignore do
        case value
        when true        then true
        when false, nil  then false
        else
          column = self.class.columns_hash[attr_name]
          if column.nil?
            if Numeric === value || value !~ /[^0-9]/
              !value.to_i.zero?
            else
              return false if ActiveModel::Type::Boolean::FALSE_VALUES.include?(value)
              !value.blank?
            end
          elsif value.respond_to?(:zero?)
            !value.zero?
          else
            !value.blank?
          end
        end
      end

      if value.symbolic?
        res = res.with_sym_ast Dse::TranscriptProto::Expression.new(
          call: Dse::TranscriptProto::Call.new(
            function: "RAILS_QUERY_ATTRIBUTE",
            arguments: [value.sym_ast]
          )
        )
      end
      res
    end
  end

  module Inheritance::ClassMethods
    private
      def find_sti_class(type_name)
        type_name = base_class.type_for_attribute(inheritance_column).cast(type_name)

        descendants.sort_by(&:name).each do |klass| # TODO(zhangwen): is `sort_by` necessary?
          return klass if klass.name == type_name
        end

        subclass = begin
          if store_full_sti_class
            ActiveSupport::Dependencies.constantize(type_name)
          else
            compute_type(type_name)
          end
        rescue NameError
          raise SubclassNotFound,
            "The single-table inheritance mechanism failed to locate the subclass: '#{type_name}'. " \
            "This error is raised because the column '#{inheritance_column}' is reserved for storing the class in case of inheritance. " \
            "Please rename this column if you didn't intend it to be used for storing the inheritance class " \
            "or overwrite #{name}.inheritance_column to use another column for that information."
        end
        unless subclass == self || descendants.include?(subclass)
          raise SubclassNotFound, "Invalid single-table inheritance type: #{subclass.name} is not a subclass of #{name}"
        end
        subclass
      end
  end

  class Associations::Association
    private
      def skip_statement_cache?(_scope)
        true
      end
  end
end

class << Time
  alias_method :orig_now, :now
  def now
    # Check if an invocation is in progress -- after we're done running, `now` should return its normal value.
    Dse::is_invocation_in_progress ? Dse::get_input_ts("now") : orig_now
  end
end

class NilClass
  def blank?
    nil?  # This will record a nil check.
  end
end

class String
  alias_method :orig_blank?, :blank?
  def blank?
    !nil? && orig_blank?  # `!nil?` will record a nil check.
  end
end
#endregion

#region Redefinitions of Gem methods
module FriendlyId
  module History
    module FinderMethods
      def slug_history_clause(id)
        Slug.arel_table[:sluggable_type].eq(base_class.to_s).and(
          Slug.arel_table[:slug].eq(
            predicate_builder.build_bind_attribute(:slug, id)
          )
        )
      end
    end
  end
end
#endregion

describe StaticPagesController, type: :controller do
  include DseHelpers

  describe '#success_stories' do
    it 'runs' do
      run_test :success_stories, {}
    end
  end

  describe '#about' do
    it 'runs' do
      run_test :about, {}
    end
  end
end

describe SitemapController, type: :controller do
  include DseHelpers

  describe '#index' do
    it 'runs' do
      run_test :index, {}, format: :xml
    end
  end
end

describe PathsController, type: :controller do
  include DseHelpers

  describe '#show' do
    it 'runs' do
      sym_params = { id: Dse::get_input_str('path_id') }.freeze
      run_test :show, sym_params
    end
  end

  describe '#index' do
    it 'runs' do
      run_test :index, {}
    end
  end
end

describe CoursesController, type: :controller do
  include DseHelpers

  describe '#show' do
    it 'runs' do
      sym_params = { path_id: Dse::get_input_str('path_id'), id: Dse::get_input_str('course_id')  }.freeze
      run_test :show, sym_params
    end
  end
end

describe LessonsController, type: :controller do
  include DseHelpers

  describe '#show' do
    it 'runs' do
      sym_params = { path_id: Dse::get_input_str('path_id'), course_id: Dse::get_input_str('course_id'),
                     id: Dse::get_input_str('lesson_id') }.freeze
      run_test :show, sym_params
    end
  end
end

describe UsersController, type: :controller do
  include DseHelpers

  describe '#show' do
    it 'runs' do
      run_test :show, {}
    end
  end
end

describe Lessons::ProjectSubmissionsController, type: :controller do
  include DseHelpers

  describe '#index' do
    it 'runs' do
      sym_params = { lesson_id: Dse::get_input_str('lesson_id') }.freeze
      run_test :index, sym_params
    end
  end
end
