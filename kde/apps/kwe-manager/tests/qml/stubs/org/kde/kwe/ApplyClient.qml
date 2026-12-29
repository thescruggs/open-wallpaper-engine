// SPDX-License-Identifier: GPL-3.0-or-later
import QtQml

// Test stand-in for the C++ type; only the enum is read through the type.
// Keep the values in step with src/applyclient.h.
QtObject {
    enum State { Idle, ListingOutputs, Applying, Restoring, Applied, Failed }
}
