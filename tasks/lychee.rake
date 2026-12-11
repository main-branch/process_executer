# frozen_string_literal: true

require_relative 'support/external_tool'

# Markdown link checking with lychee.
#
# This task is part of the default task, so lychee is required to run `rake`. It is
# configured in .lychee.toml, which needs lychee 0.24.0 or later. The Lint and Docs job
# in .github/workflows/continuous-integration.yml runs the same check on every pull
# request, with the newest lychee release.
#
# A run that passes here can still fail in that job, in three ways:
#
#   * Filename case. macOS ignores case in filenames by default and Linux does not, so
#     a link to `readme.md` resolves here against README.md and fails in CI.
#   * No links found. The CI action fails when lychee finds nothing to check, which is
#     what a badly broken .lychee.toml produces. lychee itself exits 0 then, so this
#     task passes.
#   * Untracked files. lychee skips what .gitignore lists, but it scans a file that is
#     only untracked, and CI sees committed files alone. This one can fail here and
#     pass in CI.

namespace :lint do
  desc 'Check markdown links and heading anchors with lychee (requires lychee on PATH)'
  task :'markdown-links' do
    ExternalTool.run(%w[lychee --config .lychee.toml .], task: 'lint:markdown-links', install_hint: <<~HINT)
      Install lychee 0.24.0 or later with one of:
        macOS    brew install lychee
        Ubuntu   snap install lychee
        Arch     pacman -S lychee
        Windows  winget install --id lycheeverse.lychee
      Others: https://github.com/lycheeverse/lychee#installation
    HINT
  end
end
