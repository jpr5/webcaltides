# frozen_string_literal: true

require 'spec_helper'

# OpenTideConstants in place of XTide/TICON (clients/otc.rb, WebCalTides otc_* helpers).  The
# gem's client is a double here: the real release is exercised by the local red/green run in
# the PR, not by the offline suite.
RSpec.describe 'OpenTideConstants' do
    let(:logger) { Logger.new('/dev/null') }

    GOOD_SETS = [
        { 'set_id' => 'OTC-0000abcd/fes2022', 'quantity' => 'water_level', 'qc_status' => 'flagged', 'fallback' => { 'reason' => 'reliability_withheld' } },
        { 'set_id' => 'OTC-0000abcd/gauge', 'quantity' => 'water_level', 'qc_status' => 'ok', 'fallback' => nil },
        { 'set_id' => 'OTC-0000abcd/gauge-current', 'quantity' => 'current', 'qc_status' => 'ok', 'fallback' => nil }
    ].freeze

    def otc_station(id: 'OTC-0000abcd', kind: :tide, name: 'Helgoland Binnenhafen', country: 'DEU', raw: nil, offset_id: nil, aliases: {})
        raw ||= { 'constant_sets' => GOOD_SETS, 'recommended_set_id' => 'OTC-0000abcd/fes2022' }
        instance_double(OpenTideConstants::Station, station_id: id, kind: kind, name: name, country: country,
                        lat: 54.18, lon: 7.89, raw: raw, aliases: aliases,
                        subordinate_offsets: offset_id && double(offset_id: offset_id))
    end

    def extreme(type, time, height)
        instance_double(OpenTideConstants::Extreme, type: type, time: time, height_m: height)
    end

    describe Clients::Otc do
        let(:gem_client) { instance_double(OpenTideConstants) }
        let(:client) { described_class.new(logger, cache_dir: Dir.tmpdir).tap { |c| c.instance_variable_set(:@otc, gem_client) } }
        let(:station) { build_station(id: 'X1234567', public_id: 'OTC-0000abcd', provider: 'otc', url: '#otc') }
        let(:st) { otc_station }

        before do
            allow(gem_client).to receive(:station).with('OTC-0000abcd').and_return(st)
        end

        it 'predicts highs and lows above chart datum from the OTC station in public_id' do
            t = Time.utc(2026, 12, 24, 3, 15)
            allow(gem_client).to receive(:extremes)
                .with('OTC-0000abcd',hash_including(datum: 'chart'))
                .and_return(double(items: [extreme(:high, t, 2.3456), extreme(:low, t + 6 * 3600, -0.1)]))

            data = client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map(&:type)).to eq(%w[High Low])
            expect(data.first.prediction).to eq(2.346)
            expect(data.first.units).to eq('m')
            expect(data.first.time).to eq(t.to_datetime)
            expect(data.first.url).to eq('#otc')
            expect(data.first.notes).to be_nil
        end

        it 'falls back to mean sea level, noted MSL, when the station has no chart datum' do
            t = Time.utc(2026, 12, 24, 3, 15)
            allow(gem_client).to receive(:extremes).with('OTC-0000abcd',hash_including(datum: 'chart'))
                .and_raise(OpenTideConstants::DatumUnavailableError.new('no chart datum', missing: 'chart_datum'))
            allow(gem_client).to receive(:extremes).with('OTC-0000abcd',hash_excluding(:datum))
                .and_return(double(items: [extreme(:high, t, 1.0)]))

            data = client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map(&:notes)).to eq(['MSL'])
        end

        it 'predicts from a good constant set, never the flagged fallback the release recommends' do
            allow(gem_client).to receive(:extremes).and_return(double(items: []))

            client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(gem_client).to have_received(:extremes).with('OTC-0000abcd', hash_including(set_id: 'OTC-0000abcd/gauge', datum: 'chart'))
        end

        it "predicts a station with an official prediction profile from it" do
            allow(gem_client).to receive(:station).with('OTC-0000abcd')
                .and_return(otc_station(raw: { 'constant_sets' => GOOD_SETS, 'prediction_profiles' => { 'official' => { 'set_id' => 'x' } } }))
            allow(gem_client).to receive(:extremes).and_return(double(items: []))

            client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(gem_client).to have_received(:extremes).with('OTC-0000abcd', hash_including(profile: 'official'))
        end

        it 'predicts a NOAA subordinate station from its offsets, not its FES2022 model set' do
            sub = otc_station(raw: { 'constant_sets' => GOOD_SETS.first(1), 'subordinate_offsets' => { 'reference_station_id' => 'OTC-d77f0463' } },
                              offset_id: 'OTC-0000abcd/subordinate-offsets/OTC-d77f0463')
            allow(gem_client).to receive(:station).with('OTC-0000abcd').and_return(sub)
            allow(gem_client).to receive(:extremes).and_return(double(items: []))

            client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(gem_client).to have_received(:extremes)
                .with('OTC-0000abcd', hash_including(offset_id: 'OTC-0000abcd/subordinate-offsets/OTC-d77f0463'))
        end

        it 'does not predict a station that has only flagged or fallback model constants' do
            allow(gem_client).to receive(:station).with('OTC-0000abcd').and_return(otc_station(raw: { 'constant_sets' => GOOD_SETS.first(1) }))
            allow(gem_client).to receive(:extremes)

            expect { client.tide_data_for(station, Time.utc(2026, 12, 15)) }.to raise_error(OpenTideConstants::NoConstantsError)
            expect { client.current_data_for(station, Time.utc(2026, 12, 15)) }.to raise_error(OpenTideConstants::NoConstantsError)
            expect(gem_client).not_to have_received(:extremes)
        end

        it 'raises StationNotFoundError for an id the release does not have' do
            allow(gem_client).to receive(:station).with('OTC-0000abcd').and_return(nil)

            expect { client.tide_data_for(station, Time.utc(2026, 12, 15)) }
                .to raise_error(OpenTideConstants::StationNotFoundError)
        end

        it 'maps current events to flood, ebb and slack in knots' do
            t = Time.utc(2026, 12, 24, 1)
            events = [
                instance_double(OpenTideConstants::CurrentEvent, type: :max_flood, time: t, velocity: 1.234, direction_deg: 44.6),
                instance_double(OpenTideConstants::CurrentEvent, type: :slack_before_ebb, time: t + 3600, velocity: 0.0, direction_deg: nil),
                instance_double(OpenTideConstants::CurrentEvent, type: :max_ebb, time: t + 7200, velocity: -2.0, direction_deg: 224.4)
            ]
            allow(gem_client).to receive(:current_events)
                .with('OTC-0000abcd', hash_including(units: 'knots', set_id: 'OTC-0000abcd/gauge-current')).and_return(double(items: events))

            data = client.current_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map(&:type)).to eq(%w[flood slack ebb])
            expect(data.map(&:velocity_major)).to eq([1.23, 0.0, -2.0])
            expect(data.first.mean_flood_dir).to eq(45)
            expect(data.last.mean_ebb_dir).to eq(224)
        end

        it 'is unavailable while the release cannot be opened, and is tried again later' do
            down = described_class.new(logger, cache_dir: Dir.tmpdir)
            allow(OpenTideConstants).to receive(:new).and_raise(OpenTideConstants::Error, 'no cached release')

            expect(down.available?).to be(false)
            expect(down.available?).to be(false)
            expect(OpenTideConstants).to have_received(:new).once # not again within RETRY_OPEN_AFTER

            Timecop.travel(Time.now + described_class::RETRY_OPEN_AFTER + 1) do
                allow(OpenTideConstants).to receive(:new).and_return(gem_client)
                allow(gem_client).to receive(:release).and_return(double(datestamp: '20261223'))
                allow(gem_client).to receive(:loaded_from).and_return(:cache)
                allow(gem_client).to receive(:prune)
                expect(down.available?).to be(true)
            end
        end

        describe '#keep_legacy?' do
            let(:release) { double(:release) }

            before do
                allow(gem_client).to receive(:release).and_return(release)
                allow(release).to receive(:station_by_alias).and_return(nil)
                allow(release).to receive(:station_by_alias).with('noaa', '9455920').and_return(double(station_id: 'OTC-aaaa0000'))
            end

            it 'keeps a station in data/otc_keep_legacy.json (Anchorage, NOAA 9455920) on the XTide/TICON engine' do
                expect(client.keep_legacy?(otc_station(aliases: { noaa: ['9455920'] }))).to be(true)
                entry = OpenTideConstants::Release::Entry.new
                entry.aliases = { 'noaa' => ['9455920'] }
                expect(client.keep_legacy?(entry)).to be(true)
            end

            it 'keeps a subordinate station whose reference station is kept' do
                sub = otc_station(raw: { 'subordinate_offsets' => { 'reference_station_id' => 'OTC-aaaa0000' } }, aliases: { noaa: ['9999999'] })
                entry = OpenTideConstants::Release::Entry.new
                entry.aliases = {}
                entry.offsets = { 'reference_station_id' => 'OTC-aaaa0000' }

                expect(client.keep_legacy?(sub)).to be(true)
                expect(client.keep_legacy?(entry)).to be(true)
            end

            it 'leaves every other station on OTC' do
                expect(client.keep_legacy?(otc_station(aliases: { noaa: ['9468756'] }))).to be(false)
                expect(client.keep_legacy?(otc_station)).to be(false)
                other = otc_station(raw: { 'subordinate_offsets' => { 'reference_station_id' => 'OTC-d77f0463' } })
                expect(client.keep_legacy?(other)).to be(false)
            end
        end

        it 'is turned off by OTC_DISABLE' do
            expect(described_class.enabled?).to be(false) # spec_helper sets OTC_DISABLE=1
        end
    end

    describe 'WebCalTides with OTC on' do
        let(:otc) { instance_double(Clients::Otc, cache_key_component: 'otc20261223v1') }
        let(:map) { { 'tides' => { 'X1234567' => 'OTC-0000abcd' }, 'currents' => {} } }

        before do
            allow(WebCalTides).to receive(:otc_enabled?).and_return(true)
            allow(WebCalTides).to receive(:otc_client).and_return(otc)
            allow(WebCalTides).to receive(:legacy_otc_map).and_return(map)
            allow(WebCalTides).to receive(:tide_stations).and_return([])
            allow(otc).to receive(:station).and_return(nil)
            allow(otc).to receive(:station).with('OTC-0000abcd').and_return(otc_station)
            allow(otc).to receive(:keep_legacy?).and_return(false)
        end

        it 'serves an old id of a kept station (data/otc_keep_legacy.json) from the XTide/TICON engine' do
            legacy = build_station(id: 'X1234567', provider: 'xtide')
            allow(otc).to receive(:keep_legacy?).and_return(true)
            allow(WebCalTides).to receive(:legacy_station_for).with('tides', 'X1234567').and_return(legacy)

            expect(WebCalTides.tide_station_for('X1234567')).to eq(legacy)
        end

        it 'serves the OTC id of a kept station from the XTide/TICON engine, by its old id' do
            legacy = build_station(id: 'X1234567', provider: 'xtide')
            allow(otc).to receive(:keep_legacy?).and_return(true)
            allow(WebCalTides).to receive(:legacy_station_for).with('tides', 'X1234567').and_return(legacy)

            expect(WebCalTides.tide_station_for('OTC-0000abcd')).to eq(legacy)
        end

        it 'serves an old XTide id that maps to OTC from OTC, keeping the old id' do
            station = WebCalTides.tide_station_for('X1234567')

            expect(station.provider).to eq('otc')
            expect(station.id).to eq('X1234567')
            expect(station.public_id).to eq('OTC-0000abcd')
            expect(station.bid).to be_nil # a tide: see WebCalTides.station_type
            expect(station.region).to eq('Germany')
        end

        it 'serves an OTC id that search does not list' do
            expect(WebCalTides.tide_station_for('OTC-0000abcd').id).to eq('OTC-0000abcd')
            expect(WebCalTides.known_station_id?('OTC-0000abcd', 'tides')).to be(true)
        end

        it 'does not serve an OTC current as a tide' do
            allow(otc).to receive(:station).with('OTC-0000abcd').and_return(otc_station(kind: :current))

            expect(WebCalTides.otc_station_for('tides', 'OTC-0000abcd')).to be_nil
        end

        it 'keeps an old id without an OTC match on the XTide/TICON engine' do
            legacy = build_station(id: 'Xfffffff', provider: 'xtide')
            allow(WebCalTides).to receive(:legacy_station_for).with('tides', 'Xfffffff').and_return(legacy)

            expect(WebCalTides.tide_station_for('Xfffffff')).to eq(legacy)
        end

        it 'serves a mapped old id from the XTide/TICON engine when OTC cannot predict it' do
            station = WebCalTides.tide_station_for('X1234567')
            legacy = build_station(id: 'X1234567', provider: 'xtide')
            legacy_data = [build_tide_data(url: '#xtide')]
            allow(WebCalTides).to receive(:legacy_station_for).with('tides', 'X1234567').and_return(legacy)
            allow(otc).to receive(:tide_data_for).and_raise(OpenTideConstants::NoConstantsError, 'no constants')
            # Not tide_clients: it would memoize the client list with this example's OTC double
            harmonics = WebCalTides.get_harmonics_client
            allow(harmonics).to receive(:tide_data_for).with(legacy, anything).and_return(legacy_data)

            result = WebCalTides.otc_with_fallback('tides', station) { |s| (s.provider == 'otc' ? otc : harmonics).tide_data_for(s, Time.current) }

            expect(result).to eq(legacy_data)
        end

        it 'gives no data for an OTC-only station OTC cannot predict' do
            station = WebCalTides.tide_station_for('OTC-0000abcd')

            result = WebCalTides.otc_with_fallback('tides', station) { raise OpenTideConstants::TimeOutOfRangeError, 'year 2300' }

            expect(result).to be_nil
        end

        it 'lists stations from OTC, not from the XTide/TICON engine' do
            clients = WebCalTides.listing_clients({ a: WebCalTides.get_harmonics_client, b: otc })

            expect(clients).to eq([otc])
        end

        it 'puts the OTC attribution and DOI on the feed and every event, and MSL after MSL heights' do
            Timecop.freeze(Time.utc(2026, 12, 20))
            data = [build_tide_data(type: 'High', units: 'm', prediction: 1.2, url: '#otc', notes: 'MSL', time: DateTime.new(2026, 12, 24, 3))]
            allow(WebCalTides).to receive(:tide_data_for).and_return(data)
            allow(otc).to receive(:attribution_for)
                .and_return('Tidal constants: OpenTideConstants 20261223, doi:10.5281/zenodo.24665685. Sources: BfG: PEGELONLINE')

            cal = WebCalTides.tide_calendar_for('X1234567', units: 'metric')
            ical = cal.to_ical

            expect(cal.events.first.summary).to eq('High Tide 1.2 m MSL')
            expect(cal.events.first.description.to_s).to include('doi:10.5281/zenodo.24665685')
            expect(ical).to include('X-WR-CALDESC')
            expect(cal.description.to_s).to include('OpenTideConstants', 'creativecommons.org/licenses/by/4.0', 'NOT FOR NAVIGATION')
        end

        it 'puts OTC data in its own cache names, by release' do
            station = WebCalTides.tide_station_for('X1234567')

            expect(WebCalTides.harmonics_cache_key(station)).to eq('_otc20261223v1')
        end
    end

    describe 'WebCalTides with OTC off' do
        it 'lists stations from the XTide/TICON engine as before' do
            harmonics = WebCalTides.get_harmonics_client

            expect(WebCalTides.listing_clients({ a: harmonics })).to eq([harmonics])
            expect(WebCalTides.legacy_otc_id('tides', 'X1234567')).to be_nil
        end

        it 'lists from the XTide/TICON engine, not OTC, while the OTC release is unavailable' do
            harmonics = WebCalTides.get_harmonics_client
            otc = Clients::Otc.new(logger, cache_dir: Dir.tmpdir)

            expect(WebCalTides.listing_clients({ a: harmonics, b: otc })).to eq([harmonics])
        end
    end

    describe 'data/otc_legacy_map.json' do
        let(:doc) { JSON.parse(File.read(WebCalTides::LEGACY_OTC_MAP_FILE)) }

        it 'maps old XTide/TICON ids to OTC ids' do
            all = doc['tides'].merge(doc['currents'])

            expect(all).not_to be_empty
            expect(all.keys).to all(match(/\A[XT]\h{7}(_\d+)?\z/))
            expect(all.values).to all(match(/\AOTC-\h{8}\z/))
        end
    end
end
