// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// One row of a Wii Remote's mapping as the core holds it.
struct SourceRowState: Equatable {
  /// The raw expression, "" when unbound.
  var expression: String
  /// The expression resolves to an input of a connected device.
  var bindsInput: Bool
}

/// The mapping reads and writes `SourceBindingReconciler` makes, behind a seam for tests.
protocol SourceBindingWriting {
  /// The rows that exist on this 1-based Wii Remote. A row missing from the answer is skipped, and
  /// what the ledger says about it is kept (the config is not loaded yet).
  func rowStates(_ rows: [SourceRow], wiimote: Int) -> [SourceRow: SourceRowState]
  /// Writes every row in one pass and saves once.
  func write(_ rows: [SourceRow: String], wiimote: Int)
  /// `IMUIR/Enabled`.
  func isIMUPointerEnabled(wiimote: Int) -> Bool
  func setIMUPointerEnabled(_ enabled: Bool, wiimote: Int)
}

/// What the app wrote, per Wii Remote and row, and what the row held before. The ownership rule
/// rests on it: a row is the app's only while it still holds exactly `written`.
struct SourceBindingLedger: Codable, Equatable {
  struct Entry: Codable, Equatable {
    var written: String
    /// Put back when the app's binding is removed.
    var previous: String
  }

  struct Flag: Codable, Equatable {
    var written: Bool
    var previous: Bool
  }

  /// Wii Remote (as text) to `SourceRow.key` to entry.
  var rows: [String: [String: Entry]] = [:]
  /// Wii Remote (as text) to the forced `IMUIR/Enabled`.
  var imuPointer: [String: Flag] = [:]

  var isEmpty: Bool { rows.isEmpty && imuPointer.isEmpty }

  subscript(wiimote: Int, row: SourceRow) -> Entry? {
    get { rows[String(wiimote)]?[row.key] }
    set {
      var slot = rows[String(wiimote)] ?? [:]
      slot[row.key] = newValue
      rows[String(wiimote)] = slot.isEmpty ? nil : slot
    }
  }
}

/// The ledger in `UserDefaults`, as JSON under `wii_source_bindings_v1`.
struct SourceBindingLedgerStore {
  static let defaultsKey = "wii_source_bindings_v1"

  var defaults: UserDefaults = .standard

  func load() -> SourceBindingLedger {
    guard let data = defaults.data(forKey: Self.defaultsKey) else { return SourceBindingLedger() }
    return (try? JSONDecoder().decode(SourceBindingLedger.self, from: data)) ?? SourceBindingLedger()
  }

  func save(_ ledger: SourceBindingLedger) {
    guard !ledger.isEmpty, let data = try? JSONEncoder().encode(ledger) else {
      defaults.removeObject(forKey: Self.defaultsKey)
      return
    }
    defaults.set(data, forKey: Self.defaultsKey)
  }
}

/// What one pass could not do.
struct SourceBindingReport: Equatable {
  /// Roles whose rows hold the user's own binding, per Wii Remote: left alone, and shown as
  /// "Custom binding".
  var customRoles: [Int: Set<InputRole>] = [:]

  func isCustom(_ role: InputRole, wiimote: Int) -> Bool { customRoles[wiimote]?.contains(role) == true }
}

/// Writes each Wii Remote's source bindings into its mapping and removes the ones no longer wanted
/// (input routing redesign, project 1). Replaces the bind and unbind half of `RemotePointerBinding`.
///
/// The ownership rule: the app records every expression it writes, per slot and row, and only ever
/// replaces or removes a row that still holds exactly that. It writes over a row it does not own
/// only when the row is empty, binds nothing (a profile default for sensors the pad lacks), or is
/// the bundled profile's binding for the slot's own device (`SourceBindingPlan.isProfileDefault`);
/// what was there is recorded and put back on removal.
/// Anything else is the user's: left alone and reported as a custom binding. Mirror buttons never
/// replaces: it or-s the phone's button onto what the row holds.
///
/// A mapping stashed with the app's rows in it can come back on another Wii Remote, where this
/// slot's ledger knows nothing of them. A row holding exactly an expression the app is known to
/// have written for that same control (any slot's ledger, or the Siri Remote pointer of earlier
/// builds) is therefore the app's too.
struct SourceBindingReconciler {
  let writer: any SourceBindingWriting
  var store = SourceBindingLedgerStore()

  /// - Parameters:
  ///   - plans: 1-based Wii Remote to its plan; a missing slot gets the empty plan (everything the
  ///     app wrote there is removed).
  ///   - slotDevices: 1-based Wii Remote to its own device, for the profile-default rule.
  @discardableResult
  func reconcile(plans: [Int: SlotBindingPlan], slotDevices: [Int: String] = [:]) -> SourceBindingReport {
    var ledger = store.load()
    let known = Self.knownExpressions(in: ledger)
    var report = SourceBindingReport()
    for wiimote in PlayerSourcesResolver.slots {
      reconcile(
        wiimote: wiimote, plan: plans[wiimote] ?? .empty, ownDevice: slotDevices[wiimote] ?? "", known: known,
        ledger: &ledger, report: &report)
    }
    store.save(ledger)
    return report
  }

  /// Removes everything the app wrote on one Wii Remote, putting back what was there. Run before
  /// the slot's mapping is stashed for its device, so a stash holds only the base mapping: a row of
  /// the app's in a stash would come back later with no record left to remove it by.
  func retire(wiimote: Int) {
    var ledger = store.load()
    var report = SourceBindingReport()
    reconcile(
      wiimote: wiimote, plan: .empty, ownDevice: "", known: Self.knownExpressions(in: ledger), ledger: &ledger,
      report: &report)
    store.save(ledger)
  }

  /// `SourceRow.key` to written expression to what it replaced.
  private static func knownExpressions(in ledger: SourceBindingLedger) -> [String: [String: String]] {
    var known: [String: [String: String]] = [:]
    for (row, expression) in SourceBindingPlan.siriRemotePointerExpressions {
      known[row.key, default: [:]][expression] = ""
    }
    for slot in ledger.rows.values {
      for (key, entry) in slot where !entry.written.isEmpty {
        known[key, default: [:]][entry.written] = entry.previous
      }
    }
    return known
  }

  private func reconcile(
    wiimote: Int, plan: SlotBindingPlan, ownDevice: String, known: [String: [String: String]],
    ledger: inout SourceBindingLedger, report: inout SourceBindingReport
  ) {
    let managed = SourceBindingPlan.managedRows
    let states = writer.rowStates(managed.map(\.row), wiimote: wiimote)
    var writes: [SourceRow: String] = [:]
    for (row, role) in managed {
      guard let state = states[row] else { continue }
      let current = state.expression
      var entry = ledger[wiimote, row]
      // The row no longer holds what the app wrote: the user (or a profile load) changed it.
      if let recorded = entry, recorded.written != current { entry = nil }
      if entry == nil, !current.isEmpty, let previous = known[row.key]?[current] {
        entry = SourceBindingLedger.Entry(written: current, previous: previous)
      }

      switch plan.rows[row] {
      case nil:
        if let entry, entry.previous != current { writes[row] = entry.previous }
        ledger[wiimote, row] = nil
      case .set(let wanted):
        if let entry {
          if wanted != current { writes[row] = wanted }
          ledger[wiimote, row] = SourceBindingLedger.Entry(written: wanted, previous: entry.previous)
        } else if current == wanted {
          // Already there and not known to be the app's: the user's own binding. It does what is
          // wanted, and it is not the app's to remove later.
          ledger[wiimote, row] = nil
        } else if current.isEmpty || !state.bindsInput || SourceBindingPlan.isProfileDefault(current, row: row, ownDevice: ownDevice) {
          writes[row] = wanted
          ledger[wiimote, row] = SourceBindingLedger.Entry(written: wanted, previous: current)
        } else {
          report.customRoles[wiimote, default: []].insert(role)
          ledger[wiimote, row] = nil
        }
      case .mirror(let mirrored):
        // Already there in a row the user edited: nothing to add, and nothing of ours to remove.
        if entry == nil, current.contains(mirrored) {
          ledger[wiimote, row] = nil
          continue
        }
        let base = entry?.previous ?? current
        let wanted = base.isEmpty ? mirrored : "(\(base)) | \(mirrored)"
        if wanted != current { writes[row] = wanted }
        ledger[wiimote, row] = SourceBindingLedger.Entry(written: wanted, previous: base)
      }
    }
    if !writes.isEmpty { writer.write(writes, wiimote: wiimote) }
    // Without its rows the config is not loaded: leave the IMU pointer and its record alone too.
    if !states.isEmpty { reconcileIMUPointer(wiimote: wiimote, wanted: plan.imuPointer, ledger: &ledger) }
  }

  /// `IMUIR/Enabled` is a switch, not a binding: while a source needs it one way it is held there,
  /// and what it was before is put back afterwards unless the user changed it meanwhile.
  private func reconcileIMUPointer(wiimote: Int, wanted: Bool?, ledger: inout SourceBindingLedger) {
    let key = String(wiimote)
    guard wanted != nil || ledger.imuPointer[key] != nil else { return }
    let current = writer.isIMUPointerEnabled(wiimote: wiimote)
    var flag = ledger.imuPointer[key]
    if let recorded = flag, recorded.written != current { flag = nil }
    if let wanted {
      if wanted != current { writer.setIMUPointerEnabled(wanted, wiimote: wiimote) }
      ledger.imuPointer[key] = SourceBindingLedger.Flag(written: wanted, previous: flag?.previous ?? current)
    } else {
      if let flag, flag.previous != current { writer.setIMUPointerEnabled(flag.previous, wiimote: wiimote) }
      ledger.imuPointer[key] = nil
    }
  }
}
