import Foundation
import Combine
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Main entry point for the Onelo SDK.
///
/// ```swift
/// let onelo = Onelo(publishableKey: "pk_live_...", baseURL: URL(string: "https://...")!)
/// // Features follow the signed-in Onelo user automatically.
///
/// if onelo.features.feature("export-button").isEnabled {
///     showExportButton()
/// }
/// ```
@MainActor
public final class Onelo: ObservableObject {
    private let httpClient: _OneloHTTPClient
    private let baseURL: URL
    private let callbackScheme: String
    private var heartbeatTimer: Timer?
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// Reconciles the plan after a Store Hand-back (#659). Retained here; the
    /// auth hook holds it weakly.
    private var planChange: PlanChangeRefresher?
    /// Synchronous session observers (#731).
    private var cancellables = Set<AnyCancellable>()

    public let features: OneloFeatures
    public let paywall: OneloPaywall
    public let forms: OneloForms
    public let waitlist: OneloWaitlist
    /// Affiliate referral capture (#929): `affiliates.capture(url:consent:)`.
    public let affiliates: OneloAffiliates
    public let auth: OneloAuthModule
    public let monitor: OneloMonitor
    public let feedback: OneloFeedback

    /// Initializes the Onelo SDK.
    ///
    /// - Parameters:
    ///   - publishableKey: Publishable key from the Onelo dashboard (`onelo_pk_live_...`).
    ///   - callbackScheme: URL scheme for hosted auth callback (e.g. `"myapp"`).
    ///   - baseURL: Onelo API base URL — required, copy from the dashboard snippet.
    ///   - suppressIdentifyWarning: Suppresses the "no userId — call onelo.identify()"
    ///     warning that fires when targeted features resolve in anonymous mode. Set
    ///     to `true` if your app is intentionally anonymous.
    ///   - featureDefaultStatus: Status returned by `features.feature(_:)` for any
    ///     name that isn't (yet) in the cache. Defaults to `.hidden` — fail-closed,
    ///     so a feature instrumented in code but not yet enabled in the dashboard
    ///     stays hidden in production. Pass `.enabled` (typically guarded by a
    ///     `#if DEBUG`) to flip the default during development so new gates render
    ///     their content until you toggle them in the dashboard.
    ///   - appVersion: The host app's release version string (e.g. `"2.3.1"`).
    ///     Optional. Sent to the dashboard alongside `instance_id` and `sdk_version`
    ///     for instance tracking — lets you see which app version each connected
    ///     SDK instance is running.
    ///   - environment: Optional environment tag (`"production"` / `"staging"` /
    ///     `"dev"` / custom). Auto-attached to every monitor event so the Monitor
    ///     dashboard can facet sessions and runs by environment. NOTE: this is the
    ///     Monitor tag and is unrelated to `featureEnvironment` below.
    ///   - featureEnvironment: Explicit Feature environment, `"test"` or `"live"`.
    ///     Forwarded to the backend so it resolves the matching feature snapshot
    ///     regardless of the key prefix — set the SAME value here and in your
    ///     backend SDK so a client and its server agree on env. When omitted, the
    ///     SDK resolves it from the `OneloFeatureEnvironment` Info.plist key, then
    ///     the `ONELO_FEATURE_ENVIRONMENT` process env var; if still unset the
    ///     backend falls back to the key prefix (old behavior). See
    ///     docs/architecture/feature-environment-explicit.md.
    ///   - language: The App's language for its App User (`"de"`, `"pt-PT"`…),
    ///     or `nil` (the default) for the device language. The Hosted Pages and
    ///     this SDK's own texts ("Close", "Sign In", error messages) use it when
    ///     it is one of your App Languages; otherwise the device language when
    ///     it is one, otherwise your App's default (#1074).
    public convenience init(
        publishableKey: String,
        callbackScheme: String = "",
        baseURL: URL,
        suppressIdentifyWarning: Bool = false,
        featureDefaultStatus: FeatureStatus = .hidden,
        autoLifecycleRefresh: Bool = true,
        appVersion: String? = nil,
        environment: String? = nil,
        featureEnvironment: String? = nil,
        language: String? = nil
    ) {
        self.init(
            publishableKey: publishableKey,
            callbackScheme: callbackScheme,
            baseURL: baseURL,
            suppressIdentifyWarning: suppressIdentifyWarning,
            featureDefaultStatus: featureDefaultStatus,
            autoLifecycleRefresh: autoLifecycleRefresh,
            appVersion: appVersion,
            environment: environment,
            featureEnvironment: featureEnvironment,
            language: language,
            makeAuth: { OneloAuth(config: $0) }
        )
    }

    /// Test runs only (#1221): the same parameters as the public initializer,
    /// with the session kept in `storage`, in memory, so the Keychain is never
    /// touched. SPI, not `#if DEBUG`, so a release-built runner (sdk-e2e) can
    /// use it.
    @_spi(Testing)
    public convenience init(
        publishableKey: String,
        callbackScheme: String = "",
        baseURL: URL,
        suppressIdentifyWarning: Bool = false,
        featureDefaultStatus: FeatureStatus = .hidden,
        autoLifecycleRefresh: Bool = true,
        appVersion: String? = nil,
        environment: String? = nil,
        featureEnvironment: String? = nil,
        language: String? = nil,
        storage: OneloInMemorySessionStorage
    ) {
        self.init(
            publishableKey: publishableKey,
            callbackScheme: callbackScheme,
            baseURL: baseURL,
            suppressIdentifyWarning: suppressIdentifyWarning,
            featureDefaultStatus: featureDefaultStatus,
            autoLifecycleRefresh: autoLifecycleRefresh,
            appVersion: appVersion,
            environment: environment,
            featureEnvironment: featureEnvironment,
            language: language,
            makeAuth: { OneloAuth(config: $0, storage: storage) }
        )
    }

    /// Designated initializer. `makeAuth` builds the `OneloAuth` from the
    /// resolved config: apps get `OneloAuth(config:)` (the Keychain); tests
    /// build one over an in-memory store so they never touch the real Keychain
    /// (#732), optionally with its `initialize()` skipped.
    init(
        publishableKey: String,
        callbackScheme: String = "",
        baseURL: URL,
        suppressIdentifyWarning: Bool = false,
        featureDefaultStatus: FeatureStatus = .hidden,
        autoLifecycleRefresh: Bool = true,
        appVersion: String? = nil,
        environment: String? = nil,
        featureEnvironment: String? = nil,
        language: String? = nil,
        makeAuth: (OneloConfig) -> OneloAuth
    ) {
        // Resolve the feature environment: explicit arg → Info.plist
        // (OneloFeatureEnvironment) → process env (ONELO_FEATURE_ENVIRONMENT).
        // Normalize to "test"/"live" only; anything else (incl. empty plist
        // entries) becomes nil so we never send a junk `environment` param —
        // the backend then falls back to the key prefix.
        let rawFeatureEnv = featureEnvironment
            ?? (Bundle.main.object(forInfoDictionaryKey: "OneloFeatureEnvironment") as? String)
            ?? ProcessInfo.processInfo.environment["ONELO_FEATURE_ENVIRONMENT"]
        let resolvedFeatureEnv: String? = (rawFeatureEnv == "test" || rawFeatureEnv == "live") ? rawFeatureEnv : nil
        self.baseURL = baseURL
        self.callbackScheme = callbackScheme
        // Auth is constructed FIRST: it owns BOTH the shared OneloEventStream
        // (single SSE connection per app, shared between auth-event and
        // feature-deploy listeners) AND the shared `_OneloSecurityContext` — the
        // single source of truth for the attest bearer + codesign fingerprint.
        // Both are injected into the sibling transports below so the entire SDK
        // reads ONE security context: a token written once by the producer
        // (OneloAuth) is visible to every transport with nothing to mirror.
        let oneloAuth = makeAuth(OneloConfig(
            publishableKey: publishableKey,
            apiUrl: baseURL,
            callbackScheme: callbackScheme,
            suppressIdentifyWarning: suppressIdentifyWarning,
            language: language
        ))
        let securityContext = oneloAuth.securityContext
        let client = _OneloHTTPClient(publishableKey: publishableKey, baseURL: baseURL, securityContext: securityContext)
        self.httpClient = client
        let monitorInstance = OneloMonitor(publishableKey: publishableKey, apiUrl: baseURL.absoluteString, environment: environment, securityContext: securityContext)
        self.monitor = monitorInstance
        let featuresModule = OneloFeatures(
            client: client,
            eventStream: oneloAuth.eventStream,
            monitor: monitorInstance,
            suppressIdentifyWarning: suppressIdentifyWarning,
            defaultStatus: featureDefaultStatus,
            appVersion: appVersion,
            featureEnvironment: resolvedFeatureEnv,
            // The signed-in user's access token proves the user on every
            // Features call (#519); the shared stream already has it from auth.
            userToken: oneloAuth.userToken
        )
        self.features = featuresModule
        // #37 — gate the discovery batch-ping on the App Attest token being ready
        // so cold-start pings don't 403 tokenless (bounded wait; no-op on macOS /
        // once the token lands). Returns whether the ping may proceed: false =
        // token still pending after the wait → _batchPing skips + defers to the
        // re-ping below. Weak-captures OneloAuth to avoid a retain cycle.
        featuresModule._attestReadyGate = { [weak oneloAuth] in
            await oneloAuth?._awaitAttestReady()
            return oneloAuth?._discoveryAttestReady() ?? true
        }
        // #37 — when the attest token arrives after a cold-start skip (fresh-install
        // attestation can exceed the 5s wait cap), re-fire the deferred discovery
        // ping. `_retryPendingDiscoveryPing` is a no-op unless a send was skipped,
        // so a normal token-ready start (which already pinged) is NOT double-pinged
        // when `$attestToken` replays. Same signal that feeds securityContext.
        Task { [weak featuresModule, weak oneloAuth] in
            guard let auth = oneloAuth else { return }
            for await token in auth.$attestToken.values where token != nil {
                await featuresModule?._retryPendingDiscoveryPing()
                break
            }
        }
        self.paywall = OneloPaywall(client: client)
        self.forms = OneloForms(client: client)
        self.waitlist = OneloWaitlist(client: client, language: language)
        self.affiliates = OneloAffiliates(client: client) { [weak oneloAuth] in
            await MainActor.run {
                guard let s = oneloAuth?.currentSession else { return nil }
                return (accessToken: s.accessToken, userId: s.user.id)
            }
        }
        self.feedback = OneloFeedback(client: client, features: featuresModule, userToken: oneloAuth.userToken)
        // #681 — the feedback chrome follows the one brand-token model.
        Task { @MainActor [weak feedback = self.feedback, weak oneloAuth] in
            guard let auth = oneloAuth else { return }
            for await t in auth.$brandTokens.values {
                guard let feedback else { break }
                feedback.brandTokens = t
            }
        }
        self.auth = OneloAuthModule(auth: oneloAuth)

        // Wire the upsell tap router: "Available in <plan>" UI (menu badges
        // etc.) routes through the singleton because FeatureState has no
        // client reference. Last-created instance wins — the standard
        // single-instance setup.
        OneloUpgradeRouter.shared.install { [weak self] plan in
            Task { await self?.openUpgrade(forPlan: plan) }
        }

        // FAZA 3 — wire per-request App Attest assertions + self-heal into the
        // features/paywall transport. The provider forwards to OneloAuth's shared
        // OneloAppAttest and returns nil until attestation is set up (→ the legacy
        // X-Attest-Token bearer still applies), so ordering is not a concern.
        self.httpClient.assertionProvider = { [weak authObject = self.auth.authObject] m, p, q, b in
            await authObject?.assertionHeaders(method: m, path: p, query: q, body: b)
        }
        self.httpClient.onAttestReject = { [weak authObject = self.auth.authObject] _ in
            Task { @MainActor in authObject?.resetAttestedKeyForSelfHeal() }
        }

        // Features follow the identity (onelo-swift-staging#1). At launch with a stored
        // session, render that user's persisted snapshot (unconfirmed) at once —
        // not the anonymous one — and let refreshes wait for the restore, so
        // nothing resolves anonymously ahead of the restored user. The identity
        // itself loads from the session watcher below; when the restore ends
        // without a session, the watcher after it loads the signed-out identity.
        //
        // Nothing is mirrored for transport security: the attest bearer + codesign
        // fingerprint reach every transport through the shared `securityContext`.
        featuresModule._identityPending = { [weak oneloAuth] in
            oneloAuth?.isRestoringSession ?? false
        }
        // #731: tell features about a sign-in synchronously, before the host
        // app's own observers run and before the async session watcher below
        // loads the identity — so a host that awaits `ready()` on `isAllowedIn`
        // waits for the signed-in user's snapshot, not the previous one.
        oneloAuth.$currentSession
            .map { $0?.user.id }
            .removeDuplicates()
            .sink { [weak featuresModule] uid in featuresModule?._signedInUserWillChange(to: uid) }
            .store(in: &cancellables)
        if oneloAuth.isRestoringSession, let storedUserId = oneloAuth.storedUserIdSync() {
            featuresModule._seedPersistedSnapshot(userId: storedUserId)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for await restoring in self.auth.authObject.$isRestoringSession.values where !restoring {
                if self.auth.authObject.currentSession == nil {
                    await self.features._loadInitialIdentityIfNeeded()
                }
                break
            }
        }

        // React to auth session changes. We track (userId, entitlement) by hand
        // instead of `removeDuplicates(user.id)` so we can distinguish THREE
        // cases that a single emit could be:
        //
        //  • USER changed (login / logout / user-switch) → full re-identify:
        //    mirror the monitor id, re-subscribe the SSE features stream, and
        //    start/stop the heartbeat. (Same as before.)
        //  • SAME user, ENTITLEMENT changed (plan upgrade/downgrade picked up by
        //    revalidateEntitlement after a purchase) → re-resolve features with a
        //    LIGHT REST refresh. Without this, a buyer's newly-unlocked features
        //    stayed greyed until app foreground/heartbeat (~13min) because the
        //    old user-id-only watcher saw "same user" and did nothing.
        //  • Token refresh (same user, same entitlement, new accessToken, every
        //    ~13min) → NO-OP. We MUST NOT tear down + reopen the SSE on a token
        //    rotation (caused 499s in nginx + feature drift right after login).
        Task { @MainActor [weak self] in
            guard let self else { return }
            var lastUserId: String? = nil
            var lastEntitlement: OneloEntitlement? = nil
            var seenFirst = false
            for await session in self.auth.authObject.$currentSession.values {
                let uid = session?.user.id
                let ent = session?.user.entitlement
                let isFirst = !seenFirst
                let userChanged = !seenFirst || uid != lastUserId
                let entChanged = seenFirst && uid == lastUserId && ent != lastEntitlement
                lastUserId = uid
                lastEntitlement = ent
                seenFirst = true

                if userChanged {
                    self.monitor.setUserId(uid)
                    // The launch's first `nil` while a stored session is still
                    // being restored is not a signed-out identity: loading it
                    // would put the anonymous snapshot in front of the user.
                    let restorePending = uid == nil && self.auth.authObject.isRestoringSession
                    if restorePending {
                        // The restore watcher above loads the outcome.
                    } else if isFirst && uid == nil {
                        await self.features._loadInitialIdentityIfNeeded()
                    } else {
                        await self.features._load(userId: uid)
                    }
                    if let session {
                        // #929: a referral kept on this device goes to the user who signs in.
                        Task { [affiliates = self.affiliates] in await affiliates.claimForSession() }
                        self.startHeartbeat(accessToken: session.accessToken)
                    } else {
                        self.stopHeartbeat()
                    }
                } else if entChanged {
                    await self.features.refresh(force: true)
                }
                // else: token refresh → no-op (preserves SSE stability).
            }
        }

        // #659: a purchase / plan switch handed back by any hosted container
        // (auth view store, portal, browser deep link) reconciles features +
        // entitlement at once, instead of waiting for the stream. One
        // refresher, so the containers cannot drift.
        let refresher = PlanChangeRefresher(
            refreshFeatures: { [weak featuresModule] in await featuresModule?.refresh(force: true) },
            revalidateEntitlement: { [weak oneloAuth] in _ = await oneloAuth?.revalidateEntitlement() },
            snapshot: { [weak featuresModule] in featuresModule?.snapshotKey() ?? "" }
        )
        self.planChange = refresher
        oneloAuth.planChangeHandler = { [weak refresher] change in
            Task { @MainActor in await refresher?.handBack(change) }
        }

        if autoLifecycleRefresh {
            registerLifecycleObservers()
        }
    }

    deinit {
        for token in lifecycleObservers {
            NotificationCenter.default.removeObserver(token)
            #if canImport(AppKit)
            NSWorkspace.shared.notificationCenter.removeObserver(token)
            #endif
        }
    }

    // MARK: - Lifecycle refresh
    //
    // App Nap aggressively suspends URLSession activity for `.accessory` macOS
    // apps (menu-bar tools, voice assistants). The SSE socket stays
    // `ESTABLISHED` but stops delivering data — Apple's recommended response is
    // to re-sync on app foreground / system wake, not to fight App Nap with a
    // power-assertion (battery anti-pattern).
    //
    // The auto-registered observers below call `features.refresh()`, which
    // pulls a fresh snapshot via REST and is debounced internally so the
    // foreground + wake notifications coalesce to a single network call.
    // Opt out via `autoLifecycleRefresh: false` if you orchestrate refresh
    // yourself.

    private func registerLifecycleObservers() {
        // Resync on lifecycle, NOT just refresh. App Nap can suspend both the
        // SSE socket AND the healthcheck timer at the same time, so the
        // periodic detector can't rescue us — the system-delivered foreground/
        // wake notification is the only reliable trigger to:
        //   1) tear down a likely-zombie SSE and reopen a fresh one
        //   2) pull a snapshot via REST so the cache updates immediately
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.features._resyncOnLifecycle()
            }
        }
        #if canImport(AppKit)
        lifecycleObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSApplication.willBecomeActiveNotification,
                object: nil, queue: .main, using: handler
            )
        )
        lifecycleObservers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil, queue: .main, using: handler
            )
        )
        #elseif canImport(UIKit)
        lifecycleObservers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil, queue: .main, using: handler
            )
        )
        #endif
    }

    /// Deprecated: the signed-in Onelo user is used automatically. Onelo Auth
    /// is mandatory (#511), and every Features call proves that user with
    /// their access token, so there is nothing to identify. `userIdHash` is
    /// ignored (Secure Mode is retired). Kept so existing code compiles.
    ///
    /// Without an Onelo session the id is still sent unverified until the
    /// server stops trusting it (#521); with one, the token decides the user.
    @available(*, deprecated, message: "The signed-in Onelo user is used automatically; Features calls prove them with their access token. userIdHash is ignored.")
    public func identify(_ userId: String, userIdHash: String? = nil) async {
        await features._load(userId: userId)
        self.monitor.setUserId(userId)
    }

    /// Clear the active identity. Use when the host's own auth signs the
    /// user out. (Onelo Auth has its own ``signOut`` flow that already
    /// resets state via the session watcher — call this only in
    /// identity-mode deployments.)
    public func clearIdentity() async {
        await features._load(userId: nil)
        self.monitor.setUserId(nil)
    }

    // MARK: - Upgrade flow ("Available in <plan>" tap)

    /// Resolves the right upgrade destination for `plan` and opens it in the
    /// SDK's own portal window (#606), returning when it closes. The BACKEND
    /// decides the target (single source of truth for billing state): active
    /// subscribers land on the plan switch with the target plan pinned (one
    /// explicit click to confirm — the link never executes the change itself);
    /// users without a paid plan land on the hosted store; with plan changes
    /// off, the portal explains it. A purchase or switch made there closes the
    /// window, and the new plan reaches `features` over the Event Stream.
    ///
    /// Requires a signed-in user. Wired automatically to upsell menu badges
    /// via ``OneloUpgradeRouter``; call directly from custom upsell UI.
    @MainActor
    public func openUpgrade(forPlan plan: String) async {
        if auth.authObject.currentSession?.isExpired == true {
            _ = try? await auth.authObject.refreshSession()
        }
        guard let session = auth.authObject.currentSession else {
            print("[Onelo] openUpgrade: no signed-in user — upgrade flow requires a session")
            return
        }
        // App Review guideline 3.1.1 — nothing to open on an Apple platform.
        // A silent no-op with a log rather than a thrown error: this is wired
        // to upsell badges via OneloUpgradeRouter, and a tap that throws would
        // have to be handled in every host app. The backend 409 is the real
        // enforcement; this makes the reason visible while building.
        guard auth.authObject.inAppStoreAllowed else {
            print("[Onelo] openUpgrade: the in-app store is closed on Apple platforms "
                  + "(App Review 3.1.1). Buyers purchase on your website and sign in here. "
                  + "To take compliance on yourself, switch Paywall → Store → Access Gate.")
            return
        }
        var query: [URLQueryItem] = [
            URLQueryItem(name: "key", value: httpClient.publishableKey),
            URLQueryItem(name: "plan", value: plan),
            // #1039: the App's language, else the device language (#1074); the
            // backend picks the Page Language.
            URLQueryItem(name: "lang", value: auth.authObject.config.requestLanguage()),
        ]
        if !callbackScheme.isEmpty {
            query.append(URLQueryItem(name: "callback_scheme", value: callbackScheme))
        }
        do {
            let resp = try await httpClient.get(
                path: "/api/sdk/paywall/upgrade-initiate",
                queryItems: query,
                headers: ["Authorization": "Bearer \(session.accessToken)"]
            )
            guard let urlStr = resp["upgrade_url"] as? String, let url = URL(string: urlStr) else {
                print("[Onelo] openUpgrade: malformed upgrade-initiate response")
                return
            }
            await auth.authObject.adoptBrandTokens(fromJSON: resp) // #681
            // #606 — the SDK's own portal container, not the system browser: a
            // browser tab never hands a finished purchase or plan switch back.
            // The container decodes every hand-back, closes itself, and the
            // entitlement is re-read before this returns.
            await auth.authObject.presentInPortalContainer(url)
        } catch {
            print("[Onelo] openUpgrade failed: \(error)")
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeat(accessToken: String) {
        stopHeartbeat()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 780, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                // Refresh token if expired so the heartbeat doesn't silently 401
                if self.auth.authObject.currentSession?.isExpired == true {
                    _ = try? await self.auth.authObject.refreshSession()
                }
                guard let session = self.auth.authObject.currentSession else { return }
                var request = URLRequest(url: self.baseURL.appendingPathComponent("/api/sdk/presence/heartbeat"))
                request.httpMethod = "POST"
                request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
                request.setValue(OneloInstanceId.current(), forHTTPHeaderField: "X-Onelo-Instance-Id")
                _ = try? await URLSession.shared.data(for: request)
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }
}

