# frozen_string_literal: true

# public/robots.txt asks named AI and bulk crawlers to skip the .ics feeds; everyone else,
# including the calendar fetchers that subscribe to them, may fetch everything.
RSpec.describe 'public/robots.txt' do
    # { user-agent => [disallow paths] }, per RFC 9309 groups (consecutive User-agent lines share
    # the rules that follow them)
    let(:groups) do
        groups, agents, in_rules = {}, [], false
        File.readlines(File.expand_path('../../public/robots.txt', __dir__)).each do |line|
            key, value = line.sub(/#.*/, '').strip.split(':', 2).map { |s| s&.strip }
            next if key.nil? || key.empty?

            case key.downcase
            when 'user-agent'
                agents, in_rules = [], false if in_rules
                agents << value
                groups[value] ||= []
            when 'disallow'
                in_rules = true
                agents.each { |a| groups[a] << value }
            end
        end
        groups
    end

    %w[Claude-SearchBot ClaudeBot GPTBot].each do |bot|
        it "disallows the .ics feeds for #{bot}" do
            expect(groups[bot]).to contain_exactly('/tides/*.ics', '/currents/*.ics')
        end
    end

    it 'allows everything for other user agents, such as calendar fetchers' do
        expect(groups['*']).to eq([''])
        expect(groups).not_to have_key('Google-Calendar-Importer')
    end
end
