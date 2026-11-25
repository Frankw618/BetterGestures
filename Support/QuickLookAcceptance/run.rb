#!/usr/bin/env ruby
# This is the GUI entry point. Bind the compiled candidate inputs to the signed app before using Finder.
require 'digest'
require 'fileutils'
require 'json'

abort 'usage: ruby run.rb EVIDENCE_DIRECTORY PASSED_MAKE_VERIFY_DIRECTORY [NEW_RUN_DIRECTORY]' unless (2..3).cover?(ARGV.size)
output, verify = ARGV.first(2).map { |argument| File.realpath(argument) }
digest = ->(path) { Digest::SHA256.file(path).hexdigest }
abort 'A successful candidate make verify run is required' unless File.file?(File.join(verify, 'PASS'))
before = File.join(verify, 'inputs-before.sha256')
after = File.join(verify, 'inputs-after.sha256')
abort 'Candidate build input manifests differ' unless File.binread(before) == File.binread(after)
signed_inputs = File.readlines(after, chomp: true).to_h do |line|
  sum, path = line.split(/  /, 2)
  [path, sum]
end
binary_hash, binary = File.read(File.join(verify, 'executable.sha256')).chomp.split(/  /, 2)
abort 'App executable differs from the verified candidate' unless binary&.end_with?('/BetterGestures.app/Contents/MacOS/BetterGestures') && digest.call(binary) == binary_hash
abort 'Candidate signature verification failed' unless system('/usr/bin/codesign', '--verify', '--deep', '--strict', File.dirname(File.dirname(File.dirname(binary))))
variants = %w[baseline candidate]
variants.each do |variant|
  manifest = JSON.parse(File.read(File.join(output, "#{variant}-inputs.json")))
  abort 'Incorrect variant' unless manifest.fetch('variant') == variant
  abort 'Helper differs from its manifest' unless digest.call(File.join(output, variant, 'FinderTrial')) == manifest.fetch('executableSHA256')
  manifest.fetch('fixture').each do |relative, sum|
    abort "Fixture differs: #{relative}" unless digest.call(File.join(output, 'fixture', relative)) == sum
    abort "Fixture differs from signed candidate verification: #{relative}" unless signed_inputs[relative] == sum
  end
  manifest.fetch('samples').each do |name, sample|
    abort "Sample differs: #{name}" unless digest.call(File.join(output, manifest.fetch('sampleFolder'), name)) == sample.fetch('sha256')
  end
  next unless variant == 'candidate'
  manifest.fetch('originalInputs').each do |relative, sum|
    abort "Quick Look and app sources differ: #{relative}" unless signed_inputs[relative] == sum
  end
end
# Serialize replays of this package, including runs that use different evidence directories.
lock = File.open(File.join(output, 'candidate-inputs.json'), 'r')
abort 'This Quick Look package already has an active run' unless lock.flock(File::LOCK_EX | File::LOCK_NB)
run = ARGV[2] ? File.expand_path(ARGV[2]) : File.join(output, 'run')
FileUtils.mkdir_p(File.dirname(run))
Dir.mkdir(run) # Refuse existing complete and partial evidence.
File.write(File.join(run, 'verified-candidate.json'), JSON.pretty_generate({
  'workingDirectory' => Dir.pwd, 'preparedDirectory' => output, 'verificationDirectory' => verify, 'signedExecutableSHA256' => binary_hash, 'buildInputManifestSHA256' => digest.call(after)
}) + "\n")
variants.each do |variant|
  abort "#{variant} Finder trial failed; results retained in #{run}" unless system(File.join(output, variant, 'FinderTrial'), variant, run)
end
puts "Completed both Finder trials in #{run}"
