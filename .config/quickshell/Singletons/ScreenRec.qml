pragma Singleton
import QtQuick
import Quickshell
import Quickshell.Io

/**
 * Screen-recorder backend, shared by the 録 RECORD surface, the pill's hover
 * cluster record indicator and the record OSD. gpu-screen-recorder is the
 * encoder (cross-vendor nvenc/vaapi/cpu); this singleton owns the capture
 * settings, builds the argv from them, starts and stops the recorder and keeps
 * a live `recording` flag polled from the real process so an externally started
 * or stopped recorder is reflected too.
 *
 * The capture target is chosen at leisure BEFORE any countdown, so the user
 * picks WHAT to record with no recording running yet. The surface calls one of
 * two resolvers, each emitting `targetReady(token)` on a valid pick or
 * `targetAborted()` on cancel: `prepareScreen(name)` resolves synchronously to a
 * monitor connector name (`-w DP-1`, falling back to `-w screen`);
 * `prepareWindow()` asks the Snip region selector (Snip.qml) for one combined
 * Window / Region pick — clicking a window resolves to `window:<address>`,
 * dragging draws a freeform `WxH+X+Y` region, a whole monitor resolves to its
 * connector name. A window is recorded as the window itself (it follows moves
 * and resizes, and stays clean when covered) through the screencast portal:
 * the address is written to `$XDG_RUNTIME_DIR/lumen-share-window` and gsr runs
 * with `-w portal`; xdph's custom picker (hypr/scripts/xdph-picker.sh) answers
 * with that window so no second picker shows. Only after
 * `targetReady` does the surface run its countdown and call `start(token)`, so
 * the order is pick → countdown → record. Audio uses gsr's device aliases (`default_output` for desktop,
 * `default_input` for the mic) so no device id is ever hardcoded. Desktop audio
 * is always captured; the surface's only audio choice is whether the mic is
 * mixed in. Stop sends SIGINT, which makes gsr finalise and save the file, then
 * notify-send announces the saved file; a recorder that exits non-zero before it
 * ever started reports its stderr and resets. The on-pill record OSD shows the
 * started/stopped state, so the start is not also pushed as a notification.
 *
 * The output directory is the Flags-persisted `recordDir`, falling back to
 * `$HOME/Videos/Recordings`; `pickDir()` runs a native folder picker (kdialog
 * or zenity) and writes the chosen path back to Flags so the displayed path,
 * Open action and recent list all follow it. A `recording` poll reconciles an
 * externally started or stopped recorder so the state is never stale.
 *
 * The recent list carries a cover thumbnail per clip: `refreshRecent()` first
 * runs the thumb script (ffmpeg extracts a single frame into a cache dir under
 * `$XDG_CACHE_HOME/lumen/rec-thumbs`, skipping clips already cached) and only
 * then re-reads the list, so each entry's `thumb` path is on disk by the time
 * the filmstrip binds to it. Entries are `{ path, name, mtime, sizeLabel,
 * thumb }`.
 */
Singleton {
    id: root

    readonly property string home: Quickshell.env("HOME")
    readonly property string defaultDir: home + "/Videos/Recordings"
    readonly property string thumbDir: (Quickshell.env("XDG_CACHE_HOME") || (home + "/.cache")) + "/lumen/rec-thumbs/"
    readonly property string thumbScript: home + "/.config/hypr/scripts/rec-thumbs.sh"
    readonly property string outDir: {
        var d = Flags.recordDir;
        return d && d.length > 0 ? d : defaultDir;
    }

    onOutDirChanged: refreshRecent()

    /** Read straight from Flags (the recorder page writes Flags), so what the page shows is what gets recorded. */
    readonly property int fps: Flags.recordFps
    readonly property string quality: Flags.recordQuality
    readonly property bool captureCursor: Flags.recordCursor
    readonly property bool micOn: Flags.recordMic

    property bool recording: false
    property bool recorderOpen: false
    property string currentFile: ""
    property var recent: []
    readonly property int recentCount: recent.length

    /**
     * Pre-roll countdown, owned here rather than in the surface so the quick-record
     * keybind flow gets it for free with no surface open. `beginCountdown(token)`
     * runs after any target resolves; at zero the recorder starts. `pendingTarget`
     * holds the resolved capture token across the tick-down. `counting` gates the
     * countdown UI in both the surface action bar and the standalone top toast.
     */
    property int countdown: 0
    readonly property bool counting: countdown > 0
    property string pendingTarget: ""

    /**
     * Standalone quick-capture state, read by both pills. `quickMon` is the focused
     * monitor's connector name the keybind targeted, so only that pill renders the
     * chooser and the countdown toast. `quickChoosing` shows the source chooser;
     * `quickScreenChoosing` the monitor sub-choice. The recorder surface stays out
     * of this entirely.
     */
    property bool quickChoosing: false
    property bool quickScreenChoosing: false
    property string quickMon: ""

    signal targetReady(string token)
    signal targetAborted

    /**
     * Run the pre-roll for a freshly resolved capture token. Zero countdown starts
     * gsr at once; otherwise the token is parked and the timer ticks it down to the
     * start. Fired from this singleton's own `targetReady`, so every caller — the
     * recorder surface or the quick-record keybind — counts down the same way.
     */
    function beginCountdown(token) {
        pendingTarget = token;
        var n = Flags.recordCountdown;
        if (n > 0) {
            countdown = n;
            cdTimer.restart();
        } else {
            countdown = 0;
            cdTimer.stop();
            start(token);
            pendingTarget = "";
        }
    }

    /**
     * Abort an in-flight pre-roll: stop the timer, clear the countdown and the
     * parked token. Used by a cancelled pick and the surface's tap-to-cancel.
     */
    function cancel() {
        cdTimer.stop();
        countdown = 0;
        pendingTarget = "";
    }

    Timer {
        id: cdTimer
        interval: 1000
        repeat: true
        running: false
        onTriggered: {
            root.countdown -= 1;
            if (root.countdown <= 0) {
                cdTimer.stop();
                root.start(root.pendingTarget);
                root.pendingTarget = "";
            }
        }
    }

    Connections {
        target: root
        function onTargetReady(token) {
            root.beginCountdown(token);
        }
        function onTargetAborted() {
            root.cancel();
        }
    }

    onRecordingChanged: if (recording) {
        cancel();
        quickChoosing = false;
        quickScreenChoosing = false;
    }

    /**
     * Connected monitors as `{ name, w, h, label }` for the Screen sub-chooser.
     * gsr's `-w <name>` records a monitor by its connector name, so the chooser
     * passes the chosen `name` straight into `prepareScreen()`. A single screen
     * needs no chooser; the surface uses the lone entry directly.
     */
    readonly property var monitors: {
        var out = [];
        var sc = Quickshell.screens;
        for (let i = 0; i < sc.length; i++) {
            const s = sc[i];
            out.push({
                name: s.name,
                w: s.width,
                h: s.height,
                label: s.name + " · " + s.width + "×" + s.height
            });
        }
        return out;
    }

    /**
     * gsr quality preset for the surface's quality value. The UI labels Ultra and
     * Lossless above gsr's named presets, so Ultra maps to gsr `very_high` and
     * Lossless to gsr `ultra` (its highest QP quality); gsr has no literal
     * lossless preset.
     */
    readonly property var qualityPreset: ({
            medium: "medium",
            high: "high",
            ultra: "very_high",
            lossless: "ultra"
        })

    function timestamp() {
        return Qt.formatDateTime(new Date(), "yyyy-MM-dd_HH-mm-ss");
    }

    function audioArg() {
        var sources = ["default_output"];
        if (micOn)
            sources.push("default_input");
        return sources.join("|");
    }

    /**
     * True while a recording is live or a region/window picker is still up, so
     * the surface and the resolvers never stack a second pick on a busy backend.
     */
    /** True while Snip's selector is up for a Window / Region pick. */
    property bool regionPicking: false
    readonly property bool picking: regionPicking
    readonly property bool busy: recording || recProc.running || picking

    /**
     * Resolve a whole-screen target synchronously to a monitor connector name
     * (or `screen` when none was passed) and announce it. No picker runs; the
     * surface chose the screen at leisure already, so the countdown follows.
     */
    function prepareScreen(name) {
        if (busy)
            return;
        targetReady(name && name.length > 0 ? name : "screen");
    }

    /**
     * Ask Snip's region selector for a pick at leisure with nothing recording
     * yet: clicking a window snaps to it, dragging draws a freeform region,
     * Enter or Screen takes a whole monitor. Snip answers through
     * `regionPicked()`; an empty token means the pick was cancelled.
     */
    signal regionPickRequested
    function prepareWindow() {
        if (busy)
            return;
        regionPicking = true;
        regionPickRequested();
    }
    function regionPicked(token) {
        if (!regionPicking)
            return;
        regionPicking = false;
        if (token && token.length > 0)
            targetReady(token);
        else
            targetAborted();
    }

    readonly property string shareRequest: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/lumen-share-window"

    function buildArgs(captureToken, file) {
        var target = captureToken.indexOf("window:") === 0 ? "portal" : captureToken;
        var args = ["gpu-screen-recorder", "-w", target, "-f", String(fps), "-q", qualityPreset[quality] || "high", "-cursor", captureCursor ? "yes" : "no", "-fallback-cpu-encoding", "yes"];
        var a = audioArg();
        if (a.length > 0)
            args = args.concat(["-a", a]);
        args = args.concat(["-o", file]);
        return args;
    }

    /**
     * Begin recording the already-resolved capture token (a monitor name,
     * `screen`, a WxH+X+Y geometry or `window:<address>`). Builds the output
     * path, ensures the directory exists (and for a window, leaves the portal
     * picker its share request), then launches gsr.
     */
    function start(captureToken) {
        if (recording || recProc.running)
            return;
        var file = outDir + "/recording_" + timestamp() + ".mp4";
        stopGuard.stop();
        forcedStop = false;
        var win = captureToken.indexOf("window:") === 0 ? captureToken.substring(7) : "";
        mkdirProc.command = ["sh", "-c", 'mkdir -p "$1" && if [ -n "$3" ]; then printf "%s\\n" "$3" > "$2"; else rm -f -- "$2"; fi', "_", outDir, shareRequest, win];
        mkdirProc.pendingToken = captureToken;
        mkdirProc.pendingFile = file;
        mkdirProc.running = true;
    }

    function stop() {
        if (!recording)
            return;
        stopProc.command = ["pkill", "-SIGINT", "-f", "(^|/)gpu-screen-recorder"];
        stopProc.running = true;
        stopGuard.restart();
    }

    property bool forcedStop: false

    /** gsr sometimes hangs after SIGINT with its file already finalized, and ignores SIGTERM too, so a stop still running after 5 s is killed. */
    Timer {
        id: stopGuard
        interval: 5000
        onTriggered: {
            root.forcedStop = true;
            killProc.running = true;
        }
    }

    Process {
        id: killProc
        command: ["pkill", "-KILL", "-f", "(^|/)gpu-screen-recorder"]
    }

    /**
     * Re-read the recent list, regenerating any missing cover thumbnails first.
     * The thumb script extracts a frame per clip with ffmpeg into the cache dir
     * (skipping clips whose thumb already exists and is newer) and only then does
     * the list land, so filmstrip delegates never bind to a not-yet-written jpg;
     * a thumb run already in flight is left to finish rather than stacked.
     */
    function refreshRecent() {
        if (thumbProc.running)
            return;
        thumbProc.running = true;
    }

    /**
     * Hide every current clip from the recent list without touching the files:
     * the newest clip's mtime is parked as a persisted watermark and the list is
     * emptied, so refreshes filter out anything at or before it while later
     * recordings still surface. The clips stay on disk in the save folder.
     */
    function clearRecent() {
        var newest = 0;
        for (let i = 0; i < recent.length; i++)
            newest = Math.max(newest, recent[i].mtime);
        Flags.recordClearedBefore = newest;
        recent = [];
    }

    function openFile(path) {
        openProc.command = ["xdg-open", path];
        openProc.running = true;
    }

    function openDir() {
        openProc.command = ["xdg-open", outDir];
        openProc.running = true;
    }

    /**
     * Run a native folder picker (kdialog, else zenity) seeded at the current
     * directory and write the chosen path to Flags so the surface, Open action
     * and recent list all follow it. A cancelled pick prints nothing and leaves
     * the directory unchanged.
     */
    function pickDir() {
        pickProc.command = ["sh", "-c", "d=\"$1\"; if command -v kdialog >/dev/null 2>&1; then kdialog --getexistingdirectory \"$d\"; else zenity --file-selection --directory --filename=\"$d/\"; fi", "_", outDir];
        pickProc.running = true;
    }

    Process {
        id: openProc
    }

    Process {
        id: pickProc
        stdout: StdioCollector {
            onStreamFinished: {
                var dir = this.text.trim();
                if (dir.length > 0)
                    Flags.recordDir = dir;
            }
        }
    }

    Process {
        id: mkdirProc
        property string pendingToken: ""
        property string pendingFile: ""
        onExited: {
            root.currentFile = pendingFile;
            recProc.command = root.buildArgs(pendingToken, pendingFile);
            recProc.running = true;
        }
    }

    /**
     * The live recorder. Its own lifecycle drives `recording` so start/stop UI is
     * immediate instead of waiting up to a poll cycle: onStarted marks running,
     * onExited marks stopped. The poll stays an external reconciler. A clean stop
     * (SIGINT) finalises and exits zero and the saved file is announced; a
     * non-zero exit before it ever reached the recording state means gsr failed to
     * start, so its stderr is surfaced and no save is announced.
     */
    Process {
        id: recProc
        stderr: StdioCollector {
            id: recErr
        }
        onStarted: {
            root.recording = true;
        }
        onExited: function (exitCode) {
            stopGuard.stop();
            root.recording = false;
            var forced = root.forcedStop;
            root.forcedStop = false;
            if (exitCode !== 0 && !forced) {
                const msg = recErr.text.trim();
                failProc.command = ["notify-send", "-a", "Lumen", "-u", "critical", "Recording failed", msg.length > 0 ? msg : "gpu-screen-recorder exited " + exitCode];
                failProc.running = true;
            } else {
                savedProc.running = true;
                Qt.callLater(root.refreshRecent);
            }
        }
    }

    Process {
        id: failProc
    }

    Process {
        id: stopProc
    }

    Process {
        id: savedProc
        command: ["notify-send", "-a", "Lumen", "Recording saved", root.currentFile.substring(root.currentFile.lastIndexOf("/") + 1)]
    }

    Process {
        id: thumbProc
        command: ["sh", root.thumbScript, root.outDir]
        onExited: listProc.running = true
    }

    Process {
        id: listProc
        command: ["sh", "-c", "d=\"$1\"; [ -d \"$d\" ] || exit 0; find \"$d\" -maxdepth 1 -type f -name 'recording_*.mp4' -printf '%T@\\t%s\\t%p\\n' | sort -rn | head -n 40", "_", root.outDir]
        stdout: StdioCollector {
            onStreamFinished: {
                var lines = this.text.split("\n");
                var out = [];
                for (let i = 0; i < lines.length; i++) {
                    const cols = lines[i].split("\t");
                    if (cols.length < 3)
                        continue;
                    const mtime = parseFloat(cols[0]);
                    if (mtime <= Flags.recordClearedBefore)
                        continue;
                    const path = cols[2];
                    const name = path.substring(path.lastIndexOf("/") + 1);
                    out.push({
                        path: path,
                        name: name,
                        mtime: mtime,
                        sizeLabel: root.humanSize(parseFloat(cols[1])),
                        thumb: root.thumbDir + name.replace(/\.mp4$/, "") + ".jpg"
                    });
                }
                root.recent = out;
            }
        }
    }

    function humanSize(bytes) {
        if (bytes >= 1073741824)
            return (bytes / 1073741824).toFixed(1) + " GB";
        if (bytes >= 1048576)
            return Math.round(bytes / 1048576) + " MB";
        if (bytes >= 1024)
            return Math.round(bytes / 1024) + " KB";
        return bytes + " B";
    }

    /**
     * Poll the real recorder process so the flag tracks gsr started or stopped
     * from anywhere, not just this surface. On a save the recent list re-reads so
     * the new file appears.
     */
    Process {
        id: pollProc
        command: ["pgrep", "-f", "(^|/)gpu-screen-recorder"]
        stdout: StdioCollector {
            onStreamFinished: {
                var running = this.text.trim().length > 0;
                if (running !== root.recording) {
                    root.recording = running;
                    if (!running)
                        Qt.callLater(root.refreshRecent);
                }
            }
        }
    }

    Timer {
        interval: 1000
        running: root.recording || root.recorderOpen
        repeat: true
        onTriggered: if (!pollProc.running)
            pollProc.running = true
    }

    Component.onCompleted: refreshRecent()
}
