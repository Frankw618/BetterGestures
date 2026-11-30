#!/usr/bin/env ruby
require 'fileutils'
require 'digest'
require 'json'
require 'open3'
require 'cgi'
raise 'usage: build.rb NEW_DIRECTORY prototype|production|baseline39' unless ARGV.length == 2 && %w[prototype production baseline39].include?(ARGV[1])
out = File.expand_path(ARGV[0])
repo = File.expand_path('../..', __dir__)
FileUtils.mkdir_p(File.dirname(out))
Dir.mkdir(out)
snapshot = File.join(out, 'source')
Dir.mkdir(snapshot)
baseline = 'cf6eeea4526c46ef5cfd277beba8e929eafa2036' if ARGV[1] == 'baseline39'
manifest = { 'mode' => ARGV[1], 'inputs' => {}, 'executables' => {} }
manifest['productionRevision'] = baseline if baseline
copy = lambda do |path|
  relative = path.delete_prefix(repo + '/')
  dest = File.join(snapshot, relative)
  FileUtils.mkdir_p(File.dirname(dest))
  if baseline && (relative.start_with?('Sources/') || relative == 'Support/Acceptance/FixtureRoutingPlatform.swift')
    raw, status = Open3.capture2('git','-C',repo,'show',baseline+':'+relative)
    raise "Missing pinned input #{relative}" unless status.success?
    File.binwrite(dest,raw)
  else
    FileUtils.cp(path, dest)
  end
  manifest['inputs'][relative] = Digest::SHA256.file(dest).hexdigest
  dest
end
run_command = lambda { |*args| abort("failed: #{args.first} #{args.last}") unless system(*args) }
sources = Dir[File.join(__dir__, '*')].select { |p| File.file?(p) }.to_h { |p| [File.basename(p), copy.call(p)] }
ids, status = Open3.capture2('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning')
abort 'No development signing identity' unless status.success? && ids =~ /\)\s+([A-Fa-f0-9]+)\s+"Apple Development:/
identity = Regexp.last_match[1]
build_number = baseline ? '39' : IO.popen(['/usr/bin/plutil','-extract','CFBundleVersion','raw',File.join(repo,'Support/Info.plist')], &:read).strip
raise 'Missing build number' unless build_number.match?(/\A[0-9]+\z/)
bundle = lambda do |name, id, exe|
  app = File.join(out,name+'.app')
  FileUtils.mkdir_p(File.join(app,'Contents/MacOS'))
  plist = {'CFBundleIdentifier'=> 'local.bettergestures.focus29.'+id,'CFBundleName'=>name,'CFBundleExecutable'=>exe,
           'CFBundlePackageType'=>'APPL', 'CFBundleVersion'=>build_number,'CFBundleShortVersionString'=>'1.0',
           'LSMinimumSystemVersion'=>'15.0','NSPrincipalClass'=>'NSApplication'}
  File.write(File.join(app,'Contents/Info.plist'), '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>' + plist.map { |k,v| "<key>#{k}</key><string>#{CGI.escapeHTML(v)}</string>" }.join + '</dict></plist>')
  path = File.join(app,'Contents/MacOS',exe)
  [app,path]
end
finish = lambda do |app,path|
  run_command.call('/usr/bin/codesign','--force','--timestamp=none','--sign',identity,app)
  manifest['executables'][path.delete_prefix(out+'/')] = Digest::SHA256.file(path).hexdigest
end
%w[Receiver Host Third].each do |kind|
  app, path = bundle.call(kind,kind.downcase,'receiver')
  run_command.call('/usr/bin/xcrun','clang','-fobjc-arc','-O2','-Wno-incompatible-pointer-types','-Wno-deprecated-declarations',sources.fetch('Receiver.m'),'-framework','AppKit','-framework','ApplicationServices','-o',path)
  finish.call(app,path)
end
app, path = bundle.call('CandidateSender','candidate','sender')
# SDK modules can be shared across immutable evidence directories. Per-run sources and the linked GestureCore archive stay isolated.
sdk_cache = File.join(repo,'build.noindex','restore-acceptance-module-cache')
swift = ['/usr/bin/xcrun','swiftc','-O','-whole-module-optimization','-parse-as-library','-swift-version','6','-module-cache-path', sdk_cache]
extra = []
unless ARGV[1] == 'prototype'
  sources_at_revision = lambda do |pattern|
    next Dir[File.join(repo,pattern)].sort unless baseline
    listing, result = Open3.capture2('git','-C',repo,'ls-tree','-r','--name-only',baseline,'Sources')
    raise 'Cannot list pinned source' unless result.success?
    listing.lines.map(&:chomp).select { |path| File.fnmatch?(pattern,path,File::FNM_PATHNAME) }.map { |path| File.join(repo,path) }
  end
  core = sources_at_revision.call('Sources/GestureCore/*.swift').map(&copy)
  run_command.call(*swift,'-emit-library','-static','-emit-module','-module-name','GestureCore','-emit-module-path',File.join(out,'GestureCore.swiftmodule'),*core,'-o',File.join(out,'libGestureCore.a'))
  names = %w[GestureOutcome PointerWindow ShortcutSender WindowFocus]
  names.concat(sources_at_revision.call('Sources/BetterGestures/*Close*.swift').map { |p| File.basename(p,'.swift') })
  production = names.uniq.map { |name| copy.call(File.join(repo,"Sources/BetterGestures/#{name}.swift")) }
  require File.join(repo,'Support/Acceptance/routing_source.rb')
  production.each { |p| RoutingSource.check_endpoints!(p,File.read(p)) }
  platform = copy.call(File.join(repo,'Support/Acceptance/FixtureRoutingPlatform.swift'))
  extra = ['-D','PRODUCTION','-D','RESTORE_CLOSE_ACCEPTANCE','-I',out,'-L',out,'-lGestureCore',*production,platform]
end
run_command.call(*swift,*extra,sources.fetch('Sender.swift'),sources.fetch('PersistentTrial.swift'),'-o',path)
finish.call(app,path)
File.write(File.join(out,'inputs.json'),JSON.pretty_generate(manifest)+"\n")
