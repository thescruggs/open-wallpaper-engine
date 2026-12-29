// SPDX-License-Identifier: GPL-3.0-or-later
import QtQml

// Test stand-in for the C++ type; only the enum is read through the type.
// Keep the values in step with src/workshopclient.h.
QtObject {
    enum AuthState { Unknown, WorkerUnavailable, SignedOut, Starting, AwaitingScan,
                     AwaitingConfirmation, SignedIn, Failed }
}
