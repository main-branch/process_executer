# frozen_string_literal: true

require_relative 'support/installed_gem_check'

# The gem that `rake build` writes
def built_gem_file
  File.join('pkg', "#{Bundler::GemHelper.gemspec.full_name}.gem")
end

desc 'Install the built gem into an empty gem home and run a command through it'
task 'test:gem' => :build do
  expected = 'the installed gem ran this'

  # The child is the running Ruby, not `ruby`, which on PATH may be another Ruby
  output = InstalledGemCheck.run(built_gem_file, <<~RUBY)
    require 'process_executer'
    print ProcessExecuter.run_with_capture(RbConfig.ruby, '-e', 'print #{expected.inspect}').stdout
  RUBY
  raise "Expected the installed gem to capture #{expected.inspect}, got: #{output.inspect}" unless output == expected

  puts 'Gem Test Succeeded'
end

# Documentation hosts build on MRI, so that is where this is checked. YARD is not a
# development dependency on JRuby.
if RUBY_ENGINE == 'ruby'
  require_relative 'support/packaged_docs_check'

  desc 'Build the YARD docs from the built gem, as rubydoc.info does'
  task 'test:gem_docs' => :build do
    PackagedDocsCheck.run(built_gem_file)

    puts 'Gem Docs Test Succeeded'
  end
end
