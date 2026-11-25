# Compile the production shortcut sender with each acceptance fixture's own Probe.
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

  def self.check_endpoints!(path, source)
    if source.match?(/\.\s*postToPid\s*\(|\.\s*post\s*\(\s*tap\s*:|\bCGEventPost(?:ToPid|ToPSN)?\s*\(/)
      raise "Unrestricted event-post endpoint in #{path}"
    end
  end
end
