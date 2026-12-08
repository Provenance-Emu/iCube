// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// What drives a Shake, Tilt or Swing control, pushed from its row on the player screen: the
/// controller's own motion, a captured button, or nothing. A list where each choice is one row and
/// only selecting a row acts, so moving focus over "Press a button…" never arms a capture. Its own
/// host, as `ProfileListView` is: it pops itself after a pick.
struct MotionChoiceListView: View {
  let title: String
  /// Builds the rows; the closure it is given closes this list.
  let model: (_ onPick: @escaping () -> Void) -> MenuModel

  @Environment(\.dismiss) private var dismiss

  init(title: String, model: @escaping (_ onPick: @escaping () -> Void) -> MenuModel) {
    self.title = title
    self.model = model
  }

  var body: some View {
    MenuScreen(model: model { dismiss() }, style: .list, onBack: { dismiss() })
      .navigationTitle(title)
  }
}
