#!/usr/bin/env ruby
# Preflight failures only. None of these fixtures can reach the desktop launch step.
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'tmpdir'

runner = File.expand_path('../../Support/RestoreCloseAcceptance/run.rb', __dir__)
Dir.mktmpdir('restore-close-runner-') do |out|
  executables = %w[Host Receiver Third CandidateSender].to_h do |app|
    binary = app == 'CandidateSender' ? 'sender' : 'receiver'
    relative = "#{app}.app/Contents/MacOS/#{binary}"
    path = File.join(out, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, 'unsigned inert test input')
    [relative, Digest::SHA256.file(path).hexdigest]
  end
  manifest = { 'inputs' => { 'Support/RestoreCloseAcceptance/run.rb' => Digest::SHA256.file(runner).hexdigest },
               'executables' => executables, 'mode' => 'production' }
  write_manifest = -> { File.write(File.join(out, 'inputs.json'), JSON.generate(manifest)) }
  reject = lambda do |message, scenario = 'cross-window'|
    output, status = Open3.capture2e(RbConfig.ruby, runner, out, *Array(scenario))
    raise "Expected #{message.inspect}, got #{output.inspect}" unless !status.success? && output.include?(message)
  end
  lock = File.join(out, 'running')
  target, original_digest = executables.first
  executables[target] = 'wrong'
  write_manifest.call
  reject.call('Duplicate scenario', %w[cross-window same-window cross-window])
  reject.call('unprotected control', 'unprotected')
  manifest['mode'] = 'prototype'
  write_manifest.call
  reject.call('unprotected control', 'same-window')
  reject.call('unverified', 'unprotected')
  # A legacy sender without the bound HID counter cannot exercise this input transition.
  manifest['mode'] = 'baseline43'
  write_manifest.call
  reject.call('Input-interruption trials require', 'during-input-key')
  manifest['mode'] = 'baseline44'
  write_manifest.call
  reject.call('unverified', 'during-input-key')
  manifest['mode'] = 'production'
  write_manifest.call
  reject.call('unverified')
  raise 'Digest failure left a busy marker' if File.exist?(lock)

  executables[target] = original_digest
  omitted_path, omitted_digest = executables.to_a.last
  executables.delete(omitted_path)
  write_manifest.call
  reject.call('Incomplete helper manifest')
  raise 'Incomplete manifest left a busy marker' if File.exist?(lock)

  executables[omitted_path] = omitted_digest
  write_manifest.call
  reject.call('Invalid helper signature')
  raise 'Signature failure left a busy marker' if File.exist?(lock)

  Dir.mkdir(lock)
  reject.call('running')
  raise 'Concurrent attempt removed the owner marker' unless File.directory?(lock)
  Dir.rmdir(lock)

  FileUtils.touch(File.join(out, 'done'))
  reject.call('completed run')
  raise 'Completed run left a busy marker' if File.exist?(lock)
end
puts 'OK: restore-close preflight failures are retryable and preserve concurrent owners'
