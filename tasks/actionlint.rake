# frozen_string_literal: true

require_relative 'support/external_tool'

# GitHub Actions workflow linting with actionlint.
#
# This task is part of the default task, so actionlint and shellcheck are required to
# run `rake`. The Lint and Docs job in .github/workflows/continuous-integration.yml
# runs the same check on every pull request. CI runs the newest actionlint release
# with the runner's shellcheck, so a local run can pass a workflow that CI rejects, or
# the reverse, when the two versions differ.
#
# actionlint uses shellcheck to lint the shell in `run:` steps. Without shellcheck it
# skips that part and says so only under `-verbose`, so the task requires shellcheck
# too: a run that passes has checked what the CI job checks.

namespace :lint do
  desc 'Lint the GitHub Actions workflows with actionlint (requires actionlint and shellcheck on PATH)'
  task :actions do
    workflows = Dir.glob(File.expand_path('../.github/workflows/*.{yml,yaml}', __dir__))
    # Without file arguments actionlint looks for a workflows directory above the
    # current directory, so an empty glob would lint whatever it finds there instead of
    # reporting that nothing matched here.
    abort 'rake lint:actions found no workflow files under .github/workflows' if workflows.empty?

    # Checked first so that a missing shellcheck stops the task before actionlint runs
    # without it. The version it prints also records which shellcheck was used.
    ExternalTool.run(%w[shellcheck --version], task: 'lint:actions', install_hint: <<~HINT)
      Install with one of:
        macOS    brew install shellcheck
        Debian   apt install shellcheck
        Windows  winget install koalaman.shellcheck
      Others: https://github.com/koalaman/shellcheck#installing
    HINT

    # `-pyflakes ''` disables the pyflakes integration, as the CI job does, so the local
    # run and the job check the same things.
    ExternalTool.run(['actionlint', '-pyflakes', '', *workflows], task: 'lint:actions', install_hint: <<~HINT)
      Install with one of:
        macOS    brew install actionlint
        Arch     pacman -S actionlint
        Windows  winget install rhysd.actionlint
        Go       go install github.com/rhysd/actionlint/cmd/actionlint@latest
      Others: https://github.com/rhysd/actionlint/blob/main/docs/install.md
    HINT
  end
end
