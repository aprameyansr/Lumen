pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io

/**
 * 覚 Keep-awake controller. Holds the logind inhibitor for as long as
 * Flags.keepAwake is set, picking its scope from Flags.awakeLid: "awake" also
 * takes the lid switch so a closed lid keeps the machine running, "sleep"
 * blocks only idle so the lid suspends as usual. A timed session ends at
 * Flags.awakeUntil; a minute before a sleep or shutdown it posts a
 * notification, then drops the inhibitor and, a beat later, runs the action
 * (the inhibitor would otherwise block it). Start, end and preset all persist
 * through Flags, so a shell restart resumes the countdown. A deadline missed by
 * more than a couple of minutes (the machine slept through it) just ends the
 * session instead of firing a shutdown on wake.
 *
 * With the lid held awake, closing it darkens the screen and keyboard lights
 * and opening it brings them back at the levels they had (see onLid). Nothing
 * is machine-specific: the lid comes from logind's LidClosed signal, lights are
 * every sysfs backlight and every LED the kernel names *kbd_backlight, written
 * through logind so no root or udev rule is needed.
 */
Singleton {
    id: root

    /** Wall clock, ticking only while a timed session runs. */
    property real now: Date.now()
    property bool warned: false

    /**
     * Session span held in memory as the source of truth. Flags only keeps a
     * copy for restarts: its file is rewritten per property and reloaded on
     * change, so a reload landing between two writes could hand back a stale
     * end and turn a timed session untimed.
     */
    property real from: 0
    property real until: 0
    Component.onCompleted: {
        root.from = Flags.awakeFrom;
        root.until = Flags.awakeUntil;
        root.guard();
    }

    function persist() {
        Flags.awakeFrom = root.from;
        Flags.awakeUntil = root.until;
    }

    /** On with a finite length must always carry an end; off carries none. */
    function guard() {
        if (Flags.keepAwake && root.until <= 0 && Flags.awakeMins > 0)
            root.arm();
        else if (!Flags.keepAwake && root.until > 0) {
            root.from = 0;
            root.until = 0;
            root.persist();
        }
    }

    Connections {
        target: Flags
        function onKeepAwakeChanged() {
            Qt.callLater(root.guard);
        }
    }

    readonly property bool on: Flags.keepAwake
    readonly property bool timed: on && root.until > 0
    readonly property real remainingMs: timed ? Math.max(0, root.until - now) : 0
    readonly property real frac: (timed && root.until > root.from) ? Math.max(0, Math.min(1, remainingMs / (root.until - root.from))) : 0

    readonly property var endLabels: ({
            off: "turn off",
            sleep: "sleep",
            poweroff: "shut down"
        })

    /** "1h 30m", "45m", "∞" for a length in minutes. */
    function durLabel(mins) {
        if (mins <= 0)
            return "∞";
        var h = Math.floor(mins / 60);
        var m = mins % 60;
        return h > 0 ? (m > 0 ? h + "h " + m + "m" : h + "h") : m + "m";
    }

    /** Countdown text: "1:04:09" or "4:09". */
    function clock(ms) {
        var t = Math.ceil(ms / 1000);
        var h = Math.floor(t / 3600);
        var m = Math.floor((t % 3600) / 60);
        var sec = t % 60;
        var mm = (h > 0 && m < 10 ? "0" : "") + m;
        return (h > 0 ? h + ":" : "") + mm + ":" + (sec < 10 ? "0" : "") + sec;
    }

    /** Wall time "HH:MM" for an epoch ms, following the clock's 12/24h setting. */
    function wall(ms) {
        return Qt.formatTime(new Date(ms), Flags.time12h ? "h:mm AP" : "HH:mm");
    }

    function arm() {
        root.now = Date.now();
        root.warned = false;
        root.from = root.now;
        root.until = Flags.awakeMins > 0 ? root.now + Flags.awakeMins * 60000 : 0;
        root.persist();
    }

    function start() {
        root.arm();
        Flags.keepAwake = true;
    }

    function stop() {
        root.from = 0;
        root.until = 0;
        root.persist();
        Flags.keepAwake = false;
        root.warned = false;
    }

    function toggle() {
        if (root.on)
            root.stop();
        else
            root.start();
    }

    /** Pick a length; a running session re-arms from now so the chip means "this long from here". */
    function setMins(mins) {
        Flags.awakeMins = mins;
        if (root.on)
            root.arm();
    }

    /** Push a timed session's end out by `mins`, starting the clock from now if it was untimed. */
    function extend(mins) {
        if (!root.on)
            return;
        root.now = Date.now();
        if (root.until <= 0) {
            root.from = root.now;
            root.until = root.now + mins * 60000;
        } else {
            root.until = Math.max(root.until, root.now) + mins * 60000;
        }
        root.persist();
        root.warned = false;
    }

    function applyPreset(p) {
        Flags.awakeLid = p.lid;
        Flags.awakeEnd = p.end;
        Flags.awakeMins = p.mins;
        root.start();
    }

    function presetMatches(p) {
        return p.lid === Flags.awakeLid && p.mins === Flags.awakeMins && p.end === Flags.awakeEnd;
    }

    function savePreset(name) {
        var n = (name || "").trim();
        if (!n.length)
            return false;
        var list = (Flags.awakePresets || []).filter(function (p) {
            return p.name.toLowerCase() !== n.toLowerCase();
        });
        list.push({
            name: n,
            lid: Flags.awakeLid,
            mins: Flags.awakeMins,
            end: Flags.awakeEnd
        });
        Flags.awakePresets = list;
        return true;
    }

    function deletePreset(i) {
        var list = (Flags.awakePresets || []).slice();
        if (i < 0 || i >= list.length)
            return;
        list.splice(i, 1);
        Flags.awakePresets = list;
    }

    function notify(body) {
        Quickshell.execDetached(["notify-send", "-a", "Keep awake", "-i", "preferences-desktop-screensaver", "Keep awake", body]);
    }

    function tick() {
        root.now = Date.now();
        if (!root.timed)
            return;
        var left = root.until - root.now;
        var end = Flags.awakeEnd;
        if (left <= 0) {
            const missed = left < -120000;
            root.stop();
            if (missed || end === "off") {
                root.notify("Session ended. Idle and lid are back to normal.");
                return;
            }
            endCmd.command = ["systemctl", end === "sleep" ? "suspend" : "poweroff"];
            endDelay.restart();
            return;
        }
        if (!root.warned && left <= 60000 && end !== "off") {
            root.warned = true;
            root.notify((end === "sleep" ? "Sleeping" : "Shutting down") + " in a minute. Open keep awake to stop or extend.");
        }
    }

    Timer {
        interval: 1000
        repeat: true
        triggeredOnStart: true
        running: root.timed
        onTriggered: root.tick()
    }

    /** Lets the inhibitor process die before the action, which it would otherwise block. */
    Timer {
        id: endDelay
        interval: 1500
        onTriggered: endCmd.running = true
    }

    Process {
        id: endCmd
        command: []
    }

    /**
     * Closing a held-awake lid darkens the machine without stopping the
     * compositor: the panel's backlight goes to 0 and it shows an empty named
     * workspace, so nothing on it redraws (hidden windows get no frame
     * callbacks) yet screenshots still work, which a DPMS-off output would hang.
     * Keyboard lights go off too. Opening it puts every level and the workspace
     * back, and pulls any window opened meanwhile onto that workspace. An
     * animated wallpaper (awww gif or mpvpaper video) would keep that empty
     * workspace redrawing, so wallpaper.sh pauses it for as long as the lid is
     * shut. With an external screen on, only the keyboard lights change.
     */
    readonly property bool lidHeld: Flags.keepAwake && Flags.awakeLid !== "sleep"
    property bool lidClosed: false
    /** Set once a close was handled, so the open restores even if the session ended in between. */
    property bool lidDimmed: false
    /** Raised across a lid change so the OSD doesn't flash brightness or the workspace switch. */
    property bool lidQuiet: false
    /** Lights saved at close, as [class, name, level, ...] for sysfs backlight and leds devices. */
    property var lightsSaved: []
    /** Workspace to return to on open, as a focus selector; empty when the screen was left alone. */
    property string lidReturn: ""
    /** Wallpapers the close paused, as wallpaper.sh printed them, so the open only resumes those. */
    property var wallPaused: []
    readonly property string wallScript: Quickshell.env("HOME") + "/.config/hypr/scripts/wallpaper.sh"

    readonly property string lidWs: "lid"

    /** Built-in panels sit behind the lid; with any other screen on, leave the displays alone. */
    function externalOn() {
        return Hyprland.monitors.values.some(function (m) {
            return !/^(eDP|LVDS|DSI)/.test(m.name) && !(m.lastIpcObject && m.lastIpcObject.disabled);
        });
    }

    function onLid(closed) {
        if (closed === root.lidClosed)
            return;
        root.lidClosed = closed;
        if (closed) {
            if (!root.lidHeld || root.lidDimmed)
                return;
            root.lidDimmed = true;
            root.lidQuiet = true;
            quietEnd.stop();
            var screen = !root.externalOn();
            var ws = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.activeWorkspace : null;
            root.lidReturn = (screen && ws) ? (ws.id > 0 ? String(ws.id) : "name:" + ws.name) : "";
            lightsOff.command = ["sh", "-c", lightsOff.script, "sh", screen ? "1" : "0"];
            lightsOff.running = true;
            if (root.lidReturn) {
                Hyprland.dispatch('hl.dsp.focus({workspace="name:' + root.lidWs + '"})');
                wallPause.running = true;
            }
        } else if (root.lidDimmed) {
            root.lidDimmed = false;
            // As with the lights, a pause still running resumes from its own handler.
            if (!wallPause.running)
                root.resumeWall();
            if (root.lidReturn) {
                var back = root.lidReturn;
                root.lidReturn = "";
                Hyprland.toplevels.values.forEach(function (t) {
                    if (t.workspace && t.workspace.name === root.lidWs) {
                        var addr = t.address.indexOf("0x") === 0 ? t.address : "0x" + t.address;
                        Hyprland.dispatch('hl.dsp.window.move({ workspace = "' + back + '", follow = false, window = "address:' + addr + '" })');
                    }
                });
                var cur = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.activeWorkspace : null;
                if (!cur || cur.name === root.lidWs)
                    Hyprland.dispatch('hl.dsp.focus({workspace="' + back + '"})');
            }
            // A close and open faster than the save finishes restores from its handler instead.
            if (!lightsOff.running)
                root.restoreLights();
        }
    }

    function resumeWall() {
        var paused = root.wallPaused;
        root.wallPaused = [];
        if (paused.length)
            Quickshell.execDetached(["sh", "-c", "\"$0\" resume \"$@\" >/dev/null 2>&1", root.wallScript].concat(paused));
    }

    function restoreLights() {
        var saved = root.lightsSaved;
        root.lightsSaved = [];
        if (saved.length) {
            lightsOn.command = ["sh", "-c", "while [ $# -gt 2 ]; do busctl call org.freedesktop.login1 /org/freedesktop/login1/session/auto org.freedesktop.login1.Session SetBrightness ssu \"$1\" \"$2\" \"$3\" >/dev/null 2>&1; shift 3; done", "sh"].concat(saved);
            lightsOn.running = true;
        }
        quietEnd.restart();
    }

    /** Lets the restored levels and workspace land before the OSD reacts again. */
    Timer {
        id: quietEnd
        interval: 1500
        onTriggered: root.lidQuiet = false
    }

    /** Watches logind for the lid; it only needs to run while a close or open has work to do. */
    Process {
        running: root.lidHeld || root.lidDimmed
        command: ["gdbus", "monitor", "--system", "--dest", "org.freedesktop.login1", "--object-path", "/org/freedesktop/login1"]
        stdout: SplitParser {
            onRead: line => {
                var m = /'LidClosed': <(true|false)>/.exec(line);
                if (m)
                    root.onLid(m[1] === "true");
            }
        }
        onRunningChanged: if (!running && !root.lidDimmed)
            root.lidClosed = false
    }

    /**
     * Prints "class name level" for each lit keyboard light (and, when $1 is 1,
     * each screen backlight), then sets it to 0 through logind, which lets the
     * session user write it without root.
     */
    Process {
        id: lightsOff
        readonly property string script: "off() { for d in $2; do [ -r \"$d/brightness\" ] || continue; n=${d##*/}; v=$(cat \"$d/brightness\"); [ \"$v\" -gt 0 ] 2>/dev/null || continue; echo \"$1 $n $v\"; busctl call org.freedesktop.login1 /org/freedesktop/login1/session/auto org.freedesktop.login1.Session SetBrightness ssu \"$1\" \"$n\" 0 >/dev/null 2>&1; done; }; off leds '/sys/class/leds/*kbd_backlight*'; [ \"$1\" = 1 ] && off backlight '/sys/class/backlight/*'; true"
        command: []
        stdout: StdioCollector {
            onStreamFinished: {
                var out = [];
                this.text.trim().split("\n").forEach(function (l) {
                    var f = l.trim().split(" ");
                    if (f.length === 3)
                        out.push(f[0], f[1], f[2]);
                });
                root.lightsSaved = out;
                if (!root.lidDimmed)
                    root.restoreLights();
            }
        }
    }

    Process {
        id: lightsOn
        command: []
    }

    /** Pauses animated wallpapers and keeps the list wallpaper.sh prints of what it paused. */
    Process {
        id: wallPause
        command: ["sh", "-c", "[ -x \"$0\" ] && \"$0\" pause 2>/dev/null; true", root.wallScript]
        stdout: StdioCollector {
            onStreamFinished: {
                root.wallPaused = this.text.split("\n").map(function (l) {
                    return l.trim();
                }).filter(function (l) {
                    return l.length > 0;
                });
                if (!root.lidDimmed)
                    root.resumeWall();
            }
        }
    }

    /**
     * The Wayland IdleInhibitor in shell.qml only pauses the compositor's own
     * idle; hypridle runs its own timer and respects logind inhibitors, so hold
     * one for the session. One process per lid mode, so switching the lid mode
     * mid-session swaps the lock cleanly instead of editing a running command.
     */
    Process {
        running: Flags.keepAwake && Flags.awakeLid !== "sleep"
        command: ["systemd-inhibit", "--what=idle:sleep:handle-lid-switch", "--who=Lumen", "--why=keep awake", "--mode=block", "sleep", "infinity"]
    }

    Process {
        running: Flags.keepAwake && Flags.awakeLid === "sleep"
        command: ["systemd-inhibit", "--what=idle", "--who=Lumen", "--why=keep awake (lid sleeps)", "--mode=block", "sleep", "infinity"]
    }
}
