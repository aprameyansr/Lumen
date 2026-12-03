pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io

/**
 * Calendar events, backed by Proton Calendar through the unofficial `proton-cal`
 * CLI (~/.local/bin/proton-cal), which does Proton's end-to-end encryption
 * client-side and keeps its own login session in ~/.config/proton-cal/. Run
 * `proton-cal login` once in a terminal; nothing here ever sees the password.
 *
 * Proton is the source of truth. `calendars` lists the account's own calendars
 * (subscribed feeds such as holidays are left out); the shell shows events from
 * all of them and the add form picks which one a new event goes to, starting on
 * the account default. `events` holds the occurrences of the month the
 * calendar is showing (show(year, month) fetches it; recurring series arrive
 * already expanded by the CLI, one row per occurrence). Each row is normalised to
 * { id, cal, calName, occ, date, endDate, time, endTime, text, recur } with date/endDate as
 * zero-padded "YYYY-MM-DD" (endDate "" for a single day, else the last day
 * covered), so a plain string compare orders and spans dates without Date math.
 * time/endTime are "HH:MM" or "" for all-day. recur is "", "day", "week", "month"
 * or "year" from the series RRULE. occ is the original start of one occurrence
 * of a series ("" otherwise): delete passes it so ✕ removes only that day.
 *
 * add()/remove() run the CLI, then re-fetch the shown month. A month request
 * that lands while another is in flight is queued, and a reply for a month no
 * longer shown is discarded, so flicking through months never shows stale rows.
 * Failures set `error` (shown in the editor) and leave the last good list in place.
 *
 * Reminders: every few minutes the next 8 days of events are fetched with their
 * effective reminders (the event's own, else the calendar default). Each
 * "notify" reminder whose moment passes while the shell is running is sent as a
 * critical notification through notify-send, so the shell's own notification
 * server shows it even in DND (critical always pops) and keeps it until
 * dismissed. Email reminders are left to Proton. Only moments that pass between
 * two ticks fire, so a reload or restart never replays old ones, and a moment
 * missed by more than 15 minutes (suspend) is skipped rather than sent late.
 *
 * Avoids Date.now()/Math.random() (both throw in this engine).
 */
Singleton {
    id: root

    readonly property string bin: Quickshell.env("HOME") + "/.local/bin/proton-cal"
    /** Reminder notification icon: the shell's calendar glyph as a PNG (the toast shows non-SVG image paths as-is). */
    readonly property string icon: Quickshell.shellDir + "/icons/calendar-reminder.png"

    /** Own calendars as { id, name, isDefault }, default first; [] until loaded. */
    property var calendars: []
    property bool calendarsLoaded: false
    readonly property string defaultCal: calendars.length > 0 ? calendars[0].id : ""

    property var events: []
    property string error: ""
    property bool loading: false
    property bool saving: false

    /** Upcoming reminder moments: { key, at (ms), title, body }. */
    property var reminders: []
    property var fired: ({})
    property real lastTick: 0

    /** "YYYY-MM" of the month shown, and of the request in flight. */
    property string wantKey: ""
    property string flightKey: ""

    /**
     * Birthday-looking titles across the languages Erik's contacts use, so a new
     * entry can suggest yearly. Plain substring alternation, case-insensitive;
     * accented forms are caught by a safe stem.
     */
    readonly property var birthdayRe: /geburtstag|geb\.|birthday|b-?day|🎂|cumplea|anniversaire|compleanno|anivers|verjaardag|рожд|誕生|생일|urodziny|do[ğg]um/i

    function isBirthday(t) {
        return root.birthdayRe.test(t || "");
    }

    function pad(n) {
        return n < 10 ? "0" + n : "" + n;
    }

    /** "YYYY-MM-DD" shifted by `delta` days (noon anchor keeps DST out of it). */
    function shiftDay(key, delta) {
        var p = key.split("-");
        var d = new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2]) + delta, 12);
        return d.getFullYear() + "-" + root.pad(d.getMonth() + 1) + "-" + root.pad(d.getDate());
    }

    /** Common CLI prefix: JSON output, no colour. */
    function baseArgs() {
        return [root.bin, "-o", "json", "--no-color"];
    }
    /** "--flag=value" keeps an ID that starts with "-" from reading as a flag. */
    function calArg(id) {
        return "--calendar=" + id;
    }
    function calName(id) {
        for (let i = 0; i < root.calendars.length; i++) {
            if (root.calendars[i].id === id)
                return root.calendars[i].name;
        }
        return "";
    }

    /** First meaningful stderr line, with the not-logged-in case spelled out. */
    function errText(raw, fallback) {
        var t = (raw || "").trim();
        if (/not logged in|proton-cal login/i.test(t))
            return "Not signed in to Proton: run proton-cal login";
        var lines = t.split("\n").filter(function (l) {
            return l.trim().length > 0;
        });
        var last = lines.length ? lines[lines.length - 1].replace(/^Error:\s*/, "") : "";
        return last.length > 0 ? last : fallback;
    }

    function recurOf(rrule) {
        var m = /FREQ=([A-Z]+)/.exec(rrule || "");
        if (!m)
            return "";
        return {
            "YEARLY": "year",
            "MONTHLY": "month",
            "WEEKLY": "week",
            "DAILY": "day"
        }[m[1]] || "";
    }

    /**
     * One CLI occurrence → the row shape above. Timed start/end are RFC3339 in
     * local time; all-day ones are UTC midnights with an exclusive end, so the
     * last covered day is end − 1. A timed end at 00:00 on a later day also
     * belongs to the day before.
     */
    function normalise(o) {
        var s = o.start || "";
        var en = o.end || "";
        if (s.length < 10)
            return null;
        var date = s.slice(0, 10);
        var time = "", endTime = "", last = date;
        if (o.all_day) {
            if (en.length >= 10)
                last = root.shiftDay(en.slice(0, 10), -1);
        } else {
            time = s.slice(11, 16);
            if (en.length >= 16) {
                endTime = en.slice(11, 16);
                last = en.slice(0, 10);
                if (last > date && endTime === "00:00")
                    last = root.shiftDay(last, -1);
            }
        }
        if (last < date)
            last = date;
        var series = o.recurring && !o.edited_occurrence;
        return {
            id: o.id,
            cal: o.calendar_id || "",
            calName: o.calendar_name || "",
            occ: series ? (o.all_day ? date : date + " " + time) : "",
            date: date,
            endDate: last > date ? last : "",
            time: time,
            endTime: endTime,
            text: o.summary || "(untitled)",
            recur: root.recurOf(o.rrule)
        };
    }

    /** Last day an event covers: its endDate, or its start when single-day. */
    function lastDay(e) {
        return e.endDate && e.endDate.length > 0 ? e.endDate : e.date;
    }

    function covers(e, dateStr) {
        return dateStr >= e.date && dateStr <= root.lastDay(e);
    }

    /** Events covering `dateStr`, sorted by start time; an empty time sorts first. */
    function forDate(dateStr) {
        var out = root.events.filter(function (e) {
            return root.covers(e, dateStr);
        });
        out.sort(function (a, b) {
            var at = a.time || "";
            var bt = b.time || "";
            if (at === bt)
                return 0;
            if (at === "")
                return -1;
            if (bt === "")
                return 1;
            return at < bt ? -1 : 1;
        });
        return out;
    }

    function hasEvents(dateStr) {
        for (let i = 0; i < root.events.length; i++) {
            if (root.covers(root.events[i], dateStr))
                return true;
        }
        return false;
    }

    /** Show a month (month is 0-based, as in Date). Coalesced, so a jump that sets month and year fetches once. */
    function show(year, month) {
        root.wantKey = year + "-" + root.pad(month + 1);
        coalesce.restart();
    }

    /** Re-fetch the month currently shown. */
    function refresh() {
        if (root.wantKey.length > 0)
            coalesce.restart();
    }

    function fetch() {
        if (root.wantKey.length === 0)
            return;
        if (!root.calendarsLoaded) {
            root.loadCalendars(); // fetches the month once the list is in
            return;
        }
        if (listProc.running)
            return; // its onExited sees the key moved and fetches again
        var p = root.wantKey.split("-");
        var y = Number(p[0]), m = Number(p[1]);
        var len = new Date(y, m, 0).getDate();
        // One day of slack each side keeps events straddling midnight at the edges.
        var from = root.shiftDay(root.wantKey + "-01", -1);
        root.flightKey = root.wantKey;
        root.loading = true;
        listProc.command = root.baseArgs().concat(["events", "--from", from + " 00:00", "--days", String(len + 2)], root.calendars.map(function (c) {
            return root.calArg(c.id);
        }));
        listProc.running = true;
    }

    function applyList(text, stderr, code) {
        root.loading = false;
        if (root.flightKey !== root.wantKey) {
            root.fetch();
            return;
        }
        if (code !== 0) {
            root.error = root.errText(stderr, "Couldn't reach Proton Calendar");
            return;
        }
        var parsed;
        try {
            parsed = JSON.parse(text);
        } catch (e) {
            root.error = "Proton Calendar sent an unreadable reply";
            return;
        }
        if (!Array.isArray(parsed)) {
            root.error = "Proton Calendar sent an unreadable reply";
            return;
        }
        var out = [];
        for (let i = 0; i < parsed.length; i++) {
            const n = root.normalise(parsed[i]);
            if (n)
                out.push(n);
        }
        root.error = "";
        root.events = out;
    }

    function loadCalendars() {
        if (calProc.running)
            return;
        root.loading = true;
        calProc.command = root.baseArgs().concat(["calendars"]);
        calProc.running = true;
    }

    /** Keep owned calendars (type 0), the account default first. */
    function applyCalendars(text, stderr, code) {
        root.loading = false;
        if (code !== 0) {
            root.error = root.errText(stderr, "Couldn't reach Proton Calendar");
            return;
        }
        var parsed;
        try {
            parsed = JSON.parse(text);
        } catch (e) {
            parsed = null;
        }
        if (!Array.isArray(parsed)) {
            root.error = "Proton Calendar sent an unreadable reply";
            return;
        }
        var own = parsed.filter(function (c) {
            return c && c.id && c.type === 0;
        }).map(function (c) {
            return {
                id: c.id,
                name: c.name || "Calendar",
                isDefault: !!c.is_default
            };
        });
        own.sort(function (a, b) {
            return (b.isDefault ? 1 : 0) - (a.isDefault ? 1 : 0);
        });
        if (own.length === 0) {
            root.error = "No calendars of your own in Proton";
            return;
        }
        root.calendars = own;
        root.calendarsLoaded = true;
        root.fetch();
        root.remFetch();
    }

    function nowMs() {
        return new Date().getTime();
    }

    /** iCal duration ("-PT15M", "-P1D", "-PT15H", "-P1W", "PT0S") → ms; NaN when unreadable. */
    function durMs(s) {
        var m = /^([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$/.exec(s || "");
        if (!m)
            return NaN;
        var v = ((Number(m[2] || 0) * 7 + Number(m[3] || 0)) * 86400 + Number(m[4] || 0) * 3600 + Number(m[5] || 0) * 60 + Number(m[6] || 0)) * 1000;
        return m[1] === "-" ? -v : v;
    }

    /** "YYYY-MM-DD" of a local Date. */
    function keyOf(d) {
        return d.getFullYear() + "-" + root.pad(d.getMonth() + 1) + "-" + root.pad(d.getDate());
    }

    /** "Today", "Tomorrow", or "Wed 9 Dec" for an event day, as seen at the moment the reminder fires. */
    function dayLabel(dateKey, atMs) {
        var at = new Date(atMs);
        if (dateKey === root.keyOf(at))
            return "Today";
        if (dateKey === root.shiftDay(root.keyOf(at), 1))
            return "Tomorrow";
        var p = dateKey.split("-");
        return Qt.formatDate(new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2]), 12), "ddd d MMM");
    }

    function remFetch() {
        if (!root.calendarsLoaded) {
            root.loadCalendars(); // fetches reminders once the list is in
            return;
        }
        if (remProc.running)
            return;
        remProc.command = root.baseArgs().concat(["events", "--days", "8"], root.calendars.map(function (c) {
            return root.calArg(c.id);
        }));
        remProc.running = true;
    }

    /** Flatten upcoming occurrences into reminder moments; a failed fetch keeps the last good list. */
    function applyReminders(text, code) {
        if (code !== 0)
            return;
        var parsed;
        try {
            parsed = JSON.parse(text);
        } catch (e) {
            return;
        }
        if (!Array.isArray(parsed))
            return;
        var out = [];
        for (let i = 0; i < parsed.length; i++) {
            const o = parsed[i];
            const ns = o.notifications || [];
            const s = o.start || "";
            if (ns.length === 0 || s.length < 10)
                continue;
            const date = s.slice(0, 10);
            const p = date.split("-");
            // All-day reminders count from local midnight of the day; timed ones from the start.
            const anchor = o.all_day ? new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2])).getTime() : new Date(s).getTime();
            if (isNaN(anchor))
                continue;
            const n = root.normalise(o);
            const when = o.all_day ? "All day" : (n && n.endTime && !n.endDate ? n.time + "–" + n.endTime : (n ? n.time : ""));
            for (let j = 0; j < ns.length; j++) {
                if (ns[j].type !== "notify")
                    continue;
                const d = root.durMs(ns[j].trigger);
                if (isNaN(d))
                    continue;
                const at = anchor + d;
                var body = root.dayLabel(date, at) + " · " + when;
                if (o.location)
                    body += " · " + o.location;
                out.push({
                    key: o.id + "|" + s + "|" + ns[j].trigger,
                    at: at,
                    title: o.summary || "(untitled)",
                    body: body
                });
            }
        }
        root.reminders = out;
    }

    /** Send every reminder whose moment passed since the last tick. */
    function tick() {
        var now = root.nowMs();
        var from = root.lastTick > 0 ? root.lastTick : now;
        root.lastTick = now;
        var f = Object.assign({}, root.fired);
        var changed = false;
        for (let i = 0; i < root.reminders.length; i++) {
            const r = root.reminders[i];
            if (r.at > from && r.at <= now && now - r.at < 15 * 60000 && !f[r.key]) {
                f[r.key] = r.at;
                changed = true;
                Quickshell.execDetached(["notify-send", "-a", "Proton Calendar", "-u", "critical", "-i", root.icon, "--", r.title, r.body]);
            }
        }
        // Forget fired keys a day old so the map stays small.
        for (const k in f) {
            if (f[k] < now - 86400000) {
                delete f[k];
                changed = true;
            }
        }
        if (changed)
            root.fired = f;
    }

    /**
     * Create an event in Proton. time/endTime "" makes it all-day; endDate "" is a
     * single day. recur is "" / "week" / "month" / "year". cal is the calendar ID ("" for
     * the default). done(ok) fires once Proton has
     * answered, so the form can clear on success and keep its input on failure.
     */
    function add(dateStr, endDate, time, endTime, text, recur, cal, done) {
        var target = cal && cal.length > 0 ? cal : root.defaultCal;
        if (root.saving || target.length === 0) {
            if (done)
                done(false);
            return;
        }
        var title = (text || "").trim();
        if (title.length === 0) {
            if (done)
                done(false);
            return;
        }
        var last = endDate && endDate.length > 0 ? endDate : dateStr;
        var args = ["create", "event"];
        if (!time || time.length === 0) {
            args.push("--all-day", "--start", dateStr);
            if (last !== dateStr)
                args.push("--end", last);
        } else {
            args.push("--start", dateStr + " " + time);
            if (endTime && endTime.length > 0)
                args.push("--end", last + " " + endTime);
        }
        if (recur === "year")
            args.push("--repeat", "yearly");
        else if (recur === "month")
            args.push("--repeat", "monthly");
        else if (recur === "week")
            args.push("--repeat", "weekly");
        // "--" ends the flags, so a title starting with "-" stays a title.
        args = root.baseArgs().concat(args, [root.calArg(target), "--", title]);
        root.saving = true;
        createProc.done = done || null;
        createProc.command = args;
        createProc.running = true;
    }

    /**
     * Delete from Proton. For an occurrence of a series, `whole` deletes the entire
     * series; otherwise only that occurrence goes. A one-off event is just deleted.
     */
    function remove(e, whole) {
        if (!e || !e.id || delProc.running)
            return;
        var series = !!whole && e.occ && e.occ.length > 0;
        var args = root.baseArgs().concat(["delete", "event"]);
        if (e.cal && e.cal.length > 0)
            args.push(root.calArg(e.cal));
        if (e.occ && e.occ.length > 0 && !series)
            args.push("--occurrence", e.occ);
        args.push("--", e.id);
        // Drop it from view now; the re-fetch after the CLI answers settles it either way.
        root.events = root.events.filter(function (x) {
            if (series)
                return x.id !== e.id;
            return !(x.id === e.id && x.occ === e.occ && x.date === e.date);
        });
        delProc.command = args;
        delProc.running = true;
    }

    Timer {
        interval: 5 * 60000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.remFetch()
    }

    Timer {
        interval: 20000
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: root.tick()
    }

    Process {
        id: remProc
        stdout: StdioCollector {
            id: remOut
        }
        onExited: code => root.applyReminders(remOut.text, code)
    }

    Timer {
        id: coalesce
        interval: 120
        onTriggered: root.fetch()
    }

    Process {
        id: calProc
        stdout: StdioCollector {
            id: calOut
        }
        stderr: StdioCollector {
            id: calErr
        }
        onExited: code => root.applyCalendars(calOut.text, calErr.text, code)
    }

    Process {
        id: listProc
        stdout: StdioCollector {
            id: listOut
        }
        stderr: StdioCollector {
            id: listErr
        }
        onExited: code => root.applyList(listOut.text, listErr.text, code)
    }

    Process {
        id: createProc
        property var done: null
        stdout: StdioCollector {
            id: createOut
        }
        stderr: StdioCollector {
            id: createErr
        }
        onExited: code => {
            root.saving = false;
            const ok = code === 0;
            root.error = ok ? "" : root.errText(createErr.text, "Couldn't save to Proton Calendar");
            const cb = createProc.done;
            createProc.done = null;
            if (cb)
                cb(ok);
            root.refresh();
            root.remFetch();
        }
    }

    Process {
        id: delProc
        stdout: StdioCollector {
            id: delOut
        }
        stderr: StdioCollector {
            id: delErr
        }
        onExited: code => {
            root.error = code === 0 ? "" : root.errText(delErr.text, "Couldn't delete from Proton Calendar");
            root.refresh();
            root.remFetch();
        }
    }
}
