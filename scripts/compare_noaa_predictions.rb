#!/usr/bin/env ruby
#
# Compares a running WebCalTides' tide feeds, requested by their old XTide ids as subscribers'
# URLs hold them, with NOAA's own published high/low predictions.
#
#   ruby scripts/compare_noaa_predictions.rb BASE_URL [BEGIN END]
#
# For each NOAA station below it finds the station's XTide id (X + SHA-256 of the coordinates,
# as the harmonics engine computes it) in data/latest-xtide.tcd, fetches
# BASE_URL/tides/<id>.ics?units=metric&solar=0, fetches NOAA's hilo predictions (MLLW, metres,
# GMT) for BEGIN..END (default 2027-01-04..10), pairs each NOAA event with the feed's nearest
# event of the same type within 3 h, and prints the time and height differences per station and
# per group.  Anchorage is reported apart: OTC's constants there differ from NOAA's (an OTC-side
# issue, see the PR).

require 'bundler/setup'
require 'net/http'
require 'json'
require 'digest'
require 'date'
require 'tcd'

base, b, e = ARGV
abort "usage: #{$0} BASE_URL [BEGIN END]" unless base
b ||= '20270104'
e ||= '20270110'

GROUPS = {
    'harmonic' => {
        '8443970' => 'Boston, MA', '8518750' => 'The Battery, NY', '8638610' => 'Sewells Point, VA',
        '8665530' => 'Charleston, SC', '8723214' => 'Virginia Key, FL', '8771450' => 'Galveston Pier 21, TX',
        '9410170' => 'San Diego, CA', '9414290' => 'San Francisco, CA', '9447130' => 'Seattle, WA',
        '9468756' => 'Nome, AK', '1612340' => 'Honolulu, HI', '9759110' => 'Magueyes Island, PR',
        '1630000' => 'Apra Harbor, Guam'
    },
    'subordinate' => {
        '8668282' => 'Distant Island, SC', '8636769' => 'West Point, VA', '8414684' => 'Bucksport, ME',
        '8447281' => 'Steep Brook, MA', '8533631' => 'High Bar, NJ', '8636522' => 'Urbanna, VA',
        '8661609' => 'Oaks Creek, SC', '8669575' => 'Turnbridge Landing, GA', '8727122' => 'Hernando Beach, FL',
        '8764634' => 'Point Chevreuil, LA', '8771801' => 'Alligator Point, TX', '9414486' => 'Bay Slough, CA',
        '9445017' => 'Port Ludlow, WA', '9451301' => 'Dry Strait, AK', '1613226' => 'Kolo, HI'
    },
    'apart' => { '9455920' => 'Anchorage, AK' }
}.freeze

wanted = GROUPS.values.reduce(:merge)
ids = {}
TCD.open(File.expand_path('../data/latest-xtide.tcd', __dir__)) do |db|
    db.stations.each do |s|
        next unless s.tide? && s.station_id_context == 'NOS' && wanted.key?(s.station_id)
        # A reference station and its "(sub)" twin share the point, so the id
        ids[s.station_id] ||= "X#{Digest::SHA256.hexdigest(format('%.8f_%.8f', s.latitude, s.longitude))[0...7]}"
    end
end

def get(url)
    uri = URI(url)
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 20, read_timeout: 600) do |h|
        h.get(uri.request_uri, 'User-Agent' => 'webcaltides-compare')
    end
    [res.code.to_i, res.body]
end

def feed_events(ics)
    ics.split('BEGIN:VEVENT').drop(1).filter_map do |ev|
        unfolded = ev.gsub(/\r?\n[ \t]/, '')
        t = unfolded[/DTSTART;TZID=GMT:(\d{8}T\d{6})/, 1] or next
        sum = unfolded[/SUMMARY:([^\r\n]*)/, 1].to_s
        type = sum[/\A(High|Low) Tide/, 1] or next
        { time: DateTime.strptime(t, '%Y%m%dT%H%M%S').to_time.utc, type: type, h: sum[/Tide (-?[\d.]+) m/, 1]&.to_f }
    end
end

mean = ->(a) { a.empty? ? 0.0 : a.sum / a.size }
summary = ->(label, dts, dhs) {
    format('%s %d events: time max %.1f mean %.1f min; height max %.1f mean %.1f cm', label, dts.size,
           dts.map(&:abs).max.to_f, mean.call(dts.map(&:abs)), dhs.map(&:abs).max.to_f, mean.call(dhs.map(&:abs)))
}

puts "NOAA hilo #{b}..#{e} (MLLW, metres, GMT) vs #{base} feeds"
GROUPS.each do |group, stations|
    puts "-- #{group}"
    gdt = []
    gdh = []
    stations.each do |noaa, name|
        id = ids[noaa]
        next puts(format('%-24s %-8s no XTide station', name, noaa)) unless id
        code, ics = get("#{base}/tides/#{id}.ics?units=metric&solar=0")
        next puts(format('%-24s %-8s %-9s HTTP %d', name, noaa, id, code)) unless code == 200
        events = feed_events(ics)
        src = ics.include?('OpenTideConstants') ? 'OTC' : 'XTide'
        _, body = get("https://api.tidesandcurrents.noaa.gov/api/prod/datagetter?product=predictions&interval=hilo&datum=MLLW&units=metric&time_zone=gmt&format=json&application=webcaltides_compare&station=#{noaa}&begin_date=#{b}&end_date=#{e}")
        preds = JSON.parse(body)['predictions'] || []
        dts = []
        dhs = []
        preds.each do |p|
            t = DateTime.strptime(p['t'], '%Y-%m-%d %H:%M').to_time.utc
            type = p['type'] == 'H' ? 'High' : 'Low'
            best = events.select { |ev| ev[:type] == type }.min_by { |ev| (ev[:time] - t).abs }
            next unless best && (best[:time] - t).abs <= 3 * 3600
            dts << (best[:time] - t) / 60.0
            dhs << (best[:h] - p['v'].to_f) * 100 if best[:h]
        end
        gdt.concat(dts)
        gdh.concat(dhs)
        puts format('%-24s %-8s %-9s %-5s %3d/%3d  time max %5.1f mean %5.1f min   height max %5.1f mean %5.1f cm',
                    name, noaa, id, src, dts.size, preds.size, dts.map(&:abs).max.to_f, mean.call(dts.map(&:abs)),
                    dhs.map(&:abs).max.to_f, mean.call(dhs.map(&:abs)))
    end
    puts summary.call("#{group.upcase} ALL", gdt, gdh)
end
