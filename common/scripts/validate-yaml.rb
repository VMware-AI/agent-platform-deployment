#!/usr/bin/env ruby
# validate-yaml.rb — minimal client-side YAML validator for k8s manifests
# without requiring a live cluster or pyyaml/helm.
#
# Checks each *.yaml file:
#   - parses as YAML (psych)
#   - each non-empty document has apiVersion, kind, metadata.name
#
# Usage:
#   validate-yaml.rb <file1.yaml> [file2.yaml ...]
# Exit code: 0 = all OK, 1 = at least one failure.

require 'yaml'

errors = 0
ARGV.each do |f|
  # docker-compose files don't use k8s-style apiVersion/kind/metadata.name.
  # We still parse them for syntax; we just don't enforce the k8s schema.
  is_compose = f.end_with?('docker-compose.yml', 'docker-compose.yaml') || f.include?('/docker-compose/')

  begin
    docs = YAML.load_stream(File.read(f))
    docs.each_with_index do |doc, i|
      next if doc.nil?
      next if is_compose
      unless doc.is_a?(Hash)
        puts "FAIL: #{f}:#{i+1}: top-level is #{doc.class}, expected mapping"
        errors += 1; next
      end
      missing = []
      missing << 'apiVersion' unless doc.key?('apiVersion')
      missing << 'kind'       unless doc.key?('kind')
      md = doc['metadata']
      if md.nil? || !md.is_a?(Hash) || md['name'].to_s.empty?
        missing << 'metadata.name'
      end
      unless missing.empty?
        puts "FAIL: #{f}:#{i+1}: missing #{missing.join(', ')}"
        errors += 1
      end
    end
    puts "OK:   #{f}"
  rescue Psych::SyntaxError => e
    puts "FAIL: #{f}: #{e.problem} (line #{e.line})"
    errors += 1
  end
end
exit(errors == 0 ? 0 : 1)