# Only the pinned build 31 predates the compile-time routing bindings.
module RoutingSource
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
