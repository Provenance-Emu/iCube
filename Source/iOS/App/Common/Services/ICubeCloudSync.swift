import PVCloudSync

/// Persistent identity of the existing iCube private CloudKit database.
enum ICubeCloudSync {
  static func canOpenContainer(_ identifier: String) -> Bool {
    CloudKitAvailability.buildLevelUnavailableReason(for: configuration) == nil &&
      SignedCloudKitEntitlements.allowsCloudKit(identifier: identifier)
  }

  static let configuration = CloudSyncConfiguration(
    containerIdentifier: "iCloud.com.joemattiello.iCube",
    zoneName: "iCubeUserData",
    recordType: "iCubeUserFile",
    containerIsProvisioned: true
  )
}
