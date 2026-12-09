# frozen_string_literal: true

RSpec.describe ProcessExecuter do
  describe '::VERSION' do
    subject(:version) { described_class::VERSION }

    # spec_helper loads the library with `require 'process_executer'`, and nothing
    # else in the spec process loads lib/process_executer/version.rb. This example
    # fails when the library does not load its own version file.
    it 'is the version in the gem specification once the library is loaded' do
      expect(version).to eq(Gem.loaded_specs['process_executer'].version.to_s)
    end
  end
end
