# frozen_string_literal: true

# YARD and yardstick are not development dependencies on JRuby
unless RUBY_PLATFORM == 'java'
  require 'yard'

  YARD::Rake::YardocTask.new('yard:build') do |t|
    t.files = %w[lib/**/*.rb]
    t.stats_options = ['--list-undoc']
  end

  CLEAN << '.yardoc'
  CLEAN << 'doc'

  desc 'Run yardstick to show missing YARD doc elements'
  task :'yard:audit' do
    sh "yardstick 'lib/**/*.rb'"
  end

  require 'yardstick/rake/verify'

  Yardstick::Rake::Verify.new(:'yard:coverage') do |verify|
    verify.threshold = 100
    verify.require_exact_threshold = false
  end

  task yard: %i[yard:build yard:audit yard:coverage]
end
