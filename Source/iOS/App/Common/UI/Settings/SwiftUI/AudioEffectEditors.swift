// Copyright 2025 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit

/// The in-game Audio Effects sheet: the same effect rows as the Audio settings screen, plus the plug-in
/// chain on AVAudioEngine. Reads Config, writes through `ConfigAudioSync`.
struct AudioEffectsSheet: View {
  @State private var state = ConfigAudioState()

  var body: some View {
    SettingsLeafScreen(model: ConfigAudioModelBuilder.effectsModel(state: state, apply: apply).compactAudioControls(), title: L("Audio Effects"), sync: sync)
  }

  private func sync() { state = ConfigAudioSync.read() }
  private func apply(_ change: ConfigAudioChange) { ConfigAudioSync.apply(change, to: &state) }
}

// MARK: - Audio Unit plug-in chain (iOS, AVAudioEngine backend)

#if os(iOS)
import AVFoundation
import CoreAudioKit

/// Mirrors AVAudioEngineSound::serializeEffectChainLocked. Keep unknown units and opaque state intact.
struct SavedAudioChain {
  var entries: [[String]]

  init(_ value: String) {
    entries = value.split(separator: ";").map { String($0).components(separatedBy: "|") }
  }

  var serialized: String { entries.map { $0.joined(separator: "|") }.joined(separator: ";") }

  mutating func setBypass(_ bypass: Bool, at index: Int) {
    if entries[index].count == 1 { entries[index].append("0") }
    entries[index][1] = bypass ? "1" : "0"
  }
}

struct FXChainEditor: View {
  @State private var effects: [FXItem] = []
  @State private var showingAU: Editor?

  private struct Editor: Identifiable {
    let id = UUID()
    let index: UInt
    let unit: AVAudioUnit
  }

  @State private var showAddSheet = false
  @State private var pending: AUAddSheet.FXRow?
  @State private var loading: AUAddSheet.FXRow?
  @State private var failure: String?
  @State private var saved = SavedAudioChain("")
  @State private var live = false

  struct FXItem: Identifiable {
    let name: String
    let bypass: Bool
    let id: Int
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Button(action: refresh) { Label(L("Refresh Effects"), systemImage: "arrow.clockwise") }
        Spacer()
        Button { showAddSheet = true } label: { Label(L("Add Effect"), systemImage: "plus") }
      }
      if !live {
        Text(L("Saved for the next game using AVAudioEngine. Open plug-in controls during gameplay."))
          .foregroundStyle(.secondary)
      } else if effects.isEmpty {
        Text(L("No active effects. Tap Add to insert an Audio Unit effect.")).foregroundStyle(.secondary)
      }
      ForEach(effects) { fx in
        HStack {
          Text(fx.name)
          Spacer()
          Toggle(L("Bypass"), isOn: Binding(get: { fx.bypass }, set: { setBypass(fx.id, $0) }))
          if live {
            Button { showUI(fx.id) } label: { Image(systemName: "slider.horizontal.3") }
              .accessibilityLabel(L("Plug-in Controls"))
          }
          Menu {
            Button(L("Move Up")) { move(fx.id, fx.id - 1) }.disabled(fx.id == 0)
            Button(L("Move Down")) { move(fx.id, fx.id + 1) }.disabled(fx.id >= effects.count - 1)
            Button(L("Remove"), role: .destructive) { remove(fx.id) }
          } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel(L("Edit Effect"))
        }
      }
    }
    .disabled(loading != nil)
    .overlay { if loading != nil { ProgressView() } }
    .task(id: loading?.id) {
      if let loading { await insert(loading) }
    }
    .onDisappear { loading = nil }
    .buttonStyle(.borderless)
    .onAppear(perform: refresh)
    .alert(L("Audio Unit"), isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
      Button(L("OK")) { failure = nil }
    } message: { Text(failure ?? "") }
    .sheet(item: $showingAU, onDismiss: {
      AudioFXBridge.saveEffectChain()
      refresh()
    }, content: { editor in
      AudioUnitEditor(unit: editor.unit, currentUnit: { AudioFXBridge.liveEffect(at: editor.index) })
    })
    .sheet(isPresented: $showAddSheet, onDismiss: {
      guard let selection = pending else { return }
      pending = nil
      edit({ $0.entries.append([selection.id, "0", ""]) }, running: { loading = selection })
    }, content: { AUAddSheet { pending = $0 } })
  }

  private func refresh() {
    live = AudioFXBridge.isEngineActive()
    if live {
      effects = AudioFXBridge.currentEffects().compactMap { d in
        guard let index = d["index"] as? Int else { return nil }
        return FXItem(name: d["name"] as? String ?? L("Effect"), bypass: d["bypass"] as? Bool ?? false, id: index)
      }
    } else {
      saved = SavedAudioChain(AudioFXBridge.savedChain())
      var names: [String: String] = [:]
      for unit in AudioFXBridge.availableEffects() {
        if let key = unit["identifier"] as? String { names[key] = unit["name"] as? String }
      }
      effects = saved.entries.enumerated().map { index, fields in
        FXItem(name: names[fields[0]] ?? L("Unavailable Effect"), bypass: fields.dropFirst().first == "1", id: index)
      }
    }
  }

  private func edit(_ change: (inout SavedAudioChain) -> Void, running: () -> Void) {
    defer { refresh() }
    guard live == AudioFXBridge.isEngineActive(), live || saved.serialized == AudioFXBridge.savedChain() else {
      failure = L("The audio chain changed. Please try again.")
      return
    }
    if live {
      running()
    } else {
      var updated = saved
      change(&updated)
      if !AudioFXBridge.storeChain(updated.serialized) { failure = L("Could not save the Audio Unit chain.") }
    }
  }

  // AUv3 may finish instantiating on the main queue. Never block it waiting for the plug-in.
  @MainActor
  private func insert(_ selection: AUAddSheet.FXRow) async {
    defer {
      if !Task.isCancelled {
        loading = nil
        refresh()
      }
    }
    guard let engine = AudioFXBridge.effectEngine() else {
      failure = L("The audio chain changed. Please try again.")
      return
    }
    let chain = AudioFXBridge.savedChain()
    let count = AudioFXBridge.currentEffects().count
    do {
      let unit = try await AVAudioUnit.instantiate(with: selection.component.audioComponentDescription, options: [])
      guard !Task.isCancelled else { return }
      guard chain == AudioFXBridge.savedChain(), count == AudioFXBridge.currentEffects().count,
            AudioFXBridge.attachEffect(unit, to: engine) else {
        failure = L("The audio chain changed. Please try again.")
        return
      }
      if AudioFXBridge.currentEffects().count != count + 1 {
        failure = L("The Audio Unit could not join this audio graph. Try a stereo output.")
      }
    } catch {
      guard !Task.isCancelled else { return }
      failure = L("The Audio Unit failed to load. Check that the plug-in is installed and authorized.") + "\n" + error.localizedDescription
    }
  }

  private func remove(_ index: Int) {
    edit({ $0.entries.remove(at: index) }, running: { AudioFXBridge.removeEffect(at: UInt(index)) })
  }

  private func move(_ from: Int, _ to: Int) {
    guard effects.indices.contains(to) else { return }
    edit({ $0.entries.swapAt(from, to) }, running: { AudioFXBridge.moveEffect(from: UInt(from), to: UInt(to)) })
  }

  private func setBypass(_ index: Int, _ value: Bool) {
    edit({ $0.setBypass(value, at: index) }, running: { AudioFXBridge.setEffectAt(UInt(index), bypassed: value) })
  }

  private func showUI(_ index: Int) {
    guard let unit = AudioFXBridge.liveEffect(at: UInt(index)) else {
      failure = L("The audio chain changed. Please try again.")
      refresh()
      return
    }
    showingAU = Editor(index: UInt(index), unit: unit)
  }

  private struct AUAddSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var search: String = ""
    @State private var rows: [FXRow] = []
    let onPick: (FXRow) -> Void
    var body: some View {
      NavigationStack {
        VStack(spacing: 0) {
          HStack { TextField(L("Search Effects"), text: $search).textFieldStyle(.roundedBorder) }
            .padding()
          List(filtered()) { item in
            Button(action: { onPick(item)
              dismiss()
            }, label: {
              HStack(spacing: 12) {
                if let icon = item.icon {
                  Image(uiImage: icon).resizable().scaledToFit().frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                } else {
                  Image(systemName: "waveform").frame(width: 38, height: 38).accessibilityHidden(true)
                }
                VStack(alignment: .leading) {
                  Text(item.name)
                  if !item.manufacturer.isEmpty {
                    Text(item.manufacturer).font(.footnote).foregroundStyle(.secondary)
                  }
                }
              }
            })
          }
        }
        .navigationTitle(L("Add Effect"))
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(L("Close")) { dismiss() } } }
        .onAppear { reload() }
      }
    }

    private func reload() {
      rows = AudioFXBridge.availableEffects().compactMap { dict -> FXRow? in
        guard let name = dict["name"] as? String, let id = dict["identifier"] as? String,
              let component = dict["component"] as? AVAudioUnitComponent else { return nil }
        return FXRow(name: name, identifier: id, component: component, manufacturer: dict["manufacturer"] as? String ?? "", icon: dict["icon"] as? UIImage)
      }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func filtered() -> [FXRow] {
      let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
      if q.isEmpty { return rows }
      return rows.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.manufacturer.localizedCaseInsensitiveContains(q) }
    }

    struct FXRow: Identifiable {
      var id: String { identifier }
      let name: String
      let identifier: String
      let component: AVAudioUnitComponent
      let manufacturer: String
      let icon: UIImage?
    }
  }
}

/// CoreAudioKit's Apple effect editor can throw while constructing its segmented control
/// (AUDelay on iOS 27). Never load that view. Third-party extensions keep their custom UI.
struct AudioUnitEditor: View {
  let unit: AVAudioUnit
  let currentUnit: () -> AVAudioUnit?
  @Environment(\.dismiss) private var dismiss
  @State private var controller: UIViewController?
  @State private var requested = false

  static func prefersCustomEditor(_ description: AudioComponentDescription) -> Bool {
    description.componentManufacturer != kAudioUnitManufacturer_Apple
  }

  /// The core saves and replaces its units during route rebuilds. Even two instances
  /// of the same component can have different state, so compare by identity.
  static func isCurrent(_ unit: AVAudioUnit, in graph: AVAudioUnit?) -> Bool {
    unit === graph
  }

  static func controlValue(_ value: AUValue, for parameter: AUParameter) -> AUValue {
    switch parameter.unit {
    case .boolean:
      return value >= (parameter.minValue + parameter.maxValue) / 2 ? parameter.maxValue : parameter.minValue
    case .indexed:
      return min(parameter.maxValue.rounded(.down), max(parameter.minValue.rounded(.up), value.rounded()))
    default:
      return value
    }
  }

  static func isEditable(_ parameter: AUParameter) -> Bool {
    parameter.flags.contains([.flag_IsReadable, .flag_IsWritable]) && !parameter.flags.contains(.flag_ExpertMode)
      && parameter.minValue.isFinite && parameter.maxValue.isFinite && parameter.minValue < parameter.maxValue
  }

  static func parameters(for unit: AVAudioUnit) -> [AUParameter] {
    (unit.auAudioUnit.parameterTree?.allParameters ?? []).filter(isEditable)
  }

  var body: some View {
    NavigationStack {
      Group {
        if let controller {
          PlugInView(controller: controller)
        } else if Self.prefersCustomEditor(unit.audioComponentDescription), !requested {
          ProgressView()
        } else {
          let parameters = Self.parameters(for: unit)
          if parameters.isEmpty {
            Text(L("This Audio Unit did not provide an editor."))
          } else {
            List(parameters, id: \.address) { parameter in
              ParameterRow(parameter: parameter, isCurrent: { Self.isCurrent(unit, in: currentUnit()) })
            }
          }
        }
      }
      .navigationTitle(unit.name)
      .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(L("Close")) { dismiss() } } }
      // Third-party views can edit their unit without going through ParameterRow.
      .task {
        while !Task.isCancelled {
          guard Self.isCurrent(unit, in: currentUnit()) else {
            dismiss()
            return
          }
          do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
        }
      }
      .task {
        guard !requested, Self.prefersCustomEditor(unit.audioComponentDescription) else { return }
        let view = await unit.auAudioUnit.requestViewController()
        guard !Task.isCancelled, Self.isCurrent(unit, in: currentUnit()) else { return }
        controller = view
        requested = true
      }
    }
  }

  private struct PlugInView: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
  }

  private struct ParameterRow: View {
    let parameter: AUParameter
    let isCurrent: () -> Bool
    @State private var value: AUValue
    @State private var observer: AUParameterObserverToken?

    init(parameter: AUParameter, isCurrent: @escaping () -> Bool) {
      self.isCurrent = isCurrent
      self.parameter = parameter
      _value = State(initialValue: parameter.value)
    }

    private var formatted: String {
      var current = value
      let text = parameter.string(fromValue: &current)
      if !text.isEmpty { return text }
      let number = value.formatted(.number.precision(.fractionLength(0 ... 3)))
      switch parameter.unit {
      case .percent: return number + "%"
      case .seconds: return number + " s"
      case .hertz: return number + " Hz"
      case .decibels: return number + " dB"
      default: return number
      }
    }

    private func write(_ updated: AUValue) {
      guard isCurrent() else { return }
      parameter.setValue(AudioUnitEditor.controlValue(updated, for: parameter), originator: observer)
      value = parameter.value
    }

    var body: some View {
      control
        .onAppear {
          guard observer == nil else { return }
          let address = parameter.address
          observer = parameter.token(byAddingParameterObserver: { changed, _ in
            guard changed == address else { return }
            DispatchQueue.main.async {
              guard observer != nil, isCurrent() else { return }
              value = parameter.value
            }
          })
          value = parameter.value
        }
        .onDisappear {
          if let observer { parameter.removeParameterObserver(observer) }
          observer = nil
        }
    }

    @ViewBuilder private var control: some View {
      let binding = Binding(get: { value }, set: write)
      if parameter.unit == .boolean {
        Toggle(parameter.displayName, isOn: Binding(get: { value == parameter.maxValue }, set: {
          write($0 ? parameter.maxValue : parameter.minValue)
        }))
      } else {
        VStack(alignment: .leading) {
          HStack {
            Text(parameter.displayName)
            Spacer()
            Text(formatted).foregroundStyle(.secondary)
          }
          Group {
            if parameter.unit == .indexed {
              Slider(value: binding, in: parameter.minValue ... parameter.maxValue, step: 1)
            } else {
              Slider(value: binding, in: parameter.minValue ... parameter.maxValue)
            }
          }
          .accessibilityLabel(parameter.displayName)
          .accessibilityValue(formatted)
        }
      }
    }
  }
}
#endif
