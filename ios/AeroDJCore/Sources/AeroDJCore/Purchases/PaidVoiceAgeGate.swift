import Foundation
#if canImport(Security)
import Security
#endif

/// The listener's answer to "Are you 18 or older?", asked before the cloud-voice consent sheet
/// (Orion + owner, 2026-10-29: Pro voice is 18+, the app stays 13+). There is no default answer:
/// `.unanswered` is not a yes, so it keeps the listener on the on-device voice.
public enum PaidVoiceAgeAnswer: String, Equatable, Sendable, CaseIterable {
    case unanswered, adult, notAdult

    /// Only an explicit yes confirms the age.
    public var isAdultConfirmed: Bool { self == .adult }
}

/// Where the age answer comes from. Must answer `.unanswered` until the listener answered, and
/// reflect a change (or a cleared answer) on the next read. Synchronous and on-device only.
public protocol PaidVoiceAgeProviding: Sendable {
    func paidVoiceAgeAnswer() -> PaidVoiceAgeAnswer
}

/// Fail-closed default: never answered.
public struct NoPaidVoiceAgeAnswer: PaidVoiceAgeProviding {
    public init() {}
    public func paidVoiceAgeAnswer() -> PaidVoiceAgeAnswer { .unanswered }
}

/// Raw storage for the age answer (one optional string). Injectable so Linux tests use
/// `InMemoryPaidVoiceAgeStorage`; the app uses `KeychainPaidVoiceAgeStorage` (Sentinel N2, #267).
public protocol PaidVoiceAgeStorage: Sendable {
    func readAnswer() -> String?
    /// `nil` deletes the stored answer.
    func writeAnswer(_ value: String?)
}

/// In-process storage (tests, and platforms without a Keychain). Lost on relaunch.
public final class InMemoryPaidVoiceAgeStorage: PaidVoiceAgeStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    public init(_ value: String? = nil) { self.value = value }
    public func readAnswer() -> String? { lock.withLock { value } }
    public func writeAnswer(_ value: String?) { lock.withLock { self.value = value } }
}

/// Where the live answer is kept: one generic-password Keychain item on this device only.
/// `AfterFirstUnlockThisDeviceOnly`: never in a backup or iCloud Keychain, never migrated to
/// another device, and still readable while the phone is locked with the DJ playing (a read that
/// failed while locked would silently drop the cloud voice). Not synchronizable.
public enum PaidVoiceAgeKeychain {
    public static let service = "com.aerodj.paid-voice.age"
    public static let account = "answer"
    /// The `kSecAttrAccessible` constant's name, for platform-neutral tests and logs.
    public static let accessibilityName = "kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly"
}

/// The three Keychain calls `PaidVoiceAgeKeychainStorage` makes, as plain status codes and data,
/// so the checked write path and its fail-closed latch run the same in Linux tests and on Apple
/// platforms. Status codes are OSStatus values (errSecSuccess is 0, errSecItemNotFound is -25300).
struct PaidVoiceAgeKeychainOps: Sendable {
    static let success: Int32 = 0
    static let itemNotFound: Int32 = -25300

    /// Deletes the item. Returns the status.
    var delete: @Sendable () -> Int32
    /// Adds the item with the given value. Returns the status.
    var add: @Sendable (String) -> Int32
    /// Reads the item. Returns the status and, on success, the stored string.
    var copy: @Sendable () -> (Int32, String?)

    #if canImport(Security)
    /// The real Keychain, for the item described by `PaidVoiceAgeKeychain`.
    static let live = PaidVoiceAgeKeychainOps(
        delete: { Int32(SecItemDelete(KeychainPaidVoiceAgeStorage.query() as CFDictionary)) },
        add: { value in Int32(SecItemAdd(KeychainPaidVoiceAgeStorage.addAttributes(value) as CFDictionary, nil)) },
        copy: {
            var q = KeychainPaidVoiceAgeStorage.query()
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &out)
            guard status == errSecSuccess, let data = out as? Data else { return (Int32(status), nil) }
            return (Int32(status), String(data: data, encoding: .utf8))
        })
    #endif
}

/// The checked Keychain read/write path for the age answer.
///
/// Every write deletes first, then (unless clearing) adds. A delete counts as done only on
/// success or item-not-found; an add only on success. The result is then read back and must
/// match what was written. If a clear or a "no" cannot be confirmed, a stale "yes" may still be
/// in the Keychain, so the storage latches fail-closed: reads answer nil (.unanswered, never
/// .adult) until a later write is confirmed. The latch is process-wide because
/// `PaidVoiceAgeStore.live` makes a new storage for every store. It is not persisted: after a
/// relaunch a stale "yes" would be read again.
final class PaidVoiceAgeKeychainStorage: PaidVoiceAgeStorage, @unchecked Sendable {
    static let shared = PaidVoiceAgeKeychainStorage(ops: {
        #if canImport(Security)
        PaidVoiceAgeKeychainOps.live
        #else
        // No Keychain off Apple platforms: nothing stored, and every write fails closed.
        PaidVoiceAgeKeychainOps(delete: { -1 }, add: { _ in -1 }, copy: { (PaidVoiceAgeKeychainOps.itemNotFound, nil) })
        #endif
    }())

    private let ops: PaidVoiceAgeKeychainOps
    private let lock = NSLock()
    private var failClosed = false

    init(ops: PaidVoiceAgeKeychainOps) { self.ops = ops }

    /// True while a clear or a "no" could not be confirmed in the Keychain.
    var isFailClosed: Bool { lock.withLock { failClosed } }

    private func stored() -> String? {
        let (status, value) = ops.copy()
        guard status == PaidVoiceAgeKeychainOps.success else { return nil }
        return value
    }

    func readAnswer() -> String? {
        lock.withLock {
            if failClosed { return nil }
            return stored()
        }
    }

    func writeAnswer(_ value: String?) {
        lock.withLock {
            let deleteStatus = ops.delete()
            let deleted = deleteStatus == PaidVoiceAgeKeychainOps.success
                || deleteStatus == PaidVoiceAgeKeychainOps.itemNotFound
            var confirmed = false
            if deleted {
                if let value {
                    if ops.add(value) == PaidVoiceAgeKeychainOps.success {
                        confirmed = stored() == value
                    }
                } else {
                    let (status, back) = ops.copy()
                    confirmed = status == PaidVoiceAgeKeychainOps.itemNotFound
                        || (status == PaidVoiceAgeKeychainOps.success && back == nil)
                }
            }
            if confirmed {
                failClosed = false
            } else if value != "yes" {
                // A clear or a "no" that is not confirmed: never let a stale "yes" count.
                failClosed = true
            }
            // An unconfirmed "yes" leaves the latch as it was, and reads back whatever is stored
            // (not "yes" unless it already was), so it never turns a latched state into .adult.
        }
    }
}

#if canImport(Security)
/// The live storage: the Keychain item described by `PaidVoiceAgeKeychain`.
public struct KeychainPaidVoiceAgeStorage: PaidVoiceAgeStorage {
    /// Must match `PaidVoiceAgeKeychain.accessibilityName` (checked by PaidVoiceAgeGateTests).
    public static var accessibility: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }

    public init() {}

    static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: PaidVoiceAgeKeychain.service,
         kSecAttrAccount as String: PaidVoiceAgeKeychain.account,
         kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
    }

    /// The attributes `writeAnswer` adds the item with.
    static func addAttributes(_ value: String) -> [String: Any] {
        var q = query()
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = accessibility
        return q
    }

    public func readAnswer() -> String? { PaidVoiceAgeKeychainStorage.shared.readAnswer() }

    /// Checked: see `PaidVoiceAgeKeychainStorage`. The signature is unchanged.
    public func writeAnswer(_ value: String?) { PaidVoiceAgeKeychainStorage.shared.writeAnswer(value) }
}
#endif

/// The on-device store for the age answer. Never sent anywhere, never in a backup.
/// This is the read/write API for the "Are you 18 or older?" step (Nova builds the UI).
/// After `record(isAdult:)` or `clear()`, the caller calls `DJBreakSession.paidVoiceAccessChanged()`
/// exactly as it does after a consent change: a "no" or a cleared answer drops prepared cloud
/// breaks at once, and a "yes" lets the next break use the cloud voice (no relaunch).
public struct PaidVoiceAgeStore: PaidVoiceAgeProviding {
    private static let yes = "yes", no = "no"
    private let storage: any PaidVoiceAgeStorage

    /// No default storage: callers say where the answer lives (tests: in-memory).
    public init(storage: any PaidVoiceAgeStorage) { self.storage = storage }

    /// The app's store: the Keychain item (`PaidVoiceAgeKeychain`). Without a Keychain
    /// (Linux), in-memory, so the answer is never written anywhere that is backed up.
    public static var live: PaidVoiceAgeStore {
        #if canImport(Security)
        PaidVoiceAgeStore(storage: KeychainPaidVoiceAgeStorage())
        #else
        PaidVoiceAgeStore(storage: InMemoryPaidVoiceAgeStorage())
        #endif
    }

    /// The stored answer. Missing or unrecognised values read as `.unanswered`.
    public var answer: PaidVoiceAgeAnswer {
        switch storage.readAnswer() {
        case Self.yes?: return .adult
        case Self.no?: return .notAdult
        default: return .unanswered
        }
    }

    public var isAdultConfirmed: Bool { answer.isAdultConfirmed }

    public func paidVoiceAgeAnswer() -> PaidVoiceAgeAnswer { answer }

    /// The listener's explicit answer: `true` for "yes, 18 or older", `false` for "no".
    public func record(isAdult: Bool) { storage.writeAnswer(isAdult ? Self.yes : Self.no) }

    /// Withdraws the answer (back to `.unanswered`, which is not confirmed).
    public func clear() { storage.writeAnswer(nil) }
}

extension ProVoiceAccess {
    /// This gate with the age check in front of it: unless `age` answers `.adult` at the moment
    /// of the lookup, the decision is `.denied(.ageNotConfirmed)` and the inner gate (consent,
    /// then Pro) is not even asked. `PaidVoice.publicComposition` applies it to the access it
    /// returns, so the per-cue check, the take re-check and bundled clips all see the age.
    public func requiringAdult(_ age: any PaidVoiceAgeProviding) -> ProVoiceAccess {
        let inner = self
        return ProVoiceAccess(deciding: {
            if age.paidVoiceAgeAnswer().isAdultConfirmed { return await inner.decision() }
            // No yes: the owner A/B trial still runs (it is not age-gated). Any other access
            // is denied here, and the inner gate (consent, then Pro) is not asked.
            #if AERODJ_OWNER_AB
            let current = await inner.decision()
            if case .ownerTrial = current { return current }
            #endif
            return .denied(.ageNotConfirmed)
        })
    }
}

/// Build rule for the 18+ check (#267, confirmed by #281): the owner A/B trial is not
/// age-gated, the same as it skips the consent sheet. Every other build, including a real
/// Pro + consent grant inside an owner A/B build, still requires an explicit yes.
public enum PaidVoiceAgeGate {
    public static var isRequiredInThisBuild: Bool {
        #if AERODJ_OWNER_AB
        false
        #else
        true
        #endif
    }

    public static func allowsCloudVoice(_ age: any PaidVoiceAgeProviding) -> Bool {
        !isRequiredInThisBuild || age.paidVoiceAgeAnswer().isAdultConfirmed
    }
}
