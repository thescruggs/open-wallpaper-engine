// SPDX-License-Identifier: GPL-3.0-or-later
import QtQml

// Test stand-in for the C++ type; only the enum is read through the type.
// Keep the values in step with src/packageinstaller.h.
QtObject {
    enum State { Unavailable, Ready, Installed, SafeMode, Failed }
}
