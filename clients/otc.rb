require 'opentideconstants'

require_relative 'base'
require_relative '../models/station'
require_relative '../models/tide_data'
require_relative '../models/current_data'

module Clients
    # Tides and currents predicted from OpenTideConstants (https://opentideconstants.org), with
    # the opentideconstants gem.  It replaces XTide and TICON for search and new stations; the
    # Harmonics client stays only for old XTide/TICON ids that have no confident OTC match (see
    # data/otc_legacy_map.json and WebCalTides.legacy_otc_id).
    #
    # The release is read in stream mode: only the station index is held in memory, and station
    # records are read from the cached bundle when a query needs them.  The bundle is downloaded
    # once into cache/otc (the Railway volume) and checked against its SHA-256.  If the OTC site
    # is down, the newest cached release is used.  A running process checks for a newer release
    # once a day; the release datestamp is in every cache key (cache_key_component), so station
    # lists and feeds are rebuilt for a new release.
    class Otc < Base
        include TimeWindow

        # The same window as the Harmonics client
        self.window_size = 13.months

        # Bump when the output changes for the same release
        VERSION = 4

        # OTC country codes (ISO 3166-1 alpha-3) to the names search shows as the region
        COUNTRIES = JSON.parse(File.read(File.expand_path('../data/iso3_countries.json', __dir__))).freeze

        # Old XTide ids OTC predicts worse than XTide did, by type ('tides', 'currents'): they stay
        # on the XTide/TICON engine, from data/otc_keep_legacy.json (see keep_legacy?)
        KEEP_LEGACY = JSON.parse(File.read(File.expand_path('../data/otc_keep_legacy.json', __dir__)))
                          .slice('tides', 'currents').transform_values(&:freeze).freeze

        # The OTC tide stations of kept old ids, and those whose subordinate stations stay too
        KEEP_LEGACY_OTC_TIDES = KEEP_LEGACY['tides'].values.map { |e| e['otc'] }.compact.to_set.freeze
        KEEP_LEGACY_OTC_REFS  = KEEP_LEGACY['tides'].values.select { |e| e['subordinates'] }.map { |e| e['otc'] }.to_set.freeze

        # True for an old id (type 'tides' or 'currents') that stays on the XTide/TICON engine
        def self.keep_legacy_id?(type, id)
            KEEP_LEGACY.fetch(type, {}).key?(id)
        end

        URL = "#otc".freeze

        HOME_URL     = "https://opentideconstants.org".freeze
        LICENSE_URL  = "https://creativecommons.org/licenses/by/4.0/".freeze
        CONCEPT_DOI  = "10.5281/zenodo.24665685".freeze
        DOI_URL      = "https://doi.org/#{CONCEPT_DOI}".freeze

        # OTC_DISABLE=1 serves XTide/TICON as before (and the test suite uses it, see spec_helper)
        def self.enabled?
            !ENV['OTC_DISABLE'].to_s.match?(/\A(1|true|yes|on)\z/i)
        end

        def initialize(logger, cache_dir:)
            super(logger)
            @cache_dir = cache_dir
            @open_mutex = Mutex.new
        end

        # The open gem client.  OTC_FILE opens a local bundle; OTC_RELEASE pins a release
        # (default: the latest, checked daily).
        def otc
            return @otc if @otc
            @open_mutex.synchronize do
                @otc ||= begin
                    options = { cache_dir: @cache_dir, mode: :stream, logger: logger, user_agent: "webcaltides",
                                on_network_error: :use_cache }
                    if ENV['OTC_FILE'].present?
                        options[:file] = ENV['OTC_FILE']
                    elsif ENV['OTC_RELEASE'].present?
                        options[:release] = ENV['OTC_RELEASE']
                    else
                        options.merge!(auto_update: true, update_interval: 86_400)
                    end
                    logger.info "opening OpenTideConstants (#{options.except(:logger).inspect})"
                    OpenTideConstants.new(**options).tap do |c|
                        logger.info "OpenTideConstants release #{c.release.datestamp} loaded from #{c.loaded_from}"
                        # Older cached releases are not used again: keep the cache volume small
                        begin
                            c.prune(keep: 2)
                        rescue OpenTideConstants::Error => e
                            logger.warn "OpenTideConstants prune failed: #{e.class} - #{e.message}"
                        end
                    end
                end
            end
        end

        # How long after a failed open the release is not tried again
        RETRY_OPEN_AFTER = 600

        # True when the release is open or opens now.  A failed open is logged and not tried again
        # for RETRY_OPEN_AFTER seconds, so requests don't each wait on the OTC site.
        def available?
            return true if @otc
            return false if @failed_at && Time.now - @failed_at < RETRY_OPEN_AFTER

            otc
            @failed_at = nil
            true
        rescue StandardError => e
            @failed_at = Time.now
            logger.error "!! OpenTideConstants unavailable, serving XTide/TICON: #{e.class} - #{e.message}"
            false
        end

        def datestamp
            otc.release.datestamp
        end

        # True for an OTC tide station (a Station or an index entry) that stays on the XTide/TICON
        # engine: the OTC station of a kept old tide id, or a subordinate station on a kept
        # reference station marked "subordinates".  Search leaves it out, and its OTC id is served
        # by the old id.  An OTC current station is never kept: a kept old current id can map to
        # another station, so only the old id stays (keep_legacy_id?).
        def self.keep_legacy?(st)
            return false unless st.kind.to_s == "tide"
            return true if KEEP_LEGACY_OTC_TIDES.include?(st.station_id)

            ref = st.respond_to?(:offsets) ? st.offsets : st.raw["subordinate_offsets"]
            ref.is_a?(Hash) && KEEP_LEGACY_OTC_REFS.include?(ref["reference_station_id"])
        end

        # Release + client version, for cache names
        def cache_key_component
            "otc#{datestamp}v#{VERSION}"
        end

        def tide_stations
            list_stations(:tide)
        end

        def current_stations
            list_stations(:current)
        end

        # The station with this OTC id (a merged id is followed to the station that holds it now),
        # or nil
        def station(id)
            otc.station(id)
        end

        # Predictions take the station's id, not its Station: a daily update can switch the release
        # between the lookup and the prediction, and a Station belongs to the release it came from
        def tide_data_for(station, around)
            found = require_station(station)
            st = found.station_id
            route = tide_route(found)
            start_time, end_time = window(around)

            # Heights above the station's chart datum where its constants declare one, else above
            # mean sea level, which the feed says ("MSL" in the notes, after every height)
            # A margin either side, so the high/low filter sees the same neighbours at the window's
            # ends as anywhere else; the result is cut back to the window after it
            from = start_time - HILO_MARGIN_S
            to   = end_time + HILO_MARGIN_S
            notes = nil
            result = begin
                otc.extremes(st, start: from, stop: to, datum: "chart", **route)
            rescue OpenTideConstants::DatumUnavailableError
                notes = "MSL"
                otc.extremes(st, start: from, stop: to, **route)
            end

            items = self.class.hilo_filter(result.items).select { |e| start_time <= e.time && e.time < end_time }

            items.map do |e|
                Models::TideData.new(
                    type: e.type == :high ? 'High' : 'Low',
                    units: 'm',
                    prediction: e.height_m.round(3),
                    time: e.time.utc.to_datetime,
                    url: URL,
                    notes: notes
                )
            end
        end

        CURRENT_TYPES = {
            max_flood: 'flood', max_ebb: 'ebb', slack_before_flood: 'slack', slack_before_ebb: 'slack'
        }.freeze

        def current_data_for(station, around)
            found = require_station(station)
            st = found.station_id
            bin = self.class.split_bid(station.bid)[1]
            route = current_route(found, bin)
            start_time, end_time = window(around)

            otc.current_events(st, start: start_time, stop: end_time, units: "knots", **route).items.filter_map do |e|
                type = CURRENT_TYPES[e.type] or next
                dir  = e.direction_deg&.round
                Models::CurrentData.new(
                    type: type,
                    time: e.time.utc.to_datetime,
                    velocity_major: type == 'slack' ? 0.0 : e.velocity.round(2),
                    mean_flood_dir: type == 'flood' ? dir : nil,
                    mean_ebb_dir: type == 'ebb' ? dir : nil,
                    depth: station.depth,
                    url: URL
                )
            end
        end

        # The attribution text OTC asks for wherever its data is shown (dataset, DOI and the
        # licences of this station's constants)
        def attribution_for(station)
            otc.attribution([require_station(station)])
        end

        # How a station's tides are predicted, as extremes options.  Left to itself the gem can
        # predict a NOAA subordinate station from its flagged FES2022 model set (a low of -0.94 m
        # at Distant Island where NOAA says 0.09 m) and a reference station from a refitted
        # seasonal set.  So, in order:
        #   1. the station's "official" prediction profile, where it has one (NOAA's own constants)
        #   2. its subordinate offsets on the reference station's NOAA constants, as NOAA predicts
        #      a subordinate station (to the minute and the mm)
        #   3. a constant set with qc ok that is not a fallback, the recommended one first
        # A station with none of these has only flagged or fallback model constants, and is not
        # predicted: NoConstantsError (an old XTide/TICON id then stays on that engine).
        def tide_route(st)
            raw = st.raw
            return { profile: "official" } if raw.dig("prediction_profiles", "official")

            if raw["subordinate_offsets"].is_a?(Hash) && (offset_id = st.subordinate_offsets&.offset_id)
                return { offset_id: offset_id }
            end

            set = good_set(st, "water_level") or
                raise OpenTideConstants::NoConstantsError, "#{st.station_id} has only flagged or fallback tide constants"
            { set_id: set["set_id"] }
        end

        # The same for currents, for one bin (nil: the station's default bin).  A bin that only the
        # station's own current offsets have (NOAA's subordinate bins, e.g. ACT8851 bin 1 on its
        # harmonic bin 2) is predicted from them, as NOAA does; any other bin from the official
        # profile, a good current set, or else the station's current offsets (the gem predicts
        # those from the reference station's current bin).
        def current_route(st, bin = nil)
            raw = st.raw
            at  = bin ? { bin_number: bin } : {}
            set = good_set(st, "current")
            harmonic = set ? Array(set["current_bins"]).map { |b| b["bin"] } : []
            offsets  = Array(raw["current_offsets"]).map { |c| c["bin"] }
            return at if bin && offsets.include?(bin) && !harmonic.include?(bin)
            return { profile: "official" }.merge(at) if raw.dig("prediction_profiles", "official")
            return { set_id: set["set_id"] }.merge(at) if set
            return at if offsets.any?

            raise OpenTideConstants::NoConstantsError, "#{st.station_id} has only flagged or fallback current constants"
        end

        # NOAA leaves the small high/low pairs of a stand (slack water at high or low tide) out of
        # its published highs and lows; the gem gives every turning point.  The rule here was
        # worked out from NOAA's highs and lows against OTC's extremes for 3,226 stations, Jan 4-10
        # 2027 (PR #76).  A high and the next low (or a low and the next high) are a small pair
        # when they are less than 0.03 m apart in height and less than 120 minutes apart, or less
        # than 0.001 m and 150 minutes apart.  Small pairs less than 44 minutes apart go first, the
        # shortest first; then, going forward in time, each small pair goes, and the pair before
        # it is looked at again.  A subordinate station is filtered the same way, after its
        # offsets: NOAA keeps a small reference pair that different high and low offsets make big.
        HILO_RANGE_M       = 0.03
        HILO_GAP_MIN       = 120
        HILO_FLAT_RANGE_M  = 0.001
        HILO_FLAT_GAP_MIN  = 150
        HILO_SHORT_GAP_MIN = 44
        HILO_MARGIN_S      = 12 * 3600

        # The extremes (anything with time, type and height_m, in time order) without the small
        # pairs NOAA leaves out
        def self.hilo_filter(items)
            kept = items.dup
            minute = ->(e) { (e.time.to_r / 60).round }
            gap    = ->(i) { minute.call(kept[i + 1]) - minute.call(kept[i]) }
            small  = lambda do |i|
                a, b = kept[i], kept[i + 1]
                next false if a.type == b.type
                range = (a.height_m - b.height_m).abs
                (range < HILO_RANGE_M && gap.call(i) < HILO_GAP_MIN) || (range < HILO_FLAT_RANGE_M && gap.call(i) < HILO_FLAT_GAP_MIN)
            end

            loop do
                short = (0...kept.size - 1).select { |i| small.call(i) && gap.call(i) < HILO_SHORT_GAP_MIN }
                break if short.empty?
                kept.slice!(short.min_by { |i| gap.call(i) }, 2)
            end

            i = 0
            while i < kept.size - 1
                if small.call(i)
                    kept.slice!(i, 2)
                    i = [i - 1, 0].max
                else
                    i += 1
                end
            end
            kept
        end

        private

        # A constant set of this quantity with qc ok that is not a fallback, preferring the
        # recommended set, or nil
        def good_set(st, quantity)
            sets = Array(st.raw["constant_sets"]).select do |cs|
                cs["quantity"].to_s == quantity && cs["qc_status"] == "ok" && cs["fallback"].nil?
            end
            sets.find { |cs| cs["set_id"] == st.raw["recommended_set_id"] } || sets.first
        end

        def window(around)
            [beginning_of_window(around).utc, end_of_window(around).utc]
        end

        # The OTC id is the bid of a current and the public_id of a tide (for an old XTide/TICON id
        # that maps to OTC, the id is the old one)
        def require_station(station)
            id = self.class.split_bid(station.bid)[0] || station.public_id || station.id
            otc.station(id) or raise OpenTideConstants::StationNotFoundError, "no OTC station #{id}"
        end

        # A current's bid as [OTC id, bin]: "OTC-7c4e4c70_1" is bin 1 of OTC-7c4e4c70 (an old id
        # mapped to that bin, see WebCalTides.otc_station_for); a bare OTC id has no bin (nil)
        def self.split_bid(bid)
            m = bid.to_s.match(/\A(.+)_(\d+)\z/) or return [bid, nil]
            [m[1], m[2].to_i]
        end

        # The release's index entries of this kind that have usable constants, read from the
        # station index only.  The gem's discovery (each_station / stations) reads each station's
        # record from the bundle to check eligibility, which took over 20 minutes for the 14k
        # stations here; the index summaries hold what a station list needs.  The rule is the
        # gem's default discovery without its record-only checks: a set with qc_status ok that is
        # not a fallback, or subordinate offsets.  Release's entries are internal, so this falls
        # back to each_station if a gem version lacks them.
        def self.index_entries(otc, kind)
            entries = otc.release.instance_variable_get(:@entries)
            return nil unless entries.is_a?(Array)

            entries.select { |e| e.kind.to_s == kind.to_s && discoverable?(e) }
        end

        def self.discoverable?(entry)
            Array(entry.sets).any? { |cs| cs['qc_status'] == 'ok' && cs['fallback'].nil? } ||
                entry.offsets.is_a?(Hash) || Array(entry.current_offsets).any?
        end

        def list_stations(kind)
            entries = self.class.index_entries(otc, kind) || otc.each_station(kind: kind.to_s).to_a
            stations = []
            entries.each do |st|
                next unless st.lat && st.lon
                next if self.class.keep_legacy?(st)

                stations << Models::Station.new(
                    name: st.name,
                    alternate_names: [],
                    id: st.station_id,
                    public_id: st.station_id,
                    region: COUNTRIES[st.country] || st.country || "Unknown",
                    location: st.name,
                    lat: st.lat,
                    lon: st.lon,
                    url: URL,
                    provider: 'otc',
                    bid: kind == :current ? st.station_id : nil,
                    depth: nil
                )
            end
            logger.info "listed #{stations.size} OTC #{kind} stations from release #{datestamp}"
            stations
        end
    end
end
