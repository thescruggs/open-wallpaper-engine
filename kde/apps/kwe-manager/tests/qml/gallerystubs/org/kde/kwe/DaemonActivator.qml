// SPDX-License-Identifier: GPL-3.0-or-later
import QtQml

// Test stand-in for the C++ type; only the enum is read through the type.
// Keep the values in step with src/daemonactivator.h.
QtObject {
    enum State { Unknown, Running, Activating, Failed }
}
