import AeroDJCore
import Foundation
import SwiftUI
#if AERODJ_OWNER_AB
import OSLog
import Security
#endif

/// Owner-only ElevenLabs A/B wiring. Compiled only with the Swift condition
/// `AERODJ_OWNER_AB` (TestFlight `owner_ab: true`). Every other build gets the two
/// pass-through hooks below and nothing else: `liveDefault()` is the on-device renderer
/// and `ownerVoiceTrialEntry()` returns the view unchanged.
///
/// The proxy URL and owner token come only from a Keychain entry the owner fills in at
/// runtime; nothing is compiled in or stored in the repo, Info.plist or build settings.
/// Spend: ElevenLabs Starter, hard 40k-credit ceiling with no usage-based billing, a 9k-credit
/// key cap and the proxy's 9,000-character daily cap. The route is priced at 0 µ$, so the
/// app-side VoiceBudget does not apply to it.
extension VoiceRenderer {
    static func liveDefault() -> VoiceRenderer {
        let base = onDeviceDefault()
        #if AERODJ_OWNER_AB
        let composition = PremiumVoiceRoutes.compose(
            onDevice: base.routes,
            paidProvidersEnabled: OwnerVoiceTrial.paidProvidersEnabled,
            access: .ownerTrial, selectedVoiceID: PremiumVoiceSelectionStore().selectedVoiceID,
            credentials: OwnerProxyKeychain.load(),
            backoff: OwnerVoiceTrial.proxyBackoff)
        OwnerProxyKeychain.logDecision(composition.decision, routeCount: composition.routes.count)
        // Owner, Nov 9 2026 (#433): the same consent as testers. `.noLines` until "Use cloud
        // voice" on copy v3 (#432) (the owner route hears nothing), `.allLines` after it.
        // #719: a nil or unanswered age is also `.noLines`. -Fry
        return VoiceRenderer(routes: composition.routes, budget: base.budget, cache: base.cache,
                             revocations: base.revocations)
            .gated(by: OwnerCloudVoice.consentStore, age: PaidVoiceAgeStore.live)
        #elseif AERODJ_TESTER_VOICE
        // Internal TestFlight tester build (#378): ElevenLabs through an App Attest install token,
        // only after the consent sheet; on-device on any attest failure. AppAttestService+App.swift.
        // Owner, Nov 9 2026 ("I want it all elevenlabs."): every attributed DJ line once copy v3
        // is accepted (#432), nothing before (`CloudVoiceConsentStore.scope`), read per cue.
        // #719: a nil or unanswered age is also `.noLines`. -Fry
        return VoiceRenderer(routes: TesterCloudVoice.compose(onDevice: base.routes), budget: base.budget,
                             cache: base.cache, revocations: base.revocations)
            .gated(by: TesterCloudVoice.consentStore, age: PaidVoiceAgeStore.live)
        #else
        return base
        #endif
    }
}

extension View {
    /// Adds the owner voice picker entry in an `AERODJ_OWNER_AB` build; a no-op otherwise.
    @ViewBuilder func ownerVoiceTrialEntry() -> some View {
        #if AERODJ_OWNER_AB
        modifier(OwnerVoiceTrialEntry())
        #else
        self
        #endif
    }
}

#if AERODJ_OWNER_AB
/// The owner A/B build's cloud-voice consent (owner, Nov 9 2026, #433): the same store type, copy
/// and sheet as the tester build (`CloudVoiceConsentApp`). A decline drops prepared cloud breaks
/// and deletes cached cloud clips, as in the tester build. -Fry
enum OwnerCloudVoice {
    static let consentStore = CloudVoiceConsentStore()
    /// Set once at launch (`TesterCloudVoiceConsentHooks.attach`).
    @MainActor static var preparer: DJBreakPreparer?
    @MainActor static var renderer: VoiceRenderer?

    @MainActor static func record(accepted: Bool) {
        if accepted {
            consentStore.accept()
        } else {
            consentStore.decline()
            let preparer = preparer, renderer = renderer
            Task {
                await preparer?.dropCloudVoiceBreaks()
                await renderer?.purgeCloudClips()
            }
        }
    }
}

extension OwnerVoiceTrial {
    /// One backoff for the proxy route, persisted in UserDefaults so a relaunch during a 429
    /// suspension goes straight to the on-device voice (see `PaidVoiceBackoff`).
    static let proxyBackoff = PaidVoiceBackoff(store: UserDefaultsPaidVoiceBackoffStore())
}

/// Keychain entry (this device only, when unlocked) for the proxy endpoint and owner token.
enum OwnerProxyKeychain {
    private static let service = "com.aerodj.owner-ab.tts-proxy"
    private static let log = Logger(subsystem: "com.aerodj.app", category: "speech")

    static func load() -> PremiumProxyCredentials? {
        guard let endpoint = read("endpoint").flatMap(URL.init(string:)), let token = read("token") else { return nil }
        return PremiumProxyCredentials(endpoint: endpoint, token: token)
    }

    static var hasToken: Bool { read("token")?.isEmpty == false }
    static var endpoint: String { read("endpoint") ?? "" }

    static func save(endpoint: String, token: String?) {
        write("endpoint", endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
        if let token { write("token", token.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    static func clear() {
        for account in ["endpoint", "token"] { SecItemDelete(query(account) as CFDictionary) }
    }

    /// Type, code, catalog index and counts only: never text, voice names, URLs or tokens.
    static func logDecision(_ decision: PremiumVoiceRoutes.Decision, routeCount: Int) {
        switch decision {
        case .included(let index):
            log.notice("voice.route premium=included index=\(index, privacy: .public) routes=\(routeCount, privacy: .public)")
        case .omitted(let reason):
            log.notice("voice.route premium=omitted code=\(reason.rawValue, privacy: .public) routes=\(routeCount, privacy: .public)")
        }
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ account: String, _ value: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return }
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

private struct OwnerVoiceTrialEntry: ViewModifier {
    @State private var showPicker = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, alignment: .leading) {
                Button("Owner voice test") { showPicker = true }
                    .font(.footnote)
                    .padding(8)
                    .accessibilityIdentifier("ownerVoiceTrial.open")
            }
            .sheet(isPresented: $showPicker) { OwnerVoicePickerSheet(isPresented: $showPicker) }
    }
}

/// The owner's voice picker. Persists only the selected voice ID; the token goes to the Keychain.
private struct OwnerVoicePickerSheet: View {
    @Binding var isPresented: Bool
    @State private var selected: String = PremiumVoiceSelectionStore().selectedVoiceID ?? ""
    @State private var endpoint: String = PremiumVoicePickerStatus.initialEndpoint(saved: OwnerProxyKeychain.endpoint)
    @State private var token: String = ""
    private let store = PremiumVoiceSelectionStore()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("DJ voice", selection: $selected) {
                        Text("On-device only").tag("")
                        ForEach(PremiumVoiceCatalog.voices) { voice in
                            VStack(alignment: .leading) {
                                Text(voice.displayName)
                                Text(voice.description).font(.caption).foregroundStyle(.secondary)
                            }
                            .tag(voice.id)
                        }
                    }
                    .pickerStyle(.inline)
                } footer: {
                    Text("ElevenLabs first, on-device voice as fallback. Captions show whole lines. Applies on next launch.")
                }
                Section {
                    TextField("Proxy URL (exact pinned host)", text: $endpoint)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    SecureField(OwnerProxyKeychain.hasToken ? "Token saved (enter to replace)" : "Owner token",
                                text: $token)
                    Button("Clear proxy settings", role: .destructive) {
                        OwnerProxyKeychain.clear()
                        endpoint = ""
                        token = ""
                    }
                } header: {
                    Text("Proxy (owner only)")
                } footer: {
                    Text(PremiumVoicePickerStatus.endpointFooter(endpoint))
                        .accessibilityIdentifier("ownerVoiceTrial.hostCheck")
                }
                Section {
                    // Read-only: catalog index or omit reason code, never the token.
                    Text(PremiumVoicePickerStatus.statusLine(PremiumVoicePickerStatus.pendingDecision(
                        paidProvidersEnabled: OwnerVoiceTrial.paidProvidersEnabled,
                        selectedVoiceID: selected.isEmpty ? nil : selected, endpoint: endpoint,
                        enteredToken: token, hasSavedToken: OwnerProxyKeychain.hasToken)))
                        .font(.footnote.monospaced())
                        .accessibilityIdentifier("ownerVoiceTrial.status")
                    // Read-only: reason and resume time of any 429 / 5xx backoff.
                    Text(OwnerVoiceTrial.proxyBackoff.statusLine())
                        .font(.footnote.monospaced())
                        .accessibilityIdentifier("ownerVoiceTrial.backoff")
                }
            }
            .navigationTitle("Owner voice test")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        store.select(selected.isEmpty ? nil : selected)
                        OwnerProxyKeychain.save(endpoint: endpoint, token: token.isEmpty ? nil : token)
                        token = ""
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isPresented = false }
                }
            }
        }
    }
}
#endif
