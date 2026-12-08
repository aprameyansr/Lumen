pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import Quickshell
import "Singletons"

/**
 * Calendar surface: a weather glance, the month grid, and an event editor that
 * grows out to the right when a day is picked.
 *
 * The centre is the month grid (header with month/year and prev/next nav, weekday
 * row, day cells sized to exactly the rows the month needs). Today keeps its warm
 * frame and the Ame ring; a day that holds a stored event marks its number warm
 * with a small ember dot. To the left, when Weather.ready, a slim panel shows the
 * current temperature, condition and feels-like, the last update with a refresh
 * tap (R), today's high/low and humidity, the AQI, a rain line only when rain is still
 * ahead today, and the next four days from tomorrow; the town is set in Clock & weather. To
 * the right, selecting a day slides open an editor listing that day's events with
 * a delete tap and an add form (start, end, title).
 *
 * The date math (offset/monthLen/rows/today/shiftMonth/resetToday) is unchanged;
 * the grid is wrapped, not rewritten. implicitWidth sums the visible panels so the
 * pill morphs wider as the editor opens; implicitHeight still drives the height
 * down to the live row count. View date resets to the real today on every open,
 * and Ame keeps targeting today via ameForm/amePoint.
 */
PillSurface {
    id: root

    mTop: 16
    mLeft: 18
    mRight: 18
    mBottom: 16

    readonly property var loc: Qt.locale(Clocks.localeName(Flags.dateLang))

    signal requestSurface(string name)

    readonly property date today: sysClock.date
    property int viewYear: today.getFullYear()
    property int viewMonth: today.getMonth()

    readonly property int offset: firstWeekdayOffset(viewYear, viewMonth)
    readonly property int monthLen: daysInMonth(viewYear, viewMonth)
    readonly property int rows: Math.ceil((offset + monthLen) / 7)

    readonly property real cellH: 24 * s
    readonly property real rowGap: 2 * s

    readonly property real gridW: 282 * s
    readonly property real weatherW: 152 * s
    readonly property real editorW: 232 * s
    readonly property real gutter: 16 * s

    readonly property bool weatherShown: Weather.ready
    readonly property bool editorShown: selectedDate.length > 0

    /**
     * Selection: selectedDate is the picked day (and a span's start), selEndDate
     * the span's last day or "" for a single day. pickingEnd arms the grid so the
     * next day click closes the span; hoverDay previews that span live while the
     * pointer moves. Keys are zero-padded "YYYY-MM-DD" so a string compare spans
     * them, even across months.
     */
    property string selectedDate: ""
    property string selEndDate: ""
    property bool pickingEnd: false
    property int hoverDay: 0

    /** Span end the grid paints: the live hover while arming, else the set end. */
    readonly property string rangeEndKey: pickingEnd && hoverDay > 0 ? dateKey(hoverDay) : selEndDate
    readonly property string rangeLo: {
        if (selectedDate.length === 0)
            return "";
        var b = rangeEndKey;
        if (b.length === 0)
            return selectedDate;
        return selectedDate < b ? selectedDate : b;
    }
    readonly property string rangeHi: {
        if (selectedDate.length === 0)
            return "";
        var b = rangeEndKey;
        if (b.length === 0)
            return selectedDate;
        return selectedDate < b ? b : selectedDate;
    }
    function inRange(key) {
        return key.length > 0 && rangeLo.length > 0 && key >= rangeLo && key <= rangeHi;
    }

    /** "ddd d MMM" for a single day, "d MMM" without the weekday. */
    function fmtDay(key, dow) {
        var p = key.split("-");
        var d = new Date(Number(p[0]), Number(p[1]) - 1, Number(p[2]));
        return loc.toString(d, dow ? "ddd d MMM" : "d MMM");
    }

    /** "22–25 Jun" within a month, "29 Jun – 2 Jul" across one. */
    function fmtSpan(loKey, hiKey) {
        var lp = loKey.split("-");
        var hp = hiKey.split("-");
        if (lp[0] === hp[0] && lp[1] === hp[1]) {
            const d = new Date(Number(lp[0]), Number(lp[1]) - 1, Number(lp[2]));
            return Number(lp[2]) + "–" + Number(hp[2]) + " " + loc.toString(d, "MMM");
        }
        return fmtDay(loKey, false) + " – " + fmtDay(hiKey, false);
    }

    readonly property real gridHeight: grid.y + rows * cellH + (rows - 1) * rowGap

    /** The weather panel and the editor each add their column plus a divider gutter only when visible. */
    implicitWidth: gridW + (weatherShown ? weatherW + gutter : 0) + (editorShown ? editorW + gutter : 0)

    /** The weather column only grows the pill when a rain line pushes it past the grid. */
    implicitHeight: Math.max(editorShown ? Math.max(gridHeight, edCol.implicitHeight) : gridHeight, weatherShown ? wxCol.implicitHeight : 0)

    readonly property bool todayVisible: viewMonth === today.getMonth() && viewYear === today.getFullYear()

    /**
     * Ame is the focus cursor: it rings the picked day, or today when this month
     * is in view with nothing picked. Browsing another month with nothing picked
     * leaves no focus, so the bead parks as a soul ember on the 暦 header glyph
     * (the calendar's lantern, mirroring Sysmon) rather than floating over a
     * random date cell — which is what read as Ame jumping somewhere random.
     */
    readonly property bool selectedInView: selectedDate.length > 0 && Number(selectedDate.split("-")[1]) === viewMonth + 1 && Number(selectedDate.split("-")[0]) === viewYear
    readonly property int focusDay: selectedInView ? Number(selectedDate.split("-")[2]) : (todayVisible ? today.getDate() : 0)
    readonly property bool focused: focusDay > 0
    readonly property int focusIndex: offset + focusDay - 1
    readonly property real cellW: grid.width / 7
    readonly property real focusX: gridPane.x + grid.x + (focusIndex % 7 + 0.5) * cellW
    readonly property real focusY: gridPane.y + grid.y + (Math.floor(focusIndex / 7) + 0.5) * (cellH + rowGap) - rowGap / 2

    readonly property point soulPoint: {
        void width;
        void height;
        if (Flags.showGlyphs)
            return calGlyph.mapToItem(root, calGlyph.width / 2, -3 * s);
        return monthLabel.mapToItem(root, -8 * s, monthLabel.height / 2);
    }

    ameForm: focused ? "ring" : "soul"
    amePoint: focused ? Qt.point(focusX, focusY) : soulPoint

    SystemClock {
        id: sysClock
        precision: SystemClock.Minutes
    }

    function firstWeekdayOffset(year, month) {
        var d = new Date(year, month, 1).getDay();
        return (d - Flags.weekStart + 7) % 7;
    }

    function daysInMonth(year, month) {
        return new Date(year, month + 1, 0).getDate();
    }

    function isToday(day) {
        return day === today.getDate() && viewMonth === today.getMonth() && viewYear === today.getFullYear();
    }

    /** "YYYY-MM-DD" for a day number in the viewed month, zero-padded for keys. */
    function dateKey(day) {
        var m = viewMonth + 1;
        var mm = m < 10 ? "0" + m : "" + m;
        var dd = day < 10 ? "0" + day : "" + day;
        return viewYear + "-" + mm + "-" + dd;
    }

    /**
     * Jump the grid to a typed month and/or year. Forgiving: "march 2027",
     * "mar 27", "3/2027", "2027-03", "dec" (keeps the shown year), "2030" or
     * "30" (keep the shown month). A lone 1-12 is a month; 13-999 counts from 2000 (101 is 2101).
     * Returns false when nothing parses.
     */
    function jumpTo(text) {
        var toks = String(text).toLowerCase().trim().split(/[\s\/\-.,]+/).filter(function (t) {
            return t.length;
        });
        var month = -1, year = -1, nums = [];
        for (let i = 0; i < toks.length; i++) {
            const t = toks[i];
            if (/^\d+$/.test(t)) {
                nums.push(t);
                continue;
            }
            for (let m = 0; m < 12 && month < 0; m++) {
                const name = root.loc.standaloneMonthName(m, Locale.LongFormat).toLowerCase();
                if (t.length >= 3 && name.indexOf(t) === 0)
                    month = m;
            }
            if (month < 0)
                return false;
        }
        for (let j = 0; j < nums.length; j++) {
            const n = parseInt(nums[j], 10);
            if (nums[j].length === 4 && year < 0)
                year = n;
            else if (month < 0 && n >= 1 && n <= 12)
                month = n - 1;
            else if (nums[j].length <= 3 && year < 0)
                year = 2000 + n;
            else
                return false;
        }
        if (month < 0 && year < 0)
            return false;
        if (month >= 0)
            root.viewMonth = month;
        if (year >= 0)
            root.viewYear = year;
        return true;
    }

    function shiftMonth(delta) {
        var m = viewMonth + delta;
        var y = viewYear;
        while (m < 0) {
            m += 12;
            y -= 1;
        }
        while (m > 11) {
            m -= 12;
            y += 1;
        }
        viewMonth = m;
        viewYear = y;
        hoverDay = 0;
        if (!pickingEnd) {
            selectedDate = "";
            selEndDate = "";
        }
    }

    function resetToday() {
        viewYear = today.getFullYear();
        viewMonth = today.getMonth();
        selectedDate = "";
        selEndDate = "";
        pickingEnd = false;
        hoverDay = 0;
    }

    /**
     * Click handling: while arming a span the next click sets its end (clicking
     * the start again drops the span); a click below the start swaps the two so
     * the earlier day stays the start. Otherwise it toggles a single day and
     * re-clicking the open day closes the editor.
     */
    function selectDay(day) {
        var key = dateKey(day);
        if (pickingEnd) {
            pickingEnd = false;
            hoverDay = 0;
            if (key === selectedDate)
                selEndDate = "";
            else if (key < selectedDate) {
                selEndDate = selectedDate;
                selectedDate = key;
            } else {
                selEndDate = key;
            }
            return;
        }
        if (selectedDate === key && selEndDate.length === 0) {
            selectedDate = "";
            return;
        }
        selectedDate = key;
        selEndDate = "";
    }

    onActiveChanged: if (active) {
        resetToday();
        Events.show(viewYear, viewMonth);
    }
    /** Proton events are fetched per month; a jump that moves both is coalesced into one fetch. */
    onViewMonthChanged: if (active)
        Events.show(viewYear, viewMonth)
    onViewYearChanged: if (active)
        Events.show(viewYear, viewMonth)

    Item {
        id: weather
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: root.weatherShown ? root.weatherW : 0
        clip: true
        visible: width > 1
        opacity: root.weatherShown ? 1 : 0
        Behavior on opacity {
            NumberAnimation {
                duration: Motion.standard
                easing.type: Motion.easeStandard
            }
        }

        Column {
            id: wxCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.rightMargin: 6 * root.s
            spacing: 9 * root.s

            Row {
                spacing: 9 * root.s

                GlyphIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    width: 32 * root.s
                    height: 32 * root.s
                    name: Weather.glyphFor(Weather.codeNow, Weather.isDay)
                    color: Theme.todayWarm
                    stroke: 1.9
                }
                Column {
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 0
                    Text {
                        text: Weather.tempNow + "°"
                        color: Theme.cream
                        font.family: Theme.font
                        font.pixelSize: 26 * root.s
                        font.weight: Font.DemiBold
                        font.features: {
                            "tnum": 1
                        }
                    }
                    Text {
                        width: Math.min(implicitWidth, wxCol.width - 41 * root.s)
                        elide: Text.ElideRight
                        text: Weather.labelFor(Weather.codeNow) + "  ·  Feels " + Weather.feelsNow + "°"
                        color: Theme.subtle
                        font.family: Theme.font
                        font.pixelSize: 10 * root.s
                        font.weight: Font.Medium
                        font.features: {
                            "tnum": 1
                        }
                    }
                    /**
                     * Last fetch time with a refresh tap beside it (R on the
                     * keyboard). The glyph turns while a fetch is in flight and
                     * always finishes its turn; a failed refresh keeps the last
                     * readings and reads "Offline".
                     */
                    Row {
                        visible: Weather.updatedAt > 0
                        topPadding: 2 * root.s
                        spacing: 4 * root.s

                        Text {
                            anchors.verticalCenter: refreshBtn.verticalCenter
                            text: (Weather.offline ? "Offline · " : "Updated ") + Clocks.wallTime(Weather.updatedAt)
                            color: Weather.offline ? Theme.flameGlow : Theme.faint
                            font.family: Theme.font
                            font.pixelSize: 8.5 * root.s
                            font.weight: Font.Medium
                            font.features: {
                                "tnum": 1
                            }
                        }
                        Item {
                            id: refreshBtn
                            width: 13 * root.s
                            height: 13 * root.s

                            Accessible.role: Accessible.Button
                            Accessible.name: "Refresh weather"
                            Accessible.onPressAction: Weather.reload()

                            Rectangle {
                                anchors.centerIn: parent
                                width: 17 * root.s
                                height: 17 * root.s
                                radius: width / 2
                                color: refreshArea.containsMouse ? Theme.frameBg : "transparent"
                                Behavior on color {
                                    ColorAnimation {
                                        duration: Motion.fast
                                    }
                                }
                            }
                            GlyphIcon {
                                id: refreshIcon
                                anchors.centerIn: parent
                                width: 9.5 * root.s
                                height: 9.5 * root.s
                                name: "reboot"
                                color: refreshArea.containsMouse || Weather.busy ? Theme.subtle : Theme.faint
                                stroke: 2
                                opacity: Flags.reduceMotion && Weather.busy ? 0.5 : 1

                                NumberAnimation on rotation {
                                    running: Weather.busy && !Flags.reduceMotion
                                    loops: Animation.Infinite
                                    alwaysRunToEnd: true
                                    from: 0
                                    to: 360
                                    duration: 800
                                    easing.type: Easing.InOutQuad
                                }
                            }
                            MouseArea {
                                id: refreshArea
                                anchors.fill: parent
                                anchors.margins: -3 * root.s
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: Weather.reload()
                            }
                        }
                    }
                }
            }

            /** Today's high and low, with the current humidity on the right. */
            Item {
                width: parent.width
                height: 14 * root.s

                Row {
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    visible: Weather.hasRange
                    spacing: 9 * root.s

                    Repeater {
                        model: [
                            {
                                k: "H",
                                v: Weather.tempHigh
                            },
                            {
                                k: "L",
                                v: Weather.tempLow
                            }
                        ]

                        Row {
                            id: rangeCell
                            required property var modelData
                            spacing: 3 * root.s

                            Text {
                                anchors.baseline: rangeVal.baseline
                                text: rangeCell.modelData.k
                                color: Theme.faint
                                font.family: Theme.font
                                font.pixelSize: 9 * root.s
                                font.weight: Font.DemiBold
                                font.letterSpacing: 0.8 * root.s
                            }
                            Text {
                                id: rangeVal
                                text: rangeCell.modelData.v + "°"
                                color: Theme.subtle
                                font.family: Theme.font
                                font.pixelSize: 9.5 * root.s
                                font.weight: Font.Medium
                                font.features: {
                                    "tnum": 1
                                }
                            }
                        }
                    }
                }
                Row {
                    id: humidityRow
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 3 * root.s

                    GlyphIcon {
                        anchors.verticalCenter: parent.verticalCenter
                        width: 11 * root.s
                        height: 11 * root.s
                        name: "droplet"
                        color: Theme.faint
                        stroke: 1.6
                    }
                    Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: Weather.humidity + "%"
                        color: Theme.faint
                        font.family: Theme.font
                        font.pixelSize: 9.5 * root.s
                        font.weight: Font.Medium
                        font.features: {
                            "tnum": 1
                        }
                    }
                }
            }

            /** Current US AQI with its category; the dot warms as the air worsens. */
            Row {
                visible: Weather.aqi >= 0
                width: parent.width
                spacing: 3 * root.s

                readonly property color tone: Weather.aqi > 200 ? Theme.vermLit : Weather.aqi > 100 ? Theme.flameGlow : Weather.aqi > 50 ? Theme.todayWarm : Theme.subtle

                Text {
                    id: aqiKey
                    anchors.baseline: aqiVal.baseline
                    text: "AQI"
                    color: Theme.faint
                    font.family: Theme.font
                    font.pixelSize: 9 * root.s
                    font.weight: Font.DemiBold
                    font.letterSpacing: 0.8 * root.s
                }
                Text {
                    id: aqiVal
                    text: Weather.aqi
                    color: Theme.subtle
                    font.family: Theme.font
                    font.pixelSize: 9.5 * root.s
                    font.weight: Font.Medium
                    font.features: {
                        "tnum": 1
                    }
                }
                Item {
                    width: 6 * root.s
                    height: 1
                }
                Rectangle {
                    anchors.verticalCenter: aqiVal.verticalCenter
                    width: 5 * root.s
                    height: 5 * root.s
                    radius: width / 2
                    color: parent.tone
                }
                Text {
                    anchors.baseline: aqiVal.baseline
                    width: parent.width - aqiKey.width - aqiVal.width - 20 * root.s
                    elide: Text.ElideRight
                    text: Weather.aqiLabel(Weather.aqi)
                    color: Weather.aqi > 100 ? parent.tone : Theme.subtle
                    font.family: Theme.font
                    font.pixelSize: 9.5 * root.s
                    font.weight: Font.Medium
                }
            }

            /** Only while rain is still ahead today; a dry day drops the line entirely. */
            Row {
                visible: Weather.rainToday.length > 0
                width: parent.width
                spacing: 5 * root.s

                GlyphIcon {
                    anchors.verticalCenter: parent.verticalCenter
                    width: 12 * root.s
                    height: 12 * root.s
                    name: Weather.rainToday.indexOf("Thunder") === 0 ? "cloud-lightning" : "cloud-rain"
                    color: Weather.rainSevere ? Theme.todayWarm : Theme.subtle
                    stroke: 1.7
                }
                Text {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width - 17 * root.s
                    elide: Text.ElideRight
                    text: Weather.rainToday
                    color: Weather.rainSevere ? Theme.cream : Theme.subtle
                    font.family: Theme.font
                    font.pixelSize: 9.5 * root.s
                    font.weight: Font.Medium
                }
            }

            Rectangle {
                width: wxCol.width
                height: 1
                color: Theme.hairSoft
            }

            Row {
                width: wxCol.width

                Repeater {
                    /** The next four days, starting tomorrow (index 0 is today). */
                    model: Weather.daily.slice(1, 5)

                    Column {
                        id: dayCol
                        required property var modelData
                        width: wxCol.width / 4
                        spacing: 5 * root.s

                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: dayCol.modelData.day
                            color: Theme.faint
                            font.family: Theme.font
                            font.pixelSize: 9 * root.s
                            font.weight: Font.DemiBold
                            font.capitalization: Font.AllUppercase
                            font.letterSpacing: 0.5 * root.s
                        }
                        GlyphIcon {
                            anchors.horizontalCenter: parent.horizontalCenter
                            width: 15 * root.s
                            height: 15 * root.s
                            name: Weather.glyphFor(dayCol.modelData.code, true)
                            color: Theme.subtle
                            stroke: 1.7
                        }
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter
                            text: dayCol.modelData.temp + "°"
                            color: Theme.cream
                            font.family: Theme.font
                            font.pixelSize: 11 * root.s
                            font.weight: Font.Medium
                            font.features: {
                                "tnum": 1
                            }
                        }
                    }
                }
            }
        }
    }

    Rectangle {
        anchors.left: weather.right
        anchors.leftMargin: root.gutter / 2
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: Theme.hair
        visible: root.weatherShown
        opacity: weather.opacity
    }

    Item {
        id: gridPane
        anchors.left: root.weatherShown ? weather.right : parent.left
        anchors.leftMargin: root.weatherShown ? root.gutter : 0
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: root.gridW

        Item {
            id: header
            anchors.top: parent.top
            anchors.left: parent.left
            anchors.right: parent.right
            height: 24 * root.s

            Row {
                anchors.left: parent.left
                anchors.verticalCenter: parent.verticalCenter
                spacing: 8 * root.s

                Text {
                    id: calGlyph
                    anchors.verticalCenter: parent.verticalCenter
                    visible: Flags.showGlyphs
                    text: "暦"
                    color: Theme.cream
                    font.family: Theme.fontJp
                    font.weight: Font.Medium
                    font.pixelSize: 16 * root.s
                }
                /**
                 * Month and year: click to type where to go ("march 2027",
                 * "3/27", "dec", "2030"); Enter jumps, Esc cancels. An entry that
                 * doesn't parse stays open in the warm tone so it can be fixed.
                 */
                Item {
                    id: monthBox
                    property bool editing: false
                    property bool bad: false
                    anchors.verticalCenter: parent.verticalCenter
                    width: editing ? 140 * root.s : monthLabel.implicitWidth
                    height: monthLabel.implicitHeight

                    Text {
                        id: monthLabel
                        visible: !monthBox.editing
                        anchors.verticalCenter: parent.verticalCenter
                        text: root.loc.standaloneMonthName(root.viewMonth, Locale.LongFormat) + " " + root.viewYear
                        color: monthArea.containsMouse ? Theme.cream : Theme.subtle
                        font.family: Theme.font
                        font.pixelSize: 11 * root.s
                        font.weight: Font.DemiBold
                        font.capitalization: Font.AllUppercase
                        font.letterSpacing: 1.0 * root.s
                    }
                    MouseArea {
                        id: monthArea
                        visible: !monthBox.editing
                        anchors.fill: parent
                        anchors.margins: -4 * root.s
                        hoverEnabled: true
                        cursorShape: Qt.IBeamCursor
                        onClicked: {
                            monthField.text = "";
                            monthBox.bad = false;
                            monthBox.editing = true;
                            monthField.forceActiveFocus();
                        }
                    }
                    TextField {
                        id: monthField
                        visible: monthBox.editing
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        background: null
                        padding: 0
                        verticalAlignment: TextInput.AlignVCenter
                        color: monthBox.bad ? Theme.vermLit : Theme.cream
                        font.family: Theme.font
                        font.pixelSize: 11 * root.s
                        font.weight: Font.DemiBold
                        font.capitalization: Font.AllUppercase
                        font.letterSpacing: 1.0 * root.s
                        placeholderText: "month year"
                        placeholderTextColor: Theme.faint
                        selectByMouse: true
                        selectionColor: Theme.verm
                        onTextEdited: monthBox.bad = false
                        onAccepted: {
                            if (root.jumpTo(text))
                                monthBox.editing = false;
                            else
                                monthBox.bad = true;
                        }
                        Keys.onEscapePressed: monthBox.editing = false
                        onActiveFocusChanged: if (!activeFocus)
                            monthBox.editing = false
                    }
                }
            }

            Row {
                anchors.right: parent.right
                anchors.verticalCenter: parent.verticalCenter
                spacing: 2 * root.s

                /** Link to the clock page (stopwatch, timer, world clock). */
                Rectangle {
                    width: 22 * root.s
                    height: 22 * root.s
                    radius: Motion.rSmall * root.s
                    color: clockLinkArea.containsMouse ? Theme.frameBg : "transparent"
                    border.width: clockLinkArea.containsMouse ? 1 : 0
                    border.color: Theme.frameBorder

                    GlyphIcon {
                        anchors.centerIn: parent
                        width: 15 * root.s
                        height: 15 * root.s
                        name: "clock"
                        color: clockLinkArea.containsMouse ? Theme.cream : Theme.iconDim
                        stroke: 1.7
                    }

                    MouseArea {
                        id: clockLinkArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.requestSurface("clock")
                    }
                }

                Repeater {
                    model: [-1, 1]

                    Rectangle {
                        id: nav
                        required property int modelData
                        width: 22 * root.s
                        height: 22 * root.s
                        radius: Motion.rSmall * root.s
                        color: navArea.containsMouse ? Theme.frameBg : "transparent"
                        border.width: navArea.containsMouse ? 1 : 0
                        border.color: Theme.frameBorder

                        GlyphIcon {
                            anchors.centerIn: parent
                            width: 16 * root.s
                            height: 16 * root.s
                            name: nav.modelData < 0 ? "chevron-left" : "chevron-right"
                            color: navArea.containsMouse ? Theme.cream : Theme.iconDim
                            stroke: 1.8
                        }

                        MouseArea {
                            id: navArea
                            anchors.fill: parent
                            hoverEnabled: true
                            cursorShape: Qt.PointingHandCursor
                            onClicked: root.shiftMonth(nav.modelData)
                        }
                    }
                }
            }
        }

        Rectangle {
            id: divider
            anchors.top: header.bottom
            anchors.topMargin: 9 * root.s
            anchors.left: parent.left
            anchors.right: parent.right
            height: 1
            color: Theme.hair
        }

        Row {
            id: weekdays
            anchors.top: divider.bottom
            anchors.topMargin: 8 * root.s
            anchors.left: parent.left
            anchors.right: parent.right

            Repeater {
                model: 7

                Item {
                    id: wd
                    required property int index
                    readonly property int dow: (index + Flags.weekStart) % 7
                    readonly property bool weekend: dow === 0 || dow === 6
                    width: weekdays.width / 7
                    height: 16 * root.s

                    Text {
                        anchors.centerIn: parent
                        text: root.loc.standaloneDayName(wd.dow, Locale.NarrowFormat)
                        color: wd.weekend ? Theme.faint : Theme.dim
                        font.family: Theme.font
                        font.pixelSize: 9 * root.s
                        font.weight: Font.Medium
                        font.letterSpacing: 0.5 * root.s
                    }
                }
            }
        }

        Grid {
            id: grid
            y: weekdays.y + weekdays.height + 4 * root.s
            anchors.left: parent.left
            anchors.right: parent.right
            columns: 7
            rowSpacing: root.rowGap
            columnSpacing: 0

            Repeater {
                model: root.rows * 7

                Item {
                    id: cell
                    required property int index
                    readonly property int weekday: (index + Flags.weekStart) % 7
                    readonly property bool weekend: weekday === 0 || weekday === 6
                    width: grid.width / 7
                    height: root.cellH

                    readonly property int dayNum: index - root.offset + 1
                    readonly property bool inMonth: dayNum >= 1 && dayNum <= root.monthLen
                    readonly property bool current: inMonth && root.isToday(dayNum)
                    readonly property string dayKey: inMonth ? root.dateKey(dayNum) : ""
                    readonly property bool hasEvent: inMonth && Events.hasEvents(cell.dayKey)
                    readonly property bool sel: inMonth && root.inRange(cell.dayKey)
                    readonly property bool selEdge: cell.sel && (cell.dayKey === root.rangeLo || cell.dayKey === root.rangeHi)
                    readonly property int ghostNum: dayNum < 1 ? root.daysInMonth(root.viewYear, root.viewMonth - 1) + dayNum : dayNum - root.monthLen

                    Rectangle {
                        anchors.centerIn: parent
                        width: 22 * root.s
                        height: 22 * root.s
                        radius: Motion.rSmall * root.s
                        color: cellArea.containsMouse && cell.inMonth && !cell.current ? Qt.rgba(0.94, 0.88, 0.84, 0.04) : "transparent"
                    }

                    Rectangle {
                        anchors.centerIn: parent
                        width: 24 * root.s
                        height: 24 * root.s
                        radius: Motion.rSmall * root.s
                        visible: cell.current || cell.sel
                        color: cell.sel && !cell.current ? Qt.alpha(Theme.vermLit, 0.12) : Theme.frameBg
                        border.width: 1
                        border.color: cell.selEdge ? Qt.alpha(Theme.vermLit, 0.55) : (cell.sel ? Qt.alpha(Theme.vermLit, 0.22) : Theme.frameBorder)
                    }

                    Text {
                        anchors.centerIn: parent
                        text: cell.inMonth ? cell.dayNum : cell.ghostNum
                        color: cell.inMonth ? (cell.current ? Theme.todayWarm : (cell.hasEvent ? Theme.flameGlow : (cell.weekend ? Theme.subtle : Theme.cream))) : Theme.ghost
                        opacity: cell.inMonth && !cell.current && !cell.weekend && !cell.hasEvent ? 0.85 : 1.0
                        font.family: Theme.font
                        font.pixelSize: 11 * root.s
                        font.weight: cell.current || cell.hasEvent ? Font.DemiBold : Font.Normal
                        font.features: {
                            "tnum": 1
                        }
                    }

                    Rectangle {
                        anchors.horizontalCenter: parent.horizontalCenter
                        anchors.top: parent.verticalCenter
                        anchors.topMargin: 9 * root.s
                        visible: cell.hasEvent && !cell.current
                        width: 3 * root.s
                        height: 3 * root.s
                        radius: width / 2
                        color: Theme.flameGlow
                    }

                    MouseArea {
                        id: cellArea
                        anchors.fill: parent
                        hoverEnabled: true
                        enabled: cell.inMonth
                        cursorShape: cell.inMonth ? Qt.PointingHandCursor : Qt.ArrowCursor
                        onClicked: if (cell.inMonth)
                            root.selectDay(cell.dayNum)
                        onContainsMouseChanged: if (root.pickingEnd && cell.inMonth && containsMouse)
                            root.hoverDay = cell.dayNum
                    }
                }
            }
        }

        Text {
            anchors.horizontalCenter: grid.horizontalCenter
            anchors.top: grid.bottom
            anchors.topMargin: 6 * root.s
            visible: root.pickingEnd
            text: "click the end day"
            color: Theme.flameGlow
            font.family: Theme.font
            font.pixelSize: 9 * root.s
            font.weight: Font.DemiBold
            font.letterSpacing: 0.4 * root.s
        }

        MouseArea {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: grid.bottom
            anchors.bottom: parent.bottom
            enabled: root.editorShown && !root.pickingEnd
            onClicked: {
                root.selectedDate = "";
                root.selEndDate = "";
                root.pickingEnd = false;
            }
        }
    }

    Rectangle {
        anchors.left: gridPane.right
        anchors.leftMargin: root.gutter / 2
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: Theme.hair
        visible: root.editorShown
        opacity: editor.opacity
    }

    Item {
        id: editor
        anchors.left: gridPane.right
        anchors.leftMargin: root.gutter
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: root.editorShown ? root.editorW : 0
        clip: true
        visible: width > 1
        opacity: root.editorShown ? 1 : 0
        Behavior on opacity {
            NumberAnimation {
                duration: Motion.standard
                easing.type: Motion.easeStandard
            }
        }

        /** Events covering the picked day (a span's start), empty until a day is picked. */
        readonly property var dayEvents: root.selectedDate.length > 0 ? Events.forDate(root.selectedDate) : []

        /** Single day reads "Mon 9 Jun"; a span reads its range. */
        readonly property string heading: {
            if (root.selectedDate.length === 0)
                return "";
            if (root.selEndDate.length === 0)
                return root.fmtDay(root.selectedDate, true);
            return root.fmtSpan(root.rangeLo, root.rangeHi);
        }

        readonly property string spanLabel: root.selEndDate.length === 0 ? root.fmtDay(root.selectedDate, false) : root.fmtSpan(root.rangeLo, root.rangeHi)

        /** "allday" (default) hides the time fields; "timed" reveals start/end. */
        property string mode: "allday"
        property string startVal: ""
        property string endVal: ""
        property string titleVal: ""

        /**
         * recur is "" / "week" / "month" / "year". It suggests yearly by itself once the
         * title reads like a birthday and then stays as the user left it after they
         * work the Repeat toggle by hand (recurManual).
         */
        property string recur: ""
        property bool recurManual: false

        /** Proton calendar the add goes to; "" follows the account default. */
        property string cal: ""
        readonly property string calPicked: cal.length > 0 ? cal : Events.defaultCal

        /** Suggest yearly for a birthday title, unless the user already chose. */
        function autoRecur() {
            if (!recurManual)
                recur = Events.isBirthday(titleVal) ? "year" : "";
        }

        function clearForm() {
            startVal = "";
            endVal = "";
            titleVal = "";
            recur = "";
            recurManual = false;
            startField.text = "";
            endField.text = "";
            titleField.text = "";
        }

        /** A time is kept only when it reads as HH:MM, otherwise it drops to an all-day blank. */
        function cleanTime(t) {
            var v = t.trim();
            return /^\d{1,2}:\d{2}$/.test(v) ? v : "";
        }

        /** "9:00" → "09:00", the form Proton expects. */
        function padTime(t) {
            return t.length === 4 ? "0" + t : t;
        }

        /**
         * Save the form's event to Proton when a title is set. The inputs clear only
         * once Proton confirms; on failure they stay so the add can be retried.
         */
        function commit() {
            if (titleVal.trim().length === 0 || Events.saving)
                return;
            var t = editor.mode === "timed" ? editor.padTime(editor.cleanTime(startVal)) : "";
            var e = t.length > 0 ? editor.padTime(editor.cleanTime(endVal)) : "";
            Events.add(root.selectedDate, editor.recur !== "" ? "" : root.selEndDate, t, e, titleVal.trim(), editor.recur, editor.calPicked, function (ok) {
                if (!ok)
                    return;
                editor.clearForm();
                titleField.forceActiveFocus();
            });
        }

        onWidthChanged: if (width < 1) {
            clearForm();
            mode = "allday";
            cal = "";
        }

        Column {
            id: edCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            spacing: 8 * root.s

            Text {
                width: parent.width
                text: editor.heading
                color: Theme.cream
                font.family: Theme.font
                font.pixelSize: 12 * root.s
                font.weight: Font.DemiBold
                font.capitalization: Font.AllUppercase
                font.letterSpacing: 0.8 * root.s
                elide: Text.ElideRight
            }

            Rectangle {
                width: parent.width
                height: 1
                color: Theme.hair
            }

            /** Proton sync state: an error in the warm tone, otherwise a quiet note while busy. */
            Text {
                width: parent.width
                visible: text.length > 0
                text: Events.error.length > 0 ? Events.error : (Events.saving ? "saving to Proton…" : (Events.loading ? "syncing…" : ""))
                color: Events.error.length > 0 ? Theme.vermLit : Theme.faint
                font.family: Theme.font
                font.pixelSize: 9.5 * root.s
                font.weight: Font.Medium
                wrapMode: Text.Wrap
            }

            /** Capped so a day stacked with events scrolls instead of growing the surface. */
            Item {
                width: parent.width
                height: edFlick.height

                Flickable {
                    id: edFlick
                    width: parent.width
                    height: Math.min(edList.implicitHeight, 230 * root.s)
                    contentHeight: edList.implicitHeight
                    clip: true
                    boundsBehavior: Flickable.StopAtBounds
                    onContentHeightChanged: returnToBounds()

                    Column {
                        id: edList
                        width: edFlick.width
                        spacing: 4 * root.s

                        Text {
                            visible: editor.dayEvents.length === 0
                            text: "Nothing yet"
                            color: Theme.faint
                            font.family: Theme.font
                            font.pixelSize: 11 * root.s
                            font.weight: Font.Medium
                            font.italic: true
                        }

                        Repeater {
                            model: editor.dayEvents

                            Rectangle {
                                id: evRow
                                required property var modelData
                                width: edList.width
                                height: evBody.implicitHeight + 12 * root.s
                                radius: Motion.rSmall * root.s
                                color: evArea.hovered || asking ? Theme.frameBg : "transparent"

                                /** ✕ on an occurrence of a repeating event asks: this day, the whole series, or cancel. */
                                property bool asking: false

                                /** "all day" or "09:00–10:00", a date span when multi-day, "every year" when recurring. */
                                readonly property string meta: {
                                    var datePart = "";
                                    if (evRow.modelData.endDate && evRow.modelData.endDate.length > 0)
                                        datePart = root.fmtSpan(evRow.modelData.date, evRow.modelData.endDate);
                                    var t = evRow.modelData.time || "";
                                    var e = evRow.modelData.endTime || "";
                                    var timePart = t.length === 0 ? "all day" : (e.length > 0 ? t + "–" + e : t);
                                    var base = datePart.length > 0 ? datePart + " · " + timePart : timePart;
                                    if (Events.calendars.length > 1 && evRow.modelData.calName)
                                        base = evRow.modelData.calName + " · " + base;
                                    var r = evRow.modelData.recur;
                                    if (r === "year")
                                        return "every year · " + base;
                                    if (r === "month")
                                        return "every month · " + base;
                                    if (r === "week")
                                        return "every week · " + base;
                                    if (r === "day")
                                        return "every day · " + base;
                                    return base;
                                }

                                HoverHandler {
                                    id: evArea
                                }

                                Column {
                                    id: evBody
                                    anchors.left: parent.left
                                    anchors.leftMargin: 8 * root.s
                                    anchors.right: evDel.left
                                    anchors.rightMargin: 6 * root.s
                                    anchors.top: parent.top
                                    anchors.topMargin: 6 * root.s
                                    spacing: 2 * root.s

                                    Text {
                                        text: evRow.modelData.text
                                        width: parent.width
                                        color: Theme.cream
                                        font.family: Theme.font
                                        font.pixelSize: 11 * root.s
                                        font.weight: Font.Medium
                                        wrapMode: Text.Wrap
                                        maximumLineCount: 4
                                        elide: Text.ElideRight
                                    }
                                    Text {
                                        text: evRow.meta
                                        width: parent.width
                                        color: Theme.flameGlow
                                        font.family: Theme.font
                                        font.pixelSize: 9 * root.s
                                        font.weight: Font.DemiBold
                                        font.features: {
                                            "tnum": 1
                                        }
                                        wrapMode: Text.Wrap
                                        elide: Text.ElideRight
                                    }

                                    Flow {
                                        width: parent.width
                                        visible: evRow.asking
                                        topPadding: 4 * root.s
                                        spacing: 5 * root.s

                                        Repeater {
                                            model: [
                                                {
                                                    label: "This day",
                                                    act: "one"
                                                },
                                                {
                                                    label: "Series",
                                                    act: "all"
                                                },
                                                {
                                                    label: "Cancel",
                                                    act: "keep"
                                                }
                                            ]

                                            Rectangle {
                                                id: askBtn
                                                required property var modelData
                                                readonly property bool danger: modelData.act !== "keep"
                                                width: askLabel.implicitWidth + 12 * root.s
                                                height: 20 * root.s
                                                radius: Motion.rSmall * root.s
                                                color: askArea.containsMouse ? (askBtn.danger ? Qt.alpha(Theme.vermLit, 0.18) : Theme.frameBg) : "transparent"
                                                border.width: 1
                                                border.color: askBtn.danger ? Qt.alpha(Theme.vermLit, 0.45) : Theme.frameBorder

                                                Text {
                                                    id: askLabel
                                                    anchors.centerIn: parent
                                                    text: askBtn.modelData.label
                                                    color: askBtn.danger ? Theme.vermLit : Theme.dim
                                                    font.family: Theme.font
                                                    font.pixelSize: 9.5 * root.s
                                                    font.weight: Font.Bold
                                                    font.letterSpacing: 0.3 * root.s
                                                }

                                                MouseArea {
                                                    id: askArea
                                                    anchors.fill: parent
                                                    hoverEnabled: true
                                                    cursorShape: Qt.PointingHandCursor
                                                    onClicked: {
                                                        evRow.asking = false;
                                                        if (askBtn.modelData.act !== "keep")
                                                            Events.remove(evRow.modelData, askBtn.modelData.act === "all");
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }

                                Item {
                                    id: evDel
                                    anchors.right: parent.right
                                    anchors.rightMargin: 7 * root.s
                                    anchors.top: parent.top
                                    anchors.topMargin: 7 * root.s
                                    width: 16 * root.s
                                    height: 16 * root.s
                                    opacity: evArea.hovered ? 1 : 0.32
                                    Behavior on opacity {
                                        NumberAnimation {
                                            duration: Motion.fast
                                        }
                                    }

                                    GlyphIcon {
                                        anchors.fill: parent
                                        name: "close"
                                        color: delArea.containsMouse ? Theme.vermLit : Theme.iconDim
                                        stroke: 1.6
                                    }

                                    MouseArea {
                                        id: delArea
                                        anchors.fill: parent
                                        anchors.margins: -5 * root.s
                                        hoverEnabled: true
                                        cursorShape: Qt.PointingHandCursor
                                        onClicked: {
                                            if (evRow.modelData.occ && evRow.modelData.occ.length > 0)
                                                evRow.asking = !evRow.asking;
                                            else
                                                Events.remove(evRow.modelData, false);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                WheelScroller {
                    anchors.fill: parent
                    s: root.s
                    flick: edFlick
                }
            }

            Rectangle {
                width: parent.width
                height: 1
                color: Theme.hair
            }

            Row {
                width: parent.width
                spacing: 8 * root.s

                Item {
                    width: parent.width - addBtn.width - 8 * root.s
                    height: 28 * root.s

                    TextField {
                        id: titleField
                        anchors.fill: parent
                        background: null
                        padding: 0
                        leftPadding: 2 * root.s
                        verticalAlignment: TextInput.AlignVCenter
                        color: Theme.cream
                        font.family: Theme.font
                        font.pixelSize: 13 * root.s
                        placeholderText: "what's on"
                        placeholderTextColor: Theme.faint
                        selectByMouse: true
                        selectionColor: Theme.verm
                        onTextChanged: {
                            editor.titleVal = text;
                            editor.autoRecur();
                        }
                        Keys.onReturnPressed: editor.commit()
                    }
                    Rectangle {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 1
                        color: Theme.faint
                        opacity: titleField.activeFocus ? 0.7 : 0.2
                        Behavior on opacity {
                            NumberAnimation {
                                duration: Motion.standard
                                easing.type: Motion.easeStandard
                            }
                        }
                    }
                }

                Rectangle {
                    id: addBtn
                    anchors.verticalCenter: parent.verticalCenter
                    width: 28 * root.s
                    height: 28 * root.s
                    radius: Motion.rSmall * root.s
                    readonly property bool armed: editor.titleVal.trim().length > 0 && !Events.saving
                    color: addArea.containsMouse && armed ? Qt.alpha(Theme.vermLit, 0.22) : (armed ? Qt.alpha(Theme.vermLit, 0.12) : Theme.frameBg)
                    border.width: 1
                    border.color: armed ? Qt.alpha(Theme.vermLit, 0.5) : Theme.frameBorder
                    Behavior on color {
                        ColorAnimation {
                            duration: Motion.fast
                        }
                    }

                    Text {
                        anchors.centerIn: parent
                        text: "+"
                        color: addBtn.armed ? Theme.vermLit : Theme.iconDim
                        font.family: Theme.font
                        font.pixelSize: 18 * root.s
                        font.weight: Font.Medium
                    }

                    MouseArea {
                        id: addArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: editor.commit()
                    }
                }
            }

            SettingsSeg {
                s: root.s
                options: [
                    {
                        label: "All day",
                        value: "allday"
                    },
                    {
                        label: "Timed",
                        value: "timed"
                    }
                ]
                value: editor.mode
                onPicked: v => editor.mode = v
            }

            Row {
                width: parent.width
                spacing: 8 * root.s
                visible: editor.mode === "timed"

                Item {
                    width: (parent.width - 8 * root.s) / 2
                    height: 26 * root.s

                    TextField {
                        id: startField
                        anchors.fill: parent
                        background: null
                        padding: 0
                        leftPadding: 2 * root.s
                        verticalAlignment: TextInput.AlignVCenter
                        color: Theme.cream
                        font.family: Theme.font
                        font.pixelSize: 13 * root.s
                        font.features: {
                            "tnum": 1
                        }
                        placeholderText: "09:00"
                        placeholderTextColor: Theme.faint
                        inputMethodHints: Qt.ImhPreferNumbers
                        selectByMouse: true
                        selectionColor: Theme.verm
                        onTextChanged: editor.startVal = text
                        Keys.onReturnPressed: editor.commit()
                    }
                    Rectangle {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 1
                        color: Theme.faint
                        opacity: startField.activeFocus ? 0.7 : 0.2
                        Behavior on opacity {
                            NumberAnimation {
                                duration: Motion.standard
                                easing.type: Motion.easeStandard
                            }
                        }
                    }
                }

                Item {
                    width: (parent.width - 8 * root.s) / 2
                    height: 26 * root.s

                    TextField {
                        id: endField
                        anchors.fill: parent
                        background: null
                        padding: 0
                        leftPadding: 2 * root.s
                        verticalAlignment: TextInput.AlignVCenter
                        color: Theme.cream
                        font.family: Theme.font
                        font.pixelSize: 13 * root.s
                        font.features: {
                            "tnum": 1
                        }
                        placeholderText: "until"
                        placeholderTextColor: Theme.faint
                        inputMethodHints: Qt.ImhPreferNumbers
                        selectByMouse: true
                        selectionColor: Theme.verm
                        onTextChanged: editor.endVal = text
                        Keys.onReturnPressed: editor.commit()
                    }
                    Rectangle {
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        height: 1
                        color: Theme.faint
                        opacity: endField.activeFocus ? 0.7 : 0.2
                        Behavior on opacity {
                            NumberAnimation {
                                duration: Motion.standard
                                easing.type: Motion.easeStandard
                            }
                        }
                    }
                }
            }

            SettingsSeg {
                s: root.s
                options: [
                    {
                        label: "Once",
                        value: ""
                    },
                    {
                        label: "Weekly",
                        value: "week"
                    },
                    {
                        label: "Monthly",
                        value: "month"
                    },
                    {
                        label: "Yearly",
                        value: "year"
                    }
                ]
                value: editor.recur
                onPicked: v => {
                    editor.recurManual = true;
                    editor.recur = v;
                    if (v !== "") {
                        root.selEndDate = "";
                        root.pickingEnd = false;
                    }
                }
            }

            /** Which Proton calendar the add goes to; shown once there is a choice. */
            SettingsSeg {
                s: root.s
                visible: Events.calendars.length > 1
                options: Events.calendars.map(function (c) {
                    return {
                        label: c.name,
                        value: c.id
                    };
                })
                value: editor.calPicked
                onPicked: v => editor.cal = v
            }

            /**
             * Span control: the chip shows the day or range, the button arms the
             * grid so the next day click closes a span (the under-grid hint and
             * range tint guide it), and ✕ drops a set span back to a single day.
             * Hidden for a recurring entry, which is a single repeating day.
             */
            Row {
                width: parent.width
                spacing: 8 * root.s
                visible: editor.recur === ""

                Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width - extendBtn.width - clearSpan.width - 16 * root.s
                    height: 28 * root.s
                    radius: Motion.rSmall * root.s
                    color: Theme.frameBg
                    border.width: 1
                    border.color: Theme.frameBorder

                    Row {
                        anchors.left: parent.left
                        anchors.leftMargin: 9 * root.s
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 7 * root.s

                        Rectangle {
                            anchors.verticalCenter: parent.verticalCenter
                            width: 9 * root.s
                            height: 9 * root.s
                            radius: 3 * root.s
                            color: Theme.flameGlow
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: editor.spanLabel
                            color: root.selEndDate.length > 0 ? Theme.cream : Theme.subtle
                            font.family: Theme.font
                            font.pixelSize: 11 * root.s
                            font.weight: Font.Medium
                            font.features: {
                                "tnum": 1
                            }
                        }
                    }
                }

                Rectangle {
                    id: extendBtn
                    anchors.verticalCenter: parent.verticalCenter
                    readonly property bool armed: root.pickingEnd
                    width: extendLabel.implicitWidth + 18 * root.s
                    height: 28 * root.s
                    radius: Motion.rSmall * root.s
                    color: armed ? Qt.alpha(Theme.vermLit, 0.14) : Theme.frameBg
                    border.width: 1
                    border.color: armed ? Qt.alpha(Theme.vermLit, 0.5) : Theme.frameBorder
                    Behavior on color {
                        ColorAnimation {
                            duration: Motion.fast
                        }
                    }

                    Text {
                        id: extendLabel
                        anchors.centerIn: parent
                        text: root.pickingEnd ? "pick…" : (root.selEndDate.length > 0 ? "edit" : "+ days")
                        color: extendBtn.armed ? Theme.vermLit : Theme.dim
                        font.family: Theme.font
                        font.pixelSize: 10.5 * root.s
                        font.weight: Font.Bold
                        font.letterSpacing: 0.3 * root.s
                    }

                    MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: {
                            if (root.pickingEnd) {
                                root.pickingEnd = false;
                                root.hoverDay = 0;
                            } else {
                                root.selEndDate = "";
                                root.pickingEnd = true;
                            }
                        }
                    }
                }

                Item {
                    id: clearSpan
                    anchors.verticalCenter: parent.verticalCenter
                    width: visible ? 16 * root.s : 0
                    height: 16 * root.s
                    visible: root.selEndDate.length > 0 && !root.pickingEnd

                    GlyphIcon {
                        anchors.fill: parent
                        name: "close"
                        color: clearArea.containsMouse ? Theme.vermLit : Theme.iconDim
                        stroke: 1.6
                    }
                    MouseArea {
                        id: clearArea
                        anchors.fill: parent
                        anchors.margins: -5 * root.s
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.selEndDate = ""
                    }
                }
            }
        }
    }
}
