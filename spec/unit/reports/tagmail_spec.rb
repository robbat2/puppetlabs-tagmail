#! /usr/bin/env ruby
# frozen_string_literal: true

require 'spec_helper'

require 'puppet/reports'

tagmail = Puppet::Reports.report(:tagmail)

describe tagmail do
  let(:processor) do
    processor = Puppet::Transaction::Report.new('apply')
    processor.extend(Puppet::Reports.report(:tagmail))
  end

  passers = my_fixture 'tagmail_passers.conf'
  File.readlines(passers).each do |line|
    it "is able to parse '#{line.inspect}'" do
      processor.parse_tagmap(line)
    end
  end

  failers = my_fixture 'tagmail_failers.conf'
  File.readlines(failers).each do |line|
    it "is not able to parse '#{line.inspect}'" do
      -> { processor.parse_tagmap(line) }.should raise_error(ArgumentError)
    end
  end

  {
    'tag: abuse@domain.com' => [['abuse@domain.com'], ['tag'], []],
    'tag.localhost: abuse@domain.com' => [['abuse@domain.com'], ['tag.localhost'], []],
    'tag, other: abuse@domain.com' => [['abuse@domain.com'], ['tag', 'other'], []],
    'tag-other: abuse@domain.com' => [['abuse@domain.com'], ['tag-other'], []],
    'tag, !other: abuse@domain.com' => [['abuse@domain.com'], ['tag'], ['other']],
    'tag, !other, one, !two: abuse@domain.com' => [['abuse@domain.com'], ['tag', 'one'], ['other', 'two']],
    'tag: abuse@domain.com, other@domain.com' => [['abuse@domain.com', 'other@domain.com'], ['tag'], []],

  }.each do |line, results|
    it "parses '#{line}' as #{results.inspect}" do
      processor.parse_tagmap(line).shift.should == results
    end
  end

  describe 'when matching logs' do
    before(:each) do
      processor << Puppet::Util::Log.new(level: :notice, message: 'first', tags: ['one'])
      processor << Puppet::Util::Log.new(level: :notice, message: 'second', tags: ['one', 'two'])
      processor << Puppet::Util::Log.new(level: :notice, message: 'third', tags: ['one', 'two', 'three'])
    end

    def match(pos = [], neg = [])
      pos = Array(pos)
      neg = Array(neg)
      result = processor.match([[['abuse@domain.com'], pos, neg]])
      actual_result = result.shift
      if actual_result
        actual_result[1]
      else
        nil
      end
    end

    it "matches all messages when provided the 'all' tag as a positive matcher" do
      results = match('all')
      ['first', 'second', 'third'].each do |str|
        results.should be_include(str)
      end
    end

    it 'removes messages that match a negated tag' do
      match('all', 'three').should_not be_include('third')
    end

    it 'finds any messages tagged with a provided tag' do
      results = match('two')
      results.should be_include('second')
      results.should be_include('third')
      results.should_not be_include('first')
    end

    it 'allows negation of specific tags from a specific tag list' do
      results = match('two', 'three')
      results.should be_include('second')
      results.should_not be_include('third')
    end

    it 'allows a tag to negate all matches' do
      results = match([], 'one')
      results.should be_nil
    end
  end

  describe 'when matching catalog lifecycle logs' do
    let(:recipients) { ['abuse@domain.com'] }
    let(:taglists) { [[recipients, ['all'], []]] }
    let(:lifecycle_logs) do
      [
        'Requesting catalog from puppet.example.com (2001:db8::1)',
        'Catalog compiled by puppet.example.com',
        'Applied catalog in 0.12 seconds',
      ].map { |message| Puppet::Util::Log.new(level: :notice, message: message) }
    end

    before(:each) do
      lifecycle_logs.each { |log| processor << log }
    end

    it 'suppresses mail containing only the three lifecycle notices' do
      expect(processor.match(taglists)).to eq([])
    end

    it 'suppresses any subset, ordering, or number of lifecycle notices' do
      [[], [lifecycle_logs.last], lifecycle_logs.reverse, lifecycle_logs * 3].each do |logs|
        allow(processor).to receive(:logs).and_return(logs)
        expect(processor.match(taglists)).to eq([])
      end
    end

    it 'accepts catalog requests without an IP address' do
      processor << Puppet::Util::Log.new(level: :notice, message: 'Requesting catalog from puppet.example.com')
      expect(processor.match(taglists)).to eq([])
    end

    [:debug, :info, :notice, :warning, :err, :alert, :emerg, :crit].each do |level|
      it "retains the complete log context when another #{level} message matches" do
        processor << Puppet::Util::Log.new(level: level, message: 'Something to report')
        expect(processor.match(taglists)).to eq([[recipients, processor.logs.map(&:to_report).join("\n")]])
      end
    end

    [:warning, :err, :alert, :emerg, :crit].each do |level|
      it "does not suppress lifecycle text logged at #{level}" do
        processor << Puppet::Util::Log.new(level: level, message: lifecycle_logs.first.message)
        expect(processor.match(taglists)).not_to be_empty
      end
    end

    it 'does not mistake resource notices for lifecycle notices' do
      processor << Puppet::Util::Log.new(level: :notice, source: '/Stage[main]/Notify[test]/message', message: lifecycle_logs.last.message)
      expect(processor.match(taglists)).not_to be_empty
    end

    it 'does not match lifecycle text embedded in another message' do
      processor << Puppet::Util::Log.new(level: :notice, message: "Problem: #{lifecycle_logs.last.message}")
      expect(processor.match(taglists)).not_to be_empty
    end

    it 'retains lifecycle messages logged at info when requested by the tagmap' do
      log = Puppet::Util::Log.new(level: :info, message: lifecycle_logs.last.message)
      allow(processor).to receive(:logs).and_return([log])
      expect(processor.match(taglists)).to eq([[recipients, log.to_report]])
    end

    it 'decides separately for each recipient after positive and negative tag filtering' do
      change = Puppet::Util::Log.new(level: :notice, message: 'Changed a resource', tags: ['changed'])
      processor << change
      taglists = [
        [recipients, ['all'], ['changed']],
        [['changes@domain.com'], ['changed'], []],
        [['notices@domain.com'], ['notice'], []],
        [['absent@domain.com'], ['absent'], []],
      ]

      expect(processor.match(taglists)).to eq([
        [['changes@domain.com'], change.to_report],
        [['notices@domain.com'], processor.logs.map(&:to_report).join("\n")],
      ])
      expect(processor.logs).to eq(lifecycle_logs + [change])
    end
  end

  describe 'the behavior of tagmail.process' do
    let(:processor) do
      processor = Puppet::Transaction::Report.new('apply')
      processor.extend(Puppet::Reports.report(:tagmail))
      processor
    end

    context 'when any messages match a positive tag' do
      before(:each) do
        processor << log_entry
      end

      let(:log_entry) do
        Puppet::Util::Log.new(
          level: :notice, message: 'Secure change', tags: ['secure'],
        )
      end

      let(:message) do
        "#{log_entry.time} Puppet (notice): Secure change"
      end

      it 'sends email if there are changes' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 1, 'out_of_sync' => 0 }, 'events' => { 'audit' => nil })

        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends email if there are resources out of sync' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 1 }, 'events' => { 'audit' => nil })

        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends email if there are audit failure' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 1, 'out_of_sync' => 0 }, 'events' => { 'audit' => 1 })

        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends explicit notices even if the metrics report no changes' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 0 }, 'events' => { 'audit' => nil })

        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'does not log a notice about its own decision to send mail' do
        allow(processor).to receive(:send)
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 0 }, 'events' => { 'audit' => nil })

        expect(Puppet).not_to receive(:notice)
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends email if raw_summary is not defined' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return(nil)
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends email if there are no resource metrics' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return('resources' => nil)
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends email if there are no events metrics' do
        expect(processor).to receive(:send).with([[['user@domain.com'], message]])
        allow(processor).to receive(:raw_summary).and_return('events' => nil)
        processor.process(my_fixture('tagmail_email.conf'))
      end
    end

    context 'when metrics report no changes' do
      before(:each) do
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 0 }, 'events' => {})
      end

      [:warning, :err, :alert, :emerg, :crit].each do |level|
        it "sends matching #{level} messages" do
          log = Puppet::Util::Log.new(level: level, message: 'Run needs attention', tags: ['secure'])
          processor << log
          expect(processor).to receive(:send).with([[['user@domain.com'], log.to_report]])
          processor.process(my_fixture('tagmail_email.conf'))
        end
      end
    end

    context 'when only lifecycle notices match' do
      before(:each) do
        ['Requesting catalog from puppet.example.com', 'Catalog compiled by puppet.example.com', 'Applied catalog in 0.12 seconds'].each do |message|
          processor << Puppet::Util::Log.new(level: :notice, message: message, tags: ['secure'])
        end
      end

      it 'sends no email even if metrics are unavailable' do
        allow(processor).to receive(:raw_summary).and_return(nil)
        expect(processor).not_to receive(:send)
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email even if metrics report changes' do
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 1 })
        expect(processor).not_to receive(:send)
        processor.process(my_fixture('tagmail_email.conf'))
      end
    end

    context 'when no message match a positive tag' do
      before(:each) do
        processor << log_entry
      end

      let(:log_entry) do
        Puppet::Util::Log.new(
          level: :notice,
          message: 'Unnotices change',
          tags: ['not_present_in_tagmail.conf'],
        )
      end

      it 'sends no email if there are changes' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 1, 'out_of_sync' => 0 }, 'events' => { 'audit' => nil })
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email if there are resources out of sync' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 1 }, 'events' => { 'audit' => nil })
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email if there are audit failure' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 0 }, 'events' => { 'audit' => 1 })

        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email if no changes or resources out of sync or no audit failure' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return('resources' => { 'changed' => 0, 'out_of_sync' => 0 }, 'events' => { 'audit' => nil })
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email if raw_summary is not defined' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return(nil)
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email if there are no resource metrics' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return('resources' => nil)
        processor.process(my_fixture('tagmail_email.conf'))
      end

      it 'sends no email if there are no events metrics' do
        allow(processor).to receive(:send).never
        allow(processor).to receive(:raw_summary).and_return('events' => nil)
        processor.process(my_fixture('tagmail_email.conf'))
      end
    end
  end
end
