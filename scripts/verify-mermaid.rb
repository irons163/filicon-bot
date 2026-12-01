#!/usr/bin/env ruby
require 'digest'
require 'find'
require 'json'

abort 'usage: ruby scripts/verify-mermaid.rb /explicit/path/Mermaid' unless ARGV.length == 1
root = File.expand_path(ARGV.fetch(0))
abort 'Mermaid resource root must be a regular directory' unless File.directory?(root) && !File.symlink?(root)
manifest_path = File.join(root, 'manifest.json')
abort 'manifest must be regular' unless File.file?(manifest_path) && !File.symlink?(manifest_path)
manifest_bytes = File.binread(manifest_path)
abort 'unrecognized Mermaid manifest' unless Digest::SHA256.hexdigest(manifest_bytes) == 'c35d804bf3ff93cac37a20800ec4b5e4072548b0aeff2a50453fb13e5d3b5a6f'
manifest = JSON.parse(manifest_bytes)
abort 'wrong Mermaid version or provenance' unless manifest['package'] == 'mermaid' && manifest['version'] == '12.3.0' &&
  manifest['integrity'] == 'sha512-4113TdXeLAsMruJ79OpFL5O8+LTFXhQqZ260rF3tgUmiNAtRm4Uume04I+65PRN6yZ69J4f8rVYWW8zRk65UYw==' &&
  manifest.fetch('components').length == 73 && manifest['embeddedParserChunks'] == 32 && manifest['embeddedParserArchiveMatches'] == 0
files = manifest.fetch('files')
abort 'incomplete Mermaid resources' unless files.length == 76 && files.key?('LICENSE') && files.key?('mermaid.min.js')
files.each do |relative, metadata|
  safe = %w[LICENSE mermaid.min.js notices/fastdom-1.0.12/README.md].include?(relative) || relative.match?(%r{\Anotices/[a-z0-9+_.-]+/(?:licen[sc]e|copying|notice)(?:-(?:MIT|APACHE|MPL))?(?:\.(?:txt|md|markdown|rst))?\z}i)
  abort 'unsafe resource path' unless safe && !relative.include?('..')
  path = File.join(root, relative)
  cursor = path
  loop do
    abort "symlinked resource path: #{relative}" if File.symlink?(cursor)
    break if cursor == root
    cursor = File.dirname(cursor)
  end
  abort "resource must be regular: #{relative}" unless File.file?(path)
  bytes = File.binread(path)
  abort "resource integrity mismatch: #{relative}" unless bytes.bytesize == metadata.fetch('bytes') && Digest::SHA256.hexdigest(bytes) == metadata.fetch('sha256')
end
allowed = files.keys.map { |relative| File.join(root, relative) } + [manifest_path]
Find.find(root) do |path|
  abort "unexpected resource symlink: #{path}" if File.symlink?(path)
  abort "unexpected resource file: #{path}" if File.file?(path) && !allowed.include?(path)
end
puts 'Verified public Mermaid 12.3.0: engine, MIT notice and 74 pinned component notices.'
