# frozen_string_literal: true

require_relative 'redmine_contracts/patches/issue_patch'
require_relative 'redmine_contracts/patches/project_patch'
require_relative 'redmine_contracts/patches/time_entry_patch'

module RedmineContracts
  module Patches
    def self.apply
      require_dependency 'issue'
      require_dependency 'project'
      require_dependency 'time_entry'

      Issue.include(RedmineContracts::Patches::IssuePatch) unless Issue.include?(RedmineContracts::Patches::IssuePatch)
      Project.include(RedmineContracts::Patches::ProjectPatch) unless Project.include?(RedmineContracts::Patches::ProjectPatch)
      TimeEntry.include(RedmineContracts::Patches::TimeEntryPatch) unless TimeEntry.include?(RedmineContracts::Patches::TimeEntryPatch)
    end
  end
end
