#!/usr/bin/env ruby
#
# Builds data/otc_legacy_map.json: old XTide (X...) and TICON (T...) station ids, as they appear
# in subscribed feed URLs, to the OpenTideConstants station that replaces them.
#
#   ruby scripts/build_otc_legacy_map.rb [--cache-dir DIR] [--release YYYYMMDD]
#
# An old id is mapped only on a confident match, by kind (tide or current):
#
# Only OTC stations that its default discovery returns (as search lists them) are matches.
#
#   1. noaa:  the XTide station's NOAA id is an OTC station's noaa alias.  A NOAA current id
#             names its bin ("ACT8851_1" is bin 1): the OTC station must predict that bin, from
#             its harmonic bins or its own current offsets, and where it has more than one bin
#             the bin goes in "current_bins" (the app predicts that bin, not the default one)
#   2. near:  the nearest OTC station is within NEAR_KM (0.1 km), or within MATCH_KM (1 km) and
#             the names agree (see names_agree?).  Not for a current with a NOAA id: OTC has
#             no station for it, so an OTC current nearby is another NOAA station (XTide's
#             subordinate currents sit 0.1-1 km from NOAA's reference currents)
#
# A current with a depth in its name ("(depth 15 ft)") is mapped only to an OTC current with a
# single harmonic bin, so the depth can't be the wrong one.  Every other old id is left out of
# the map, and the app serves it from the XTide/TICON engine as before.
#
# The old ids are computed as Harmonics::Engine computes them (SHA-256 of the coordinates), and
# every XTide/TICON station is listed, also those the engine's dedupe merged into another
# (their ids still resolve, so subscribers may hold them).

require 'bundler/setup'
require 'json'
require 'digest'
require 'optparse'
require 'set'
require 'tcd'
require 'opentideconstants'

ROOT     = File.expand_path('..', __dir__)
XTIDE    = File.join(ROOT, 'data/latest-xtide.tcd')
TICON    = File.join(ROOT, 'data/latest-ticon.json')
OUT      = File.join(ROOT, 'data/otc_legacy_map.json')
NEAR_KM  = 0.1
MATCH_KM = 1.0

options = { cache_dir: nil, release: nil }
OptionParser.new do |o|
    o.on('--cache-dir DIR') { |v| options[:cache_dir] = v }
    o.on('--release D')     { |v| options[:release] = v }
end.parse!

def old_id(prefix, lat, lon)
    "#{prefix}#{Digest::SHA256.hexdigest(sprintf('%.8f_%.8f', lat, lon))[0...7]}"
end

def haversine_km(lat1, lon1, lat2, lon2)
    rad = Math::PI / 180
    dlat = (lat2 - lat1) * rad
    dlon = (lon2 - lon1) * rad
    a = Math.sin(dlat / 2)**2 + Math.cos(lat1 * rad) * Math.cos(lat2 * rad) * Math.sin(dlon / 2)**2
    6371.0 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))
end

STOP_WORDS = %w[the of de la le du del and harbor harbour hbr port point pt river bay island is entrance ent
                station current tide depth ft m sub mile miles n s e w ne nw se sw nne ene ese sse ssw wsw wnw nnw].to_set

def tokens(name)
    name.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, '').downcase.gsub(/\(.*?\)/, ' ')
        .scan(/[a-z]+/).reject { |t| t.length < 3 || STOP_WORDS.include?(t) }.to_set
end

# Names agree when they share a significant word ("Acapulco, Gro." and "Acapulco")
def names_agree?(a, b)
    (tokens(a) & tokens(b)).any?
end

# ---- old stations

old = [] # { id:, kind:, name:, lat:, lon:, noaa:, depth: }

TCD.open(XTIDE) do |db|
    db.stations.each do |s|
        kind = s.tide? ? :tide : :current
        base = old_id('X', s.latitude, s.longitude)
        depth = s.name[/\(depth (\d+)\s*(ft|m)\)/i, 1]
        id = kind == :current && depth ? "#{base}_#{depth}" : base
        noaa = s.station_id if s.station_id_context == 'NOS' && s.station_id.to_s != ''
        old << { id: id, kind: kind, name: s.name, lat: s.latitude, lon: s.longitude, noaa: noaa, depth: depth, source: 'xtide' }
    end
end

JSON.parse(File.read(TICON))['stations'].each do |d|
    kind = d['units'].to_s.downcase == 'knots' ? :current : :tide
    base = old_id('T', d['lat'], d['lon'])
    depth = d['name'][/\(depth (\d+)\s*(ft|m)\)/i, 1]
    id = kind == :current && depth ? "#{base}_#{depth}" : base
    old << { id: id, kind: kind, name: d['name'], lat: d['lat'], lon: d['lon'], noaa: nil, depth: depth, source: 'ticon' }
end

# ---- OTC stations

open_opts = { mode: :stream }
open_opts[:cache_dir] = options[:cache_dir] if options[:cache_dir]
open_opts[:release] = options[:release] if options[:release]
otc = OpenTideConstants.new(**open_opts)
release = otc.release.datestamp
warn "OTC release #{release} (#{otc.loaded_from})"

targets = [] # { id:, kind:, name:, lat:, lon:, bins: }
by_noaa = Hash.new { |h, k| h[k] = [] }
# Index entries (see Clients::Otc.index_entries): reading every station record takes minutes.
# Only the stations OTC's default discovery returns (search lists the same): a station whose
# only constants are flagged or a fallback (e.g. a global-model set) is no match for an old id
# that has gauge constants in XTide/TICON.
entries = otc.release.instance_variable_get(:@entries)
entries.each do |st|
    # Same rule as Clients::Otc.discoverable? (search lists the same stations)
    usable = Array(st.sets).any? { |cs| cs['qc_status'] == 'ok' && cs['fallback'].nil? } ||
             st.offsets.is_a?(Hash) || Array(st.current_offsets).any?
    next unless st.kind && st.lat && st.lon && usable
    bins = Array(st.sets).flat_map { |cs| Array(cs['current_bins']) }.compact.uniq
    # Every bin the station predicts: its harmonic bins and the bins of its own current offsets
    # (the index holds bin numbers, or the bin rows themselves)
    bin_no   = ->(b) { b.is_a?(Hash) ? b['bin'] : b }
    all_bins = (bins.map(&bin_no) + Array(st.current_offsets).map(&bin_no)).compact.map(&:to_i).uniq
    t = { id: st.station_id, kind: st.kind.to_sym, name: st.name, lat: st.lat, lon: st.lon, bins: bins.size, all_bins: all_bins }
    targets << t
    Array((st.aliases || {})['noaa']).each { |a| by_noaa[a] << t }
end
warn "OTC stations with a kind: #{targets.size}"

# 1-degree grid for the nearest-station search
grid = Hash.new { |h, k| h[k] = [] }
targets.each { |t| grid[[t[:lat].floor, t[:lon].floor]] << t }
nearby = lambda do |lat, lon, kind|
    cells = (-1..1).flat_map { |dy| (-1..1).map { |dx| [lat.floor + dy, ((lon.floor + dx + 180) % 360) - 180] } }
    cells.flat_map { |c| grid[c] }.select { |t| t[:kind] == kind }
         .map { |t| [haversine_km(lat, lon, t[:lat], t[:lon]), t] }.sort_by(&:first)
end

map = { tide: {}, current: {} }
bins_map = {} # old current id => the OTC station's bin, where the station has more than one
stats = Hash.new(0)
seen = Set.new

old.each do |o|
    key = [o[:kind], o[:id]]
    next if seen.include?(key) # a TCD twin (reference + "(sub)" at one point) has one id
    seen << key

    match = nil
    how = nil
    bin = nil

    if o[:noaa]
        base, noaa_bin = o[:noaa].split('_')
        cands = (by_noaa[o[:noaa]] + by_noaa[base]).uniq.select { |t| t[:kind] == o[:kind] }
        if cands.size == 1
            match, how = cands.first, 'noaa'
            # A NOAA current id names its bin ("ACT8851_1"): only that bin of the OTC station
            if o[:kind] == :current && noaa_bin
                if match[:all_bins].include?(noaa_bin.to_i)
                    bin = noaa_bin.to_i if match[:all_bins].size > 1
                else
                    match = nil
                    stats["#{o[:source]}_current_noaa_bin_missing"] += 1
                end
            end
        end
    end

    # A current with a NOAA id that no one OTC current has is another NOAA station than any OTC
    # current nearby (XTide's subordinate currents sit 0.1-1 km from NOAA's reference currents,
    # e.g. Salem River ACT4296 and DEB2114): no match by position
    if !match && !how && o[:kind] == :current && o[:noaa]
        stats["#{o[:source]}_current_noaa_unmatched"] += 1
        how = 'none'
    end

    unless match || how
        d, t = nearby.call(o[:lat], o[:lon], o[:kind]).first
        if t && (d <= NEAR_KM || (d <= MATCH_KM && names_agree?(o[:name], t[:name])))
            match, how = t, 'near'
        end
    end

    # A depth-specific current only to an OTC current with a single harmonic bin
    if match && o[:kind] == :current && o[:depth] && match[:bins] != 1
        match = nil
        stats["#{o[:source]}_current_depth_ambiguous"] += 1
    end

    if match
        map[o[:kind]][o[:id]] = match[:id]
        bins_map[o[:id]] = bin if bin
        stats["mapped_#{how}"] += 1
        stats["#{o[:source]}_#{o[:kind]}_mapped"] += 1
    else
        stats['fallback'] += 1
        stats["#{o[:source]}_#{o[:kind]}_fallback"] += 1
    end
end

stats['old_ids'] = seen.size
stats['mapped'] = map.values.sum(&:size)
stats['unmatched'] = 0 # every old id not mapped is still served by the XTide/TICON engine

doc = {
    'about' => 'Old XTide/TICON station ids to OpenTideConstants station ids; built by scripts/build_otc_legacy_map.rb',
    'otc_release' => release,
    'stats' => stats.sort.to_h,
    'tides' => map[:tide].sort.to_h,
    'currents' => map[:current].sort.to_h,
    'current_bins' => bins_map.sort.to_h
}
File.write(OUT, JSON.pretty_generate(doc) + "\n")
warn JSON.pretty_generate(doc['stats'])
otc.close
