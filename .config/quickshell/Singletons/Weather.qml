pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io

/**
 * Live weather for the pill's hover glance, served by Open-Meteo with no API key.
 * By default the city, latitude and longitude come from a keyless IP lookup
 * (ip-api), re-run on every start and refresh so the forecast follows you when
 * you travel; the last place is cached as a fallback for when the lookup fails.
 * A non-empty `Flags.weatherCity` override geocodes that name via Open-Meteo's
 * geocoder instead, once per change. Once coordinates are known the forecast runs
 * immediately and then every 20 minutes (or on demand via `reload`), exposing the
 * current conditions, feels-like, today's high and low, any rain still ahead
 * today, the current US AQI, plus a 24-hour hourly strip.
 *
 * Everything is async through `Process` + `curl`, mirroring how Sysmon and Devices
 * fetch, so startup never blocks on a slow or absent connection. Every JSON parse
 * is guarded: a partial body or network blip leaves the last good values in place
 * and `ready` simply stays false until the first clean fetch lands.
 *
 * Conditions render as on-brand kanji rather than icons — 晴 clear, 曇 cloud,
 * 雨 rain, 雪 snow, 霧 fog, 雷 thunder, 月 a clear night — keyed off the WMO weather
 * code via `glyphFor`, with `labelFor` giving the short english word.
 */
Singleton {
    id: root

    readonly property string cacheDir: (Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache")) + "/lumen"

    /** Fetched temperatures stay in Celsius, so a unit switch converts at once without a refetch. */
    property real rawNow: 0
    property real rawFeels: 0
    property real rawHigh: 0
    property real rawLow: 0
    property var rawHourly: []
    property var rawDaily: []

    readonly property bool fahrenheit: Flags.weatherUnit === "f"
    readonly property int tempNow: temp(rawNow)
    readonly property int feelsNow: temp(rawFeels)
    readonly property int tempHigh: temp(rawHigh)
    readonly property int tempLow: temp(rawLow)
    /** False until a forecast carries today's high and low. */
    property bool hasRange: false

    /**
     * Strongest rain still ahead today (the hourly rows from now to midnight),
     * as a short phrase: "" when the rest of the day stays dry.
     */
    property string rainToday: ""
    property bool rainSevere: false
    readonly property var hourly: rawHourly.map(r => ({
                hour: r.hour,
                temp: root.temp(r.t),
                code: r.code
            }))
    readonly property var daily: rawDaily.map(r => ({
                day: Clocks.weekday(r.date, Flags.dateLang),
                code: r.code,
                temp: root.temp(r.t),
                rh: r.rh
            }))

    /** Epoch ms of the last good forecast (0 until the first one). */
    property real updatedAt: 0

    /** A Celsius reading as a whole number in the chosen unit. */
    function temp(c) {
        return Math.round(fahrenheit ? c * 9 / 5 + 32 : c);
    }

    /** Retry delays after a failed lookup or fetch; past the last one the 20 minute cycle takes over. */
    readonly property var backoff: [20000, 60000, 180000]
    property int failures: 0

    function failed() {
        offline = true;
        if (retry.running || failures >= backoff.length)
            return;
        retry.interval = backoff[failures];
        failures++;
        retry.restart();
    }

    function succeeded() {
        failures = 0;
        offline = false;
        retry.stop();
    }

    /** True after a lookup or fetch fails, until the next clean one; the last good readings stay shown. */
    property bool offline: false

    /** A location lookup or forecast fetch is in flight. */
    readonly property bool busy: !!(wxProc.running || aqProc.running || ipProc.running || geoProc.running)

    /** Manual refresh: skip any pending backoff and fetch now. */
    function reload() {
        if (wxProc.running || ipProc.running || geoProc.running)
            return;
        retry.stop();
        refresh();
    }

    /**
     * Rain intensity rank for a WMO code: 0 dry, 1 drizzle, 2 light, 3 moderate,
     * 4 freezing, 5 heavy, 6 thunderstorm.
     */
    function rainRank(code) {
        if (code >= 95)
            return 6;
        if (code === 65 || code === 82)
            return 5;
        if (code >= 56 && code <= 57 || code >= 66 && code <= 67)
            return 4;
        if (code === 63 || code === 81)
            return 3;
        if (code === 61 || code === 80)
            return 2;
        if (code >= 51 && code <= 55)
            return 1;
        return 0;
    }

    readonly property var rainPhrases: ["", "Drizzle expected", "Light rain expected", "Moderate rain expected", "Freezing rain expected", "Heavy rain expected", "Thunderstorms expected"]

    readonly property bool autoLocate: !(Flags.weatherCity && Flags.weatherCity.trim().length > 0)

    /**
     * One update: with no town set, re-run the IP lookup first so the forecast
     * follows you when you travel (the lookup then fetches); with a town set,
     * fetch for its geocoded spot, geocoding first if that hasn't landed yet.
     */
    function refresh() {
        if (autoLocate || !located)
            locate();
        else
            fetchWeather();
    }

    Timer {
        id: retry
        onTriggered: root.refresh()
    }

    property int codeNow: 0
    property int humidity: 0
    property bool isDay: true
    property string city: ""
    property bool ready: false

    property real lat: 0
    property real lon: 0
    property bool located: false

    /**
     * Maps a WMO weather code to its on-brand kanji. Clear skies show 月 at night
     * so the glance reads day-versus-night at a glance; every other condition is
     * the same glyph round the clock.
     */
    function glyphFor(code, day) {
        if (code === 0)
            return day ? "sun" : "moon";
        if (code <= 3)
            return "cloud";
        if (code === 45 || code === 48)
            return "cloud-fog";
        if (code >= 95)
            return "cloud-lightning";
        if ((code >= 71 && code <= 77) || code === 85 || code === 86)
            return "cloud-snow";
        if ((code >= 51 && code <= 67) || (code >= 80 && code <= 82))
            return "cloud-rain";
        return "cloud";
    }

    /** Short english word for a WMO weather code, for labels and accessibility. */
    function labelFor(code) {
        if (code === 0)
            return "Clear";
        if (code <= 3)
            return "Cloudy";
        if (code === 45 || code === 48)
            return "Fog";
        if (code >= 95)
            return "Thunder";
        if ((code >= 71 && code <= 77) || code === 85 || code === 86)
            return "Snow";
        if ((code >= 51 && code <= 67) || (code >= 80 && code <= 82))
            return "Rain";
        return "Cloudy";
    }

    /** Persist resolved coordinates so a restart skips the location round-trip. */
    function writeLoc() {
        locCache.setText(JSON.stringify({
            city: root.city,
            lat: root.lat,
            lon: root.lon
        }));
    }

    function fetchWeather() {
        if (!located)
            return;
        if (!aqProc.running)
            aqProc.running = true;
        if (!wxProc.running)
            wxProc.running = true;
    }

    /**
     * Current US AQI (-1 until known), computed here from this hour's PM2.5 and
     * PM10 with the EPA breakpoints (2024 revision). Open-Meteo's own `us_aqi`
     * uses a trailing 24-hour average, which lags well behind the air right now
     * and reads far above what phone apps show; it stays only as a fallback when
     * the particle readings are missing. It rides
     * along with every forecast fetch; a failed or partial reply keeps the last
     * reading and never marks the panel offline on its own.
     */
    property int aqi: -1

    /** Piecewise-linear EPA index for one pollutant: rows are [concLo, concHi, aqiLo, aqiHi]. */
    function aqiFrom(c, table) {
        for (let i = 0; i < table.length; i++) {
            const b = table[i];
            if (c <= b[1])
                return Math.round((b[3] - b[2]) / (b[1] - b[0]) * (Math.max(c, b[0]) - b[0]) + b[2]);
        }
        return 500;
    }

    readonly property var pm25Table: [[0, 9.0, 0, 50], [9.1, 35.4, 51, 100], [35.5, 55.4, 101, 150], [55.5, 125.4, 151, 200], [125.5, 225.4, 201, 300], [225.5, 325.4, 301, 500]]
    readonly property var pm10Table: [[0, 54, 0, 50], [55, 154, 51, 100], [155, 254, 101, 150], [255, 354, 151, 200], [355, 424, 201, 300], [425, 604, 301, 500]]

    /** EPA category for a US AQI value, shortened to fit the panel. */
    function aqiLabel(v) {
        if (v <= 50)
            return "Good";
        if (v <= 100)
            return "Moderate";
        if (v <= 150)
            return "Sensitive groups";
        if (v <= 200)
            return "Unhealthy";
        if (v <= 300)
            return "Very unhealthy";
        return "Hazardous";
    }

    Process {
        id: aqProc
        command: ["curl", "-s", "--max-time", "10", "https://air-quality-api.open-meteo.com/v1/air-quality?latitude=" + root.lat + "&longitude=" + root.lon + "&current=pm2_5,pm10,us_aqi&timezone=auto"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(this.text);
                    const c = d.current;
                    if (!c)
                        return;
                    if (typeof c.pm2_5 === "number" || typeof c.pm10 === "number") {
                        // EPA truncation: PM2.5 to 0.1 µg/m³, PM10 to whole µg/m³; the worse pollutant sets the index.
                        const a = typeof c.pm2_5 === "number" ? root.aqiFrom(Math.floor(c.pm2_5 * 10) / 10, root.pm25Table) : 0;
                        const b = typeof c.pm10 === "number" ? root.aqiFrom(Math.floor(c.pm10), root.pm10Table) : 0;
                        root.aqi = Math.max(a, b);
                    } else if (typeof c.us_aqi === "number") {
                        root.aqi = Math.round(c.us_aqi);
                    }
                } catch (e) {}
            }
        }
    }

    /**
     * Loads cached coordinates synchronously (blockLoading) as a fallback, then
     * runs a normal refresh: a fresh IP lookup when no town is set (so a restart
     * somewhere new picks up the new place), else a fetch for the cached spot.
     */
    Component.onCompleted: {
        try {
            const c = JSON.parse(locCache.text());
            if (c && typeof c.lat === "number" && typeof c.lon === "number") {
                root.city = c.city || "";
                root.lat = c.lat;
                root.lon = c.lon;
                root.located = true;
            }
        } catch (e) {}
        root.refresh();
    }

    FileView {
        id: locCache
        path: root.cacheDir + "/weather-loc.json"
        blockLoading: true
        printErrors: false
    }

    /** Resolve coordinates: geocode the manual city override, else fall back to IP. */
    function locate() {
        if (Flags.weatherCity && Flags.weatherCity.trim().length > 0)
            geoProc.running = true;
        else
            ipProc.running = true;
    }

    Connections {
        target: Flags
        function onWeatherCityChanged() {
            root.locate();
        }
    }

    Process {
        id: ipProc
        command: ["curl", "-s", "--max-time", "8", "http://ip-api.com/json?fields=lat,lon,city"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(this.text);
                    if (typeof d.lat === "number" && typeof d.lon === "number") {
                        root.city = d.city || "";
                        root.lat = d.lat;
                        root.lon = d.lon;
                        root.located = true;
                        root.writeLoc();
                        root.fetchWeather();
                        return;
                    }
                } catch (e) {}
                // Lookup down but a place is known: keep forecasting for it rather than going blank.
                if (root.located)
                    root.fetchWeather();
                else
                    root.failed();
            }
        }
    }

    Process {
        id: geoProc
        command: ["curl", "-s", "--max-time", "8", "-G", "https://geocoding-api.open-meteo.com/v1/search", "--data-urlencode", "name=" + (Flags.weatherCity || ""), "--data-urlencode", "count=1"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(this.text);
                    const r = d.results && d.results[0];
                    if (r && typeof r.latitude === "number" && typeof r.longitude === "number") {
                        root.city = r.name || "";
                        root.lat = r.latitude;
                        root.lon = r.longitude;
                        root.located = true;
                        root.writeLoc();
                        root.fetchWeather();
                        return;
                    }
                } catch (e) {}
                root.failed();
            }
        }
    }

    Process {
        id: wxProc
        command: ["curl", "-s", "--max-time", "10", "https://api.open-meteo.com/v1/forecast?latitude=" + root.lat + "&longitude=" + root.lon + "&current=temperature_2m,apparent_temperature,weather_code,is_day,relative_humidity_2m" + "&hourly=temperature_2m,weather_code&forecast_hours=24" + "&daily=weather_code,temperature_2m_max,temperature_2m_min,relative_humidity_2m_mean&forecast_days=5&timezone=auto"]
        stdout: StdioCollector {
            onStreamFinished: {
                try {
                    const d = JSON.parse(this.text);
                    const cur = d.current;
                    if (!cur || typeof cur.temperature_2m !== "number") {
                        root.failed();
                        return;
                    }
                    const rows = [];
                    const today = typeof cur.time === "string" ? cur.time.slice(0, 10) : "";
                    let rank = 0;
                    const h = d.hourly;
                    if (h && h.time && h.temperature_2m && h.weather_code) {
                        const n = Math.min(h.time.length, h.temperature_2m.length, h.weather_code.length);
                        for (let i = 0; i < n; i++) {
                            rows.push({
                                hour: h.time[i].slice(11, 13),
                                t: h.temperature_2m[i],
                                code: h.weather_code[i]
                            });
                            if (h.time[i].slice(0, 10) === today)
                                rank = Math.max(rank, root.rainRank(h.weather_code[i]));
                        }
                    }
                    const days = [];
                    const dd = d.daily;
                    if (dd && dd.time && dd.weather_code && dd.temperature_2m_max && dd.relative_humidity_2m_mean) {
                        const m = Math.min(dd.time.length, dd.weather_code.length, dd.temperature_2m_max.length, dd.relative_humidity_2m_mean.length);
                        for (let j = 0; j < m; j++) {
                            days.push({
                                date: new Date(dd.time[j] + "T12:00"),
                                code: dd.weather_code[j],
                                t: dd.temperature_2m_max[j],
                                rh: Math.round(dd.relative_humidity_2m_mean[j])
                            });
                        }
                    }
                    root.rawNow = cur.temperature_2m;
                    root.rawFeels = typeof cur.apparent_temperature === "number" ? cur.apparent_temperature : cur.temperature_2m;
                    const hi = dd && dd.temperature_2m_max ? dd.temperature_2m_max[0] : null;
                    const lo = dd && dd.temperature_2m_min ? dd.temperature_2m_min[0] : null;
                    root.hasRange = typeof hi === "number" && typeof lo === "number";
                    if (root.hasRange) {
                        root.rawHigh = hi;
                        root.rawLow = lo;
                    }
                    root.rainToday = root.rainPhrases[rank];
                    root.rainSevere = rank >= 5;
                    root.codeNow = cur.weather_code;
                    root.humidity = Math.round(cur.relative_humidity_2m);
                    root.isDay = cur.is_day === 1;
                    root.rawHourly = rows;
                    root.rawDaily = days;
                    root.ready = true;
                    root.updatedAt = Date.now();
                    root.succeeded();
                    return;
                } catch (e) {}
                root.failed();
            }
        }
    }

    Timer {
        interval: 1200000
        running: true
        repeat: true
        onTriggered: root.refresh()
    }
}
