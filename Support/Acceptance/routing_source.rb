require 'cgi'
require 'fileutils'

# All three controlled fixtures compile these sources with their restricted platform.
# The live ShortcutRoutingPlatform is recorded separately and never linked.
module RoutingSource
  BUILD_53 = %w[GestureOutcome PointerWindow ShortcutSender WindowFocus
                CloseWindowEnvironment CloseWindowCoordinator CloseFocusContinuity].freeze
  BUILD_56 = (BUILD_53 + %w[KeyboardEventSender CommandClickSender ShortcutRouter ActionContext
                            WindowLookup CloseWindowEvidence]).freeze
  ARCHIVED = { '53' => BUILD_53, '56' => BUILD_56, '57' => BUILD_56, '58' => BUILD_56, '59' => BUILD_56 }.freeze
  CURRENT = BUILD_56

  # Both AppKit fixtures need the same bundle layout. The caller supplies
  # its own identity and version so existing acceptance protocols stay intact.
  def self.bundle(path, executable, identifier, name, version:)
    FileUtils.mkdir_p(File.join(path, 'Contents', 'MacOS'))
    fields = {
      'CFBundleIdentifier' => identifier, 'CFBundleName' => name,
      'CFBundleExecutable' => executable, 'CFBundlePackageType' => 'APPL',
      'CFBundleShortVersionString' => '1.0', 'CFBundleVersion' => version,
      'LSMinimumSystemVersion' => '15.0', 'NSPrincipalClass' => 'NSApplication'
    }
    entries = fields.map { |key, value| "<key>#{key}</key><string>#{CGI.escapeHTML(value)}</string>" }.join
    File.write(File.join(path, 'Contents', 'Info.plist'), %(<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>#{entries}</dict></plist>\n))
    File.join(path, 'Contents', 'MacOS', executable)
  end

  def self.replace_once(source, original, replacement)
    raise "Expected exactly one acceptance seam: #{original}" unless source.scan(original).length == 1
    source.sub(original) { replacement }
  end

  def self.restrict_sender(source)
    source = replace_once(source, 'let point = CGEvent(source: nil)?.location', 'let point = Probe.point')
    branch = 'case .success(let target):'
    source = replace_once(source, branch, branch + "\n                    guard Probe.permits(target) else { return .targetChanged }")
    source = replace_once(source, '$0.postToPid(target.pid)', 'Probe.post($0, recipient: target.pid)')
    source.gsub('$0.post(tap: .cghidEventTap)', 'Probe.rejectGlobal($0)')
  end

  def self.count_baseline_window_list(source)
    read = 'guard let windows = attribute(app, kAXWindowsAttribute)'
    raise 'Uncounted baseline AXWindows access' unless source.scan('kAXWindowsAttribute').length == 1
    replace_once(source, read, "Probe.recordWindowListRead()\n        " + read)
  end

  def self.check_endpoints!(path, source)
    if source.match?(/\.\s*postToPid\s*\(|\.\s*post\s*\(\s*tap\s*:|\bCGEventPost(?:ToPid|ToPSN)?\s*\(/)
      raise "Unrestricted event-post endpoint in #{path}"
    end
  end
end
