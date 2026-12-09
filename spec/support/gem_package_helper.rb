# frozen_string_literal: true

require 'rubygems/package'
require 'stringio'
require 'zlib'

# Writes a gem package for a spec that needs a built gem as its input
#
# The package is written in the spec's own process: a tar archive holding the gzipped
# specification and a gzipped tar archive of the files. `gem build` would need a child
# process, and Gem::Package.build reads the files from the current directory, which a
# spec must not change.
module GemPackageHelper
  # Write a gem package
  #
  # @param path [String] where to write the package
  # @param gemspec [Gem::Specification] the specification to package; its files
  #   should be the keys of files
  # @param files [Hash{String => String}] the content of each packaged file by name
  # @return [void]
  def write_gem(path, gemspec, files)
    File.open(path, 'wb') do |io|
      Gem::Package::TarWriter.new(io) do |package|
        add_gem_entry(package, 'metadata.gz', Zlib.gzip(gemspec.to_yaml))
        add_gem_entry(package, 'data.tar.gz', Zlib.gzip(gem_data_tar(files)))
      end
    end
  end

  private

  def gem_data_tar(files)
    archive = StringIO.new(String.new(encoding: Encoding::BINARY))
    Gem::Package::TarWriter.new(archive) do |tar|
      files.each { |name, content| add_gem_entry(tar, name, content) }
    end
    archive.string
  end

  def add_gem_entry(tar, name, content)
    tar.add_file_simple(name, 0o644, content.bytesize) { |entry| entry.write(content) }
  end
end
