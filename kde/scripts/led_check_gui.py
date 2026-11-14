#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""LED check window: light each channel of an OpenRGB device and adjust its
LED count while watching the strips.

Started by scripts/led-check.sh, which builds the back end
(crates/kwe-openrgb/examples/led_bench.rs) and passes its path:

    led_check_gui.py --tool PATH [--] [led_bench arguments...]

The window only sends commands to that back end over stdin and shows the
state it reports on stdout; it never talks to OpenRGB itself.
"""

import json
import sys

try:
    from PySide6.QtCore import QProcess, Qt, QTimer
    from PySide6.QtWidgets import (
        QApplication, QCheckBox, QGridLayout, QHBoxLayout, QLabel,
        QMessageBox, QPushButton, QScrollArea, QSlider, QSpinBox,
        QVBoxLayout, QWidget,
    )
except ImportError:  # same API for what is used here
    from PyQt6.QtCore import QProcess, Qt, QTimer
    from PyQt6.QtWidgets import (
        QApplication, QCheckBox, QGridLayout, QHBoxLayout, QLabel,
        QMessageBox, QPushButton, QScrollArea, QSlider, QSpinBox,
        QVBoxLayout, QWidget,
    )

SIZE_DEBOUNCE_MS = 180
STOP_WAIT_MS = 8000


class Row:
    """Widgets of one channel."""

    def __init__(self, window, zone):
        self.index = zone["index"]
        self.resizable = zone["min"] < zone["max"]
        self.start = zone["start"]
        self.pending = None  # size typed but not sent yet

        self.lit = QCheckBox(zone["name"] or f"Zone {self.index + 1}")
        self.lit.setToolTip("Light this channel: white, first LED red, last LED green")
        self.lit.toggled.connect(lambda on: window.set_lit(self, on))

        self.minus10 = QPushButton("−10")
        self.minus = QPushButton("−")
        self.count = QSpinBox()
        self.count.setRange(zone["min"], zone["max"])
        self.count.setAccelerated(True)
        self.count.setKeyboardTracking(False)
        self.count.setAccessibleName(f"LED count of {self.lit.text()}")
        self.plus = QPushButton("+")
        self.plus10 = QPushButton("+10")
        for button, step in ((self.minus10, -10), (self.minus, -1),
                             (self.plus, 1), (self.plus10, 10)):
            button.setFixedWidth(48)
            button.setAutoRepeat(True)
            button.setAccessibleName(f"{button.text()} LEDs on {self.lit.text()}")
            button.clicked.connect(
                lambda _=False, s=step: self.count.setValue(self.count.value() + s))
        self.count.valueChanged.connect(lambda value: window.size_changed(self, value))

        self.note = QLabel()
        self.note.setMinimumWidth(170)
        self.timer = QTimer()
        self.timer.setSingleShot(True)
        self.timer.setInterval(SIZE_DEBOUNCE_MS)
        self.timer.timeout.connect(lambda: window.send_size(self))

        for widget in (self.minus10, self.minus, self.count, self.plus, self.plus10):
            widget.setEnabled(self.resizable)
        self.apply(zone)

    def widgets(self):
        return (self.lit, self.minus10, self.minus, self.count,
                self.plus, self.plus10, self.note)

    def apply(self, zone):
        """Shows the back end's state without echoing it back as edits."""
        self.lit.blockSignals(True)
        self.lit.setChecked(zone["on"])
        self.lit.blockSignals(False)
        if self.pending is None and not self.count.hasFocus():
            self.count.blockSignals(True)
            self.count.setValue(zone["leds"])
            self.count.blockSignals(False)
        if not self.resizable:
            self.note.setText(f"fixed size ({zone['leds']})")
        elif zone["leds"] != self.start:
            self.note.setText(f"was {self.start} at start")
        else:
            self.note.setText(f"range {zone['min']}–{zone['max']}")


class Window(QWidget):
    def __init__(self, tool, tool_args):
        super().__init__()
        self.setWindowTitle("KWE LED check")
        self.rows = {}
        self.closing = False
        self.buffer = b""

        self.title = QLabel("Connecting to OpenRGB …")
        font = self.title.font()
        font.setBold(True)
        self.title.setFont(font)
        hint = QLabel(
            "Tick a channel to light it: white, FIRST LED red, LAST LED green.\n"
            "Raise the count until the green LED is no longer visible, then go "
            "back until it is: that is the real LED count. Each change is "
            "applied in OpenRGB at once.")
        hint.setWordWrap(True)

        self.solo = QCheckBox("One channel at a time")
        self.solo.setChecked(True)
        self.solo.setToolTip("Lighting a channel switches the others off")
        all_on = QPushButton("All on")
        all_off = QPushButton("All off")
        all_on.clicked.connect(lambda: self.set_all(True))
        all_off.clicked.connect(lambda: self.send({"cmd": "all", "on": False}))
        self.level = QSlider(Qt.Orientation.Horizontal)
        self.level.setRange(8, 255)
        self.level.setValue(64)
        self.level.setFixedWidth(160)
        self.level.setAccessibleName("Brightness of the test pattern")
        self.level.sliderReleased.connect(
            lambda: self.send({"cmd": "level", "value": self.level.value()}))
        revert = QPushButton("Revert counts")
        revert.setToolTip("Put every channel back to the count it had when this window opened")
        revert.clicked.connect(self.revert)

        top = QHBoxLayout()
        for widget in (self.solo, all_on, all_off):
            top.addWidget(widget)
        top.addSpacing(16)
        top.addWidget(QLabel("Brightness"))
        top.addWidget(self.level)
        top.addStretch(1)
        top.addWidget(revert)

        self.grid = QGridLayout()
        self.grid.setColumnStretch(6, 1)
        holder = QWidget()
        rows = QVBoxLayout(holder)
        rows.addLayout(self.grid)
        rows.addStretch(1)
        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setWidget(holder)

        self.status = QLabel()
        self.status.setWordWrap(True)

        layout = QVBoxLayout(self)
        layout.addWidget(self.title)
        layout.addWidget(hint)
        layout.addLayout(top)
        layout.addWidget(scroll, 1)
        layout.addWidget(self.status)
        self.resize(760, 640)

        self.process = QProcess(self)
        self.process.setProcessChannelMode(QProcess.ProcessChannelMode.SeparateChannels)
        self.process.readyReadStandardOutput.connect(self.read_events)
        self.process.finished.connect(self.back_end_finished)
        self.process.errorOccurred.connect(self.back_end_error)
        self.process.start(tool, tool_args)

    # ---- back end ---------------------------------------------------------

    def send(self, command):
        if self.process.state() != QProcess.ProcessState.Running:
            return
        self.process.write((json.dumps(command) + "\n").encode())

    def read_events(self):
        self.buffer += bytes(self.process.readAllStandardOutput())
        while b"\n" in self.buffer:
            line, self.buffer = self.buffer.split(b"\n", 1)
            try:
                event = json.loads(line)
            except ValueError:
                continue
            kind = event.get("event")
            if kind in ("ready", "state"):
                self.show_state(event)
                if kind == "ready":
                    self.status.setText("")
            elif kind == "error":
                self.status.setText("⚠ " + str(event.get("text", "")))
            elif kind == "bye" and not event.get("restored", True):
                self.status.setText("⚠ The device's previous lighting mode could not be restored.")

    def show_state(self, event):
        self.title.setText(event.get("device", ""))
        self.level.blockSignals(True)
        if not self.level.isSliderDown():
            self.level.setValue(int(event.get("level", 64)))
        self.level.blockSignals(False)
        for zone in event.get("zones", []):
            row = self.rows.get(zone["index"])
            if row is None:
                row = Row(self, zone)
                self.rows[zone["index"]] = row
                for column, widget in enumerate(row.widgets()):
                    self.grid.addWidget(widget, len(self.rows) - 1, column)
            else:
                row.apply(zone)

    def back_end_finished(self, code, _status):
        if self.closing:
            return
        text = bytes(self.process.readAllStandardError()).decode(errors="replace").strip()
        reason = {3: "OpenRGB's SDK server is not running. Start OpenRGB and "
                     "its SDK server (SDK Server tab → Start Server)."}.get(
            code, self.status.text() or text or f"The back end stopped (exit {code}).")
        self.title.setText("Not connected")
        self.status.setText("⚠ " + reason)
        for row in self.rows.values():
            for widget in row.widgets():
                widget.setEnabled(False)

    def back_end_error(self, _error):
        if not self.closing and self.process.state() == QProcess.ProcessState.NotRunning:
            self.status.setText("⚠ Could not start the back end: " + self.process.errorString())

    # ---- user actions -----------------------------------------------------

    def set_lit(self, row, on):
        if on and self.solo.isChecked():
            self.send({"cmd": "all", "on": False})
        self.send({"cmd": "lit", "zone": row.index, "on": on})

    def set_all(self, on):
        self.solo.setChecked(False)
        self.send({"cmd": "all", "on": on})

    def size_changed(self, row, value):
        row.pending = value
        row.timer.start()

    def send_size(self, row):
        if row.pending is None:
            return
        value, row.pending = row.pending, None
        self.send({"cmd": "size", "zone": row.index, "leds": value})

    def revert(self):
        answer = QMessageBox.question(
            self, "Revert counts",
            "Put every channel back to the LED count it had when this window opened?")
        if answer == QMessageBox.StandardButton.Yes:
            for row in self.rows.values():
                row.timer.stop()
                row.pending = None
            self.send({"cmd": "revert"})

    def closeEvent(self, event):
        # Send what is still pending, then let the back end switch the
        # strips off and restore the device's previous mode.
        self.closing = True
        for row in self.rows.values():
            row.timer.stop()
            self.send_size(row)
        if self.process.state() == QProcess.ProcessState.Running:
            self.send({"cmd": "quit"})
            self.process.closeWriteChannel()
            if not self.process.waitForFinished(STOP_WAIT_MS):
                self.process.terminate()  # SIGTERM: it still restores
                self.process.waitForFinished(STOP_WAIT_MS)
        event.accept()


def main():
    argv = sys.argv[1:]
    if len(argv) < 2 or argv[0] != "--tool":
        print(__doc__, file=sys.stderr)
        return 2
    tool, tool_args = argv[1], [a for a in argv[2:] if a != "--"]
    app = QApplication(sys.argv[:1])
    window = Window(tool, tool_args)
    window.show()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
