# frozen_string_literal: true

# Read the version out of lib/process_executer/version.rb instead of requiring it.
#
# The Gemfile uses `gemspec`, so Bundler evaluates this file on every `bundle exec`.
# Requiring the version file here would define ProcessExecuter::VERSION in every
# spec process before the library loads, which hides a library that does not load
# the file itself, and would load the file before SimpleCov starts.
#
# release-please rewrites the `VERSION = '...'` assignment in place (see
# `version-file` in release-please-config.json), so matching on it stays correct
# across releases. The raise stops the build when the match fails, so a nil version
# never reaches the specification.
version_file = File.expand_path('lib/process_executer/version.rb', __dir__)
version = File.read(version_file)[/^\s*VERSION\s*=\s*['"]([^'"]+)['"]/, 1]
raise "Could not determine ProcessExecuter::VERSION from #{version_file}" if version.nil?

Gem::Specification.new do |spec|
  spec.name = 'process_executer'
  spec.version = version
  spec.authors = ['James Couball']
  spec.email = ['jcouball@yahoo.com']

  spec.summary = <<~SUMMARY
    Enhanced subprocess execution with timeouts, output capture, and flexible redirection
  SUMMARY

  spec.description = <<~DESCRIPTION
    ProcessExecuter provides a simple API for running commands in a subprocess,
    with options for capturing output, handling timeouts, logging, and more.
    It also provides the MonitoredPipe class which expands the output
    redirection capabilities of Ruby's Process.spawn.
  DESCRIPTION

  spec.license = 'MIT'
  spec.required_ruby_version = '>= 3.1.0'

  spec.metadata['allowed_push_host'] = 'https://rubygems.org'

  # Project links
  spec.homepage = "https://github.com/main-branch/#{spec.name}"
  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = spec.homepage
  spec.metadata['documentation_uri'] = "https://rubydoc.info/gems/#{spec.name}/#{spec.version}"
  spec.metadata['changelog_uri'] = "https://rubydoc.info/gems/#{spec.name}/#{spec.version}/file/CHANGELOG.md"

  # Specify which files should be added to the gem when it is released.
  #
  # This is an allowlist: the tracked files under lib/ and four documents. The
  # documents are the README and what rubydoc.info needs to build the published docs
  # from the gem, which is .yardopts and the extra files it names. `rake
  # test:gem_docs` fails when .yardopts names a file that is not listed here.
  #
  # The documents are listed directly, not through `git ls-files`, so `gem build`
  # fails when one is missing. `git ls-files` skips a path that matches nothing.
  spec.files = Dir.chdir(__dir__) { `git ls-files -z lib`.split("\x0") } +
               %w[.yardopts CHANGELOG.md LICENSE.txt README.md]
  spec.require_paths = ['lib']
  spec.requirements = [
    'Platform: Mac, Linux, or Windows',
    'Ruby: MRI 3.1 or later, TruffleRuby 24 or later, or JRuby 9.4 or later'
  ]

  spec.add_dependency 'logger', '~> 1.5'
  spec.add_dependency 'track_open_instances', '~> 0.1'

  spec.add_development_dependency 'bundler-audit', '~> 0.9'
  spec.add_development_dependency 'create_github_release', '~> 2.1'
  spec.add_development_dependency 'main_branch_shared_rubocop_config', '~> 0.1', '>= 0.1.4'
  spec.add_development_dependency 'rake', '~> 13.2'
  spec.add_development_dependency 'rspec', '~> 3.13'
  spec.add_development_dependency 'rubocop', '~> 1.66'
  spec.add_development_dependency 'semverify', '~> 0.3'
  # The ranges span two major versions because SimpleCov 1.x needs Ruby 3.2 or later
  # and this gem supports Ruby 3.1. Bundler picks the newest release the Ruby allows.
  spec.add_development_dependency 'simplecov', '>= 0.22', '< 2'
  spec.add_development_dependency 'simplecov-lcov', '~> 0.8'
  spec.add_development_dependency 'simplecov-rspec', '>= 0.3', '< 2'

  unless RUBY_PLATFORM == 'java'
    spec.add_development_dependency 'irb', '~> 1.6'
    spec.add_development_dependency 'redcarpet', '~> 3.6'
    spec.add_development_dependency 'yard', '~> 0.9', '>= 0.9.28'
    spec.add_development_dependency 'yardstick', '~> 0.9'
  end

  # For more information and examples about making a new gem, check out our
  # guide at: https://bundler.io/guides/creating_gem.html
  spec.metadata['rubygems_mfa_required'] = 'true'
end
