# frozen_string_literal: true

require_dependency 'issue'

module RedmineContracts
  module Patches
    module IssuePatch
      extend ActiveSupport::Concern

      CONTRACT_RELEVANT_FIELDS = %w[project_id fixed_version_id].freeze

      included do
        before_save :detect_contract_relevant_changes
        after_commit :reassign_contract_time_entries, on: :update
        after_rollback :clear_contract_relevant_changes
      end

      private

      # Moving an issue updates its time entries with update_all, which skips
      # their callbacks, so the entries are reassigned from here.
      def detect_contract_relevant_changes
        @contract_relevant_changes ||= changes_to_save.keys.intersect?(CONTRACT_RELEVANT_FIELDS) ||
                                       imputation_custom_value_changed?
      end

      def imputation_custom_value_changed?
        return false unless custom_field_values_changed?

        field_ids = RedmineContracts::Contract.where.not(imputation_custom_field_id: nil)
                                              .distinct
                                              .pluck(:imputation_custom_field_id)
        custom_field_values.any? do |value|
          field_ids.include?(value.custom_field_id) && value.value_was.to_s != value.value.to_s
        end
      end

      def reassign_contract_time_entries
        return unless @contract_relevant_changes

        @contract_relevant_changes = false
        contract_ids = TimeEntry.where(issue_id: id)
                                .includes(:contract, :project, issue: %i[project tracker custom_values])
                                .flat_map(&:reassign_contract!)
        contract_ids.compact.uniq.each do |contract_id|
          RedmineContracts::Contract.find_by(id: contract_id)&.recalculate_bonus_spent_hours!
        end
      end

      def clear_contract_relevant_changes
        @contract_relevant_changes = false
      end
    end
  end
end
