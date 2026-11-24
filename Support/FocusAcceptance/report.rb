#!/usr/bin/env ruby
# Read only run artifacts, validate the declared matrix, then save compact timing evidence.
require 'json'

module FocusAcceptanceReport
  MATRIX = %w[ordinary sibling empty custom sheet panel noValue noValue-sibling noValue-blocked noValue-sheet-parent noValue-panel-sibling noValue-panel noValue-host-panel].freeze
  BLOCKS = [['baseline', 1, 3, 'matrix'], ['candidate', 100, 3, 'matrix'],
            ['baseline', 1000, 11, 'benchmark'], ['candidate', 2000, 11, 'benchmark'],
            ['candidate', 3000, 11, 'benchmark'], ['baseline', 4000, 11, 'benchmark']].freeze

  def self.statistics(values)
    ordered = values.sort
    raise 'No timing samples' if ordered.empty?
    raise 'Invalid timing sample' unless ordered.all? { |value| value.is_a?(Numeric) && value.finite? && value >= 0 }
    middle = ordered.length / 2
    median = ordered.length.odd? ? ordered[middle] : (ordered[middle - 1] + ordered[middle]) / 2.0
    { 'n' => ordered.length, 'medianMS' => median, 'p95MS' => ordered[(ordered.length * 0.95).ceil - 1],
      'minMS' => ordered.first, 'maxMS' => ordered.last }
  end

  def self.build(directory)
    mode = JSON.parse(File.read(File.join(directory, 'run-mode.json'))).fetch('mode')
    raise 'Unknown run mode' unless %w[full benchmark].include?(mode)
    blocks = mode == 'full' ? BLOCKS : BLOCKS.drop(2)
    rows = blocks.flat_map do |version, first, repeats, phase|
      name = "#{version}-#{phase}-#{first}-results.json"
      data = JSON.parse(File.read(File.join(directory, name))).fetch('results')
      scenarios = phase == 'matrix' ? MATRIX : (version == 'baseline' ? %w[ordinary panel] : %w[ordinary panel noValue])
      expected = repeats.times.flat_map { |iteration| scenarios.map { |scenario| [iteration, scenario] } }
      actual = data.map { |row| [row.fetch('iteration'), row.fetch('scenario')] }
      raise "Incomplete or reordered result block: #{name}" unless actual == expected
      data.each_with_index do |row, index|
        raise "Mismatched result identity: #{name}" unless row['version'] == version && row['phase'] == phase &&
          row['firstTrial'] == first && row['trial'] == first + index
        raise "Failed trial: #{row['trial']}" unless row['passed'] == true && row['deniedPosts'] == 0 &&
          row.fetch('hostReceipts').empty? && row['modifiersBalanced'] == true
        if row.fetch('scenario').start_with?('noValue')
          ax = row.fetch('axBefore')
          valid_metadata = if row['scenario'] == 'noValue-sheet-parent'
            ax['validWindowIdentity'] == true && ax['roleValue'] == 'AXSheet'
          else
            ax['validFocusMetadata'] == true
          end
          raise "noValue precondition not established: #{row['trial']}" unless ax['reproducedNoValue'] == true &&
            ax.fetch('systemElement')['status'] == -25212 && ax.fetch('appElement')['status'] == -25212 && valid_metadata
        end
        should_deliver = !%w[noValue-blocked noValue-sheet-parent noValue-panel-sibling noValue-panel].include?(row.fetch('scenario'))
        if row['scenario'] == 'noValue-host-panel'
          ax = row.fetch('axBefore')
          should_deliver = ax['appWindowNumber'] == row['targetWindow'] &&
            row.fetch('receiverStateBefore')['keyWindow'] == row['targetWindow'] && ax['frontmostValue'] == true &&
            ax['roleValue'] == 'AXWindow' && ax['subroleValue'] == 'AXStandardWindow' &&
            ax['modalValue'] == false && ax['minimizedValue'] == false && ax['validFocusMetadata'] == true
        end
        raise "Wrong independent case classification: #{row['trial']}" unless row['candidateShouldDeliver'] == should_deliver
        expected_delivery = should_deliver && !(version == 'baseline' && row.fetch('scenario').start_with?('noValue'))
        raise "Wrong delivery classification: #{row['trial']}" unless row['expectedDelivery'] == expected_delivery
        if version == 'baseline' && %w[noValue noValue-sibling].include?(row['scenario'])
          raise "Baseline did not reproduce the original focus timeout: #{row['trial']}" unless row['outcome'] == 'timedOut'
        end
        if expected_delivery
          raise "Missing intended key pair: #{row['trial']}" unless row['outcome'] == 'sent' && row['correctKeyPair'] && row['completeChord']
          events = row.fetch('receipts')
          raise "Wrong shortcut sequence: #{row['trial']}" unless events.map { |event| event['type'] } == [12, 10, 11, 12]
          expected_flags = [0x100000, 0x100000, 0x100000, 0]
          events.each_with_index do |event, index|
            raise "Wrong event owner or modifier flags: #{row['trial']}" unless event['receiverPID'] == row['targetPID'] &&
              event['sourcePID'] == row['senderPID'] && event['flags'].is_a?(Integer) &&
              event['flags'] & 0xffff0000 == expected_flags[index] && event['keyCode'] == ([0, 3].include?(index) ? 55 : 13)
            if [1, 2].include?(index)
              raise "Wrong key recipient: #{row['trial']}" unless event['window'] == row['targetWindow'] && event['keyWindow'] == row['targetWindow']
            end
          end
        else
          raise "Unexpected key delivery: #{row['trial']}" if row['outcome'] == 'sent' || row.fetch('receipts').any? { |event| [10, 11].include?(event['type']) }
        end
      end
      data
    end
    raise 'Duplicate trial identities' unless rows.map { |row| row.fetch('trial') }.uniq.length == rows.length
    summaries = rows.select { |row| row['phase'] == 'benchmark' }.group_by { |row| [row['version'], row['scenario']] }.map do |(version, scenario), samples|
      warm = samples.reject { |row| row['iteration'] == 0 }
      raise 'Benchmark must contain 20 warm samples and two excluded first iterations per path' unless samples.length == 22 && warm.length == 20
      { 'version' => version, 'scenario' => scenario,
        'dispatch' => statistics(warm.map { |row| row.fetch('elapsedMS') }),
        'firstKeyReceipt' => statistics(warm.map { |row| row.fetch('firstKeyReceiptMS') }),
        'firstIterationSamples' => samples.select { |row| row['iteration'] == 0 }.map { |row| row.slice('trial', 'elapsedMS', 'firstKeyReceiptMS') },
        'allDispatch' => statistics(samples.map { |row| row.fetch('elapsedMS') }) }
    end
    comparisons = %w[ordinary panel].map do |scenario|
      baseline = summaries.find { |row| row['version'] == 'baseline' && row['scenario'] == scenario }.fetch('dispatch')
      candidate = summaries.find { |row| row['version'] == 'candidate' && row['scenario'] == scenario }.fetch('dispatch')
      stats = %w[medianMS p95MS].to_h do |stat|
        delta = candidate.fetch(stat) - baseline.fetch(stat)
        threshold = [2.0, baseline.fetch(stat) * 0.2].max
        [stat, { 'baselineMS' => baseline.fetch(stat), 'candidateMS' => candidate.fetch(stat),
                 'deltaMS' => delta, 'allowedIncreaseMS' => threshold, 'meetsThreshold' => delta <= threshold }]
      end
      { 'scenario' => scenario, 'statistics' => stats, 'meetsThreshold' => stats.values.all? { |stat| stat['meetsThreshold'] } }
    end
    meets_threshold = comparisons.all? { |comparison| comparison['meetsThreshold'] }
    { 'baseline' => '5552f3749cc76431ca0bd3eb477be6f25be92636', 'mode' => mode, 'order' => 'ABBA', 'trials' => rows.length,
      'meetsThreshold' => meets_threshold, 'needsRepeat' => !meets_threshold,
      'timingScope' => 'Production capture through dispatch; first-key receipt uses monotonic receiver time. Setup and artifact writes are excluded.',
      'interpretation' => 'Twenty warm samples per path, with two first-iteration samples excluded; these do not measure app cold start. Any median or p95 regression above max(2 ms, 20% of baseline) requires a fresh benchmark run; confirmed regression blocks delivery. PASS covers functional checks and sample completeness, not latency approval.',
      'paths' => summaries, 'comparisons' => comparisons }
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: ruby report.rb OUTPUT_DIRECTORY' unless ARGV.length == 1
  report = FocusAcceptanceReport.build(ARGV.fetch(0))
  File.write(File.join(ARGV.fetch(0), 'performance.json'), JSON.pretty_generate(report) + "\n")
  puts "Validated #{report.fetch('trials')} trials and 20 warm timing samples per benchmark path. meetsThreshold=#{report.fetch('meetsThreshold')} needsRepeat=#{report.fetch('needsRepeat')}"
end
