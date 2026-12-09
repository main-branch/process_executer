# frozen_string_literal: true

require 'fileutils'
require 'tempfile'
require 'tmpdir'
require_relative '../../support/gem_package_helper'
require_relative '../../../tasks/support/packaged_docs_check'

# YARD is not a development dependency on JRuby, so there is no yard to run there
RSpec.describe PackagedDocsCheck, unless: jruby? do
  include GemPackageHelper

  describe '.run' do
    subject(:result) { described_class.run(gem_file, out: out_log, err: err_log) }

    let(:tmp_dir) { Dir.mktmpdir }
    let(:gem_file) { File.join(tmp_dir, 'probe_gem-1.0.0.gem') }
    let(:out_log) { Tempfile.new('packaged-docs-check-out') }
    let(:err_log) { Tempfile.new('packaged-docs-check-err') }
    let(:yardopts) { "- NOTES.md\n" }
    let(:packaged_files) do
      {
        '.yardopts' => yardopts,
        'NOTES.md' => "# Notes\n",
        'lib/probe_gem.rb' => "# A module for the PackagedDocsCheck spec\nmodule ProbeGem\nend\n"
      }
    end

    let(:probe_gemspec) do
      Gem::Specification.new do |spec|
        spec.name = 'probe_gem'
        spec.version = '1.0.0'
        spec.summary = 'A gem built by the PackagedDocsCheck spec'
        spec.authors = ['the PackagedDocsCheck spec']
        spec.files = packaged_files.keys
      end
    end

    before { write_gem(gem_file, probe_gemspec, packaged_files) }

    after do
      out_log.close!
      err_log.close!
      FileUtils.remove_entry(tmp_dir)
    end

    context 'when the package has every file its .yardopts names' do
      it 'returns true' do
        expect(result).to be(true)
      end
    end

    context 'when .yardopts names a file the package does not contain' do
      let(:yardopts) { "- NOTES.md\n- ABSENT.md\n" }

      it 'raises Failed after YARD reports the missing file' do
        expect { result }.to raise_error(PackagedDocsCheck::Failed, /yard doc failed or printed a warning/)
        expect(File.read(out_log.path) + File.read(err_log.path)).to include('ABSENT.md')
      end
    end
  end
end
