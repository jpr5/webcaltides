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

    # The gem's ExtremeList for a harmonic prediction (method :harmonic, not :offsets)
    def extremes(*items, method: :harmonic, **fields)
        instance_double(OpenTideConstants::ExtremeList, items: items, method: method, **fields)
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
                .and_return(extremes(extreme(:high, t, 2.3456), extreme(:low, t + 6 * 3600, -0.1)))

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
                .and_return(extremes(extreme(:high, t, 1.0)))

            data = client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map(&:notes)).to eq(['MSL'])
        end

        # Nome (9468756), Jan 7 2027 (UTC): the gem gives a stand at high water as a high and a low
        # 5 mm and 1 h 44 min apart, which NOAA's hilo leaves out; a pair 12 mm and 2 h 20 min
        # apart NOAA keeps
        it "leaves out NOAA's tiny extra high/low pairs (< 0.03 m and < 2 h apart)" do
            t = Time.utc(2027, 1, 7, 4, 10)
            items = [
                extreme(:low,  t,                      0.000),
                extreme(:high, t + 390 * 60,           0.389), # 10:40
                extreme(:low,  t + 494 * 60,           0.384), # 12:24, 1 h 44 min and 5 mm later: out
                extreme(:high, t + 600 * 60,           0.400), # 14:10
                extreme(:low,  t + 960 * 60,           0.100)
            ]
            # With the pair 10:40/12:24 gone, the 14:10 high follows the 04:10 low: both kept
            allow(gem_client).to receive(:extremes).and_return(extremes(*items))

            data = client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map { |d| [d.type, d.prediction] }).to eq([['Low', 0.0], ['High', 0.4], ['Low', 0.1]])
        end

        # Kotzebue (9490424), Jan 8 2027: NOAA keeps the 18:31 high and the 23:32 low.  Going
        # forward alone would take out 18:31/20:24 and keep the 20:53 high; a pair less than 44
        # minutes apart goes first
        it 'takes out a small pair less than 44 minutes apart before going forward' do
            t = Time.utc(2027, 1, 8)
            items = [
                extreme(:low,  t + (12 * 60 + 28) * 60, -0.011),
                extreme(:high, t + (18 * 60 + 31) * 60, 0.107),
                extreme(:low,  t + (20 * 60 + 24) * 60, 0.104), # 1 h 53 min after the high
                extreme(:high, t + (20 * 60 + 53) * 60, 0.104), # 29 min after: this pair goes
                extreme(:low,  t + (23 * 60 + 32) * 60, 0.092)
            ]
            allow(gem_client).to receive(:extremes).and_return(extremes(*items))

            data = client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map { |d| [d.type, d.prediction] }).to eq([['Low', -0.011], ['High', 0.107], ['Low', 0.092]])
        end

        # Holtz Bay (TWC2317, subordinate on Attu), Jan 7 2027: NOAA has the 23:02 high, not the
        # 19:31 high and 21:47 low less than 1 mm and 2 h 16 min apart
        it 'takes out a pair less than 1 mm apart up to 150 minutes apart' do
            t = Time.utc(2027, 1, 7)
            items = [
                extreme(:low,  t + (10 * 60 + 3) * 60, -0.092),
                extreme(:high, t + (19 * 60 + 31) * 60, 1.3553),
                extreme(:low,  t + (21 * 60 + 47) * 60, 1.3546),
                extreme(:high, t + (23 * 60 + 2) * 60, 1.365)
            ]
            allow(gem_client).to receive(:extremes).and_return(extremes(*items))

            data = client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(data.map { |d| [d.type, d.prediction] }).to eq([['Low', -0.092], ['High', 1.365]])
        end

        # Estero River (8725346), Jan 6 2027: NOAA keeps a high and a low 2 mm and 2 h 11 min apart
        it 'keeps a small high/low pair 2 hours or more apart, and a big one closer than that' do
            t = Time.utc(2027, 1, 7, 4)
            items = [
                extreme(:high, t,                0.500),
                extreme(:low,  t + 131 * 60,     0.498), # 2 mm but 2 h 11 min apart: kept
                extreme(:high, t + 191 * 60,     0.600)  # 1 h after, but 10 cm higher
            ]
            allow(gem_client).to receive(:extremes).and_return(extremes(*items))

            expect(client.tide_data_for(station, Time.utc(2026, 12, 15)).size).to eq(3)
        end

        it 'predicts from a good constant set, never the flagged fallback the release recommends' do
            allow(gem_client).to receive(:extremes).and_return(extremes)

            client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(gem_client).to have_received(:extremes).with('OTC-0000abcd', hash_including(set_id: 'OTC-0000abcd/gauge', datum: 'chart'))
        end

        it "predicts a station with an official prediction profile from it" do
            allow(gem_client).to receive(:station).with('OTC-0000abcd')
                .and_return(otc_station(raw: { 'constant_sets' => GOOD_SETS, 'prediction_profiles' => { 'official' => { 'set_id' => 'x' } } }))
            allow(gem_client).to receive(:extremes).and_return(extremes)

            client.tide_data_for(station, Time.utc(2026, 12, 15))

            expect(gem_client).to have_received(:extremes).with('OTC-0000abcd', hash_including(profile: 'official'))
        end

        it 'predicts a NOAA subordinate station from its offsets, not its FES2022 model set' do
            sub = otc_station(raw: { 'constant_sets' => GOOD_SETS.first(1), 'subordinate_offsets' => { 'reference_station_id' => 'OTC-d77f0463' } },
                              offset_id: 'OTC-0000abcd/subordinate-offsets/OTC-d77f0463')
            allow(gem_client).to receive(:station).with('OTC-0000abcd').and_return(sub)
            allow(gem_client).to receive(:extremes).and_return(extremes)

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

        describe 'a current bin (an old id mapped to one bin: bid "<OTC id>_<bin>")' do
            # Galveston Bay entrance (ACT8851): harmonic bin 2, NOAA's subordinate bins 1 and 3 as
            # the station's own current offsets
            let(:galveston) do
                otc_station(kind: :current, raw: {
                    'constant_sets' => [{ 'set_id' => 'OTC-0000abcd/noaa-currents', 'quantity' => 'current', 'qc_status' => 'ok',
                                          'fallback' => nil, 'current_bins' => [{ 'bin' => 2 }] }],
                    'current_offsets' => [{ 'bin' => 1, 'reference_bin' => 2 }, { 'bin' => 3, 'reference_bin' => 2 }]
                })
            end

            before do
                allow(gem_client).to receive(:station).with('OTC-0000abcd').and_return(galveston)
                allow(gem_client).to receive(:current_events).and_return(double(items: []))
            end

            def current_for(bid)
                client.current_data_for(build_station(id: 'X14658f2_5', bid: bid, provider: 'otc', url: '#otc'), Time.utc(2026, 12, 15))
            end

            it 'predicts a bin only its current offsets have from the offsets, as NOAA does, not the harmonic set' do
                current_for('OTC-0000abcd_1')

                expect(gem_client).to have_received(:current_events).with('OTC-0000abcd', hash_including(bin_number: 1))
                expect(gem_client).not_to have_received(:current_events).with('OTC-0000abcd', hash_including(:set_id))
            end

            it 'predicts a harmonic bin from the good set, at that bin' do
                current_for('OTC-0000abcd_2')

                expect(gem_client).to have_received(:current_events)
                    .with('OTC-0000abcd', hash_including(set_id: 'OTC-0000abcd/noaa-currents', bin_number: 2))
            end

            it 'predicts the default bin from the good set when the bid has no bin' do
                current_for('OTC-0000abcd')

                expect(gem_client).to have_received(:current_events) do |_id, opts|
                    expect(opts[:set_id]).to eq('OTC-0000abcd/noaa-currents')
                    expect(opts).not_to have_key(:bin_number)
                end
            end

            it 'splits a bid into OTC id and bin' do
                expect(described_class.split_bid('OTC-7c4e4c70_1')).to eq(['OTC-7c4e4c70', 1])
                expect(described_class.split_bid('OTC-7c4e4c70')).to eq(['OTC-7c4e4c70', nil])
            end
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

        describe '.keep_legacy? and .keep_legacy_id? (data/otc_keep_legacy.json)' do
            ANCHORAGE_OTC = 'OTC-f89ce06f'

            def entry(id, kind: 'tide', offsets: nil)
                OpenTideConstants::Release::Entry.new.tap do |e|
                    e.station_id = id
                    e.kind = kind
                    e.offsets = offsets
                end
            end

            it 'keeps old ids on the list, tides and currents, on the XTide/TICON engine' do
                expect(described_class.keep_legacy_id?('tides', 'X4e1e37c')).to be(true)   # Anchorage
                expect(described_class.keep_legacy_id?('currents', 'X6a47380_3')).to be(true) # ICW Laguna Madre
                expect(described_class.keep_legacy_id?('tides', 'X6a47380_3')).to be(false)
                # Salem River entrance: no longer mapped to another NOAA station, so not kept either
                expect(described_class.keep_legacy_id?('currents', 'X13fcd23')).to be(false)
                expect(described_class.keep_legacy_id?('tides', 'X039ff8f')).to be(false)  # Distant Island
                expect(described_class.keep_legacy_id?('tides', 'Xeff1caa')).to be(false)  # Nome: the high/low filter fixes it
            end

            it "keeps a kept tide id's OTC station, as a Station and as an index entry" do
                expect(described_class.keep_legacy?(otc_station(id: ANCHORAGE_OTC))).to be(true)
                expect(described_class.keep_legacy?(entry(ANCHORAGE_OTC))).to be(true)
            end

            it 'keeps a subordinate station on a kept reference station marked "subordinates"' do
                sub = otc_station(raw: { 'subordinate_offsets' => { 'reference_station_id' => ANCHORAGE_OTC } })

                expect(described_class.keep_legacy?(sub)).to be(true)
                expect(described_class.keep_legacy?(entry('OTC-0000abcd', offsets: { 'reference_station_id' => ANCHORAGE_OTC }))).to be(true)
            end

            it 'leaves every other station on OTC, and never keeps an OTC current station' do
                expect(described_class.keep_legacy?(otc_station)).to be(false)
                other = otc_station(raw: { 'subordinate_offsets' => { 'reference_station_id' => 'OTC-d77f0463' } })
                expect(described_class.keep_legacy?(other)).to be(false)
                # Niyrakpak Lagoon (St. Lawrence Island) is kept by its old id, but not "subordinates":
                # a subordinate on it stays on OTC
                expect(described_class.keep_legacy?(entry('OTC-0000abcd', offsets: { 'reference_station_id' => 'OTC-99c58ce8' }))).to be(false)
                expect(described_class.keep_legacy?(entry('OTC-b452a9f1', kind: 'current'))).to be(false)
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
        end

        it 'serves a kept old tide or current id (data/otc_keep_legacy.json) from the XTide/TICON engine' do
            map['tides']['X4e1e37c'] = 'OTC-f89ce06f'
            map['currents']['X6a47380_3'] = 'OTC-bb22186e'
            tide = build_station(id: 'X4e1e37c', provider: 'xtide')
            current = build_station(id: 'X6a47380_3', bid: 'X6a47380_3', provider: 'xtide')
            allow(WebCalTides).to receive(:current_stations).and_return([])
            allow(WebCalTides).to receive(:legacy_station_for).with('tides', 'X4e1e37c').and_return(tide)
            allow(WebCalTides).to receive(:legacy_station_for).with('currents', 'X6a47380_3').and_return(current)

            expect(WebCalTides.legacy_otc_id('tides', 'X4e1e37c')).to be_nil
            expect(WebCalTides.legacy_otc_id('currents', 'X6a47380_3')).to be_nil
            expect(WebCalTides.tide_station_for('X4e1e37c')).to eq(tide)
            expect(WebCalTides.current_station_for('X6a47380_3')).to eq(current)
            expect(otc).not_to have_received(:station).with('OTC-f89ce06f')
        end

        it "serves an old current id mapped to one bin of its OTC station with that bin in the bid" do
            map['currents']['X14658f2_5'] = 'OTC-7c4e4c70'
            map['currents']['X14658f2_15'] = 'OTC-7c4e4c70'
            allow(WebCalTides).to receive(:legacy_otc_bins).and_return({ 'X14658f2_5' => 1 })
            allow(otc).to receive(:station).with('OTC-7c4e4c70').and_return(otc_station(id: 'OTC-7c4e4c70', kind: :current, country: 'USA'))

            expect(WebCalTides.otc_station_for('currents', 'X14658f2_5').bid).to eq('OTC-7c4e4c70_1')
            expect(WebCalTides.otc_station_for('currents', 'X14658f2_15').bid).to eq('OTC-7c4e4c70')
            expect(WebCalTides.otc_station_for('currents', 'OTC-7c4e4c70').bid).to eq('OTC-7c4e4c70')
        end

        it 'serves the OTC id of a kept tide station from the XTide/TICON engine, by its kept old id' do
            legacy = build_station(id: 'X4e1e37c', provider: 'xtide')
            allow(otc).to receive(:station).with('OTC-f89ce06f').and_return(otc_station(id: 'OTC-f89ce06f'))
            allow(WebCalTides).to receive(:legacy_station_for).with('tides', 'X4e1e37c').and_return(legacy)

            expect(WebCalTides.tide_station_for('OTC-f89ce06f')).to eq(legacy)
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

        it 'does not map an XTide current with a NOAA id OTC lacks to another NOAA station nearby' do
            # Salem River entrance ACT4296 (not DEB2114, 0.1 km away), Alcatraz PCT0301 (not SFB1204),
            # Point Wilson PCT1496 (not PUG1623), North Inian Pass PCT4361 (not SEA1007)
            %w[X13fcd23 X7c4fb88 Xcc114aa Xe3f6690].each { |id| expect(doc['currents']).not_to have_key(id) }
        end

        it "maps a NOAA current bin to that bin of its OTC station, or not at all" do
            expect(doc['currents']['X14658f2_5']).to eq('OTC-7c4e4c70') # Galveston Bay ent. ACT8851_1
            expect(doc['current_bins']['X14658f2_5']).to eq(1)
            expect(doc['currents']).not_to have_key('Xbc907f6_7')       # Richmond PCT0666_1: OTC has bin 2 only
            expect(doc['current_bins'].keys - doc['currents'].keys).to be_empty
        end
    end
end
