import Foundation
import GameController

@objcMembers
final class ControllerStateStore: NSObject, Sendable {
  static let shared = ControllerStateStore()
  override private init() {}

  struct ControllerInfo: Equatable {
    let id: ObjectIdentifier
    let vendorName: String
    let category: String
    let hasExtendedGamepad: Bool
    let hasMicroGamepad: Bool
  }

  struct PortAssignment: Equatable {
    let portOneBased: Int
    let defaultDeviceQualifier: String
    /// The port plays: a GameCube port's SIDevice is not None, a Wii Remote's source is Emulated.
    var isActive = true
  }

  struct State: Equatable {
    let controllers: [ControllerInfo]
    /// GameCube pad bindings, ports 1-4.
    let portAssignments: [PortAssignment]
    /// Wiimote bindings, slots 1-4.
    let wiimoteAssignments: [PortAssignment]
    /// Qualified names of every device the ControllerInterface currently
    /// enumerates (iOS / MFi / DSU). A binding whose qualifier is missing from
    /// this list points at a device that has gone away.
    let connectedQualifiers: [String]
    let isWiiSystem: Bool
    /// The on-screen controls are using Wii Remote 1: iOS only, the controls are shown, and
    /// Wii Remote 1 is active and bound to the Touchscreen. Auto-assign then starts at Wii Remote 2.
    let touchscreenHoldsWiimote1: Bool
    /// Qualified names of the connected menu remotes (`GCController.isMenuRemote`: the Siri
    /// Remote). They are left out of `connectedQualifiers`, so nothing auto-assigns them, and a
    /// slot still bound to one is cleared by `ControllerAssignmentService.reconcile`. Defaulted
    /// so test fixtures that predate it compile; `snapshot()` always passes it.
    var menuRemoteQualifiers: [String] = []
    /// The connected phones `PhoneControllerService` added (tvOS), as core devices. Empty on an
    /// iPhone or iPad. Defaulted, like the two below, so older fixtures compile.
    var phones: [PhoneDevice] = []
    /// What is remembered per phone `pid` (`PhoneRoleStore`).
    var phoneRoles: [String: PhoneRole] = [:]
    /// Connected pads with no motion sensors: their player has no pointer or motion source of
    /// their own, so a phone that appears attaches to them.
    var motionlessQualifiers: [String] = []
  }

  /// `PhoneControllerService`'s rows, matched to the DSU devices the core enumerates.
  static func phoneDevices(connected: [String], defaults: UserDefaults = .standard) -> [PhoneDevice] {
    PhoneAttachments.devices(ownedDescriptions: ownedPhoneDescriptions(in: defaults), connected: connected)
  }

  /// `PhoneControllerService.ownedEntriesKey`. The service is main-actor isolated and this store is
  /// read from any thread, so the key is repeated here; `ControllerStateStoreTests` holds them equal.
  static let ownedPhoneEntriesKey = "dsu_phone_controller_entries"

  /// `pid` to the description of the DSU row `PhoneControllerService` added for it.
  static func ownedPhoneDescriptions(in defaults: UserDefaults) -> [String: String] {
    (defaults.dictionary(forKey: ownedPhoneEntriesKey) ?? [:]).compactMapValues { value in
      (value as? [String: Any])?["description"] as? String
    }
  }

  /// `qualifiedName(for:)` of every connected gameplay pad that reports no motion.
  static func motionlessQualifiers() -> [String] {
    ControllerManager.shared.controllers.filter { !$0.isMenuRemote && $0.motion == nil }
      .map { TVControllerMappingBridge.qualifiedName(for: $0) as String }
      .filter { !$0.isEmpty }
  }

  /// `qualifiedName(for:)` of every connected menu remote, skipping one the ControllerInterface has
  /// not enumerated yet (an empty name).
  static func menuRemoteQualifiers() -> [String] {
    GCController.controllers().filter(\.isMenuRemote)
      .map { TVControllerMappingBridge.qualifiedName(for: $0) as String }
      .filter { !$0.isEmpty }
  }

  /// `isWiiSystem`: the title about to boot, for the pre-boot pass; nil reads the running one
  /// (`isCurrentSystemWii()`, meaningful only once the core runs).
  func snapshot(isWiiSystem: Bool? = nil) -> State {
    let controllers = ControllerManager.shared.controllers.map { c in
      ControllerInfo(
        id: ObjectIdentifier(c),
        vendorName: c.vendorName ?? "",
        category: c.productCategory,
        hasExtendedGamepad: c.extendedGamepad != nil,
        hasMicroGamepad: c.microGamepad != nil
      )
    }
    var gcAssigns: [PortAssignment] = []
    var wiiAssigns: [PortAssignment] = []
    for port in 1 ... 4 {
      gcAssigns.append(PortAssignment(
        portOneBased: port,
        defaultDeviceQualifier: TVControllerMappingBridge.defaultDevice(forGCPort: port) as String,
        isActive: DOLConfigBridge.gcPortDevice(forPort: port) != 0))
      wiiAssigns.append(PortAssignment(
        portOneBased: port,
        defaultDeviceQualifier: TVControllerMappingBridge.defaultDevice(forWiimote: port) as String,
        isActive: DOLConfigBridge.wiimoteSource(for: port) == 1))
    }
    let remotes = Self.menuRemoteQualifiers()
    let connected = TVControllerMappingBridge.allQualifiedDevices().filter { !remotes.contains($0) }
    let isWii = isWiiSystem ?? TVEmulationBridge.isCurrentSystemWii()
    #if os(iOS)
    let touchscreenHoldsWiimote1 = ControllerManager.shared.overlayVisible
      && DOLConfigBridge.wiimoteSource(for: 1) == 1
      && (wiiAssigns.first?.defaultDeviceQualifier ?? "").hasPrefix("iOS/")
    #else
    // No touchscreen to hold it: the first pad is Wii Remote 1.
    let touchscreenHoldsWiimote1 = false
    #endif
    return State(
      controllers: controllers,
      portAssignments: gcAssigns,
      wiimoteAssignments: wiiAssigns,
      connectedQualifiers: connected,
      isWiiSystem: isWii,
      touchscreenHoldsWiimote1: touchscreenHoldsWiimote1,
      menuRemoteQualifiers: remotes,
      phones: Self.phoneDevices(connected: connected),
      phoneRoles: PhoneRoleStore().roles(),
      motionlessQualifiers: Self.motionlessQualifiers())
  }
}
