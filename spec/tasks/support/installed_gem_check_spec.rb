# frozen_string_literal: true

require 'fileutils'
require 'rubygems/package'
require 'stringio'
require 'tempfile'
require 'tmpdir'
require 'zlib'
require_relative '../../../tasks/support/installed_gem_check'

RSpec.describe InstalledGemCheck do
  describe '.run' do
    subject(:result) { described_class.run(gem_file, script, out: out_log, err: err_log) }

    let(:tmp_dir) { Dir.mktmpdir }
    let(:gem_file) { File.join(tmp_dir, 'probe_gem-1.0.0.gem') }
    let(:script) { "require 'probe_gem'\nputs Gem.loaded_specs.fetch('probe_gem').full_name\n" }
    let(:packaged_files) { { 'lib/probe_gem.rb' => entry_point } }
    let(:entry_point) { "module ProbeGem\nend\n" }
    let(:out_log) { Tempfile.new('installed-gem-check-out') }
    let(:err_log) { Tempfile.new('installed-gem-check-err') }

    # The gem has no dependencies, so installing it fetches nothing
    let(:probe_gemspec) do
      Gem::Specification.new do |spec|
        spec.name = 'probe_gem'
        spec.version = '1.0.0'
        spec.summary = 'A gem built by the InstalledGemCheck spec'
        spec.authors = ['the InstalledGemCheck spec']
        spec.files = packaged_files.keys
      end
    end

    before { write_gem(gem_file, probe_gemspec, packaged_files) }

    after do
      out_log.close!
      err_log.close!
      FileUtils.remove_entry(tmp_dir)
    end

    # Write a gem package in this process: a tar archive holding the gzipped
    # specification and a gzipped tar archive of the files. `gem build` would need a
    # child process, and Gem::Package.build reads the files from the current
    # directory, which a spec must not change.
    def write_gem(path, gemspec, files)
      File.open(path, 'wb') do |io|
        Gem::Package::TarWriter.new(io) do |package|
          add_entry(package, 'metadata.gz', Zlib.gzip(gemspec.to_yaml))
          add_entry(package, 'data.tar.gz', Zlib.gzip(tar_of(files)))
        end
      end
    end

    def tar_of(files)
      archive = StringIO.new(String.new(encoding: Encoding::BINARY))
      Gem::Package::TarWriter.new(archive) do |tar|
        files.each { |name, content| add_entry(tar, name, content) }
      end
      archive.string
    end

    def add_entry(tar, name, content)
      tar.add_file_simple(name, 0o644, content.bytesize) { |entry| entry.write(content) }
    end

    # The LoadError message for a missing feature. Older JRuby releases say "no such
    # file to load" where MRI says "cannot load such file".
    def load_error_for(feature)
      /(?:cannot load such file|no such file to load) -- #{Regexp.escape(feature)}/
    end

    context 'when the installed gem loads' do
      it 'returns the output of the script run against the installed gem' do
        expect(result).to eq("probe_gem-1.0.0\n")
      end
    end

    context 'when the file is not a gem package' do
      before { File.write(gem_file, 'not a gem package') }

      it 'raises Failed after gem install reports the file to err' do
        expect { result }.to raise_error(InstalledGemCheck::Failed, /gem install failed/)
        expect(File.read(err_log.path)).to include('probe_gem-1.0.0.gem')
      end
    end

    context 'when the gem requires a file its package does not contain' do
      let(:entry_point) { "require 'probe_gem/unpackaged'\n" }

      it 'raises Failed after the script reports the missing file to err' do
        expect { result }.to raise_error(InstalledGemCheck::Failed, /script failed/)
        expect(File.read(err_log.path)).to match(load_error_for('probe_gem/unpackaged'))
      end
    end

    # rake is in the bundle running this spec and is not a default gem of any Ruby, so
    # the installed gem fails to load only if the script cannot see the bundle's gems.
    context 'when the gem requires a gem its gemspec does not declare' do
      let(:entry_point) { "require 'rake'\n" }

      # The premise of the next example: rake is a gem the bundle has and Ruby does not
      it 'runs on a Ruby that does not ship rake as a default gem' do
        expect(Gem::Specification.default_stubs.map(&:name)).not_to include('rake')
      end

      it 'raises Failed after the script reports the undeclared gem to err' do
        expect { result }.to raise_error(InstalledGemCheck::Failed, /script failed/)
        expect(File.read(err_log.path)).to match(load_error_for('rake'))
      end
    end
  end
end
