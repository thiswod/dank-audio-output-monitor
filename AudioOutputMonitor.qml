import QtQuick
import Quickshell.Io
import qs.Common
import qs.Widgets
import qs.Modules.Plugins
import qs.DCommon.Widgets

PluginComponent {
    id: root

    layerNamespacePlugin: "audio-output-monitor"
    property var streams: []
    property int activeCount: 0
    property bool pactlAvailable: true
    property bool refreshPending: false
    property double currentTime: Date.now()
    property var nodeStreamKeys: ({})
    property var candidateStreams: ({})
    property var activityProbes: ({})

    function requestRefresh() {
        if (snapshotProcess.running) {
            refreshPending = true;
            return;
        }
        snapshotProcess.running = true;
    }

    function applicationName(properties) {
        const binary = String(properties["application.process.binary"] || "").toLowerCase();
        const applicationId = String(properties["application.id"] || "").toLowerCase();
        const aliases = {
            "steamwebhelper": "Steam",
            "steam": "Steam",
            "qqmusic": "QQ Music",
            "qq": "QQ",
            "msedge": "Microsoft Edge",
            "google-chrome": "Google Chrome",
            "google-chrome-stable": "Google Chrome",
            "wechat": "WeChat",
            "wechatappex": "WeChat",
            "wxplayer": "WeChat",
            "deepchat.bin": "DeepChat",
            "kiro": "Kiro"
        };
        const idAliases = {
            "org.valvesoftware.steam": "Steam",
            "com.tencent.qqmusic": "QQ Music",
            "com.tencent.qq": "QQ",
            "com.tencent.wechat": "WeChat",
            "com.microsoft.edge": "Microsoft Edge"
        };

        return idAliases[applicationId] || aliases[binary] || properties["application.name"] || properties["node.name"] || properties["device.description"] || binary || "Unknown application";
    }

    function updateStreams(output) {
        let snapshot;
        try {
            snapshot = JSON.parse(output || "[]");
            pactlAvailable = true;
        } catch (error) {
            console.warn("AudioOutputMonitor: invalid pactl output:", error);
            return;
        }

        const next = streams.map(stream => Object.assign({}, stream));
        for (const item of snapshot) {
            const properties = item.properties || {};
            const pid = properties["application.process.id"] || "";
            const application = applicationName(properties);
            const key = application + "\u0000" + pid;
            const index = next.findIndex(stream => stream.key === key);
            if (index >= 0)
                next[index].muted = Boolean(item.mute);
        }

        next.sort((a, b) => {
            if (a.active !== b.active)
                return a.active ? -1 : 1;
            return b.lastSeen - a.lastSeen;
        });
        streams = next.slice(0, 30);
        activeCount = streams.filter(stream => stream.active).length;
    }

    function clearHistory() {
        streams = streams.filter(stream => stream.active);
    }

    function recordStream(properties, nodeId) {
        const now = Date.now();
        const pid = properties["application.process.id"] || "";
        const binary = properties["application.process.binary"] || "";
        const application = applicationName(properties);
        const media = properties["media.name"] || properties["media.role"] || "Audio stream";
        const key = application + "\u0000" + pid;
        const next = streams.map(stream => Object.assign({}, stream));
        const index = next.findIndex(stream => stream.key === key);
        const detected = {
            key: key,
            application: application,
            binary: binary,
            pid: pid,
            media: media,
            active: true,
            muted: false,
            lastSeen: now,
            lifecycleChangedAt: now,
            nodeIds: nodeId ? [nodeId] : []
        };

        if (index >= 0) {
            const nodeIds = next[index].nodeIds || [];
            if (nodeId && nodeIds.indexOf(nodeId) < 0)
                nodeIds.push(nodeId);
            detected.nodeIds = nodeIds;
            next[index] = Object.assign(next[index], detected);
        } else {
            next.unshift(detected);
        }
        if (nodeId) {
            const keys = Object.assign({}, nodeStreamKeys);
            keys[nodeId] = key;
            nodeStreamKeys = keys;
        }
        streams = next.slice(0, 30);
        activeCount = streams.filter(stream => stream.active).length;
    }

    function deactivateStreamNode(nodeId) {
        const key = nodeStreamKeys[nodeId];
        if (!key)
            return;

        const now = Date.now();
        const next = streams.map(stream => Object.assign({}, stream));
        const index = next.findIndex(stream => stream.key === key);
        if (index < 0)
            return;

        next[index].nodeIds = (next[index].nodeIds || []).filter(id => id !== nodeId);
        if (next[index].nodeIds.length === 0) {
            next[index].active = false;
            next[index].lastSeen = now;
            next[index].lifecycleChangedAt = now;
        }
        streams = next;
        activeCount = streams.filter(stream => stream.active).length;
    }

    function handleActivity(nodeId, active) {
        if (active) {
            const candidate = candidateStreams[nodeId];
            if (candidate)
                recordStream(candidate, nodeId);
        } else {
            deactivateStreamNode(nodeId);
        }
    }

    function removeStreamNode(nodeId) {
        deactivateStreamNode(nodeId);

        const keys = Object.assign({}, nodeStreamKeys);
        delete keys[nodeId];
        nodeStreamKeys = keys;

        const candidates = Object.assign({}, candidateStreams);
        delete candidates[nodeId];
        candidateStreams = candidates;

        const probes = Object.assign({}, activityProbes);
        const probe = probes[nodeId];
        delete probes[nodeId];
        activityProbes = probes;
        if (probe)
            probe.running = false;
    }

    function probeExited(nodeId) {
        deactivateStreamNode(nodeId);

        const candidates = Object.assign({}, candidateStreams);
        delete candidates[nodeId];
        candidateStreams = candidates;

        const probes = Object.assign({}, activityProbes);
        delete probes[nodeId];
        activityProbes = probes;
    }

    function startActivityProbe(nodeId, properties) {
        const streamIndex = properties["object.serial"] || "";
        if (!nodeId || !streamIndex)
            return;

        const candidates = Object.assign({}, candidateStreams);
        candidates[nodeId] = properties;
        candidateStreams = candidates;

        const probe = activityProbeComponent.createObject(root, {
            nodeId: nodeId,
            streamIndex: streamIndex
        });
        const probes = Object.assign({}, activityProbes);
        probes[nodeId] = probe;
        activityProbes = probes;
        probe.running = true;
    }

    function processPipeWireEvent(event) {
        const idMatch = event.match(/^\s*id:\s*(\d+)/m);
        const nodeId = idMatch ? idMatch[1] : "";
        if (event.indexOf("removed:") === 0) {
            removeStreamNode(nodeId);
            return;
        }
        if (event.indexOf("added:") !== 0 || event.indexOf("PipeWire:Interface:Node") < 0 || event.indexOf("media.class = \"Stream/Output/Audio\"") < 0)
            return;

        const properties = {};
        for (const line of event.split("\n")) {
            const match = line.match(/^\s*([\w.-]+)\s*=\s*"(.*)"\s*$/);
            if (match)
                properties[match[1]] = match[2];
        }
        startActivityProbe(nodeId, properties);
    }

    function timeText(timestamp) {
        if (!timestamp)
            return "";
        const elapsed = Math.max(0, Math.floor((currentTime - timestamp) / 1000));
        if (elapsed < 5)
            return "just now";
        if (elapsed < 60)
            return elapsed + "s ago";
        if (elapsed < 3600)
            return Math.floor(elapsed / 60) + "m ago";
        return Qt.formatDateTime(new Date(timestamp), "HH:mm:ss");
    }

    Process {
        id: snapshotProcess
        command: ["pactl", "-f", "json", "list", "sink-inputs"]

        stdout: StdioCollector {
            onStreamFinished: root.updateStreams(text)
        }

        onExited: exitCode => {
            if (exitCode !== 0)
                root.pactlAvailable = false;
            if (root.refreshPending) {
                root.refreshPending = false;
                Qt.callLater(root.requestRefresh);
            }
        }
    }

    Component {
        id: activityProbeComponent

        Process {
            id: probe
            property string nodeId: ""
            property string streamIndex: ""

            command: ["python3", "-c", "import signal,struct,subprocess,sys,time\nidx=sys.argv[1]\np=subprocess.Popen(['parec','--raw','--format=s16le','--channels=1','--rate=8000','--latency-msec=50','--monitor-stream='+idx],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)\ndef stop(*_):\n p.terminate();sys.exit(0)\nsignal.signal(signal.SIGTERM,stop)\nsignal.signal(signal.SIGINT,stop)\nactive=False\nsilent=time.monotonic()\nwhile True:\n data=p.stdout.read(800)\n if not data: break\n samples=struct.unpack('<%dh'%(len(data)//2),data)\n loud=max(map(abs,samples),default=0)>160\n now=time.monotonic()\n if loud:\n  silent=now\n  if not active:\n   active=True;print('1',flush=True)\n elif active and now-silent>=0.75:\n  active=False;print('0',flush=True)\nif active: print('0',flush=True)\np.terminate()", streamIndex]

            stdout: SplitParser {
                splitMarker: "\n"
                onRead: data => root.handleActivity(probe.nodeId, data.trim() === "1")
            }

            onExited: {
                root.probeExited(nodeId);
                destroy();
            }
        }
    }

    Process {
        id: eventProcess
        running: true
        command: ["pw-mon", "-N", "-a", "-p"]

        stdout: SplitParser {
            splitMarker: "\n\n"
            onRead: data => root.processPipeWireEvent(data)
        }

        onExited: eventRestartTimer.restart()
    }

    Timer {
        id: eventRestartTimer
        interval: 2000
        onTriggered: eventProcess.running = true
    }

    Timer {
        interval: 3000
        running: true
        repeat: true
        onTriggered: root.requestRefresh()
    }

    Timer {
        interval: 1000
        running: true
        repeat: true
        onTriggered: root.currentTime = Date.now()
    }

    Component.onCompleted: requestRefresh()

    horizontalBarPill: Component {
        Row {
            spacing: Theme.spacingXS

            DIcon {
                name: root.activeCount > 0 ? "graphic_eq" : "volume_up"
                color: root.activeCount > 0 ? Theme.primary : Theme.surfaceVariantText
                size: root.iconSize
                anchors.verticalCenter: parent.verticalCenter
            }

            StyledText {
                text: root.activeCount > 0 ? String(root.activeCount) : "Audio"
                color: root.activeCount > 0 ? Theme.primary : Theme.surfaceVariantText
                font.pixelSize: Theme.fontSizeMedium
                anchors.verticalCenter: parent.verticalCenter
            }
        }
    }

    verticalBarPill: Component {
        Column {
            spacing: Theme.spacingXS

            DIcon {
                name: root.activeCount > 0 ? "graphic_eq" : "volume_up"
                color: root.activeCount > 0 ? Theme.primary : Theme.surfaceVariantText
                size: root.iconSize
                anchors.horizontalCenter: parent.horizontalCenter
            }

            StyledText {
                text: String(root.activeCount)
                color: root.activeCount > 0 ? Theme.primary : Theme.surfaceVariantText
                font.pixelSize: Theme.fontSizeSmall
                anchors.horizontalCenter: parent.horizontalCenter
            }
        }
    }

    popoutContent: Component {
        PopoutComponent {
            id: popout
            headerText: "Audio output"
            detailsText: root.activeCount > 0 ? root.activeCount + " active output application(s)" : "No application is currently outputting audio"
            showCloseButton: true

            Row {
                width: parent.width
                height: 34
                spacing: Theme.spacingS

                StyledText {
                    width: parent.width - refreshButton.width - clearButton.width - parent.spacing * 2
                    text: root.pactlAvailable ? "Recent activity is retained until cleared" : "pactl is unavailable"
                    color: root.pactlAvailable ? Theme.surfaceVariantText : Theme.error
                    font.pixelSize: Theme.fontSizeSmall
                    anchors.verticalCenter: parent.verticalCenter
                }

                StyledRect {
                    id: refreshButton
                    width: 32
                    height: 32
                    radius: 16
                    color: refreshArea.containsMouse ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh

                    DIcon {
                        anchors.centerIn: parent
                        name: "refresh"
                        size: Theme.iconSize - 4
                        color: Theme.surfaceText
                    }

                    MouseArea {
                        id: refreshArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.requestRefresh()
                    }
                }

                StyledRect {
                    id: clearButton
                    width: 32
                    height: 32
                    radius: 16
                    color: clearArea.containsMouse ? Theme.errorHover : Theme.surfaceContainerHigh

                    DIcon {
                        anchors.centerIn: parent
                        name: "delete_sweep"
                        size: Theme.iconSize - 4
                        color: clearArea.containsMouse ? Theme.error : Theme.surfaceText
                    }

                    MouseArea {
                        id: clearArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.clearHistory()
                    }
                }
            }

            Item {
                width: parent.width
                height: root.popoutHeight - popout.headerHeight - popout.detailsHeight - 34

                StyledText {
                    anchors.centerIn: parent
                    visible: root.streams.length === 0
                    text: "No audio output activity recorded"
                    color: Theme.surfaceVariantText
                    font.pixelSize: Theme.fontSizeMedium
                }

                ListView {
                    anchors.fill: parent
                    clip: true
                    spacing: Theme.spacingXS
                    model: root.streams

                    delegate: StyledRect {
                        required property var modelData
                        width: ListView.view.width
                        height: 72
                        radius: Theme.cornerRadius
                        color: modelData.active ? Theme.primaryContainer : Theme.surfaceContainerHigh

                        Rectangle {
                            id: statusDot
                            anchors.left: parent.left
                            anchors.leftMargin: Theme.spacingM
                            anchors.verticalCenter: parent.verticalCenter
                            width: 10
                            height: 10
                            radius: 5
                            color: modelData.active ? Theme.primary : Theme.outline
                        }

                        Column {
                            anchors.left: statusDot.right
                            anchors.leftMargin: Theme.spacingM
                            anchors.right: stateLabel.left
                            anchors.rightMargin: Theme.spacingM
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 3

                            StyledText {
                                width: parent.width
                                text: modelData.application
                                color: Theme.surfaceText
                                font.pixelSize: Theme.fontSizeMedium
                                font.weight: Font.DemiBold
                                elide: Text.ElideRight
                            }

                            StyledText {
                                width: parent.width
                                text: modelData.media
                                color: Theme.surfaceVariantText
                                font.pixelSize: Theme.fontSizeSmall
                                elide: Text.ElideRight
                            }

                            StyledText {
                                width: parent.width
                                text: (modelData.pid ? "PID " + modelData.pid : modelData.binary) + (modelData.muted ? "  ·  muted" : "")
                                color: Theme.surfaceVariantText
                                font.pixelSize: Theme.fontSizeSmall
                                elide: Text.ElideRight
                            }
                        }

                        StyledText {
                            id: stateLabel
                            anchors.right: parent.right
                            anchors.rightMargin: Theme.spacingM
                            anchors.verticalCenter: parent.verticalCenter
                            text: modelData.active ? "ACTIVE" : root.timeText(modelData.lastSeen)
                            color: modelData.active ? Theme.primary : Theme.surfaceVariantText
                            font.pixelSize: Theme.fontSizeSmall
                            font.weight: modelData.active ? Font.Bold : Font.Normal
                        }
                    }
                }
            }
        }
    }

    popoutWidth: 440
    popoutHeight: 470
}
