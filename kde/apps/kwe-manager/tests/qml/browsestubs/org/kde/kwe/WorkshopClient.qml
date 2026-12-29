// SPDX-License-Identifier: GPL-3.0-or-later
// Test stand-in for the C++ type: only its enum (tst_workshopbrowse.qml).
import QtQml

QtObject {
    enum AuthState {
        Unknown,
        WorkerUnavailable,
        SignedOut,
        Starting,
        AwaitingScan,
        AwaitingConfirmation,
        SignedIn,
        Failed
    }
}
