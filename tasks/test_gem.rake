# frozen_string_literal: true

require_relative 'support/installed_gem_check'

desc 'Install the built gem into an empty gem home and run a command through it'
task 'test:gem' => :build do
  gem_file = File.join('pkg', "#{Bundler::GemHelper.gemspec.full_name}.gem")
  expected = 'the installed gem ran this'

  # The child is the running Ruby, not `ruby`, which on PATH may be another Ruby
  output = InstalledGemCheck.run(gem_file, <<~RUBY)
    require 'process_executer'
    print ProcessExecuter.run_with_capture(RbConfig.ruby, '-e', 'print #{expected.inspect}').stdout
  RUBY
  raise "Expected the installed gem to capture #{expected.inspect}, got: #{output.inspect}" unless output == expected

  puts 'Gem Test Succeeded'
end
