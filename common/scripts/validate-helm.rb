#!/usr/bin/env ruby
# validate-helm.rb — minimal client-side sanity check for Helm chart templates
# without requiring the helm binary. Verifies:
#
#   1. After stripping helm directives ({{ ... }}), the file still contains a
#      YAML-looking structure (presence of `kind:` / `apiVersion:` / `_helpers`).
#   2. {{- ... -}} directive open/close braces are balanced.
#
# This is NOT a substitute for `helm template --validate`. It catches gross
# syntax errors so CI can gate on something without requiring helm installed.

require 'yaml'

errors = 0
ARGV.each do |f|
  raw = File.read(f)

  # Strip helm directives for a "what would the file look like if all
  # {{ ... }} blocks rendered to empty strings". A real helm render will
  # fill them in, so this is a worst-case-static-analysis.
  stripped = raw.gsub(/\{\{[-+]?[\s\S]*?[-+]?\}\}/, '')
  stripped = stripped.gsub(/^\s*\n/, '')

  # Brace balance check first — if unbalanced, YAML parse will be meaningless.
  opens  = raw.scan(/\{\{[-+]?/).size
  closes = raw.scan(/[-+]?\}\}/).size
  if opens != closes
    puts "FAIL: #{f}: unbalanced helm directives: {{ = #{opens}, }} = #{closes}"
    errors += 1
    next
  end

  # For _helpers.tpl we don't expect parseable YAML.
  if f.end_with?('.tpl')
    puts "OK:   #{f} (helpers, helm-only)"
    next
  end

  # Real check: each manifest file should have at least one doc with
  # apiVersion+kind+mapping structure. We use a regex rather than YAML.parse
  # because the stripped form has gaps where helm ranges would render.
  doc_markers = stripped.scan(/^kind:\s*\S+/).size
  api_markers = stripped.scan(/^apiVersion:\s*\S+/).size
  if doc_markers == 0 || api_markers == 0
    puts "FAIL: #{f}: no kind/apiVersion markers found after stripping directives"
    errors += 1
    next
  end
  puts "OK:   #{f} (#{doc_markers} kind markers, brace-balanced)"
end
exit(errors == 0 ? 0 : 1)