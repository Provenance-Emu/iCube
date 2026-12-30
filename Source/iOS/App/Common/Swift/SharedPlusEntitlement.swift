import Foundation
import Security
import StoreKit

enum SharedPlusMirrorReader {
  static let accessGroupSuffix = "com.joemattiello.shared"
  private static let service = "com.joemattiello.shared.entitlements"
  private static let provenancePlusAccount = "provenance.plus"
  private static let iflyProAccount = "ifly.pro"
  private static let activeValue = "active"

  /// v1 mirror payload (see header contract). `expiresAt` nil = lifetime.
  struct Mirror: Codable {
    var v: Int = 1
    var period: String? // "monthly" | "yearly" | "lifetime"
    var status: String // "active" | "grace" | "expired"
    var expiresAt: Date?
    var updatedAt: Date = .init()
  }

  /// Slack past `expiresAt` before a subscription mirror stops counting —
  /// covers the renewal window when the selling app hasn't re-mirrored yet.
  private static let renewalGrace: TimeInterval = 7 * 24 * 60 * 60

  /// The decoded Provenance Plus mirror, if any (legacy "active" string is
  /// upgraded to an active/lifetime mirror for pre-v1 Provenance builds).
  static func decode(_ raw: String) -> Mirror? {
    if raw == activeValue { return Mirror(period: "lifetime", status: "active", expiresAt: nil) }
    guard let data = raw.data(using: .utf8) else { return nil }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970
    return try? decoder.decode(Mirror.self, from: data)
  }

  /// Does Provenance Plus currently grant Pro here? Status-aware: the mirror
  /// must say active/grace AND (for subscriptions) be within expiry + grace —
  /// enforced HERE so a stale mirror decays even if Provenance never runs
  /// again (uninstalled, or lapsed while iFly is the only app in use).
  static func activeSources(
    sandbox: Bool,
    read: (String) -> String? = SharedPlusMirrorReader.read(account:)
  ) -> [String] {
    let now = Date()
    func grantsAccess(_ account: String) -> Bool {
      guard let raw = read(account), let mirror = decode(raw) else { return false }
      return grants(mirror, now: now)
    }
    let suffix = sandbox ? ".sandbox" : ""
    let hasProvenance = grantsAccess(provenancePlusAccount + suffix)
    return [(hasProvenance, "Provenance"), (grantsAccess(iflyProAccount + suffix), "iFly")].compactMap { active, name in
      active ? name : nil
    }
  }

  /// Validate subscription and lifetime shapes separately; an incomplete subscription
  /// must never accidentally become an unlimited lifetime purchase.
  static func grants(_ mirror: Mirror, now: Date) -> Bool {
    guard mirror.v == 1, mirror.status == "active" || mirror.status == "grace" else { return false }
    switch mirror.period {
    case "lifetime": return mirror.expiresAt == nil
    case "monthly", "yearly":
      guard let expiry = mirror.expiresAt else { return false }
      return now < expiry.addingTimeInterval(renewalGrace)
    default: return false
    }
  }

  // MARK: - Keychain plumbing

  /// The shared group needs the team-ID prefix, which isn't in Info.plist.
  /// Standard trick: add (or find) a probe item with no explicit group —
  /// it lands in the app's default group "<TEAMID>.<bundle id>" — and read
  /// the prefix off its `kSecAttrAccessGroup`.
  private static let teamPrefix: String? = {
    let probeQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.joemattiello.icube.team-probe",
      kSecAttrAccount as String: "probe",
      kSecReturnAttributes as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: CFTypeRef?
    var status = SecItemCopyMatching(probeQuery as CFDictionary, &result)
    if status == errSecItemNotFound {
      var addQuery = probeQuery
      addQuery.removeValue(forKey: kSecReturnAttributes as String)
      addQuery.removeValue(forKey: kSecMatchLimit as String)
      addQuery[kSecValueData as String] = Data("probe".utf8)
      addQuery[kSecReturnAttributes as String] = true
      status = SecItemAdd(addQuery as CFDictionary, &result)
    }
    guard status == errSecSuccess,
          let attrs = result as? [String: Any],
          let group = attrs[kSecAttrAccessGroup as String] as? String,
          let dot = group.firstIndex(of: ".") else { return nil }
    return String(group[..<dot])
  }()

  private static var sharedGroup: String? {
    teamPrefix.map { "\($0).\(accessGroupSuffix)" }
  }

  /// Publish only ownership verified by iCube's own StoreKit transaction.
  static func publishLifetime(owned: Bool, account: String) {
    guard let group = sharedGroup else { return }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: group,
    ]
    guard owned else {
      SecItemDelete(query as CFDictionary)
      return
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    guard let data = try? encoder.encode(Mirror(period: "lifetime", status: "active")) else { return }
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecDuplicateItem {
      SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    }
  }

  private static func read(account: String) -> String? {
    guard let group = sharedGroup else { return nil }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrAccessGroup as String: group,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

@MainActor
final class SharedPlusEntitlement: ObservableObject {
  static let shared = SharedPlusEntitlement()
  private var observation: NSObjectProtocol?
  private var refreshTimer: Timer?
  static let productID = "ICubeEmu.Plus.Lifetime"
  @Published private(set) var ownsLifetime = false
  /// False until StoreKit has answered once. Until then, ownership is unknown, not absent.
  @Published private(set) var settled = false
  @Published private(set) var product: Product?
  @Published private(set) var busy = false
  @Published private(set) var message: String?
  private var updates: Task<Void, Never>?
  @Published private var pendingScan: Task<Bool, Never>?
  @Published private var verificationUnavailable = false
  // Bridge only the short interval between a verified lifetime delivery and StoreKit's
  // next snapshot. Never persist a second source of entitlement truth.
  private var recentDelivery: (id: UInt64, environment: AppStore.Environment, deadline: ContinuousClock.Instant)?
  private var storeEnvironment: AppStore.Environment?
  private var sources: [String] {
    guard let environment = storeEnvironment, environment == .production || environment == .sandbox else { return [] }
    return SharedPlusMirrorReader.activeSources(sandbox: environment == .sandbox)
  }

  private init() {}

  /// An incomplete verification must not overwrite the last verified membership.
  @discardableResult
  func refresh() async -> Bool {
    // Wait for earlier work, then scan again. A restore must see transactions
    // delivered by its own sync even when a foreground scan was already running.
    while let pendingScan { _ = await pendingScan.value }
    guard !Task.isCancelled else { return false }
    let scan = Task {
      defer { pendingScan = nil }
      return await verifyMembership()
    }
    pendingScan = scan
    return await withTaskCancellationHandler {
      await scan.value
    } onCancel: {
      scan.cancel()
    }
  }

  private func verifyMembership() async -> Bool {
    var complete = false
    defer {
      if !Task.isCancelled {
        verificationUnavailable = !complete
        NotificationCenter.default.post(name: .sharedPlusEntitlementDidChange, object: nil)
      }
    }
    guard case let .verified(app)? = try? await AppTransaction.shared else { return false }
    let environment = app.environment
    var recent = recentDelivery
    if recent?.environment != environment { recent = nil }
    var owned = false
    for await result in Transaction.currentEntitlements {
      guard result.unsafePayloadValue.productID == Self.productID else { continue }
      guard case let .verified(transaction) = result, transaction.environment == environment else { return false }
      if transaction.revocationDate == nil && !transaction.isUpgraded { owned = true }
      if recent?.id == transaction.id { recent = nil }
    }
    // StoreKit retains unfinished deliveries across launches. Recover a transaction
    // received before the app receipt was available, even if the snapshot lags.
    var deliveries: [Transaction] = []
    if !settled || verificationUnavailable {
      for await result in Transaction.unfinished {
        guard case let .verified(transaction) = result, transaction.productID == Self.productID,
              transaction.environment == environment else { continue }
        if transaction.revocationDate == nil && !transaction.isUpgraded {
          if !owned { recent = (transaction.id, environment, .now + .seconds(120)) }
          owned = true
        } else if recent?.id == transaction.id {
          recent = nil
        }
        deliveries.append(transaction)
      }
    }
    if !owned, let delivery = recent {
      if let result = await Transaction.latest(for: Self.productID) {
        guard case let .verified(latest) = result, latest.environment == environment else { return false }
        if latest.id == delivery.id {
          if latest.revocationDate != nil || latest.isUpgraded {
            recent = nil
          } else {
            owned = true
          }
        }
      }
      if !owned, recent != nil {
        if ContinuousClock.now < delivery.deadline { return false }
        recent = nil
      }
    }
    guard !Task.isCancelled else { return false }
    recentDelivery = recent
    applyOwnership(owned, environment: environment)
    for transaction in deliveries { await transaction.finish() }
    complete = true
    return true
  }

  private func applyOwnership(_ owned: Bool, environment: AppStore.Environment) {
    storeEnvironment = environment
    ownsLifetime = owned
    settled = true
    if environment == .production || environment == .sandbox {
      let account = environment == .sandbox ? "icube.plus.sandbox" : "icube.plus"
      SharedPlusMirrorReader.publishLifetime(owned: owned, account: account)
    }
  }

  /// A verified lifetime purchase can arrive before currentEntitlements catches up.
  /// Only deliver it into an independently verified, matching app environment.
  private func deliver(_ transaction: Transaction) async -> Bool {
    guard transaction.productID == Self.productID else { return false }
    if storeEnvironment == nil {
      // A successful initial scan delivers matching unfinished transactions.
      // Otherwise the retry timer will scan again, without consuming another store’s purchase.
      if let pendingScan {
        _ = await pendingScan.value
      } else {
        await refresh()
      }
      guard transaction.environment == storeEnvironment else { return false }
      if ownsLifetime && transaction.revocationDate == nil && !transaction.isUpgraded { return true }
    }
    while let pendingScan { _ = await pendingScan.value }
    guard transaction.environment == storeEnvironment else { return false }
    // A refund can refer to an older transaction followed by a new purchase.
    if transaction.revocationDate != nil || transaction.isUpgraded {
      if recentDelivery?.id == transaction.id { recentDelivery = nil }
      await refresh()
      await transaction.finish()
      return false
    }
    recentDelivery = (transaction.id, transaction.environment, .now + .seconds(120))
    applyOwnership(true, environment: transaction.environment)
    verificationUnavailable = false
    NotificationCenter.default.post(name: .sharedPlusEntitlementDidChange, object: nil)
    await transaction.finish()
    return true
  }

  func loadProduct() async {
    product = try? await Product.products(for: [Self.productID]).first
  }

  var canOfferPurchase: Bool { pendingScan == nil && access == .inactive && !verificationUnavailable }

  func purchase() async {
    guard !busy, canOfferPurchase, let product else { return }
    busy = true
    message = nil
    defer { busy = false }
    do {
      switch try await product.purchase() {
      case .success(let result):
        guard case let .verified(transaction) = result, transaction.productID == Self.productID else {
          message = "Apple could not verify the purchase."
          return
        }
        if !(await deliver(transaction)) {
          message = L("Your purchase is being verified. Please try Restore Purchases again before buying.")
        }
      case .pending: message = "Purchase approval is pending."
      case .userCancelled: break
      @unknown default: message = "Purchase status is unavailable."
      }
    } catch {
      message = error.localizedDescription
    }
  }

  func restore() async {
    guard !busy else { return }
    busy = true
    message = nil
    defer { busy = false }
    do {
      try await AppStore.sync()
      guard await refresh() else {
        message = L("Couldn’t verify Plus right now. Try Restore Purchases again later.")
        return
      }
      message = hasPurchased ? L("Provenance Plus is active.") : PlusWording.emptyRestore(sandbox: storeEnvironment == .sandbox)
    } catch {
      message = error.localizedDescription
    }
  }

  /// Read at the decision boundary so expiry never relies on a launch latch.
  var hasPurchased: Bool { ownsLifetime || !sources.isEmpty }

  /// What a Plus-only feature may do right now.
  enum Access: Equatable {
    /// StoreKit has not answered yet: start nothing, and never show a lock.
    case unknown
    case active
    case inactive
  }

  /// Read at the decision boundary, like `hasPurchased`.
  var access: Access {
    #if APPSTORE
    if hasPurchased { return .active }
    return settled ? .inactive : .unknown
    #else
    // Builds outside the App Store sell nothing, so they hold nothing back.
    return .active
    #endif
  }

  var statusText: String {
    #if APPSTORE
    if verificationUnavailable && !hasPurchased { return L("Couldn’t verify Plus right now. Try Restore Purchases again later.") }
    if !settled { return L("Checking Provenance Plus…") }
    if ownsLifetime { return "Provenance Plus Lifetime is active." }
    return sources.isEmpty ? "Provenance Plus is not recognized on this device" : "Provenance Plus, bought in " + sources.joined(separator: " and ")
    #else
    return L("Plus features are included in this build.")
    #endif
  }

  nonisolated static var restoreGuidance: String { PlusWording.restoreGuidance() }

  func start() {
    guard observation == nil else { return }
    #if APPSTORE
    updates = Task { [weak self] in
      for await result in Transaction.updates {
        guard case let .verified(transaction) = result, transaction.productID == Self.productID else { continue }
        _ = await self?.deliver(transaction)
      }
    }
    Task { await refresh() }
    #endif
    refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
      Task { @MainActor in
        // Retry an inconclusive scan without clearing the last verified record.
        if SharedPlusEntitlement.shared.verificationUnavailable || SharedPlusEntitlement.shared.recentDelivery != nil {
          await SharedPlusEntitlement.shared.refresh()
        } else {
          NotificationCenter.default.post(name: .sharedPlusEntitlementDidChange, object: nil)
        }
      }
    }
    observation = NotificationCenter.default.addObserver(
      forName: NSNotification.Name("UIApplicationDidBecomeActiveNotification"),
      object: nil, queue: .main
    ) { _ in
      #if APPSTORE
      Task { @MainActor in await SharedPlusEntitlement.shared.refresh() }
      #else
      NotificationCenter.default.post(name: .sharedPlusEntitlementDidChange, object: nil)
      #endif
    }
  }
}

extension Notification.Name {
  static let sharedPlusEntitlementDidChange = Notification.Name("SharedPlusEntitlementDidChange")
}
