import AppIntents
import Flutter
import Foundation
import Security
import UserNotifications

/// "Log expense" for Siri, Shortcuts and the Action Button.
/// Saves the entry to the app's UserDefaults and opens Tick, which shows quick add prefilled (see lib/services/pending_add.dart).
@available(iOS 16.0, *)
struct LogExpenseIntent: AppIntent {
  static var title: LocalizedStringResource = "Log expense"
  static var description = IntentDescription("Add a purchase to Tick.")
  static var openAppWhenRun: Bool = true

  @Parameter(title: "Amount") var amount: Double
  @Parameter(title: "Merchant") var merchant: String?
  @Parameter(title: "Category") var category: String?

  static var parameterSummary: some ParameterSummary {
    Summary("Log \(\.$amount) at \(\.$merchant)")
  }

  func perform() async throws -> some IntentResult {
    var entry: [String: Any] = ["amount": amount]
    if let merchant { entry["merchant"] = merchant }
    if let category { entry["category"] = category }
    if let data = try? JSONSerialization.data(withJSONObject: entry), let s = String(data: data, encoding: .utf8) {
      // Same store shared_preferences reads ("flutter." prefix). No App Group needed, so this works with a free Apple account.
      UserDefaults.standard.set(s, forKey: "flutter.pendingAdd")
    }
    return .result()
  }
}

@available(iOS 16.4, *)
struct TickShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(intent: LogApplePurchaseIntent(), phrases: ["Log an Apple Card purchase in \(.applicationName)"], shortTitle: "Log Apple Card purchase", systemImageName: "creditcard")
    AppShortcut(intent: LogExpenseIntent(), phrases: ["Log an expense in \(.applicationName)", "Add a purchase to \(.applicationName)"], shortTitle: "Log expense", systemImageName: "plus.circle")
    AppShortcut(intent: ImportStatementIntent(), phrases: ["Import a statement to \(.applicationName)"], shortTitle: "Import statement", systemImageName: "square.and.arrow.down")
  }
}

// MARK: - Apple Card capture

/// "Log Apple Card purchase": the action for the Wallet automation "When Apple Card is tapped". It runs in the background (the app never
/// opens), sends the purchase to Tick with this phone's capture credential, and when Tick asks "Was this for Tally?" it shows a notification
/// that opens that question. Signed out, offline or refused: the purchase waits in the Keychain and is sent on the next run or launch.
/// A purchase is only taken off the queue after Tick confirmed it, and Tick recognises a resend as the same purchase, so none is lost or doubled.
@available(iOS 16.0, *)
struct LogApplePurchaseIntent: AppIntent {
  static var title: LocalizedStringResource = "Log Apple Card purchase"
  static var description = IntentDescription("Send an Apple Card purchase from the Wallet automation to Tick.")
  static var openAppWhenRun: Bool = false

  @Parameter(title: "Merchant") var merchant: String
  @Parameter(title: "Amount") var amount: String
  @Parameter(title: "Name") var name: String?

  static var parameterSummary: some ParameterSummary {
    Summary("Log \(\.$amount) at \(\.$merchant)") {
      \.$name
    }
  }

  func perform() async throws -> some IntentResult {
    let p = QueuedPurchase(id: UUID().uuidString, merchant: merchant, amount: amount, name: name, occurredAt: ISO8601DateFormatter().string(from: Date()))
    switch await TickCapture.send(p) {
    case .sent(let ask, let prompt, let txn):
      if ask, let prompt, let txn { await TickCapture.notify(prompt: prompt, txnId: txn) }
    case .failed:
      TickCaptureStore.enqueue(p)
    }
    await TickCapture.flushQueue()            // anything an earlier run had to hold back
    return .result()
  }
}

struct QueuedPurchase: Codable, Equatable {
  let id: String
  let merchant: String
  let amount: String
  let name: String?
  let occurredAt: String
}

/// The phone credential, the API address and the queue, in the Keychain (after first unlock, this device only, never in a backup).
enum TickCaptureStore {
  private static let service = "tick.capture"
  private static let lock = NSLock()

  static func get(_ account: String) -> Data? {
    let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
                            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var out: AnyObject?
    return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
  }

  @discardableResult
  static func set(_ account: String, _ data: Data) -> Bool {
    let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    let attrs: [String: Any] = [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
    if SecItemUpdate(base as CFDictionary, attrs as CFDictionary) == errSecSuccess { return true }
    return SecItemAdd(base.merging(attrs) { $1 } as CFDictionary, nil) == errSecSuccess
  }

  static func delete(_ account: String) {
    SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] as CFDictionary)
  }

  static var credential: String? { Self.get("device").flatMap { String(data: $0, encoding: .utf8) } }
  static var apiBase: String? { Self.get("api").flatMap { String(data: $0, encoding: .utf8) } }

  static func queue() -> [QueuedPurchase] {
    lock.lock(); defer { lock.unlock() }
    return get("queue").flatMap { try? JSONDecoder().decode([QueuedPurchase].self, from: $0) } ?? []
  }

  static func enqueue(_ p: QueuedPurchase) {
    lock.lock(); defer { lock.unlock() }
    var q = get("queue").flatMap { try? JSONDecoder().decode([QueuedPurchase].self, from: $0) } ?? []
    if !q.contains(where: { $0.id == p.id }) { q.append(p) }
    if let d = try? JSONEncoder().encode(Array(q.suffix(500))) { set("queue", d) }
  }

  static func remove(ids: Set<String>) {
    lock.lock(); defer { lock.unlock() }
    let q = (get("queue").flatMap { try? JSONDecoder().decode([QueuedPurchase].self, from: $0) } ?? []).filter { !ids.contains($0.id) }
    if let d = try? JSONEncoder().encode(q) { set("queue", d) }
  }
}

enum TickCapture {
  enum Outcome { case sent(Bool, String?, String?), failed }

  static func send(_ p: QueuedPurchase) async -> Outcome {
    guard let token = TickCaptureStore.credential, let base = TickCaptureStore.apiBase, let url = URL(string: base + "/ingest/device") else { return .failed }
    var req = URLRequest(url: url, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue(token, forHTTPHeaderField: "X-Tick-Device")
    var body: [String: Any] = ["merchant": p.merchant, "amount": p.amount, "occurred_at": p.occurredAt]
    if let n = p.name, !n.isEmpty { body["name"] = n }
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    guard let (data, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return .failed }
    if http.statusCode == 422 { return .sent(false, nil, nil) }          // not a purchase Tick can read: holding it would only retry forever
    guard (200..<300).contains(http.statusCode), let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed }
    return .sent(j["ask_tally"] as? Bool ?? false, j["prompt"] as? String, j["txn_id"] as? String)
  }

  static func flushQueue() async {
    var done = Set<String>()
    for p in TickCaptureStore.queue() {
      if case .sent = await send(p) { done.insert(p.id) } else { break }
    }
    if !done.isEmpty { TickCaptureStore.remove(ids: done) }
  }

  /// Only when notifications are already allowed: the action never asks. The keys make the app's notification plugin treat a tap like its own,
  /// so the app routes it ("tally:<id>" opens that purchase's question).
  static func notify(prompt: String, txnId: String) async {
    let center = UNUserNotificationCenter.current()
    let settings = await center.notificationSettings()
    guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }
    let id = Int(Date().timeIntervalSince1970) % 1_000_000_000 + 1_000_000_000
    let content = UNMutableNotificationContent()
    content.body = prompt
    content.sound = .default
    content.userInfo = ["NotificationId": id, "presentAlert": true, "presentSound": true, "presentBadge": false, "presentBanner": true, "presentList": true,
                        "payload": "tally:\(txnId)"]
    try? await center.add(UNNotificationRequest(identifier: String(id), content: content, trigger: nil))
  }
}

/// Dart side: keeps the credential and API address in the Keychain, and hands over the queue so the signed-in app can send it.
final class TickCapturePlugin: NSObject, FlutterPlugin {
  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "tick/capture", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(TickCapturePlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "setCredential":
      guard let token = args["token"] as? String, let api = args["api"] as? String else { return result(false) }
      result(TickCaptureStore.set("device", Data(token.utf8)) && TickCaptureStore.set("api", Data(api.utf8)))
    case "hasCredential":
      result(TickCaptureStore.credential != nil)
    case "clearCredential":
      TickCaptureStore.delete("device")
      result(true)
    case "queue":
      result(TickCaptureStore.queue().map { ["id": $0.id, "merchant": $0.merchant, "amount": $0.amount, "name": $0.name as Any, "occurred_at": $0.occurredAt] })
    case "ack":
      TickCaptureStore.remove(ids: Set(args["ids"] as? [String] ?? []))
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
