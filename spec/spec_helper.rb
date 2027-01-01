# frozen_string_literal: true

require 'rbconfig'
require 'rspec'

RSpec.configure do |config|
  # Enable flags like --only-failures and --next-failure
  config.example_status_persistence_file_path = '.rspec_status'

  # Disable RSpec exposing methods globally on `Module` and `main`
  config.disable_monkey_patching!

  config.expect_with :rspec do |c|
    c.syntax = :expect
  end

  config.after(:each) do
    # Make sure there are no open instance of ProcessExecuter::MonitoredPipe
    # after each test
    ProcessExecuter::MonitoredPipe.assert_no_open_instances
  end
end

# Check if the Ruby interpreter is JRuby or TruffleRuby
def truffleruby? = RUBY_ENGINE == 'truffleruby'
def jruby? = RUBY_ENGINE == 'jruby'
def mri? = RUBY_ENGINE == 'ruby'

if jruby?
  require 'java'
  def os_name = (@os_name = java.lang.System.getProperty('os.name').downcase)
  def windows? = os_name.include?('win')
  def mac? = os_name.include?('mac') || os_name.include?('darwin')
  def linux? = os_name.include?('nix') || os_name.include?('nux') || os_name.include?('aix')
else
  def windows? = Gem.win_platform?
  def mac? = RUBY_PLATFORM.match?(/darwin/)
  def linux? = RUBY_PLATFORM.match?(/linux/)
end

# A destination for MonitoredPipe whose #write does not return until #release is called
class BlockingDestination
  def initialize
    @release = Queue.new
    @writing = false
  end

  def writing? = @writing

  def write(data)
    @writing = true
    @release.pop
    data.bytesize
  end

  # Every #write returns from now on: popping a closed, empty queue returns nil
  def release = @release.close

  def close = nil
end

def ruby_command(code) = [RbConfig.ruby, '-e', code]

# Whether the process is currently running (POSIX only)
#
# A terminated process that has not been reaped yet (a zombie) is NOT
# running: it can do no further work and holds no file descriptors.
# `Process.kill(0, pid)` cannot make that distinction -- it succeeds for
# zombies too -- and a killed descendant that is not this process's child
# stays a zombie until the system reaper collects it, so ask `ps` for the
# process state instead. `ps` prints nothing for a pid that does not exist
# and a state starting with `Z` for a zombie.
def process_running?(pid)
  state = `ps -o state= -p #{Integer(pid)}`.strip
  !state.empty? && !state.start_with?('Z')
end

# Poll until the process with the given pid is dead or `within` seconds pass
#
# Returns true if the process is no longer running (exited, killed, or a
# zombie awaiting the system reaper) before the deadline and false if it is
# still running when the deadline passes. POSIX only, like
# {#process_running?} which it polls.
def process_dead?(pid, within:)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
  loop do
    return true unless process_running?(pid)
    return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    sleep(0.01)
  end
end

# SimpleCov configuration
#
require 'simplecov'
require 'simplecov-lcov'
require 'simplecov-rspec'

def ci_build? = ENV.fetch('GITHUB_ACTIONS', 'false') == 'true'

if ci_build?
  SimpleCov.formatters = [
    SimpleCov::Formatter::HTMLFormatter,
    SimpleCov::Formatter::LcovFormatter
  ]
end

RSpec.shared_examples 'a valid option value was given' do |option, encoding|
  let(:option) { option }
  let(:encoding) { encoding }
  let(:options_hash) { { option => encoding } }
  it "should set options.#{option} to #{encoding.inspect}" do
    expect(subject.send(option)).to eq(encoding)
  end
end

RSpec.shared_examples 'an invalid option value was given' do |option, encoding, message|
  let(:option) { option }
  let(:encoding) { encoding }
  let(:options_hash) { { option => encoding } }

  it "should raise a ProcessExecuter::ArgumentError for #{encoding.inspect}" do
    expect { subject }.to(
      raise_error(
        ProcessExecuter::ArgumentError,
        message
      )
    )
  end
end

RSpec.shared_examples 'a Boolean option' do |option|
  value = true
  context "when given { #{option}: #{value} }" do
    it_behaves_like 'a valid option value was given', option, value
  end

  value = false
  context "when given { #{option}: #{value} }" do
    it_behaves_like 'a valid option value was given', option, value
  end

  value = 'non_boolean_value'
  context "when given { #{option}: #{value.inspect} }" do
    it_behaves_like(
      'an invalid option value was given', option, value,
      "#{option} must be true or false but was #{value.inspect}"
    )
  end
end

RSpec.shared_examples 'an encoding option' do |option, default:|
  encoding = nil
  context "when given { #{option}: #{encoding.inspect} }" do
    it_behaves_like 'a valid option value was given', option, encoding
  end

  context "when given { #{option}: <Encoding object> }" do
    encoding = Encoding::UTF_8
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like 'a valid option value was given', option, encoding
    end
  end

  context "when given { #{option}: <String> }" do
    encoding = 'UTF-8'
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like 'a valid option value was given', option, encoding
    end

    encoding = 'invalid_encoding_name'
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like(
        'an invalid option value was given', option, encoding,
        %(#{option} specifies an unknown encoding name: "#{encoding}")
      )
    end
  end

  context "when given { #{option}: <Symbol> }" do
    encoding = :binary
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like 'a valid option value was given', option, encoding
    end

    encoding = :default_external
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like 'a valid option value was given', option, encoding
    end

    encoding = :invalid_encoding_symbol
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like(
        'an invalid option value was given', option, encoding,
        "#{option} when given as a symbol must be :binary or :default_external, " \
        "but was #{encoding.inspect}"
      )
    end
  end

  context "when given { #{option}: <Invalid encoding type> }" do
    encoding = 1 # Integers are not a valid encoding type
    context "when given { #{option}: #{encoding.inspect} }" do
      it_behaves_like(
        'an invalid option value was given', option, encoding,
        "#{option} must be an Encoding object, String, " \
        "Symbol (:binary, :default_external), or nil, but was #{encoding.inspect}"
      )
    end
  end

  context "when the #{option} option is not given" do
    it "should set options.#{option} to the default value #{default.inspect}" do
      expect(subject.send(option)).to eq(default)
    end
  end
end

RSpec.shared_examples 'a logger option' do |option|
  logger = nil
  context "when given { #{option}: #{logger.inspect} }" do
    it_behaves_like(
      'an invalid option value was given', option, logger,
      "#{option} must respond to #info and #debug but was #{logger.inspect}"
    )
  end

  logger = Logger.new(nil)
  context "when given { #{option}: #{logger.inspect} }" do
    it_behaves_like 'a valid option value was given', option, logger
  end

  logger = 'non_logger_object'
  context "when given { #{option}: #{logger.inspect} }" do
    it_behaves_like(
      'an invalid option value was given', option, logger,
      "#{option} must respond to #info and #debug but was #{logger.inspect}"
    )
  end
end

RSpec.shared_examples 'a timeout option' do |option|
  timeout_after = nil
  context "when given { #{option}: #{timeout_after.inspect} }" do
    it_behaves_like 'a valid option value was given', option, timeout_after
  end

  timeout_after = 10
  context "when given { #{option}: #{timeout_after.inspect} }" do
    it_behaves_like 'a valid option value was given', option, timeout_after
  end

  timeout_after = 1.5
  context "when given { #{option}: #{timeout_after.inspect} }" do
    it_behaves_like 'a valid option value was given', option, timeout_after
  end

  timeout_after = 0
  context "when given { #{option}: #{timeout_after.inspect} }" do
    it_behaves_like 'a valid option value was given', option, timeout_after
  end

  timeout_after = -1
  context "when given { #{option}: #{timeout_after.inspect} }" do
    it_behaves_like(
      'an invalid option value was given', option, timeout_after,
      "#{option} must be nil or a non-negative real number but was #{timeout_after.inspect}"
    )
  end

  timeout_after = 'non_numeric_object'
  context "when given { #{option}: #{timeout_after.inspect} }" do
    it_behaves_like(
      'an invalid option value was given', option, timeout_after,
      "#{option} must be nil or a non-negative real number but was #{timeout_after.inspect}"
    )
  end
end

# @example
#   describe 'ProcessExecuter::Options::RunOptions' do
#     non_spawn_options = {    other_options = {
#       logger: Logger.new(StringIO.new),
#       raise_errors: false
#     }
#     it_behaves_like 'it returns only Process.spawn options', **non_spawn_options
#
RSpec.shared_examples 'it returns only Process.spawn options' do |**non_spawn_options|
  spawn_options = {
    unsetenv_others: true,
    pgroup: 900,
    new_pgroup: true,
    rlimit_resourcename: [1, 2],
    umask: 0o644,
    close_others: true,
    chdir: '/tmp',
    out: '/dev/null',
    err: '/dev/null',
    in: '/dev/null',
    0 => '/dev/null',
    1 => '/dev/null',
    2 => '/dev/null',
    $stdout => '/dev/null',
    [1, 2] => '/dev/null',
    [$stdout, $stderr] => '/dev/null'
  }

  let(:spawn_options) { spawn_options }

  subject { described_class.new(**spawn_options, **non_spawn_options).spawn_options }

  it { is_expected.to eq(spawn_options) }
end

# Coverage results from JRuby, TruffleRuby, and Windows are incomplete, so only
# enforce the coverage threshold on MRI builds that are not on Windows. Setting
# the FAIL_ON_LOW_COVERAGE environment variable overrides this (simplecov-rspec
# gives the env var precedence over the fail_on_low_coverage option).
#
# Spec files are included in the coverage measurement, which shows spec code that
# no longer runs. Code in spec files that only runs on some platforms is excluded
# from coverage with `# :nocov:` comments.
#
# Ruby 3.1 runs SimpleCov 0.22 and simplecov-rspec 0.x, which name this option differently.
simplecov_v1 = Gem.loaded_specs['simplecov'].version >= Gem::Version.new('1.0')
list_uncovered = simplecov_v1 ? { list_uncovered: ci_build? && :line } : { list_uncovered_lines: ci_build? }

# SimpleCov 1.x skips spec files with this filter. SimpleCov 0.22 measures them.
spec_files_filter = %r{\A(test|features|spec|autotest)/}

SimpleCov::RSpec.start(**list_uncovered, fail_on_low_coverage: mri? && !windows?) do
  next unless simplecov_v1

  remove_filter(spec_files_filter) || raise('SimpleCov no longer has the filter that skips spec files')
end

# Make sure to require your project AFTER starting SimpleCov
#
require 'process_executer'
