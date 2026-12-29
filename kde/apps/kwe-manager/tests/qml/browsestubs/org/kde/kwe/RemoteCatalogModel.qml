// SPDX-License-Identifier: GPL-3.0-or-later
// Test stand-in for the C++ type: only its enum (tst_workshopbrowse.qml).
import QtQml

QtObject {
    enum State { Idle, Loading, Ready, Empty, Offline, SignedOut, RateLimited, Failed }
}
