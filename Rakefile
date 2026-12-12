# frozen_string_literal: true

require 'bundler'

begin
  Bundler.setup(:default, :development)
rescue Bundler::BundlerError => e
  warn e.message
  warn 'Run `bundle install` to install missing gems'
  exit e.status_code
end

require 'rake/clean'

# Load all .rake files from tasks and its subdirectories.
Dir.glob('tasks/**/*.rake').each { |r| load r }

default_tasks = %w[spec]
# RuboCop raises internal errors when run on TruffleRuby, so skip it there
default_tasks << 'rubocop' unless RUBY_ENGINE == 'truffleruby'
# actionlint and shellcheck are not gems, so this aborts with an install hint where
# either is missing
default_tasks << 'lint:actions'
# lychee and markdownlint are not gems either, and their tasks abort the same way
default_tasks << 'lint:markdown' << 'lint:markdown-links'
# tasks/yard.rake defines the yard task only where YARD is installed
default_tasks << 'yard' if Rake::Task.task_defined?(:yard)
default_tasks += %w[bundle:audit build test:gem]
# tasks/test_gem.rake defines test:gem_docs only on MRI
default_tasks << 'test:gem_docs' if Rake::Task.task_defined?('test:gem_docs')

desc 'Run every task the CI jobs run between them'
task default: default_tasks
