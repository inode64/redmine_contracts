# Redmine Contracts Plugin (Redmine 6.0+)

Track a support contract across a Redmine project and its subprojects. Time logged on eligible issues
automatically reduces the balance. The plugin supports English and Spanish.

[Install](#install) · [Create a contract](#usage) · [Requirements](#requirements)

## Example

A customer buys 20 hours of support. Both projects below use the same contract.

| Entry | Hours used | Hours left |
| --- | ---: | ---: |
| Initial balance | 0 | 20 |
| Parent project · incident review | 3 | 17 |
| Subproject · follow-up | 2 | 15 |

Open **Hour contracts** to check the balance. Group the report by week or month to see where the hours went.

## Features

- Create contracts per project.
- Extend contracts by adding new hour bonuses.
- Edit and delete hour bonus lines.
- Track bonus rows with:
  - date
  - bonus name
  - invoice reference (free text)
  - total hours
  - spent hours
  - remaining hours
- Automatically consumes contract hours from issue time entries.
- Contracts are inherited by subprojects (fallback to parent chain).
- Manual button to recalculate spent hours by bonus date, including child projects.
- Recalculation supports negative balance and automatically readjusts when a new bonus is added.
- Optional multi-select issue versions per contract to impute only matching issue versions.
- Optional boolean issue custom field per contract: when an issue has it set, it decides whatever the
  version (checked is imputed, unchecked is not); when it is empty or not enabled for the issue's project
  or tracker, the version filter decides.
- Optional multi-select subprojects per contract to restrict where the contract applies.
- Optional report category field (issue custom field) to group report rows by category.
- Courtesy hours view for non-billed entries (boolean field missing/false) from contract start date.
- Hours report by issue/project/version from contract start date with grouping by week or month.
- Sort the hours report by any column, ascending or descending, from its header; rows are sorted within
  each group and the CSV and PDF exports keep the order.
- Contract-level selection of visible report fields (base fields + issue/time-entry custom fields).
- Frontend translations in English and Spanish.

## Requirements

- Redmine 6.0 or higher
- Ruby 3.3 or higher

## Data model

- `redmine_contracts`
- `redmine_contract_bonuses`
- `time_entries.contract_id` (automatic assignment to active contract)

## Install

1. Copy folder to Redmine plugins path:
   - `plugins/redmine_contracts`
2. Run migrations:
   - `bundle exec rake redmine:plugins:migrate NAME=redmine_contracts RAILS_ENV=production`
3. Restart Redmine.

## Usage

1. Open a project.
2. Go to **Hour contracts** tab.
3. Create a contract.
4. Add one or more hour bonuses.
5. Log time on project issues; hours are automatically consumed.

## Notes

- Bonus spent/remaining rows are shown using FIFO consumption by bonus date.
- Time entries are linked to the nearest active contract that covers them (project, filters and start date).
  The link is re-evaluated when the entry or its issue changes project, version or imputation field, and
  a recalculation releases entries the contract no longer covers.
- Changing the report category from the report requires the **Edit categories in contract reports** or **Manage contracts** permission; it only applies to issues the user can see and whose category field the workflow leaves editable.
- The hours report never reveals issues or custom field values the viewer cannot see: those rows keep their date, bonus and hours so totals still match the consumed bonuses.
