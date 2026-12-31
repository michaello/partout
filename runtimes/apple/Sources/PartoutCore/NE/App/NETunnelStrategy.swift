// SPDX-FileCopyrightText: 2026 Davide De Rosa
//
// SPDX-License-Identifier: GPL-3.0

@preconcurrency import NetworkExtension

/// A tunnel strategy based on `NETunnelProviderManager`.
public actor NETunnelStrategy {
    private let ctx: LogContext

    private let bundleIdentifier: String

    private let source: AsyncStream<ProfilesEvent>

    private let coder: NEProtocolCoder

    private let preferences: NETunnelPreferences

    private let fingerprint: @Sendable (Profile) -> String?

    private let protection: @Sendable () throws -> NETunnelProtection

    private nonisolated let managerSnapshotsSubject: CurrentValueStream<[Profile.ID: NETunnelManagerSnapshot]>

    private var allManagers: [Profile.ID: NETunnelProviderManager] {
        didSet {
            publishManagerSnapshots()
        }
    }

    private var sourceTask: Task<Void, Never>?

    private var mutationTail: Task<Void, Never>?

#if os(macOS)
    private var refreshTask: Task<Void, Never>?
    private var sourceIDs = Set<Profile.ID>()
#endif

    private var didLoadManagers = false

    public init(
        bundleIdentifier: String,
        source: AsyncStream<ProfilesEvent>,
        coder: NEProtocolCoder,
        protection: @escaping @Sendable () throws -> NETunnelProtection = { .disabled },
        fingerprint: @escaping @Sendable (Profile) -> String?
    ) {
        self.init(
            bundleIdentifier: bundleIdentifier,
            source: source,
            coder: coder,
            preferences: .live,
            protection: protection,
            fingerprint: fingerprint
        )
    }

    init(
        bundleIdentifier: String,
        source: AsyncStream<ProfilesEvent>,
        coder: NEProtocolCoder,
        preferences: NETunnelPreferences,
        protection: @escaping @Sendable () throws -> NETunnelProtection = { .disabled },
        fingerprint: @escaping @Sendable (Profile) -> String?
    ) {
        ctx = LogContext(swiftCategory: .ne)
        pp_log(ctx, .info, "NETunnelStrategy.init()")
        self.bundleIdentifier = bundleIdentifier
        self.source = source
        self.coder = coder
        self.preferences = preferences
        self.fingerprint = fingerprint
        self.protection = protection
        managerSnapshotsSubject = CurrentValueStream([:])
        allManagers = [:]

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onVPNStatus),
            name: .NEVPNStatusDidChange,
            object: nil
        )
    }

    deinit {
#if os(macOS)
        refreshTask?.cancel()
#endif
        sourceTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }
}

// MARK: - TunnelObservableStrategy

extension NETunnelStrategy: TunnelObservableStrategy {
    public func prepare(purge: Bool) async throws {
        guard sourceTask == nil else {
            return
        }
#if os(macOS)
        for name in [Notification.Name.NEVPNConfigurationChange, Notification.Name("NSApplicationDidBecomeActiveNotification")] {
            NotificationCenter.default.addObserver(self, selector: #selector(onConfigurationChange), name: name, object: nil)
        }
#endif
        let source = self.source
        sourceTask = Task { [weak self] in
            for await event in source {
                guard let self else { return }
                await self.onSourceEvent(event)
            }
        }
    }

    public func install(_ profile: Profile, connect: Bool, options: Sendable?) async throws {
        try await withMutation { strategy in
            let policy = try strategy.protection()
            try policy.validate(profile)
            try await strategy.loadManagersIfNeeded()
            try strategy.requireUnchangedProtection(policy)
            if connect {
                // A switch has no verified gap-free transition yet. Reject it before
                // touching the current manager, including when enabling protection.
                try strategy.validateConnectionTransition(to: profile.id, protection: policy)
                if policy == .disabled {
                    try await strategy.disconnectCurrentManagers()
                }
            }
            let nsOptions = options as? [String: NSObject]
            try await strategy.performSave(profile, forConnecting: connect, options: nsOptions)
        }
    }

    public func uninstall(profileId: Profile.ID) async throws {
        try await withMutation { strategy in
            try await strategy.performRemove(profileId: profileId)
        }
    }

    public func disconnect(from profileId: Profile.ID) async throws {
        try await withMutation { strategy in
            try await strategy.performDisconnect(from: profileId)
        }
    }

    public func sendMessage(_ message: Data, to profileId: Profile.ID) async throws -> Data? {
        let session = try await withMutation { strategy in
            guard let manager = strategy.allManagers[profileId],
                  manager.connection.status.asTunnelStatus != .inactive else {
                return SendableProviderSession(nil)
            }
            try await strategy.preferences.load(manager)
            return SendableProviderSession(manager.connection as? NETunnelProviderSession)
        }
        guard let session = session.value else {
            return nil
        }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(message) { response in
                    continuation.resume(returning: response)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public nonisolated var didUpdateActiveProfiles: AsyncStream<[Profile.ID: TunnelSnapshot]> {
        let stream = activeProfilesStream
        return AsyncStream { [weak self] continuation in
            let task = Task { [weak self] in
                for await activeProfiles in stream {
                    guard let self else {
                        continuation.finish()
                        return
                    }
                    guard !Task.isCancelled else {
                        pp_log(ctx, .debug, "Cancelled NETunnelStrategy.didUpdateActiveProfiles")
                        break
                    }
                    continuation.yield(activeProfiles)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

// MARK: - CRUD

extension NETunnelStrategy {
    public func save(_ profile: Profile, forConnecting: Bool, options: [String: NSObject]?) async throws {
        let options = SendableTunnelOptions(options)
        try await withMutation { strategy in
            try await strategy.performSave(
                profile,
                forConnecting: forConnecting,
                options: options.value
            )
        }
    }

    public func remove(profileId: Profile.ID) async throws {
        try await withMutation { strategy in
            try await strategy.performRemove(profileId: profileId)
        }
    }
}

extension NETunnelStrategy {
    public enum ProtectionError: Error, Equatable {
        case disconnectRequiresDisablingProtection
        case removalRequiresDisablingProtection
        case reconfigurationRequiresDisablingProtection
        case profileSwitchRequiresDisablingProtection
        case devicePolicyStillRequiresVPN
        case savedConfigurationDoesNotMeetPolicy
        case policyChangedDuringOperation
    }

    /// Persist device policy on the same queue as manager changes. All production
    /// policy writers must use this boundary; a fresh read alone cannot make an
    /// awaited NetworkExtension save atomic with an unrelated file write.
    public func withDevicePolicyMutation(
        _ persist: @escaping @Sendable () throws -> Void
    ) async throws {
        try await withMutation { _ in
            try persist()
        }
    }

    /// Call only after the user explicitly chooses to allow unprotected internet
    /// and the device policy has been persisted as disabled.
    public func allowUnprotectedInternet(from profileId: Profile.ID) async throws {
        try await withMutation { strategy in
            guard try strategy.protection() == .disabled else {
                throw ProtectionError.devicePolicyStillRequiresVPN
            }
            try await strategy.loadManagersIfNeeded()
            try strategy.requireUnchangedProtection(.disabled)
            guard let manager = strategy.allManagers[profileId] else { return }
            try await strategy.saveManager(manager, expectedProtection: .disabled, allowsProtectionRelease: true) {
                if let proto = $0.protocolConfiguration as? NETunnelProviderProtocol {
                    var configuration = proto.providerConfiguration ?? [:]
                    configuration.removeValue(forKey: NETunnelProtection.configurationKey)
                    proto.providerConfiguration = configuration
                    // Force a normal configuration rebuild on the next source update.
                    proto.fingerprint = nil
                    $0.protocolConfiguration = proto
                }
                $0.isOnDemandEnabled = false
            }
            try await strategy.stopManager(manager)
        }
    }
}

private extension NETunnelStrategy {
    func requireUnchangedProtection(_ expected: NETunnelProtection) throws {
        guard try protection() == expected else {
            throw ProtectionError.policyChangedDuringOperation
        }
    }

    func loadManagersIfNeeded() async throws {
        guard !didLoadManagers else { return }
        allManagers = try await reloadAllManagers()
        didLoadManagers = true
    }

    func isProtected(_ manager: NETunnelProviderManager) throws -> Bool {
        guard let proto = manager.tunnelProtocol else { return false }
        return try NETunnelProtection(protocolConfiguration: proto) == .requireVPN
    }

    func configurationFingerprint(_ profile: Profile, protection: NETunnelProtection) -> String? {
        guard let value = fingerprint(profile) else { return nil }
        return protection == .requireVPN ? value + ":Partout.RequireVPN:v1" : value
    }

    func validateProtectedManager(_ manager: NETunnelProviderManager) throws {
#if os(tvOS)
        throw NETunnelProtectionError.unsupportedPlatform
#else
        guard #available(macOS 26, iOS 26, *) else {
            throw NETunnelProtectionError.unsupportedPlatform
        }
        guard let proto = manager.tunnelProtocol,
              try NETunnelProtection(protocolConfiguration: proto) == .requireVPN,
              proto.includeAllNetworks,
              !proto.disconnectOnSleep,
              !proto.excludeLocalNetworks,
              !proto.excludeAPNs,
              !proto.excludeCellularServices,
              !proto.excludeDeviceCommunication,
              manager.isEnabled,
              manager.isOnDemandEnabled,
              let rules = manager.onDemandRules, rules.count == 1,
              let rule = rules.first as? NEOnDemandRuleConnect,
              rule.interfaceTypeMatch == .any,
              rule.dnsSearchDomainMatch == nil,
              rule.dnsServerAddressMatch == nil,
              rule.ssidMatch == nil,
              rule.probeURL == nil else {
            throw ProtectionError.savedConfigurationDoesNotMeetPolicy
        }
#endif
    }

    func validateConnectionTransition(to profileId: Profile.ID, protection: NETunnelProtection) throws {
        for (currentId, manager) in allManagers {
            let protected = try isProtected(manager)
            let needsDisconnect = manager.connection.status.asTunnelStatus != .inactive || manager.isOnDemandEnabled
            if protected, currentId != profileId {
                throw ProtectionError.profileSwitchRequiresDisablingProtection
            }
            if protection == .requireVPN, needsDisconnect, currentId != profileId {
                throw ProtectionError.profileSwitchRequiresDisablingProtection
            }
        }
    }

    func performSave(_ profile: Profile, forConnecting: Bool, options: [String: NSObject]?) async throws {
        profile.log(.ne, .notice, withPreamble: "Encoded profile:")

        let policy = try protection()
        try policy.validate(profile)
        try await loadManagersIfNeeded()
        try requireUnchangedProtection(policy)
        if forConnecting {
            try validateConnectionTransition(to: profile.id, protection: policy)
        }
        let protectedManagers = try allManagers.filter { try isProtected($0.value) }
        if let existing = protectedManagers[profile.id] {
            // Even a same-profile settings replacement requires transition evidence.
            guard policy == .requireVPN,
                  let expectedFingerprint = configurationFingerprint(profile, protection: policy),
                  existing.fingerprint == expectedFingerprint else {
                throw ProtectionError.reconfigurationRequiresDisablingProtection
            }
            if forConnecting {
                // Reload OS state instead of trusting a marker or cached hash.
                try await preferences.load(existing)
                try requireUnchangedProtection(policy)
                guard existing.tunnelProtocol?.profileId == profile.id,
                      existing.tunnelProtocol?.providerBundleIdentifier == bundleIdentifier,
                      existing.fingerprint == expectedFingerprint else {
                    throw ProtectionError.reconfigurationRequiresDisablingProtection
                }
                try validateProtectedManager(existing)
                try existing.connection.startVPNTunnel(options: options)
            }
            return
        }
        if policy == .requireVPN {
            guard protectedManagers.isEmpty else {
                throw ProtectionError.profileSwitchRequiresDisablingProtection
            }
            // Reconciliation must not select and enable arbitrary synced profiles.
            // The first strict manager is installed by an explicit connect action.
            guard forConnecting else {
                throw ProtectionError.reconfigurationRequiresDisablingProtection
            }
        }
        let proto = try coder.protocolConfiguration(from: profile)
        try requireUnchangedProtection(policy)
        // A coder may read device policy independently. Never overwrite a newly
        // strict protocol with an older disabled policy captured by this method.
        if policy == .disabled,
           try NETunnelProtection(protocolConfiguration: proto) == .requireVPN {
            throw ProtectionError.policyChangedDuringOperation
        }
        try policy.apply(to: proto, profile: profile)

        // Protection settings are part of the saved configuration identity.
        proto.profileId = profile.id
        proto.fingerprint = configurationFingerprint(profile, protection: policy)

        let manager = try await saveManager(profile.id, expectedProtection: policy) {
            $0.localizedDescription = profile.name
            $0.protocolConfiguration = proto

            let shouldEnableOnDemand: Bool
            if policy == .requireVPN {
                $0.onDemandRules = [NEOnDemandRuleConnect()]
                shouldEnableOnDemand = true
            } else if profile.isInteractive {
                shouldEnableOnDemand = false
            } else if let onDemandModule = profile.firstModule(ofType: OnDemandModule.self, ifActive: true) {
                let rules = onDemandModule.neRules(self.ctx)
                if !rules.isEmpty {
                    $0.onDemandRules = rules
                } else {
                    $0.onDemandRules = [NEOnDemandRuleConnect()]
                }
                shouldEnableOnDemand = true
            } else {
                shouldEnableOnDemand = false
            }

            // Do not enable an inactive manager unless connecting explicitly.
            // A running manager can adopt on-demand changes without reconnecting.
            let tunnelStatus = $0.connection.status.asTunnelStatus
            let isRunning = [.active, .activating].contains(tunnelStatus)
            let canEnableOnDemand = forConnecting || isRunning || $0.isOnDemandEnabled
            $0.isEnabled = policy == .requireVPN || forConnecting || $0.isEnabled
            $0.isOnDemandEnabled = (policy == .requireVPN || canEnableOnDemand) && shouldEnableOnDemand
        }

        // Track the new/updated manager
        allManagers[profile.id] = manager

        // Initiate a connection if requested
        if forConnecting {
            try requireUnchangedProtection(policy)
            try manager.connection.startVPNTunnel(options: options)
        }
    }

    func performRemove(profileId: Profile.ID) async throws {
        let policy = try protection()
        try await loadManagersIfNeeded()
        try requireUnchangedProtection(policy)
        guard let manager = allManagers[profileId] else {
            return
        }
        guard try protection() == .disabled, try !isProtected(manager) else {
            throw ProtectionError.removalRequiresDisablingProtection
        }
        // A cached unprotected manager may now refer to a saved strict
        // configuration. Reload before deciding that deletion is permitted.
        try await preferences.load(manager)
        try Task.checkCancellation()
        guard try protection() == .disabled, try !isProtected(manager) else {
            throw ProtectionError.removalRequiresDisablingProtection
        }
        try await preferences.remove(manager)
        allManagers.removeValue(forKey: profileId)
    }
}

// MARK: - Source events

private extension NETunnelStrategy {
    func onSourceEvent(_ event: ProfilesEvent) async {
        do {
            try await withMutation { strategy in
                await strategy.performSourceEvent(event)
            }
        } catch is CancellationError {
            pp_log(ctx, .debug, "Cancelled source event")
        } catch {
            pp_log(ctx, .error, "Unable to process source event: \(error)")
        }
    }

    func performSourceEvent(_ event: ProfilesEvent) async {
        switch event {
        case .snapshot(let profiles):
            await performSourceSnapshot(profiles)
        case .changes(let changes):
            for change in changes {
                await performSourceChange(change)
            }
        }
    }

    func performSourceSnapshot(_ profiles: [Profile]) async {
        pp_log(ctx, .debug, "Reconcile source snapshot: \(profiles.map(\.id))")
#if os(macOS)
        sourceIDs = Set(profiles.map(\.id))
#endif
        var managers: [Profile.ID: NETunnelProviderManager]
        do {
            managers = try await reloadAllManagers()
            didLoadManagers = true
        } catch {
            pp_log(ctx, .fault, "Unable to reload managers: \(error)")
            return
        }

        // Remove managers that are no longer backed by the source.
        let profileIds = Set(profiles.map(\.id))
        let retainsUnownedManagers = (try? protection()) != .disabled
        managers = managers.filter {
            let profileId = $0.key
            guard profileIds.contains(profileId) else {
                // Source deletion or an iCloud snapshot cannot release protection.
                // Preserve malformed policy markers as well as armed managers.
                let protected = (try? isProtected($0.value)) ?? true
                if protected || retainsUnownedManagers { return true }
                pp_log(ctx, .debug, "Ignore manager (unowned id: \(profileId))")
                return false
            }
            return true
        }

        // Publish retained managers before saving so updates reuse them.
        allManagers = managers

        pp_log(ctx, .info, "Saving \(profiles.count) profiles...")
        let startDate = Date()
        var actuallySaved = 0
        for profile in profiles {
            // If the profile is associated with a manager, ensure that
            // it truly requires an update by comparing fingerprints.
            if let manager = managers[profile.id], let fp = manager.fingerprint {
                let expectedFingerprint = try? configurationFingerprint(profile, protection: protection())
                guard fp != expectedFingerprint else {
                    pp_log(ctx, .debug, "Manager \(profile.id) is up-to-date (fingerprint matches)")
                    actuallySaved += 1
                    continue
                }
            }
            pp_log(ctx, .info, "Manager \(profile.id) requires update (fingerprint differs)")
            do {
                try await performSave(profile, forConnecting: false, options: [:])
                actuallySaved += 1
            } catch {
                pp_log(ctx, .error, "Unable to save profile \(profile.id): \(error)")
            }
        }
        let elapsed = -startDate.timeIntervalSinceNow
        pp_log(ctx, .info, "Saved \(actuallySaved)/\(profiles.count) profiles in: \(elapsed)")
    }

    func performSourceChange(_ change: ProfilesEvent.Change) async {
        switch change {
        case .upsert(let profile):
#if os(macOS)
            sourceIDs.insert(profile.id)
#endif
            pp_log(ctx, .info, "Source upsert: \(profile.id)")
            do {
                try await performSave(
                    profile,
                    forConnecting: false,
                    options: [:]
                )
            } catch {
                pp_log(ctx, .error, "Unable to save profile \(profile.id): \(error)")
            }
        case .remove(let profileId):
#if os(macOS)
            sourceIDs.remove(profileId)
#endif
            pp_log(ctx, .info, "Source remove: \(profileId)")
            do {
                try await performRemove(profileId: profileId)
            } catch {
                pp_log(ctx, .error, "Unable to remove profile \(profileId): \(error)")
            }
        }
    }
}

// MARK: - Notifications

#if os(macOS)
extension NETunnelStrategy {
    // Called only while the app has verified its independent packet filter.
    // Never reinstall a manager, turn on a disabled rule or switch servers here.
    public func maintainOnDemand(_ profile: Profile, connected: Bool, recoveryMessage: Data) async throws {
        guard !profile.isInteractive else { return }
        try await withMutation { strategy in
            let policy = try strategy.protection()
            let managers: [Profile.ID: NETunnelProviderManager]
            if connected {
                managers = strategy.allManagers
            } else {
                // Launch Services may only register the tunnel after login.
                managers = try await strategy.reloadAllManagers(removeMalformed: false)
                try Task.checkCancellation()
                try strategy.requireUnchangedProtection(policy)
            }
            guard let manager = managers[profile.id],
                  manager.isEnabled, manager.isOnDemandEnabled,
                  let fingerprint = strategy.configurationFingerprint(profile, protection: policy),
                  manager.fingerprint == fingerprint,
                  let rules = manager.onDemandRules, rules.count == 1,
                  let rule = rules.first as? NEOnDemandRuleConnect,
                  rule.interfaceTypeMatch == .any,
                  rule.ssidMatch == nil, rule.dnsServerAddressMatch == nil,
                  rule.dnsSearchDomainMatch == nil, rule.probeURL == nil else { return }
            try policy.validate(profile)
            if policy == .requireVPN {
                try strategy.validateProtectedManager(manager)
            } else if try strategy.isProtected(manager) {
                return
            }
            for (id, other) in managers where id != profile.id {
                guard other.connection.status.asTunnelStatus == .inactive,
                      !other.isOnDemandEnabled, try !strategy.isProtected(other) else { return }
            }
            if connected {
                guard manager.connection.status == .connected,
                      let session = manager.connection as? NETunnelProviderSession else { return }
                try session.sendProviderMessage(recoveryMessage, responseHandler: nil)
            } else {
                strategy.allManagers[profile.id] = manager
                guard manager.connection.status == .disconnected else { return }
                try manager.connection.startVPNTunnel(options: nil)
            }
        }
    }

    @objc private nonisolated func onConfigurationChange(_ notification: Notification) {
        Task { [weak self] in await self?.scheduleRefresh() }
    }

    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
                try await self?.refreshManagers()
            } catch is CancellationError {
                return
            } catch {
                if let self { pp_log(self.ctx, .error, "Unable to refresh tunnel managers: \(error)") }
            }
        }
    }

    // A login or configuration change can invalidate the original manager.
    // Rebind to the saved instance without installing or starting a tunnel.
    func refreshManagers() async throws {
        try await withMutation { strategy in
            let managers = try await strategy.reloadAllManagers(removeMalformed: false)
            try Task.checkCancellation()
            let known = strategy.sourceIDs.union(strategy.allManagers.keys)
            // Do not drop protected managers on a transient ownership lookup failure.
            for (id, manager) in strategy.allManagers where managers[id] == nil {
                if try strategy.isProtected(manager) { throw ProtectionError.savedConfigurationDoesNotMeetPolicy }
            }
            strategy.allManagers = try managers.filter {
                if known.contains($0.key) { return true }
                return try strategy.isProtected($0.value)
            }
        }
    }
}
#endif

private extension NETunnelStrategy {
    @objc
    nonisolated func onVPNStatus(_ notification: Notification) {
        guard let connection = notification.object as? NETunnelProviderSession,
              let manager = connection.manager as? NETunnelProviderManager,
              manager.tunnelBundleIdentifier == bundleIdentifier,
              let profileId = manager.tunnelProtocol?.profileId else {
            return
        }
//        pp_log(ctx, .debug, "NEVPNStatusDidChange: \(notification)")
        pp_log(ctx, .debug, "NEVPNStatus(\(profileId)) -> \(connection.status.rawValue)")
        Task { [weak self] in
            await self?.updateCurrentManagersIfNeeded(with: manager, profileId: profileId)
        }
    }
}

// MARK: - Concurrency

private extension NETunnelStrategy {
    func withMutation<T: Sendable>(
        _ operation: @escaping @Sendable (isolated NETunnelStrategy) async throws -> T
    ) async throws -> T {
        let task = mutationTask(operation)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func mutationTask<T: Sendable>(
        _ operation: @escaping @Sendable (isolated NETunnelStrategy) async throws -> T
    ) -> Task<T, Error> {
        let previousTask = mutationTail
        let task = Task { [weak self] in
            await previousTask?.value
            try Task.checkCancellation()
            guard let self else {
                throw CancellationError()
            }
            return try await operation(self)
        }
        mutationTail = Task {
            _ = try? await task.value
        }
        return task
    }

    func saveManager(
        _ profileId: Profile.ID,
        expectedProtection: NETunnelProtection,
        block: @escaping @Sendable (NETunnelProviderManager) -> Void
    ) async throws -> NETunnelProviderManager {
        try await saveManager(
            allManagers[profileId] ?? NETunnelProviderManager(),
            expectedProtection: expectedProtection,
            block: block
        )
    }

    @discardableResult
    func saveManager(
        _ manager: NETunnelProviderManager,
        expectedProtection: NETunnelProtection,
        allowsProtectionRelease: Bool = false,
        block: @escaping @Sendable (NETunnelProviderManager) -> Void
    ) async throws -> NETunnelProviderManager {
        try await preferences.load(manager)
        try Task.checkCancellation()
        try requireUnchangedProtection(expectedProtection)
        if !allowsProtectionRelease, try isProtected(manager) {
            throw ProtectionError.reconfigurationRequiresDisablingProtection
        }
        block(manager)
        try Task.checkCancellation()
        try requireUnchangedProtection(expectedProtection)
        try await preferences.save(manager)
        try requireUnchangedProtection(expectedProtection)
        return manager
    }

    func performDisconnect(from profileId: Profile.ID) async throws {
        let policy = try protection()
        try await loadManagersIfNeeded()
        try requireUnchangedProtection(policy)
        guard let manager = allManagers[profileId] else {
            return
        }
        guard try protection() == .disabled, try !isProtected(manager) else {
            throw ProtectionError.disconnectRequiresDisablingProtection
        }
        try await stopManager(manager)
    }

    func stopManager(_ manager: NETunnelProviderManager) async throws {
        try await saveManager(manager, expectedProtection: .disabled) {
            $0.isOnDemandEnabled = false
        }
        // XXX: Mitigate races where the on-demand flag, despite saveToPreferences(),
        // is not disabled yet, thus causing the tunnel to reconnect.
        try await Task.sleep(for: .milliseconds(200))
        try requireUnchangedProtection(.disabled)
        guard try !isProtected(manager) else {
            throw ProtectionError.disconnectRequiresDisablingProtection
        }
        manager.connection.stopVPNTunnel()
        let connection = manager.connection
        try await waitForDisconnection { connection.status }
    }

    func disconnectCurrentManagers() async throws {
        let profileIds = allManagers.compactMap { profileId, manager in
            let status = manager.connection.status.asTunnelStatus
            return status != .inactive || manager.isOnDemandEnabled ? profileId : nil
        }
        for profileId in profileIds {
            pp_log(ctx, .notice, "Disconnect from \(profileId)...")
            try await performDisconnect(from: profileId)
            pp_log(ctx, .notice, "Disconnection of \(profileId) complete!")
        }
    }
}

private struct SendableTunnelOptions: @unchecked Sendable {
    let value: [String: NSObject]?

    init(_ value: [String: NSObject]?) {
        self.value = value
    }
}

private struct SendableProviderSession: @unchecked Sendable {
    let value: NETunnelProviderSession?

    init(_ value: NETunnelProviderSession?) {
        self.value = value
    }
}

// MARK: - Active managers

private extension NETunnelStrategy {
    nonisolated var activeProfilesStream: AsyncStream<[Profile.ID: TunnelSnapshot]> {
        let stream = managerSnapshotsSubject.subscribe()
        let mappedStream: AsyncStream<[Profile.ID: TunnelSnapshot]>

//        if options.contains(.multiple) {
//            mappedStream = stream
//                .map {
//                    // Active managers are those ranked > 0
//                    $0.filter {
//                        $0.value.rank > 0
//                    }
//                    .mapValues(\.snapshot)
//                }
//        } else {
            mappedStream = stream
                .map {
                    // Active manager is the max ranked
                    let maxRank = $0.max {
                        $0.value.rank < $1.value.rank
                    }?.value.rank ?? 0

                    // If max rank is 0, no manager is active
                    guard maxRank > 0 else {
                        return [:]
                    }

                    // Return the max ranked manager
                    let filtered = $0.filter {
                        $0.value.rank == maxRank
                    }
                    // There might be a moment where 2 managers may be enabled at the same
                    // time, e.g., while switching from one to another one. We should
                    // tolerate this scenario.
                    assert(filtered.count <= 2, "Max ranked manager must be at most two")
                    return filtered.mapValues(\.snapshot)
                }
//        }

        return mappedStream.removeDuplicates()
    }

    func publishManagerSnapshots() {
        managerSnapshotsSubject.send(allManagers.compactMapValues(\.managerSnapshot))
    }

    func reloadAllManagers(removeMalformed: Bool = true) async throws -> [Profile.ID: NETunnelProviderManager] {
        let loadedManagers = try await preferences.loadAll()
        pp_log(ctx, .debug, "All managers (\(loadedManagers.count)): \(loadedManagers.compactMap(\.localizedDescription))")
        var managers: [Profile.ID: NETunnelProviderManager] = [:]
        for manager in loadedManagers {
            guard manager.tunnelBundleIdentifier == bundleIdentifier else {
                pp_log(ctx, .debug, "Ignore manager (different bundle: \(manager.tunnelBundleIdentifier.debugDescription))")
                continue
            }
            guard let proto = manager.tunnelProtocol else {
                pp_log(ctx, .debug, "Ignore manager (wrong protocol type)")
                continue
            }
            guard let profileId = proto.profileId else {
                pp_log(ctx, .debug, "Discard manager (missing id)")
                // Unknown protected state cannot be omitted from switch checks.
                guard try protection() == .disabled,
                      (try? NETunnelProtection(protocolConfiguration: proto)) == .disabled else {
                    throw ProtectionError.savedConfigurationDoesNotMeetPolicy
                }
                if removeMalformed { try await preferences.remove(manager) }
                continue
            }
            guard coder.owns(proto, for: profileId) else {
                pp_log(ctx, .debug, "Ignore manager (different owner)")
                continue
            }
            if let existing = managers[profileId] {
                // A dictionary must not hide one protected manager behind another
                // configuration that happens to carry the same profile identifier.
                guard try protection() == .disabled,
                      (try? isProtected(existing)) == false,
                      (try? isProtected(manager)) == false else {
                    throw ProtectionError.savedConfigurationDoesNotMeetPolicy
                }
            }
            managers[profileId] = manager
        }
        logManagers(managers)
        return managers
    }

    func updateCurrentManagersIfNeeded(
        with manager: NETunnelProviderManager,
        profileId: Profile.ID
    ) {

        // IMPORTANT: It must be a tracked manager. We might receive notifications
        // from a manager with the same profile ID but owned by a different user.
        guard manager === allManagers[profileId] else { return }

        if manager.connection.status == .invalid {
#if os(macOS)
            scheduleRefresh()
#endif
            allManagers.removeValue(forKey: profileId)
        } else {
            publishManagerSnapshots()
        }
    }

    func logManagers(_ managers: [Profile.ID: NETunnelProviderManager]) {
        if !managers.isEmpty {
            pp_log(ctx, .debug, "NETunnelStrategy.allManagers:")
        } else {
            pp_log(ctx, .debug, "NETunnelStrategy.allManagers: none")
        }
        managers.values.forEach {
            guard let profileId = $0.tunnelProtocol?.profileId else {
                return
            }
            pp_log(ctx, .debug, "\t\($0.localizedDescription ?? "")(\(profileId)): isEnabled=\($0.isEnabled), isOnDemandEnabled=\($0.isOnDemandEnabled), status=\($0.connection.status), rank=\($0.rank)")
        }
    }
}

private extension NETunnelProviderManager {
    var rank: Int {
#if os(iOS) || os(tvOS)
        // Only one profile at a time is enabled on iOS/tvOS
        if isEnabled {
            return isOnDemandEnabled ? .max : .max - 1
        }
#endif
        if ![.disconnected, .invalid].contains(connection.status) {
            return 2
        }
        if isOnDemandEnabled {
            return 1
        }
        return 0
    }
}

// MARK: - Profile metadata

private enum CustomProviderKey: String {
    case profileId
    case fingerprint

    var key: String {
        "CustomProviderKey.\(rawValue)"
    }
}

private extension NETunnelProviderManager {
    var profileId: Profile.ID? {
        tunnelProtocol?.profileId
    }

    var fingerprint: String? {
        tunnelProtocol?.fingerprint
    }
}

private extension NETunnelProviderProtocol {
    var profileId: UniqueID? {
        get {
            guard let uuidString = providerConfiguration?[CustomProviderKey.profileId.key] as? String else {
                return nil
            }
            return UniqueID(uuidString: uuidString)
        }
        set {
            var cfg = providerConfiguration ?? [:]
            cfg[CustomProviderKey.profileId.key] = newValue?.uuidString
            providerConfiguration = cfg
        }
    }

    var fingerprint: String? {
        get {
            providerConfiguration?[CustomProviderKey.fingerprint.key] as? String
        }
        set {
            var cfg = providerConfiguration ?? [:]
            cfg[CustomProviderKey.fingerprint.key] = newValue
            providerConfiguration = cfg
        }
    }
}

private extension NETunnelProviderManager {
    var tunnelProtocol: NETunnelProviderProtocol? {
        protocolConfiguration as? NETunnelProviderProtocol
    }

    var tunnelBundleIdentifier: String? {
        tunnelProtocol?.providerBundleIdentifier
    }
}

// MARK: - Helpers

// Poll only during teardown. A terminal notification may precede the stop call's return.
func waitForDisconnection(timeout: Duration = .seconds(15), status: () -> NEVPNStatus) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
        try Task.checkCancellation()
        switch status() {
        case .invalid, .disconnected: return
        default: break
        }
        guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
        try await Task.sleep(for: .milliseconds(50))
    }
}

struct NETunnelManagerSnapshot: Sendable {
    let status: NEVPNStatus
    let rank: Int
    let isInvalid: Bool
    let snapshot: TunnelSnapshot

    init(manager: NETunnelProviderManager, profileId: Profile.ID) {
        self.init(
            status: manager.connection.status,
            isEnabled: manager.isEnabled,
            isOnDemandEnabled: manager.isOnDemandEnabled,
            rank: manager.rank,
            profileId: profileId
        )
    }

    init(
        status: NEVPNStatus,
        isEnabled: Bool,
        isOnDemandEnabled: Bool,
        rank: Int,
        profileId: Profile.ID
    ) {
        self.status = status
        self.rank = rank
        isInvalid = status == .invalid

        let tunnelStatus = status.asTunnelStatus
        let isEnabled = isEnabled && (isOnDemandEnabled || tunnelStatus != .inactive)
        snapshot = TunnelSnapshot(
            id: profileId,
            isEnabled: isEnabled,
            status: tunnelStatus,
            onDemand: isEnabled && isOnDemandEnabled
        )
    }
}

private extension NETunnelProviderManager {
    var managerSnapshot: NETunnelManagerSnapshot? {
        guard let profileId else { return nil }
        return NETunnelManagerSnapshot(manager: self, profileId: profileId)
    }
}

private extension NEVPNStatus {
    var asTunnelStatus: TunnelStatus {
        switch self {
        case .connecting, .reasserting:
            return .activating
        case .connected:
            return .active
        case .disconnecting:
            return .deactivating
        case .disconnected, .invalid:
            return .inactive
        @unknown default:
            return .inactive
        }
    }
}
