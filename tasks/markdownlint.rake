# frozen_string_literal: true

require_relative 'support/external_tool'

# Markdown style checking with markdownlint (the markdownlint-cli package).
#
# This task is part of the default task, so markdownlint is required to run `rake`.
# It is configured in .markdownlint.yml. The Lint and Docs job in
# .github/workflows/continuous-integration.yml installs the newest markdownlint-cli and
# runs this same task on every pull request, so a local run can pass files that CI
# rejects, or the reverse, when the two versions differ.
#
# The task lints the markdown files git tracks. Listing them with git, and not letting
# markdownlint walk the directory, keeps untracked trees out: node_modules, and the
# vendor/bundle that the CI job's Ruby setup creates inside the checkout. A new
# markdown file is linted once it is staged.
#
# CHANGELOG.md is left out. release-please writes it and nobody edits it by hand, so a
# finding in it could not be fixed.

namespace :lint do
  desc 'Check the style of the markdown files with markdownlint (requires markdownlint on PATH)'
  task :markdown do
    root = File.expand_path('..', __dir__)
    files = Dir.chdir(root) { `git ls-files -z -- "*.md"`.split("\0") } - ['CHANGELOG.md']
    # Without file arguments markdownlint lints nothing and exits 0, so an empty list
    # would pass without checking anything.
    abort 'rake lint:markdown found no tracked markdown files' if files.empty?

    command = ['markdownlint', '--config', '.markdownlint.yml', *files]
    ExternalTool.run(command, task: 'lint:markdown', install_hint: <<~HINT)
      Install with one of:
        macOS    brew install markdownlint-cli
        npm      npm install --global markdownlint-cli
      Others: https://github.com/igorshubovych/markdownlint-cli#installation
    HINT
  end
end
