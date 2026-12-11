#!/usr/bin/env ruby
require 'fileutils'
require 'digest'
require 'json'
require 'open3'
require 'cgi'
raise 'usage: build.rb NEW_DIRECTORY prototype|production|baseline39|baseline43|baseline44' unless ARGV.length == 2 && %w[prototype production baseline39 baseline43 baseline44].include?(ARGV[1])
out = File.expand_path(ARGV[0])
repo = File.expand_path('../..', __dir__)
FileUtils.mkdir_p(File.dirname(out))
Dir.mkdir(out)
snapshot = File.join(out, 'source')
Dir.mkdir(snapshot)
baseline = 'cf6eeea4526c46ef5cfd277beba8e929eafa2036' if ARGV[1] == 'baseline39'
manifest = { 'mode' => ARGV[1], 'inputs' => {}, 'executables' => {} }
manifest['productionRevision'] = baseline if baseline
frozen_build = {'baseline43' => '43', 'baseline44' => '44'}[ARGV[1]]
if frozen_build
  archive = File.join(repo, "build.noindex/validation/build-#{frozen_build}/source-inputs.zip")
  digest = {'43' => '89caaf425750f406b19a87796a1d5f7d3898ce77e6c659cc339b2811f048b041',
            '44' => '23ab9d6be69b112397477a9bb65fd47bf208ac78d6f70bfb94dae7c8e50a61ee'}.fetch(frozen_build)
  abort "Frozen build #{frozen_build} source archive differs from its signed-candidate record" unless Digest::SHA256.file(archive).hexdigest == digest
  manifest['productionArchiveSHA256'] = digest
  listing, ok = Open3.capture2('/usr/bin/unzip', '-Z1', archive)
  abort 'Cannot enumerate build 43 source archive' unless ok.success?
  archived_paths = listing.lines.map(&:chomp)
end
copy = lambda do |path|
  relative = path.delete_prefix(repo + '/')
  dest = File.join(snapshot, relative)
  FileUtils.mkdir_p(File.dirname(dest))
  frozen_input = relative.start_with?('Sources/') || (relative == 'Support/Acceptance/FixtureRoutingPlatform.swift' && frozen_build != '44')
  if archive && frozen_input
    raw, status = Open3.capture2('/usr/bin/unzip','-p',archive,relative)
    raise "Missing archived input #{relative}" unless status.success?
    File.binwrite(dest,raw)
  elsif baseline && frozen_input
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
build_number = if archive then frozen_build
               elsif baseline then '39'
               else IO.popen(['/usr/bin/plutil','-extract','CFBundleVersion','raw',File.join(repo,'Support/Info.plist')], &:read).strip
               end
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
    if archive
      next archived_paths.select { |path| File.fnmatch?(pattern,path,File::FNM_PATHNAME) }.map { |path| File.join(repo,path) }
    end
    next Dir[File.join(repo,pattern)].sort unless baseline
    listing, result = Open3.capture2('git','-C',repo,'ls-tree','-r','--name-only',baseline,'Sources')
    raise 'Cannot list pinned source' unless result.success?
    listing.lines.map(&:chomp).select { |path| File.fnmatch?(pattern,path,File::FNM_PATHNAME) }.map { |path| File.join(repo,path) }
  end
  core = sources_at_revision.call('Sources/GestureCore/*.swift').map(&copy)
  run_command.call(*swift,'-emit-library','-static','-emit-module','-module-name','GestureCore','-emit-module-path',File.join(out,'GestureCore.swiftmodule'),*core,'-o',File.join(out,'libGestureCore.a'))
  require copy.call(File.join(repo,'Support/Acceptance/routing_source.rb'))
  names = if ARGV[1] == 'production'
    RoutingSource::CURRENT
  else
    %w[GestureOutcome PointerWindow ShortcutSender WindowFocus] +
      sources_at_revision.call('Sources/BetterGestures/*Close*.swift').map { |p| File.basename(p,'.swift') }
  end
  production = names.uniq.map { |name| copy.call(File.join(repo,"Sources/BetterGestures/#{name}.swift")) }
  if frozen_build == '44'
    # Build 44 predates the input-counter binding. Keep its original snapshot immutable;
    # compile a separate copy with only that read bound to the same counter as the candidate.
    index = production.index { |p| File.basename(p) == 'CloseWindowEnvironment.swift' }
    original = production.fetch(index)
    bound = File.join(out,'counter-binding','CloseWindowEnvironment.swift')
    FileUtils.mkdir_p(File.dirname(bound))
    File.write(bound, RoutingSource.replace_once(File.read(original),
               'CGEventSource.counterForEventType(.hidSystemState, eventType: type)',
               'ShortcutRoutingPlatform.closeInputCount(type)'))
    production[index] = bound
    manifest['counterBinding'] = { 'originalSHA256' => Digest::SHA256.file(original).hexdigest,
                                   'compiledSHA256' => Digest::SHA256.file(bound).hexdigest }
  end
  production.each { |p| RoutingSource.check_endpoints!(p,File.read(p)) }
  platform = copy.call(File.join(repo,'Support/Acceptance/FixtureRoutingPlatform.swift'))
  RoutingSource.check_endpoints!(platform, File.read(platform))
  extra = ['-D','PRODUCTION','-D','RESTORE_CLOSE_ACCEPTANCE','-I',out,'-L',out,'-lGestureCore',*production,platform]
  extra += ['-D','BINDING_ACCEPTANCE', sources.fetch('BindingWindowTrial.swift')] if ARGV[1] == 'production'
  extra += ['-D','HISTORICAL_39'] if baseline
  extra += ['-D','INPUT_INTERRUPTION_ACCEPTANCE'] if frozen_build == '44' || ARGV[1] == 'production'
end
run_command.call(*swift,*extra,sources.fetch('Sender.swift'),sources.fetch('PersistentTrial.swift'),sources.fetch('DuringCloseInputTrial.swift'),'-o',path)
finish.call(app,path)
File.write(File.join(out,'inputs.json'),JSON.pretty_generate(manifest)+"\n")
