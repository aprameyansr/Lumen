pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Shapes
import QtQuick.Effects
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Widgets
import "Singletons"

/**
 * Region screenshot, after end4's region selector. Every monitor is frozen at
 * once with `grim -o` and the overlay shows that exact capture, so what is on
 * screen is precisely what gets cropped. Crop maths divide each capture's real
 * pixel size by its screen's logical size, so any fractional scale, mixed
 * scales across monitors and rotated outputs all land on exact physical pixels;
 * the selection itself snaps to that physical grid so the frame drawn is the
 * frame saved.
 *
 * Drag for a region, click a window to take it, click bare desktop (or Enter)
 * for the whole monitor. A clicked window is captured as the window itself
 * (`grim -T` on its foreign-toplevel id: covered or off-screen parts included,
 * real alpha kept), falling back to the frozen crop if that fails; for the
 * recorder it resolves to `window:<address>`, which ScreenRec records through
 * the screencast portal. Right-click or Shift on release, or the Annotate mode,
 * opens the crop in satty. Hold Space mid-drag to move the selection. Capture
 * copies to the clipboard and saves to $XDG_SCREENSHOTS_DIR (default ~/Pictures/Screenshots).
 *
 * `qs ipc call snip screenshot | annotate | screen | close`
 */
Scope {
    id: root

    property bool open: false
    property bool preparing: false
    property bool leaving: false
    property bool instant: false
    /** "copy" | "edit" for screenshots; "record" when the recorder asks for a region pick. */
    property string mode: "copy"
    readonly property bool recordPick: mode === "record"
    property bool spaceHeld: false
    property string stamp: ""
    property var ready: []
    property var hypr: ({
            clients: [],
            monitors: [],
            rounding: 0,
            border: 0
        })
    property string keyScreen: ""
    property string hoverScreen: ""
    property var wins: ({})

    readonly property string runDir: (Quickshell.env("XDG_RUNTIME_DIR") || "/tmp") + "/lumen-snip"
    readonly property string saveDir: Quickshell.env("XDG_SCREENSHOTS_DIR") || (Quickshell.env("HOME") + "/Pictures/Screenshots")
    readonly property string keyTarget: ready.indexOf(keyScreen) >= 0 ? keyScreen : (ready.length > 0 ? ready[0] : "")

    readonly property color accent: Theme.vermLit
    readonly property color onAccent: lum(accent) > 0.5 ? Theme.tileBg : Theme.bright
    readonly property color dim: Qt.alpha(Theme.tileBg, 0.55)

    function lum(c) {
        return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b;
    }

    /**
     * SVG path of a rounded rect. Hyprland draws window borders with plain
     * circular corners of radius rounding + border_size (rounding_power only
     * shapes the content), so outlines and the dim hole use circular arcs.
     */
    function roundRect(x, y, w, h, r) {
        if (w <= 0 || h <= 0)
            return "";
        r = Math.max(0, Math.min(r, w / 2, h / 2));
        if (r < 0.5)
            return "M" + x + " " + y + "H" + (x + w) + "V" + (y + h) + "H" + x + "Z";
        const n = 12;
        const corners = [[x + w - r, y + r, 1, -1, false], [x + w - r, y + h - r, 1, 1, true], [x + r, y + h - r, -1, 1, false], [x + r, y + r, -1, -1, true]];
        let d = "";
        for (const c of corners) {
            for (let i = 0; i <= n; i++) {
                const a = (Math.PI / 2) * (c[4] ? i / n : 1 - i / n);
                const px = c[0] + c[2] * r * Math.max(0, Math.cos(a));
                const py = c[1] + c[3] * r * Math.max(0, Math.sin(a));
                d += (d.length === 0 ? "M" : "L") + px.toFixed(3) + " " + py.toFixed(3);
            }
        }
        return d + "Z";
    }

    function shotPath(name) {
        return runDir + "/" + stamp + "-" + name + ".ppm";
    }

    function start(modeArg, now) {
        if (open) {
            cancel();
            return;
        }
        if (preparing)
            return;
        if (modeArg === "record" && ScreenRec.recording)
            return;
        mode = modeArg;
        instant = now;
        stamp = Date.now().toString();
        keyScreen = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.name : "";
        const names = now ? [keyScreen] : Quickshell.screens.map(s => s.name);
        preparing = true;
        prepGuard.restart();
        prep.command = ["bash", "-c", prepScript, "snip", runDir, stamp].concat(names);
        prep.running = true;
    }

    function cancel() {
        if (!open)
            return;
        if (recordPick)
            ScreenRec.regionPicked("");
        open = false;
        leaving = false;
        Quickshell.execDetached(["bash", "-c", 'rm -f -- "$1"/"$2"-*.ppm', "snip", runDir, stamp]);
    }

    /**
     * Logical rect on `win` → exact physical crop of that monitor's frozen capture.
     * With `toplevel` (a window's foreign-toplevel id) the script grabs that window
     * itself instead, and only falls back to the crop if the grab fails.
     */
    function capture(win, x, y, w, h, annotate, toplevel) {
        if (leaving)
            return;
        if (recordPick) {
            resolvePick(win, x, y, w, h, false);
            return;
        }
        const X = Math.max(0, Math.round(x * win.rx));
        const Y = Math.max(0, Math.round(y * win.ry));
        const W = Math.min(win.physW - X, Math.round((x + w) * win.rx) - X);
        const H = Math.min(win.physH - Y, Math.round((y + h) * win.ry) - Y);
        if (W < 1 || H < 1) {
            cancel();
            return;
        }
        leaving = true;
        Quickshell.execDetached(["bash", "-c", captureScript, "snip", shotPath(win.mon), String(X), String(Y), String(W), String(H), annotate ? "edit" : "copy", saveDir, runDir, stamp, toplevel || ""]);
        closeLater.restart();
    }

    /** A clicked window: the window itself, or for the recorder its `window:<address>` token. */
    function captureWindow(win, t, annotate) {
        if (leaving)
            return;
        if (recordPick && t.address) {
            leaving = true;
            Quickshell.execDetached(["bash", "-c", 'rm -f -- "$1"/"$2"-*.ppm', "snip", runDir, stamp]);
            closeLater.restart();
            ScreenRec.regionPicked("window:" + t.address);
            return;
        }
        capture(win, win.snapX(t.x), win.snapY(t.y), win.snapX(t.x + t.w) - win.snapX(t.x), win.snapY(t.y + t.h) - win.snapY(t.y), annotate, t.stableId);
    }

    /**
     * Record mode: hand the recorder the same token slurp used to give it, a
     * WxH+X+Y region in global logical coordinates, or the monitor's connector
     * name for a whole screen (gpu-screen-recorder's native `-w DP-1`).
     */
    function resolvePick(win, x, y, w, h, whole) {
        const W = Math.round(w), H = Math.round(h);
        if (!whole && (W < 2 || H < 2)) {
            cancel();
            return;
        }
        const token = whole ? win.mon : W + "x" + H + "+" + Math.round(win.monX + x) + "+" + Math.round(win.monY + y);
        leaving = true;
        Quickshell.execDetached(["bash", "-c", 'rm -f -- "$1"/"$2"-*.ppm', "snip", runDir, stamp]);
        closeLater.restart();
        ScreenRec.regionPicked(token);
    }

    function captureScreen(win, annotate) {
        if (recordPick) {
            resolvePick(win, 0, 0, win.sw, win.sh, true);
            return;
        }
        capture(win, 0, 0, win.sw, win.sh, annotate);
    }

    readonly property string prepScript: '
dir=$1; stamp=$2; shift 2
mkdir -p "$dir" && find "$dir" -name "*.ppm" -mmin +2 -delete
for o in "$@"; do grim -t ppm -o "$o" "$dir/$stamp-$o.ppm" & done
c=$(hyprctl -j clients 2>/dev/null); m=$(hyprctl -j monitors 2>/dev/null)
r=$(hyprctl -j getoption decoration:rounding 2>/dev/null | jq -r ".int // 0" 2>/dev/null)
b=$(hyprctl -j getoption general:border_size 2>/dev/null | jq -r ".int // 0" 2>/dev/null)
wait
ok=""
for o in "$@"; do [ -s "$dir/$stamp-$o.ppm" ] && ok="$ok\\"$o\\","; done
printf \'{"ok":[%s],"clients":%s,"monitors":%s,"rounding":%s,"border":%s}\' "${ok%,}" "${c:-[]}" "${m:-[]}" "${r:-0}" "${b:-0}"
'

    readonly property string captureScript: '
src=$1; x=$2; y=$3; w=$4; h=$5; mode=$6; save=$7; dir=$8; stamp=$9; toplevel=${10}
# Annotate hands satty an uncompressed PNM: no PNG encode before the window opens.
img="$dir/$stamp-shot.png"
[ "$mode" = edit ] && img="$dir/$stamp-shot.pnm"
# A window grabs itself; PNG throughout so its alpha survives. Failing that, crop the frozen frame.
if [ -n "$toplevel" ] && grim -T "$toplevel" "$dir/$stamp-win.png" 2>/dev/null && [ -s "$dir/$stamp-win.png" ]; then
  src="$dir/$stamp-win.png"; w=0; img="$dir/$stamp-shot.png"
fi
crop=(-crop "${w}x${h}+${x}+${y}" +repage)
[ "$w" = 0 ] && crop=()
magick "$src" "${crop[@]}" "$img"; ok=$?
rm -f -- "$dir/$stamp"-*.ppm "$dir/$stamp-win.png"
if [ "$ok" -ne 0 ]; then
  notify-send -a Screenshot -u critical "Screenshot failed" "Could not crop the capture."
  exit 1
fi
mkdir -p "$save"
if [ "$mode" = edit ]; then
  satty -f "$img" -o "$save/Screenshot_%Y-%m-%d_%H-%M-%S.png" --copy-command wl-copy --save-after-copy --early-exit --actions-on-enter save-to-clipboard
  rm -f -- "$img"
  exit
fi
name="Screenshot_$(date +%Y-%m-%d_%H-%M-%S).png"
[ -e "$save/$name" ] && name="Screenshot_$(date +%Y-%m-%d_%H-%M-%S)-$RANDOM.png"
out="$save/$name"
mv -- "$img" "$out"
wl-copy --type image/png < "$out"
dims=$(magick identify -format "%w × %h" "$out" 2>/dev/null)
act=$(notify-send -a Screenshot -i "$out" -h "string:image-path:$out" --action=edit=Annotate --action=open=Open "Screenshot copied" "$dims · saved as $name")
case "$act" in
  edit) satty -f "$out" -o "$save/Screenshot_%Y-%m-%d_%H-%M-%S.png" --copy-command wl-copy --save-after-copy --early-exit --actions-on-enter save-to-clipboard ;;
  open) xdg-open "$out" ;;
esac
'

    Process {
        id: prep
        stdout: StdioCollector {
            id: prepOut
        }
        onExited: {
            root.preparing = false;
            prepGuard.stop();
            let data = null;
            try {
                data = JSON.parse(prepOut.text);
            } catch (e) {
                data = null;
            }
            if (!data || !data.ok || data.ok.length === 0) {
                Quickshell.execDetached(["notify-send", "-a", "Screenshot", "-u", "critical", "Screenshot failed", "grim could not capture the screen."]);
                if (root.recordPick)
                    ScreenRec.regionPicked("");
                return;
            }
            root.hypr = {
                clients: data.clients || [],
                monitors: data.monitors || [],
                rounding: Number(data.rounding) || 0,
                border: Number(data.border) || 0
            };
            root.ready = data.ok;
            if (root.instant) {
                root.instant = false;
                Quickshell.execDetached(["bash", "-c", root.captureScript, "snip", root.shotPath(data.ok[0]), "0", "0", "0", "0", "copy", root.saveDir, root.runDir, root.stamp]);
                return;
            }
            root.leaving = false;
            root.spaceHeld = false;
            root.open = true;
        }
    }

    /** A wedged grim must never leave the shortcut dead for the session. */
    Timer {
        id: prepGuard
        interval: 6000
        onTriggered: {
            if (root.preparing && root.recordPick)
                ScreenRec.regionPicked("");
            root.preparing = false;
        }
    }

    /** Chrome fades out first, then the frozen frames drop. */
    Timer {
        id: closeLater
        interval: Motion.fast + 20
        onTriggered: {
            root.open = false;
            root.leaving = false;
        }
    }

    /**
     * Hyprland's layer popin would visibly scale the frozen frame in; this
     * runtime-only rule keeps the overlay still. Re-applied after config
     * reloads, which drop runtime rules.
     */
    function applyLayerRule() {
        Quickshell.execDetached(["hyprctl", "eval", 'hl.layer_rule({ name = "pill-snip-no-anim", match = { namespace = "^pill-snip$" }, no_anim = true })']);
    }
    Component.onCompleted: applyLayerRule()
    Connections {
        target: Hyprland
        function onRawEvent(event) {
            if (event.name === "configreloaded")
                root.applyLayerRule();
        }
    }

    /** The recorder's Window / Region pick runs through this selector instead of slurp. */
    Connections {
        target: ScreenRec
        function onRegionPickRequested() {
            if (root.open || root.preparing) {
                ScreenRec.regionPicked("");
                return;
            }
            root.start("record", false);
        }
    }

    IpcHandler {
        target: "snip"
        function screenshot(): void {
            root.start("copy", false);
        }
        function annotate(): void {
            root.start("edit", false);
        }
        /** Whole focused monitor, no overlay. */
        function screen(): void {
            root.start("copy", true);
        }
        function close(): void {
            root.cancel();
        }
    }

    Variants {
        model: Quickshell.screens

        delegate: Loader {
            id: slot
            required property ShellScreen modelData
            active: root.open && root.ready.indexOf(modelData.name) >= 0

            sourceComponent: PanelWindow {
                id: win

                screen: slot.modelData
                readonly property string mon: slot.modelData.name
                readonly property real sw: slot.modelData.width
                readonly property var hmon: root.hypr.monitors.find(mm => mm.name === mon) || null
                readonly property real monX: hmon ? hmon.x : slot.modelData.x
                readonly property real monY: hmon ? hmon.y : slot.modelData.y
                readonly property real sh: slot.modelData.height
                readonly property real s: (sh / 1080) * Flags.uiScale
                readonly property int physW: img.sourceSize.width
                readonly property int physH: img.sourceSize.height
                readonly property real rx: physW > 0 ? physW / sw : 1
                readonly property real ry: physH > 0 ? physH / sh : 1
                readonly property real hairW: 1 / rx

                function snapX(v) {
                    return Math.round(Math.max(0, Math.min(sw, v)) * rx) / rx;
                }
                function snapY(v) {
                    return Math.round(Math.max(0, Math.min(sh, v)) * ry) / ry;
                }

                color: "transparent"
                visible: img.status === Image.Ready
                exclusionMode: ExclusionMode.Ignore
                WlrLayershell.layer: WlrLayer.Overlay
                WlrLayershell.namespace: "pill-snip"
                WlrLayershell.keyboardFocus: root.keyTarget === mon ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
                anchors {
                    top: true
                    left: true
                    right: true
                    bottom: true
                }

                Component.onCompleted: {
                    const m = Object.assign({}, root.wins);
                    m[mon] = win;
                    root.wins = m;
                }
                Component.onDestruction: {
                    const m = Object.assign({}, root.wins);
                    delete m[mon];
                    root.wins = m;
                }

                /** Windows visible on this monitor, topmost first, in local logical coords and clipped to it. */
                readonly property var targets: {
                    const m = root.hypr.monitors.find(mm => mm.name === mon);
                    if (!m)
                        return [];
                    const act = m.activeWorkspace ? m.activeWorkspace.id : null;
                    const sp = m.specialWorkspace && m.specialWorkspace.name ? m.specialWorkspace.id : null;
                    const list = root.hypr.clients.filter(c => c.mapped && !c.hidden && c.monitor === m.id && (c.pinned || c.workspace.id === act || (sp !== null && c.workspace.id === sp)));
                    list.sort((a, b) => {
                        const sa = sp !== null && a.workspace.id === sp, sb = sp !== null && b.workspace.id === sp;
                        if (sa !== sb)
                            return sa ? -1 : 1;
                        if (a.fullscreen !== b.fullscreen)
                            return b.fullscreen - a.fullscreen;
                        if (a.floating !== b.floating)
                            return a.floating ? -1 : 1;
                        return a.focusHistoryID - b.focusHistoryID;
                    });
                    const out = [];
                    for (const c of list) {
                        const x0 = Math.max(0, c.at[0] - m.x), y0 = Math.max(0, c.at[1] - m.y);
                        const x1 = Math.min(sw, c.at[0] - m.x + c.size[0]), y1 = Math.min(sh, c.at[1] - m.y + c.size[1]);
                        if (x1 - x0 < 2 || y1 - y0 < 2)
                            continue;
                        const entry = DesktopEntries.heuristicLookup(c.class);
                        out.push({
                            address: c.address,
                            stableId: c.stableId || "",
                            x: x0,
                            y: y0,
                            w: x1 - x0,
                            h: y1 - y0,
                            label: entry && entry.name ? entry.name : (c.class || c.title || "Window"),
                            icon: entry && entry.icon ? entry.icon : c.class,
                            // Maximized (1) keeps border and rounding; only true fullscreen (bit 2) drops them.
                            radius: (c.fullscreen & 2) ? 0 : root.hypr.rounding,
                            bs: (c.fullscreen & 2) ? 0 : root.hypr.border
                        });
                    }
                    return out;
                }

                // Pointer and selection state, logical coords.
                property bool pressing: false
                property int button: Qt.LeftButton
                property real ax: 0
                property real ay: 0
                property real bx: 0
                property real by: 0
                readonly property bool dragged: pressing && (Math.abs(bx - ax) > 3 || Math.abs(by - ay) > 3)
                readonly property real mx: area.mouseX
                readonly property real my: area.mouseY
                readonly property bool hovering: area.containsMouse && !toolbarHover.hovered

                readonly property int hit: {
                    if (!hovering || pressing)
                        return -1;
                    for (let i = 0; i < targets.length; i++) {
                        const t = targets[i];
                        if (mx >= t.x && mx < t.x + t.w && my >= t.y && my < t.y + t.h)
                            return i;
                    }
                    return -1;
                }

                readonly property rect sel: Qt.rect(snapX(Math.min(ax, bx)), snapY(Math.min(ay, by)), snapX(Math.max(ax, bx)) - snapX(Math.min(ax, bx)), snapY(Math.max(ay, by)) - snapY(Math.min(ay, by)))
                /** The undimmed hole: live selection, or the hovered window. */
                readonly property var focusRect: {
                    if (dragged)
                        return sel;
                    if (hit >= 0) {
                        const t = targets[hit];
                        return Qt.rect(snapX(t.x - t.bs), snapY(t.y - t.bs), snapX(t.x + t.w + t.bs) - snapX(t.x - t.bs), snapY(t.y + t.h + t.bs) - snapY(t.y - t.bs));
                    }
                    return null;
                }
                property real fx: sw / 2
                property real fy: sh / 2
                property real fw: 0
                property real fh: 0
                property real fr: 0
                onFocusRectChanged: {
                    fr = (!dragged && hit >= 0) ? targets[hit].radius + targets[hit].bs : 0;
                    if (focusRect) {
                        fx = focusRect.x;
                        fy = focusRect.y;
                        fw = focusRect.width;
                        fh = focusRect.height;
                    } else {
                        fx = fx + fw / 2;
                        fy = fy + fh / 2;
                        fw = 0;
                        fh = 0;
                    }
                }
                readonly property bool snapAnim: !pressing && !root.leaving
                Behavior on fx {
                    enabled: win.snapAnim
                    NumberAnimation {
                        duration: Motion.standard
                        easing.type: Motion.easeMorph
                        easing.bezierCurve: Motion.morphCurve
                    }
                }
                Behavior on fy {
                    enabled: win.snapAnim
                    NumberAnimation {
                        duration: Motion.standard
                        easing.type: Motion.easeMorph
                        easing.bezierCurve: Motion.morphCurve
                    }
                }
                Behavior on fw {
                    enabled: win.snapAnim
                    NumberAnimation {
                        duration: Motion.standard
                        easing.type: Motion.easeMorph
                        easing.bezierCurve: Motion.morphCurve
                    }
                }
                Behavior on fr {
                    enabled: win.snapAnim
                    NumberAnimation {
                        duration: Motion.standard
                        easing.type: Motion.easeMorph
                        easing.bezierCurve: Motion.morphCurve
                    }
                }
                Behavior on fh {
                    enabled: win.snapAnim
                    NumberAnimation {
                        duration: Motion.standard
                        easing.type: Motion.easeMorph
                        easing.bezierCurve: Motion.morphCurve
                    }
                }

                // Last pointer position, for Space-drag moves.
                property real lx: 0
                property real ly: 0

                /** Space held mid-drag: slide the whole selection, kept on screen. */
                function moveBy(dx, dy) {
                    const r = Qt.rect(Math.min(ax, bx), Math.min(ay, by), Math.abs(bx - ax), Math.abs(by - ay));
                    dx = Math.max(-r.x, Math.min(sw - r.x - r.width, dx));
                    dy = Math.max(-r.y, Math.min(sh - r.y - r.height, dy));
                    if (dx === 0 && dy === 0)
                        return;
                    ax += dx;
                    bx += dx;
                    ay += dy;
                    by += dy;
                }

                function release(mouse) {
                    if (!pressing)
                        return;
                    pressing = false;
                    const annotate = root.mode === "edit" || button === Qt.RightButton || (mouse && (mouse.modifiers & Qt.ShiftModifier));
                    if ((Math.abs(bx - ax) > 3 || Math.abs(by - ay) > 3)) {
                        root.capture(win, sel.x, sel.y, sel.width, sel.height, annotate);
                        return;
                    }
                    // A click: the window under it, or the whole monitor on bare desktop.
                    let t = null;
                    for (const c of targets)
                        if (ax >= c.x && ax < c.x + c.w && ay >= c.y && ay < c.y + c.h) {
                            t = c;
                            break;
                        }
                    if (t)
                        root.captureWindow(win, t, annotate);
                    else
                        root.captureScreen(win, annotate);
                }

                Item {
                    id: stage
                    anchors.fill: parent
                    focus: true
                    Component.onCompleted: if (root.keyTarget === win.mon)
                        forceActiveFocus()

                    Keys.onReleased: event => {
                        if (event.key === Qt.Key_Space && !event.isAutoRepeat) {
                            root.spaceHeld = false;
                            event.accepted = true;
                        }
                    }
                    Keys.onPressed: event => {
                        const k = event.key;
                        if (k === Qt.Key_Space) {
                            root.spaceHeld = true;
                            event.accepted = true;
                            return;
                        }
                        if (k === Qt.Key_Escape) {
                            if (win.pressing)
                                win.pressing = false;
                            else
                                root.cancel();
                        } else if (k === Qt.Key_Return || k === Qt.Key_Enter || k === Qt.Key_F) {
                            const target = root.wins[root.hoverScreen] || win;
                            root.captureScreen(target, root.mode === "edit" || (event.modifiers & Qt.ShiftModifier));
                        } else if (k === Qt.Key_A && !root.recordPick) {
                            root.mode = root.mode === "edit" ? "copy" : "edit";
                        } else
                            return;
                        event.accepted = true;
                    }

                    // The frozen frame, at native resolution: 1:1 with the panel's device pixels.
                    Image {
                        id: img
                        anchors.fill: parent
                        source: "file://" + root.shotPath(win.mon)
                        asynchronous: false
                        cache: true
                        smooth: true
                        mipmap: false
                        fillMode: Image.Stretch
                    }

                    // Chrome fades in over the frozen frame and out before it drops.
                    Item {
                        id: chrome
                        anchors.fill: parent
                        opacity: root.leaving ? 0 : 1
                        Behavior on opacity {
                            NumberAnimation {
                                duration: Motion.fast
                                easing.type: Easing.OutCubic
                            }
                        }
                        property real enter: 0
                        Component.onCompleted: enter = 1
                        Behavior on enter {
                            NumberAnimation {
                                duration: Motion.standard
                                easing.type: Motion.easeMorph
                                easing.bezierCurve: Motion.morphCurve
                            }
                        }

                        // Dim with a hole cut to the focus shape (even-odd fill).
                        Shape {
                            anchors.fill: parent
                            opacity: chrome.enter
                            preferredRendererType: Shape.CurveRenderer
                            ShapePath {
                                fillColor: root.dim
                                fillRule: ShapePath.OddEvenFill
                                strokeColor: "transparent"
                                strokeWidth: 0
                                PathSvg {
                                    path: "M0 0H" + win.sw + "V" + win.sh + "H0Z" + root.roundRect(win.fx, win.fy, win.fw, win.fh, win.fr)
                                }
                            }
                        }

                        // Hovered window: accent laid exactly over Hyprland's own border.
                        Repeater {
                            model: win.targets
                            delegate: Item {
                                id: tgt
                                required property var modelData
                                required property int index
                                readonly property bool on: win.hit === index
                                // Stroke centred on the border band; borderless windows get a hairline just inside.
                                readonly property real sw: modelData.bs > 0 ? modelData.bs : 2 * win.hairW
                                readonly property real off: modelData.bs > 0 ? modelData.bs / 2 : -win.hairW
                                x: win.snapX(modelData.x)
                                y: win.snapY(modelData.y)
                                width: win.snapX(modelData.x + modelData.w) - x
                                height: win.snapY(modelData.y + modelData.h) - y
                                visible: on
                                opacity: win.pressing ? 0 : chrome.enter
                                Behavior on opacity {
                                    NumberAnimation {
                                        duration: Motion.fast
                                    }
                                }

                                Shape {
                                    anchors.fill: parent
                                    preferredRendererType: Shape.CurveRenderer
                                    ShapePath {
                                        fillColor: Qt.alpha(root.accent, 0.07)
                                        strokeColor: Qt.alpha(root.accent, 0.9)
                                        strokeWidth: tgt.sw
                                        joinStyle: ShapePath.RoundJoin
                                        PathSvg {
                                            path: root.roundRect(-tgt.off, -tgt.off, tgt.width + 2 * tgt.off, tgt.height + 2 * tgt.off, tgt.modelData.radius > 0 ? tgt.modelData.radius + tgt.off : 0)
                                        }
                                    }
                                }

                                Rectangle {
                                    visible: tgt.on
                                    x: 10 * win.s
                                    y: 10 * win.s
                                    height: 24 * win.s
                                    width: tgtRow.implicitWidth + 18 * win.s
                                    radius: height / 2
                                    border.width: 1
                                    border.color: Theme.border
                                    gradient: Gradient {
                                        GradientStop {
                                            position: 0
                                            color: Theme.cardTop
                                        }
                                        GradientStop {
                                            position: 1
                                            color: Theme.cardBot
                                        }
                                    }
                                    Row {
                                        id: tgtRow
                                        anchors.centerIn: parent
                                        spacing: 6 * win.s
                                        IconImage {
                                            anchors.verticalCenter: parent.verticalCenter
                                            implicitSize: 14 * win.s
                                            source: Quickshell.iconPath(tgt.modelData.icon, true)
                                            visible: source != ""
                                        }
                                        Text {
                                            anchors.verticalCenter: parent.verticalCenter
                                            text: tgt.modelData.label
                                            color: Theme.cream
                                            font.family: Theme.font
                                            font.pixelSize: 10.5 * win.s
                                            font.weight: Font.Medium
                                        }
                                    }
                                }
                            }
                        }

                        // Selection frame: a hairline just outside the region plus Lumen corner arms.
                        Item {
                            id: frame
                            visible: win.fw > 0 && win.fh > 0 && win.dragged
                            x: win.fx
                            y: win.fy
                            width: win.fw
                            height: win.fh

                            Rectangle {
                                anchors.fill: parent
                                anchors.margins: -win.hairW
                                color: "transparent"
                                border.width: win.hairW
                                border.color: root.accent
                            }

                            Repeater {
                                model: [[0, 0], [1, 0], [0, 1], [1, 1]]
                                delegate: Item {
                                    id: arm
                                    required property var modelData
                                    readonly property real len: Math.min(16 * win.s, frame.width / 2, frame.height / 2)
                                    readonly property real th: 3 / win.rx
                                    x: modelData[0] ? frame.width + th - len : -th
                                    y: modelData[1] ? frame.height + th - len : -th
                                    width: len
                                    height: len
                                    Rectangle {
                                        color: root.accent
                                        width: parent.width
                                        height: arm.th
                                        y: arm.modelData[1] ? parent.height - height : 0
                                    }
                                    Rectangle {
                                        color: root.accent
                                        width: arm.th
                                        height: parent.height
                                        x: arm.modelData[0] ? parent.width - width : 0
                                    }
                                }
                            }

                            // Physical size readout under the frame, flipped inside near the bottom edge.
                            Rectangle {
                                readonly property bool below: frame.y + frame.height + height + 12 * win.s < win.sh
                                anchors.right: parent.right
                                y: below ? parent.height + 8 * win.s : parent.height - height - 8 * win.s
                                height: 22 * win.s
                                width: sizeText.implicitWidth + 16 * win.s
                                radius: height / 2
                                color: Qt.alpha(Theme.cardBot, 0.92)
                                border.width: 1
                                border.color: Theme.border
                                Text {
                                    id: sizeText
                                    anchors.centerIn: parent
                                    text: Math.round(frame.width * win.rx) + " × " + Math.round(frame.height * win.ry)
                                    color: Theme.cream
                                    font.family: Theme.font
                                    font.pixelSize: 10 * win.s
                                    font.weight: Font.DemiBold
                                    font.features: {
                                        "tnum": 1
                                    }
                                }
                            }
                        }

                    }

                    MouseArea {
                        id: area
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.CrossCursor
                        acceptedButtons: Qt.LeftButton | Qt.RightButton
                        enabled: !root.leaving
                        onPressed: mouse => {
                            root.hoverScreen = win.mon;
                            win.button = mouse.button;
                            win.ax = mouse.x;
                            win.ay = mouse.y;
                            win.lx = mouse.x;
                            win.ly = mouse.y;
                            win.bx = mouse.x;
                            win.by = mouse.y;
                            win.pressing = true;
                        }
                        onPositionChanged: mouse => {
                            root.hoverScreen = win.mon;
                            const lx = win.lx, ly = win.ly;
                            win.lx = mouse.x;
                            win.ly = mouse.y;
                            if (!win.pressing)
                                return;
                            if (root.spaceHeld) {
                                win.moveBy(mouse.x - lx, mouse.y - ly);
                                return;
                            }
                            win.bx = mouse.x;
                            win.by = mouse.y;
                        }
                        onReleased: mouse => win.release(mouse)
                        onEntered: root.hoverScreen = win.mon
                    }

                    // Toolbar, styled as the pill body.
                    Rectangle {
                        id: bar
                        HoverHandler {
                            id: toolbarHover
                        }
                        anchors.horizontalCenter: parent.horizontalCenter
                        y: parent.height - (height + 22 * win.s) * chrome.enter + (win.pressing ? height + 40 * win.s : 0)
                        Behavior on y {
                            enabled: chrome.enter === 1
                            NumberAnimation {
                                duration: Motion.standard
                                easing.type: Motion.easeMorph
                                easing.bezierCurve: Motion.morphCurve
                            }
                        }
                        opacity: root.leaving ? 0 : Math.min(1, chrome.enter * 1.4)
                        height: 44 * win.s
                        width: barRow.implicitWidth + 12 * win.s
                        radius: height / 2
                        border.width: 1
                        border.color: Theme.border
                        gradient: Gradient {
                            GradientStop {
                                position: 0
                                color: Qt.alpha(Theme.cardTop, Math.max(0.94, Flags.pillOpacity))
                            }
                            GradientStop {
                                position: 1
                                color: Qt.alpha(Theme.cardBot, Math.max(0.94, Flags.pillOpacity))
                            }
                        }
                        layer.enabled: Flags.pillShadow
                        layer.effect: MultiEffect {
                            shadowEnabled: true
                            shadowColor: Qt.rgba(0, 0, 0, Theme.shadowOpacity)
                            shadowBlur: 0.7
                            shadowVerticalOffset: 3 * win.s
                        }
                        Rectangle {
                            anchors.top: parent.top
                            anchors.topMargin: 1
                            anchors.horizontalCenter: parent.horizontalCenter
                            width: parent.width - parent.radius * 1.2
                            height: 1
                            visible: Flags.pillSheen
                            color: Theme.sheen
                        }

                        Row {
                            id: barRow
                            anchors.centerIn: parent
                            spacing: 6 * win.s

                            // Recorder pick: a fixed label stands in for the Capture / Annotate switch.
                            SnipButton {
                                visible: root.recordPick
                                s: win.s
                                glyph: "record"
                                label: "Record"
                                selected: true
                                activeFocusOnTab: false
                                enabled: false
                            }
                            SnipSeg {
                                visible: !root.recordPick
                                s: win.s
                                current: root.mode
                                options: [
                                    {
                                        key: "copy",
                                        glyph: "camera",
                                        label: "Capture",
                                        hint: "A"
                                    },
                                    {
                                        key: "edit",
                                        glyph: "pen",
                                        label: "Annotate",
                                        hint: "A"
                                    }
                                ]
                                onPicked: key => root.mode = key
                            }
                            Rectangle {
                                anchors.verticalCenter: parent.verticalCenter
                                width: 1
                                height: 18 * win.s
                                color: Theme.hair
                            }
                            SnipButton {
                                s: win.s
                                glyph: "monitor"
                                label: "Screen"
                                onClicked: root.captureScreen(win, root.mode === "edit")
                            }
                            SnipButton {
                                s: win.s
                                glyph: "close"
                                onClicked: root.cancel()
                            }
                        }
                    }

                    // Key hints above the toolbar, shown briefly on open.
                    Row {
                        anchors.horizontalCenter: bar.horizontalCenter
                        y: bar.y - height - 10 * win.s
                        spacing: 12 * win.s
                        opacity: hintTimer.running && !win.pressing && !root.leaving ? 0.95 : 0
                        Behavior on opacity {
                            NumberAnimation {
                                duration: Motion.standard
                            }
                        }
                        Timer {
                            id: hintTimer
                            interval: 4000
                            running: true
                        }
                        Repeater {
                            model: root.recordPick ? [["Esc", "cancel"], ["Enter", "full screen"], ["Space", "move"], ["Tab", "toolbar"]] : [["Esc", "cancel"], ["Enter", "full screen"], ["Space", "move"], ["Shift", "annotate"], ["Tab", "toolbar"]]
                            delegate: Row {
                                id: hintItem
                                required property var modelData
                                spacing: 5 * win.s
                                Rectangle {
                                    anchors.verticalCenter: parent.verticalCenter
                                    height: 18 * win.s
                                    width: Math.max(height, keyText.implicitWidth + 10 * win.s)
                                    radius: 5 * win.s
                                    color: Qt.alpha(Theme.cardBot, 0.92)
                                    border.width: 1
                                    border.color: Theme.border
                                    Text {
                                        id: keyText
                                        anchors.centerIn: parent
                                        text: hintItem.modelData[0]
                                        color: Theme.cream
                                        font.family: Theme.font
                                        font.pixelSize: 9 * win.s
                                        font.weight: Font.DemiBold
                                    }
                                }
                                Text {
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: hintItem.modelData[1]
                                    color: Theme.cream
                                    style: Text.Outline
                                    styleColor: Qt.alpha(Theme.tileBg, 0.6)
                                    font.family: Theme.font
                                    font.pixelSize: 9.5 * win.s
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /** Segmented choice with a sliding accent plate; every option is a tab stop. */
    component SnipSeg: Item {
        id: seg
        property real s: 1
        property var options: []
        property string current: ""
        signal picked(string key)
        readonly property int idx: Math.max(0, options.findIndex(o => o.key === current))

        implicitWidth: segRow.implicitWidth
        implicitHeight: 34 * s
        anchors.verticalCenter: parent ? parent.verticalCenter : undefined

        Rectangle {
            readonly property Item at: segRepeater.count > seg.idx ? segRepeater.itemAt(seg.idx) : null
            x: at ? at.x : 0
            width: at ? at.width : 0
            height: parent.height
            radius: height / 2
            color: Qt.alpha(Theme.vermLit, 0.2)
            border.width: 1
            border.color: Qt.alpha(Theme.vermLit, 0.45)
            Behavior on x {
                NumberAnimation {
                    duration: Motion.standard
                    easing.type: Motion.easeMorph
                    easing.bezierCurve: Motion.morphCurve
                }
            }
            Behavior on width {
                NumberAnimation {
                    duration: Motion.standard
                    easing.type: Motion.easeMorph
                    easing.bezierCurve: Motion.morphCurve
                }
            }
        }

        Row {
            id: segRow
            Repeater {
                id: segRepeater
                model: seg.options
                delegate: SnipButton {
                    required property var modelData
                    s: seg.s
                    glyph: modelData.glyph
                    label: modelData.label
                    selected: seg.current === modelData.key
                    plate: false
                    onClicked: seg.picked(modelData.key)
                }
            }
        }
    }

    /** Toolbar button: glyph with optional label, hover plate, keyboard focus ring. */
    component SnipButton: Item {
        id: btn
        property real s: 1
        property string glyph: ""
        property string label: ""
        property bool selected: false
        property bool plate: true
        signal clicked

        implicitHeight: 34 * s
        implicitWidth: label.length > 0 ? btnRow.implicitWidth + 24 * s : implicitHeight
        anchors.verticalCenter: parent ? parent.verticalCenter : undefined
        activeFocusOnTab: true
        Keys.onReturnPressed: btn.clicked()
        Keys.onEnterPressed: btn.clicked()
        Keys.onSpacePressed: btn.clicked()

        Rectangle {
            anchors.fill: parent
            radius: height / 2
            color: btnArea.pressed ? Theme.hair : (btnArea.containsMouse && !btn.selected ? Theme.hairSoft : "transparent")
            border.width: btn.activeFocus ? 1.5 : 0
            border.color: Theme.vermLit
            Behavior on color {
                ColorAnimation {
                    duration: Motion.fast
                }
            }
        }
        Row {
            id: btnRow
            anchors.centerIn: parent
            spacing: 7 * btn.s
            Item {
                anchors.verticalCenter: parent.verticalCenter
                width: 16 * btn.s
                height: width
                SnipGlyph {
                    anchors.fill: parent
                    visible: btn.glyph !== "monitor" && btn.glyph !== "close" && btn.glyph !== "record"
                    name: btn.glyph
                    color: btn.selected ? Theme.vermLit : Theme.iconDim
                }
                GlyphIcon {
                    anchors.fill: parent
                    visible: btn.glyph === "monitor" || btn.glyph === "close" || btn.glyph === "record"
                    name: btn.glyph
                    color: btn.selected ? Theme.vermLit : Theme.iconDim
                }
            }
            Text {
                visible: btn.label.length > 0
                anchors.verticalCenter: parent.verticalCenter
                text: btn.label
                color: btn.selected ? Theme.bright : Theme.subtle
                font.family: Theme.font
                font.pixelSize: 11 * btn.s
                font.weight: btn.selected ? Font.DemiBold : Font.Medium
            }
        }
        MouseArea {
            id: btnArea
            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.PointingHandCursor
            onClicked: btn.clicked()
        }
    }

    /** The few glyphs GlyphIcon lacks, drawn the same way (24px stroked paths). */
    component SnipGlyph: Item {
        id: sg
        property string name: ""
        property color color: Theme.iconDim
        property real stroke: 1.8
        readonly property real u: Math.min(width, height) / 24
        readonly property var paths: ({
                "camera": "M14.5 4h-5L7 7H4a2 2 0 0 0-2 2v9a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V9a2 2 0 0 0-2-2h-3z M15 13a3 3 0 1 1-6 0a3 3 0 1 1 6 0",
                "pen": "M12 20h9 M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4z"
            })
        Shape {
            width: 24
            height: 24
            scale: sg.u
            transformOrigin: Item.TopLeft
            x: (sg.width - 24 * sg.u) / 2
            y: (sg.height - 24 * sg.u) / 2
            antialiasing: true
            preferredRendererType: Shape.CurveRenderer
            ShapePath {
                strokeColor: sg.color
                fillColor: "transparent"
                strokeWidth: sg.stroke
                capStyle: ShapePath.RoundCap
                joinStyle: ShapePath.RoundJoin
                PathSvg {
                    path: sg.paths[sg.name] || ""
                }
            }
        }
    }
}
