# frozen_string_literal: true

module RedmineContracts
  class Contract < ApplicationRecord
    self.table_name = 'redmine_contracts'
    AVAILABLE_REPORT_FIELD_KEYS = %w[date project issue version bonus hours].freeze
    REPORT_CUSTOM_FIELD_KEY_PATTERN = /\A(?<scope>issue|time_entry)_cf_(?<id>\d+)\z/.freeze
    DEFAULT_REPORT_FIELD_KEYS = AVAILABLE_REPORT_FIELD_KEYS.dup.freeze
    RECALCULATION_TRIGGER_FIELDS = %w[
      started_on
      imputation_custom_field_id
      imputation_version_ids
      applied_subproject_ids
    ].freeze
    # Everything imputable_time_entry? touches, so checking thousands of
    # entries does not issue several queries per entry.
    IMPUTATION_PRELOAD = [:project, { issue: %i[project tracker custom_values] }].freeze

    def self.custom_report_field_key(scope, custom_field_id)
      "#{scope}_cf_#{custom_field_id}"
    end

    def self.parse_custom_report_field_key(key)
      match = REPORT_CUSTOM_FIELD_KEY_PATTERN.match(key.to_s)
      return nil unless match

      { scope: match[:scope], id: match[:id].to_i }
    end

    belongs_to :project
    belongs_to :imputation_custom_field,
               class_name: 'IssueCustomField',
               foreign_key: :imputation_custom_field_id,
               optional: true
    belongs_to :report_category_custom_field,
               class_name: 'IssueCustomField',
               foreign_key: :report_category_custom_field_id,
               optional: true

    has_many :bonuses,
             -> { order(:awarded_on, :id) },
             class_name: 'RedmineContracts::ContractBonus',
             foreign_key: :contract_id,
             inverse_of: :contract,
             dependent: :destroy

    has_many :time_entries,
             class_name: 'TimeEntry',
             foreign_key: :contract_id,
             inverse_of: :contract,
             dependent: :nullify

    validates :name, presence: true
    validates :started_on, presence: true
    validates :status, presence: true, inclusion: { in: %w[active closed] }
    validate :validate_imputation_custom_field
    validate :validate_report_category_custom_field
    validate :validate_imputation_versions
    validate :validate_applied_subprojects
    validate :validate_report_visible_fields

    scope :for_project, ->(project) { where(project:) }
    scope :for_projects, ->(project_ids) { where(project_id: Array(project_ids)) }
    scope :active, -> { where(status: 'active') }

    def imputation_version_ids=(value)
      self[:imputation_version_ids] = normalize_version_ids(value).join(',')
    end

    def applied_subproject_ids=(value)
      self[:applied_subproject_ids] = normalize_project_ids(value).join(',')
    end

    def report_visible_field_keys
      normalize_report_field_keys(self[:report_visible_field_keys])
    end

    def report_visible_field_keys=(value)
      self[:report_visible_field_keys] = normalize_report_field_keys(value).join(',')
    end

    def selected_report_visible_field_keys
      selected_keys = report_visible_field_keys
      return DEFAULT_REPORT_FIELD_KEYS if selected_keys.empty?

      normalized_keys = selected_keys.select { |key| report_field_key_valid?(key) }
      normalized_keys.empty? ? DEFAULT_REPORT_FIELD_KEYS : normalized_keys
    end

    def self.project_lineage_ids(project)
      current = project.is_a?(Project) ? project : Project.find_by(id: project)
      current ? current.self_and_ancestors.pluck(:id) : []
    end

    def self.visible_from_project(project)
      project_obj = project.is_a?(Project) ? project : Project.find_by(id: project)
      return [] unless project_obj

      for_projects(project_lineage_ids(project_obj))
        .includes(:project)
        .order(started_on: :desc, id: :desc)
        .select { |contract| contract.applies_to_project?(project_obj) }
    end

    def self.active_for_project(project, time_entry = nil)
      project_obj = project.is_a?(Project) ? project : Project.find_by(id: project)
      return nil unless project_obj

      project_lineage_ids(project_obj).reverse_each do |project_id|
        active.where(project_id: project_id).order(started_on: :desc, id: :desc).each do |contract|
          next unless contract.applies_to_project?(project_obj)

          return contract if time_entry.nil? || contract.covers_time_entry?(time_entry)
        end
      end

      nil
    end

    def total_hours = bonuses.sum(:hours_total).to_f

    def spent_hours
      bonus_rows.sum { |row| row[:consumed_hours].to_f }
    end

    def remaining_hours = total_hours - spent_hours

    def bonus_rows
      return bonus_rows_from_cache if bonus_rows_cached?

      bonus_rows_fifo
    end

    def imputable_time_entry?(entry)
      source_project = entry.issue&.project || entry.project
      return false unless applies_to_project?(source_project)

      issue = entry.issue
      return false unless issue

      # A checked or unchecked billable field decides; when the issue lacks the
      # field (not enabled for its project or tracker) or leaves it empty, the
      # version filter does.
      if imputation_custom_field_id.present? && issue_has_custom_field?(issue, imputation_custom_field_id)
        billable = issue.custom_field_value(imputation_custom_field_id)
        return truthy_custom_value?(billable) if billable.present?
      end

      issue_version_allowed?(issue)
    end

    def covers_time_entry?(entry)
      started_on.present? && entry.spent_on.present? && entry.spent_on >= started_on && imputable_time_entry?(entry)
    end

    def selected_version_ids = normalize_version_ids(imputation_version_ids)

    def selected_versions
      ids = selected_version_ids
      return [] if ids.empty?

      versions_by_id = Version.where(id: ids).index_by(&:id)
      ids.filter_map { |version_id| versions_by_id[version_id] }
    end

    def courtesy_rows
      return [] if started_on.blank? || imputation_custom_field_id.blank?

      courtesy_candidate_entries.filter_map do |entry|
        next unless courtesy_time_entry?(entry)

        {
          entry:,
          issue: entry.issue,
          project: entry.issue&.project || entry.project,
          hours: entry.hours.to_f
        }
      end
    end

    def courtesy_hours
      courtesy_rows.sum { |row| row[:hours] }
    end

    def report_rows(bonus_id: nil)
      selected_bonus_id = bonus_id.present? ? bonus_id.to_i : nil
      entries = report_candidate_entries.to_a
      allocations_by_entry_id = report_bonus_allocations_by_entry_id(entries)
      rows = []

      entries.each do |entry|
        next unless imputable_time_entry?(entry)

        allocations = allocations_by_entry_id[entry.id] || []
        filtered_allocations = if selected_bonus_id
                                 allocations.select { |allocation| allocation[:bonus_id] == selected_bonus_id }
                               else
                                 allocations
                               end
        issue = entry.issue
        base_row = {
          time_entry: entry,
          date: entry.spent_on || entry.created_on&.to_date,
          issue:,
          project: issue&.project || entry.project,
          version: issue&.fixed_version
        }

        if filtered_allocations.any?
          filtered_allocations.each do |allocation|
            allocation_hours = allocation[:hours].to_f
            next unless allocation_hours.positive?

            rows << base_row.merge(
              hours: allocation_hours,
              bonus_label: allocation[:bonus_name].presence || '-'
            )
          end
          next
        end

        next if selected_bonus_id

        entry_hours = entry.hours.to_f
        next unless entry_hours.positive?

        rows << base_row.merge(hours: entry_hours, bonus_label: '-')
      end

      rows
    end

    def reportable_issue?(issue)
      issue_obj = issue.is_a?(Issue) ? issue : Issue.find_by(id: issue)
      return false unless issue_obj

      report_candidate_entries.where(issue_id: issue_obj.id).any? do |entry|
        entry.hours.to_f.positive? && imputable_time_entry?(entry)
      end
    end

    def recalculate_required_for_saved_changes?
      previous_changes.keys.intersect?(RECALCULATION_TRIGGER_FIELDS)
    end

    def selected_applied_subproject_ids = normalize_project_ids(applied_subproject_ids)

    def selected_applied_subprojects
      ids = selected_applied_subproject_ids
      return [] if ids.empty?

      projects_by_id = Project.where(id: ids).index_by(&:id)
      ids.filter_map { |project_id| projects_by_id[project_id] }
    end

    def applies_to_project?(target_project)
      project_obj = target_project.is_a?(Project) ? target_project : Project.find_by(id: target_project)
      return false unless project_obj
      return true if project_obj.id == project_id
      return false unless project_in_owner_tree?(project_obj)

      ids = selected_applied_subproject_ids
      ids.empty? || ids.include?(project_obj.id)
    end

    def recalculate_bonus_spent_hours!
      ordered_bonuses = bonuses.to_a
      imputable_entries = time_entries_for_recalculation
                          .includes(IMPUTATION_PRELOAD)
                          .order(spent_on: :asc, id: :asc)
                          .select { |entry| imputable_time_entry?(entry) }
      eligible_entries = imputable_entries.select { |entry| entry.hours.to_f.positive? }

      result = allocate_entries_to_bonuses(eligible_entries, ordered_bonuses)

      unlinked_eligible_ids = eligible_entries.select { |entry| entry.contract_id.nil? }.map(&:id)
      linked_entries = TimeEntry.where(id: unlinked_eligible_ids, contract_id: nil).update_all(contract_id: id)

      # Links outlive the conditions that created them (issue moved, filters or
      # start date changed); release them so the courtesy view and other
      # contracts can take those entries.
      unlinked_entries = TimeEntry.where(contract_id: id)
                                  .where.not(id: imputable_entries.map(&:id))
                                  .update_all(contract_id: nil)

      transaction do
        ordered_bonuses.each do |bonus|
          bonus.update_columns(
            hours_spent_cache: result[:spent_by_bonus][bonus.id].round(2),
            updated_at: Time.current
          )
        end
      end

      touch if persisted?

      {
        allocated_hours: result[:spent_by_bonus].values.sum.round(2),
        uncovered_hours: result[:uncovered_hours].round(2),
        negative_hours: result[:negative_hours].round(2),
        linked_entries:,
        unlinked_entries:
      }
    end

    private

    def time_entries_for_recalculation
      return TimeEntry.none unless started_on

      contract_time_entries
    end

    # Entries linked to this contract plus unlinked ones it may claim; entries
    # linked to another contract are consumed by that contract only.
    def contract_time_entries
      linked = TimeEntry.where(contract_id: id)
      inheritable = TimeEntry.where(contract_id: nil, project_id: applicable_project_ids)
      linked.or(inheritable).where(spent_on: started_on..)
    end

    def project_tree_ids
      project.self_and_descendants.pluck(:id)
    end

    def applicable_project_ids
      explicit_ids = selected_applied_subproject_ids
      ids = explicit_ids.empty? ? project_tree_ids : [project_id] + explicit_ids
      ids.map(&:to_i).uniq
    end

    def bonus_rows_cached?
      bonuses.where.not(hours_spent_cache: nil).any?
    end

    def bonus_rows_from_cache
      bonuses.map do |bonus|
        total = bonus.hours_total.to_f
        consumed = bonus.hours_spent_cache.to_f
        remaining = total - consumed

        {
          bonus:,
          consumed_hours: consumed,
          remaining_hours: remaining
        }
      end
    end

    def bonus_rows_fifo
      return [] if bonuses.empty?

      remaining_to_allocate = spent_hours_from_entries

      bonuses.map do |bonus|
        total = bonus.hours_total.to_f
        consumed = [total, [remaining_to_allocate, 0.0].max].min
        remaining = total - consumed
        remaining_to_allocate -= consumed

        {
          bonus:,
          consumed_hours: consumed,
          remaining_hours: remaining
        }
      end
    end

    def spent_hours_from_entries
      time_entries_for_recalculation.includes(IMPUTATION_PRELOAD).sum do |entry|
        imputable_time_entry?(entry) ? entry.hours.to_f : 0.0
      end
    end

    def report_bonus_allocations_by_entry_id(entries)
      epsilon = 0.00001
      ordered_bonuses = bonuses.to_a
      bonuses_by_id = ordered_bonuses.index_by(&:id)
      eligible_entries = entries.select { |entry| imputable_time_entry?(entry) && entry.hours.to_f.positive? }

      result = allocate_entries_to_bonuses(eligible_entries, ordered_bonuses)

      result[:allocations_by_entry].transform_values do |bonus_hours|
        bonus_hours.filter_map do |bonus_id, allocated_hours|
          bonus = bonuses_by_id[bonus_id]
          next unless bonus
          next unless allocated_hours.to_f > epsilon

          {
            bonus_id: bonus.id,
            bonus_name: bonus.name.to_s,
            bonus_awarded_on: bonus.awarded_on,
            hours: allocated_hours.to_f.round(2)
          }
        end.sort_by { |allocation| [allocation[:bonus_awarded_on], allocation[:bonus_id]] }
      end
    end

    # Shared FIFO allocator used by recalculate_bonus_spent_hours! and the report:
    # drains a per-entry debt queue against bonuses in award order. Remaining debt
    # spills onto the latest bonus as negative balance, or becomes uncovered hours
    # when there are no bonuses at all.
    def allocate_entries_to_bonuses(entries, ordered_bonuses)
      epsilon = 0.00001
      spent_by_bonus = Hash.new(0.0)
      allocations_by_entry = Hash.new { |hash, key| hash[key] = Hash.new(0.0) }
      debt_queue = []
      current_bonus_index = 0

      drain_debt_into = lambda do |bonus|
        capacity = bonus.hours_total.to_f - spent_by_bonus[bonus.id]
        while capacity > epsilon && debt_queue.any?
          debt = debt_queue.first
          allocated = [capacity, debt[:hours]].min
          break unless allocated.positive?

          allocations_by_entry[debt[:entry_id]][bonus.id] += allocated
          spent_by_bonus[bonus.id] += allocated
          debt[:hours] -= allocated
          capacity -= allocated

          debt_queue.shift if debt[:hours] <= epsilon
        end
        capacity
      end

      entries.each do |entry|
        hours_left = entry.hours.to_f
        entry_date = entry.spent_on || entry.created_on&.to_date || Date.current

        while hours_left > epsilon
          bonus = ordered_bonuses[current_bonus_index]
          break unless bonus
          break if bonus.awarded_on > entry_date

          capacity = bonus.hours_total.to_f - spent_by_bonus[bonus.id]
          if capacity <= epsilon
            current_bonus_index += 1
            next
          end

          capacity = drain_debt_into.call(bonus)
          if capacity <= epsilon
            current_bonus_index += 1
            next
          end

          allocated = [hours_left, capacity].min
          allocations_by_entry[entry.id][bonus.id] += allocated
          spent_by_bonus[bonus.id] += allocated
          hours_left -= allocated

          current_bonus_index += 1 if (capacity - allocated) <= epsilon
        end

        debt_queue << { entry_id: entry.id, hours: hours_left } if hours_left > epsilon
      end

      ordered_bonuses.each do |bonus|
        break if debt_queue.empty?

        drain_debt_into.call(bonus)
      end

      uncovered_hours = 0.0
      negative_hours = 0.0
      if debt_queue.any?
        if ordered_bonuses.any?
          last_bonus_id = ordered_bonuses.last.id
          debt_queue.each do |debt|
            next unless debt[:hours] > epsilon

            allocations_by_entry[debt[:entry_id]][last_bonus_id] += debt[:hours]
            spent_by_bonus[last_bonus_id] += debt[:hours]
            negative_hours += debt[:hours]
          end
        else
          uncovered_hours = debt_queue.sum { |debt| debt[:hours] }
        end
      end

      {
        spent_by_bonus:,
        allocations_by_entry:,
        uncovered_hours:,
        negative_hours:
      }
    end

    def validate_imputation_custom_field
      return if imputation_custom_field_id.blank?

      custom_field = IssueCustomField.find_by(id: imputation_custom_field_id)
      return if custom_field&.field_format == 'bool'

      errors.add(:imputation_custom_field_id, :invalid)
    end

    def validate_imputation_versions
      version_ids = selected_version_ids
      return if version_ids.empty?

      existing_ids = Version.where(id: version_ids).pluck(:id)
      return if (version_ids - existing_ids).empty?

      errors.add(:imputation_version_ids, :invalid)
    end

    def validate_report_category_custom_field
      return if report_category_custom_field_id.blank?

      custom_field = IssueCustomField.find_by(id: report_category_custom_field_id)
      return if custom_field&.field_format == 'list'

      errors.add(:report_category_custom_field_id, :invalid)
    end

    def validate_applied_subprojects
      ids = selected_applied_subproject_ids
      return if ids.empty? || project.nil?

      valid_ids = project.self_and_descendants.where(id: ids).pluck(:id)
      errors.add(:applied_subproject_ids, :invalid) if (ids - valid_ids).any?
    end

    def validate_report_visible_fields
      return if report_visible_field_keys.empty?

      invalid_keys = report_visible_field_keys.reject { |key| report_field_key_valid?(key) }
      errors.add(:report_visible_field_keys, :invalid) if invalid_keys.any?
    end

    def issue_version_allowed?(issue)
      version_ids = selected_version_ids
      return true if version_ids.empty?
      return false unless issue

      version_ids.include?(issue.fixed_version_id.to_i)
    end

    def courtesy_time_entry?(entry)
      return false if imputation_custom_field_id.blank?

      source_project = entry.issue&.project || entry.project
      return false unless applies_to_project?(source_project)
      return false unless entry.spent_on && started_on && entry.spent_on >= started_on
      return false unless entry.issue
      return false if entry.contract_id == id

      issue_value = entry.issue.custom_field_value(imputation_custom_field_id)
      !truthy_custom_value?(issue_value)
    end

    def issue_has_custom_field?(issue, custom_field_id)
      issue.custom_field_values.any? { |cfv| cfv.custom_field_id.to_i == custom_field_id.to_i }
    end

    def normalize_csv_tokens(value)
      Array(value).flat_map { |item| item.to_s.split(',') }.map(&:strip).reject(&:blank?)
    end

    def normalize_version_ids(value)
      normalize_csv_tokens(value).map(&:to_i).uniq
    end

    alias normalize_project_ids normalize_version_ids

    def normalize_report_field_keys(value)
      normalize_csv_tokens(value).uniq.select { |key| report_field_key_valid?(key) }
    end

    def report_field_key_valid?(key)
      normalized = key.to_s
      AVAILABLE_REPORT_FIELD_KEYS.include?(normalized) || normalized.match?(REPORT_CUSTOM_FIELD_KEY_PATTERN)
    end

    def base_candidate_entries
      return TimeEntry.none unless started_on

      contract_time_entries.where.not(issue_id: nil).order(:spent_on, :id)
    end

    def courtesy_candidate_entries
      base_candidate_entries.includes(IMPUTATION_PRELOAD)
    end

    def report_candidate_entries
      base_candidate_entries.includes(:project, :custom_values, issue: %i[project tracker fixed_version custom_values])
    end

    def project_in_owner_tree?(candidate_project)
      return false unless candidate_project && project

      project.is_or_is_ancestor_of?(candidate_project)
    end

    def truthy_custom_value?(value)
      raw = value.respond_to?(:value) ? value.value : value
      ActiveModel::Type::Boolean.new.cast(raw) == true
    end
  end
end
