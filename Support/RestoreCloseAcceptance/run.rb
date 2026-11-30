#!/usr/bin/env ruby
require 'json'
require 'digest'
require 'fileutils'
require 'timeout'
raise 'usage: run.rb PREPARED_DIRECTORY CASE...' if ARGV.length < 2
out = File.realpath(ARGV.shift)
safe = %w[unprotected same-window cross-window already cross-tab same-tab cross-sheet cross-ignore same-ignore same-late cross-late user-switch fenced-late origin-gone cross-profile rapid-cross failed-after-activation fenced-user-selected retained-close retained-last-window retained-order-out session-reopen session-replace session-release session-ignore session-delayed-window]
raise 'unknown scenario' unless (ARGV - safe).empty?
manifest = JSON.parse(File.read(File.join(out,'inputs.json')))
history = %w[fenced-late fenced-user-selected retained-order-out]
abort 'These historical cases validate the retired build 39 pending-close policy; select baseline39.' if manifest['mode'] != 'baseline39' && !(ARGV & history).empty?
expected_runner = manifest.fetch('inputs').fetch('Support/RestoreCloseAcceptance/run.rb')
abort 'Run the matching script saved inside the prepared directory.' unless Digest::SHA256.file(__FILE__).hexdigest == expected_runner
Dir.mkdir(File.join(out,'running'))
raise 'completed run' if File.exist?(File.join(out,'done'))
manifest.fetch('executables').each do |path,sha|
  raise "unverified #{path}" unless Digest::SHA256.file(File.join(out,path)).hexdigest == sha
end
%w[Host Receiver Third CandidateSender].each do |name|
  raise 'Invalid helper signature' unless system('/usr/bin/codesign','--verify','--strict','--deep',File.join(out,name+'.app'))
end
sender = File.join(out,'CandidateSender.app/Contents/MacOS/sender')
run = lambda { |*args| raise "failed: #{args.last}" unless system(*args) }
starting = false
failed = []
begin
  run.call(sender,out,'prepare')
  starting = true
  %w[host receiver third].each do |role|
    args = ['/usr/bin/open','-n']
    args << '-g' unless role == 'host'
    run.call(*args,File.join(out,role.capitalize+'.app'),'--args',out,role)
    Timeout.timeout(6) { sleep 0.04 until File.exist?(File.join(out,role+'-state.json')) }
  end
  ARGV.each do |scenario|
    child = Process.spawn(sender,out,scenario)
    begin
      _, status = Timeout.timeout(15) { Process.wait2(child) }
      failed << scenario unless status.success?
    rescue Timeout::Error
      Process.kill('KILL',child) rescue nil
      Process.wait(child) rescue nil
      failed << "#{scenario} (sender timeout)"
    end
  end
ensure
  begin
    if starting
      FileUtils.touch(File.join(out,'done'))
      run.call(sender,out,'cleanup')
    end
  ensure
    Dir.rmdir(File.join(out,'running'))
  end
end
raise "Failed scenarios: #{failed.join(', ')}" unless failed.empty?
File.write(File.join(out,'PASS'),ARGV.join("\n")+"\n")
