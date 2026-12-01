// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// Captures only a freshly completed state for the offered Dolphin boot.
struct ICubeSaveStateMinter {
  var saveSnapshot: @Sendable (Int, String?, UInt64) async -> SaveStateCompletedSnapshot? = { slot, gameID, session in
    await SaveStateService.saveSlotSnapshotAsync(slot, expectedGameID: gameID, expectedSessionIdentifier: session)
  }

  func snapshot(gameID: String?, boot: UInt64) async -> URL? {
    // Slot 99 is reserved for handoff and is outside the user-visible range.
    guard let state = await saveSnapshot(99, gameID, boot),
          state.sessionIdentifier == boot, state.gameID == gameID else { return nil }
    return URL(fileURLWithPath: state.filePath)
  }
}
