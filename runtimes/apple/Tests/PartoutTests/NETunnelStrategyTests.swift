// SPDX-FileCopyrightText: 2026 Davide De Rosa
//
// SPDX-License-Identifier: GPL-3.0

#if canImport(NetworkExtension)

import Foundation
@preconcurrency import NetworkExtension
@testable import PartoutCore
import Testing

struct NETunnelStrategyContractTests {
#if os(macOS)
    @Test(arguments: ["ready", "manualOff", "disabled", "conditional", "stale", "connecting", "other", "missing"])
    func guardedLoginStartsOnlySavedUnconditionalOnDemand(_ scenario: String) async throws {
        let profile = try makeOnDemandProfile(isActive: true)
        let store = MockTunnelPreferences(managers: try loginManagers(profile, scenario))
        let strategy = makeStrategy(preferences: store.preferences)
        try await strategy.maintainOnDemand(profile, connected: false, recoveryMessage: Data())
        let starts = await store.startCount
        #expect(starts == (scenario == "ready" ? 1 : 0), "scenario \(scenario)")
        #expect(await store.actions == [.loadAll])
    }

    private func loginManagers(_ profile: Profile, _ scenario: String) throws -> [NETunnelProviderManager] {
        let manager = makeManager(profileId: profile.id, fingerprint: scenario == "stale" ? "old" : profile.name,
                                  status: scenario == "connecting" ? .connecting : .disconnected,
                                  isOnDemandEnabled: scenario != "manualOff")
        manager.isEnabled = scenario != "disabled"
        let rule = NEOnDemandRuleConnect()
        if scenario == "conditional" { rule.interfaceTypeMatch = .wiFi }
        manager.onDemandRules = [rule]
        var managers = scenario == "missing" ? [] : [manager]
        if scenario == "other" {
            let other = try Profile.Builder(name: "Other").build()
            managers.append(makeManager(profileId: other.id, fingerprint: other.name, status: .connected))
        }
        return managers
    }
#endif

    @Test
    func teardownReadsTerminalStateWithoutNotification() async throws {
        try await waitForDisconnection(timeout: .zero) { .invalid }
        try await waitForDisconnection(timeout: .zero) { .disconnected }
        await #expect(throws: URLError.self) {
            try await waitForDisconnection(timeout: .zero) { .disconnecting }
        }
    }

    @Test
    func saveConfiguresAndPersistsManager() async throws {
        let store = MockTunnelPreferences(isEnabledOnLoad: false)
        let profile = try Profile.Builder(name: "My profile").build()
        let strategy = makeStrategy(preferences: store.preferences)

        try await strategy.install(profile, connect: false, options: nil)

        let actions = await store.actions
        let manager = try #require(await store.savedManagers.first)
        let proto = try #require(manager.protocolConfiguration as? NETunnelProviderProtocol)
        #expect(actions == [.loadAll, .load(nil), .save(profile.id)])
        #expect(manager.localizedDescription == profile.name)
        #expect(proto.providerBundleIdentifier == bundleIdentifier)
        #expect(proto.profileId == profile.id)
        #expect(!manager.isEnabled)
        #expect(!manager.isOnDemandEnabled)
    }

    @Test
    func saveEnablesOnDemandForRunningManager() async throws {
        for status in [NEVPNStatus.connecting, .connected, .reasserting] {
            let profile = try makeOnDemandProfile(isActive: true)
            let store = MockTunnelPreferences(
                managers: [makeManager(
                    profileId: profile.id,
                    fingerprint: profile.name,
                    status: status
                )]
            )
            let strategy = try await makePreparedStrategy(profile: profile, store: store)

            try await strategy.save(profile, forConnecting: false, options: nil)

            let manager = try #require(await store.savedManagers.last)
            #expect(manager.isOnDemandEnabled, "status: \(status.rawValue)")
        }
    }

    @Test
    func saveDoesNotEnableOnDemandForNonRunningManager() async throws {
        for status in [NEVPNStatus.invalid, .disconnected, .disconnecting] {
            let profile = try makeOnDemandProfile(isActive: true)
            let store = MockTunnelPreferences(
                managers: [makeManager(
                    profileId: profile.id,
                    fingerprint: profile.name,
                    status: status
                )]
            )
            let strategy = try await makePreparedStrategy(profile: profile, store: store)

            try await strategy.save(profile, forConnecting: false, options: nil)

            let manager = try #require(await store.savedManagers.last)
            #expect(!manager.isOnDemandEnabled, "status: \(status.rawValue)")
        }
    }

    @Test
    func savePreservesOnDemandForDisconnectedManager() async throws {
        let profile = try makeOnDemandProfile(isActive: true)
        let store = MockTunnelPreferences(
            managers: [makeManager(
                profileId: profile.id,
                fingerprint: profile.name,
                status: .disconnected,
                isOnDemandEnabled: true
            )]
        )
        let strategy = try await makePreparedStrategy(profile: profile, store: store)

        try await strategy.save(profile, forConnecting: false, options: nil)

        let manager = try #require(await store.savedManagers.last)
        #expect(manager.isOnDemandEnabled)
    }

    @Test
    func saveDisablesOnDemandForRunningManager() async throws {
        let profile = try makeOnDemandProfile(isActive: false)
        let store = MockTunnelPreferences(
            managers: [makeManager(
                profileId: profile.id,
                fingerprint: profile.name,
                status: .connected,
                isOnDemandEnabled: true
            )]
        )
        let strategy = try await makePreparedStrategy(profile: profile, store: store)

        try await strategy.save(profile, forConnecting: false, options: nil)

        let manager = try #require(await store.savedManagers.last)
        #expect(!manager.isOnDemandEnabled)
    }

    @Test
    func unknownProfileOperationsAreNoOps() async throws {
        let store = MockTunnelPreferences()
        let strategy = makeStrategy(preferences: store.preferences)
        let profileId = Profile.ID()

        try await strategy.uninstall(profileId: profileId)
        try await strategy.disconnect(from: profileId)
        let response = try await strategy.sendMessage(Data(), to: profileId)

        #expect(response == nil)
        #expect(await store.actions == [.loadAll])
    }

#if os(macOS)
    @Test
    func refreshRebindsAfterLoginWithoutStartingOrSaving() async throws {
        let profile = try Profile.Builder(name: "Login").build()
        let manager = makeManager(profileId: profile.id, fingerprint: profile.name, status: .connected)
        manager.isEnabled = true
        let store = MockTunnelPreferences(managers: [manager], loadAllFailures: 1)
        let strategy = try await makePreparedStrategy(profile: profile, store: store)
        try await strategy.refreshManagers()
        var iterator = strategy.didUpdateActiveProfiles.makeAsyncIterator()
        let snapshot = try #require(await iterator.next()?[profile.id])
        #expect(snapshot.status == .active)
        #expect(snapshot.isEnabled)
        #expect(await store.actions == [.loadAll, .loadAll])
        #expect((manager.connection as? TestVPNConnection)?.startCount == 0)
    }
#endif

    @Test
    func activeProfilesStartsEmpty() async throws {
        let strategy = makeStrategy(preferences: MockTunnelPreferences().preferences)
        var iterator = strategy.didUpdateActiveProfiles.makeAsyncIterator()

        #expect(await iterator.next()?.isEmpty == true)
    }

    @Test
    func preparedManagerIsPublishedAndCanBeUninstalled() async throws {
        let profile = try Profile.Builder(name: "loaded").build()
        let store = MockTunnelPreferences(
            managers: [makeManager(profileId: profile.id, fingerprint: profile.name)]
        )
        let strategy = try await makePreparedStrategy(
            profile: profile,
            store: store
        )

        try await strategy.uninstall(profileId: profile.id)

        #expect(await store.actions == [.loadAll, .load(profile.id), .remove(profile.id)])
    }
}

struct NETunnelStrategyProtectionTests {
    @Test(arguments: ["install", "save"])
    func immediateConnectionLoadsSavedProtectionBeforeSwitching(_ operation: String) async throws {
        let previous = try protectedProfile()
        let next = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: previous.id,
            fingerprint: previous.name + ":Partout.RequireVPN:v1",
            status: .connected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )])
        let strategy = makeStrategy(preferences: store.preferences, protection: { .requireVPN })
        try await strategy.prepare(purge: false)
        await #expect(throws: NETunnelStrategy.ProtectionError.profileSwitchRequiresDisablingProtection) {
            if operation == "install" {
                try await strategy.install(next, connect: true, options: nil)
            } else {
                try await strategy.save(next, forConnecting: true, options: nil)
            }
        }
        #expect(await store.actions == [.loadAll])
        #expect(await store.savedManagers.isEmpty)
    }

    @Test(arguments: ["disconnect", "remove", "uninstall"])
    func immediateDestructiveOperationLoadsSavedProtection(_ operation: String) async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: profile.id,
            fingerprint: profile.name + ":Partout.RequireVPN:v1",
            status: .connected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )])
        // Missing local policy cannot release an already saved strict manager.
        let strategy = makeStrategy(preferences: store.preferences)
        let expected: NETunnelStrategy.ProtectionError = operation == "disconnect"
            ? .disconnectRequiresDisablingProtection : .removalRequiresDisablingProtection
        await #expect(throws: expected) {
            switch operation {
            case "disconnect": try await strategy.disconnect(from: profile.id)
            case "remove": try await strategy.remove(profileId: profile.id)
            default: try await strategy.uninstall(profileId: profile.id)
            }
        }
        #expect(await store.actions == [.loadAll])
        #expect(await store.savedManagers.isEmpty)
    }

    @Test
    func failedInitialLoadMustBeRetriedBeforeMutation() async throws {
        let previous = try protectedProfile()
        let next = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: previous.id,
            fingerprint: previous.name + ":Partout.RequireVPN:v1",
            status: .connected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )], loadAllFailures: 1)
        let strategy = makeStrategy(preferences: store.preferences, protection: { .requireVPN })
        await #expect(throws: PreferenceFailure.loadAll) {
            try await strategy.install(next, connect: true, options: nil)
        }
        await #expect(throws: NETunnelStrategy.ProtectionError.profileSwitchRequiresDisablingProtection) {
            try await strategy.install(next, connect: true, options: nil)
        }
        #expect(await store.actions == [.loadAll, .loadAll])
        #expect(await store.savedManagers.isEmpty)
    }

    @Test(arguments: [NETunnelProtection.requireVPN.rawValue, "corrupt"])
    func unidentifiedProtectedConfigurationRejectsInitialConnection(_ marker: String) async throws {
        let profile = try protectedProfile()
        let manager = makeManager(profileId: Profile.ID(), fingerprint: nil)
        let proto = try #require(manager.protocolConfiguration as? NETunnelProviderProtocol)
        proto.providerConfiguration?.removeValue(forKey: profileIdKey)
        proto.providerConfiguration?[NETunnelProtection.configurationKey] = marker
        manager.protocolConfiguration = proto
        let store = MockTunnelPreferences(managers: [manager])
        let strategy = makeStrategy(preferences: store.preferences)
        await #expect(throws: NETunnelStrategy.ProtectionError.savedConfigurationDoesNotMeetPolicy) {
            try await strategy.install(profile, connect: true, options: nil)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test(arguments: ["strictFirst", "strictLast", "malformedFirst", "malformedLast", "devicePolicy"])
    func ambiguousProfileIdentifiersCannotHideProtectedConfiguration(_ ordering: String) async throws {
        let profile = try protectedProfile()
        let normal = makeManager(profileId: profile.id, fingerprint: profile.name)
        let guarded = makeManager(profileId: profile.id, fingerprint: profile.name, protection: .requireVPN)
        if ordering.hasPrefix("malformed") {
            let proto = try #require(guarded.protocolConfiguration as? NETunnelProviderProtocol)
            proto.providerConfiguration?[NETunnelProtection.configurationKey] = "corrupt"
            guarded.protocolConfiguration = proto
        } else if ordering == "devicePolicy" {
            let proto = try #require(guarded.protocolConfiguration as? NETunnelProviderProtocol)
            proto.providerConfiguration?.removeValue(forKey: NETunnelProtection.configurationKey)
            guarded.protocolConfiguration = proto
        }
        let managers = ordering.hasSuffix("First") ? [guarded, normal] : [normal, guarded]
        let store = MockTunnelPreferences(managers: managers)
        let strategy = makeStrategy(preferences: store.preferences, protection: {
            ordering == "devicePolicy" ? .requireVPN : .disabled
        })
        await #expect(throws: NETunnelStrategy.ProtectionError.savedConfigurationDoesNotMeetPolicy) {
            try await strategy.install(profile, connect: true, options: nil)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test
    func strictSourceSnapshotRetainsUnownedRunningManagerForSwitchChecks() async throws {
        let previous = try protectedProfile()
        let next = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: previous.id, fingerprint: previous.name, status: .connected,
            isOnDemandEnabled: true
        )])
        let (source, continuation) = AsyncStream.makeStream(of: ProfilesEvent.self)
        let strategy = NETunnelStrategy(bundleIdentifier: bundleIdentifier,
            source: source, coder: protocolCoder, preferences: store.preferences,
            protection: { .requireVPN }, fingerprint: { $0.name })
        try await strategy.prepare(purge: false)
        continuation.yield(.snapshot([]))
        continuation.finish()
        await store.waitForActionCount(1)
        await #expect(throws: NETunnelStrategy.ProtectionError.profileSwitchRequiresDisablingProtection) {
            try await strategy.install(next, connect: true, options: nil)
        }
        #expect(await store.actions == [.loadAll])
        #expect(await store.savedManagers.isEmpty)
    }

    @Test(arguments: ["fingerprint", "profileId", "providerBundleIdentifier"])
    func reconnectRechecksLoadedConfigurationIdentity(_ field: String) async throws {
        let profile = try protectedProfile()
        let manager = makeManager(
            profileId: profile.id,
            fingerprint: profile.name + ":Partout.RequireVPN:v1",
            status: .disconnected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )
        let store = MockTunnelPreferences(managers: [manager], loadMutation: { manager in
            guard let proto = manager.protocolConfiguration as? NETunnelProviderProtocol else { return }
            switch field {
            case "fingerprint":
                proto.providerConfiguration?[fingerprintKey] = "Changed:Partout.RequireVPN:v1"
            case "profileId":
                proto.providerConfiguration?[profileIdKey] = Profile.ID().uuidString
            case "providerBundleIdentifier":
                proto.providerBundleIdentifier = "com.example.other.PacketTunnel"
            default:
                Issue.record("Unknown identity field")
            }
            manager.protocolConfiguration = proto
        })
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { .requireVPN })
        await #expect(throws: NETunnelStrategy.ProtectionError.reconfigurationRequiresDisablingProtection) {
            try await strategy.install(profile, connect: true, options: nil)
        }
        #expect((manager.connection as? TestVPNConnection)?.startCount == 0)
        #expect(await store.actions == [.loadAll, .load(profile.id)])
        #expect(await store.savedManagers.isEmpty)
    }

    @Test(arguments: [NETunnelProtection.requireVPN.rawValue, "corrupt"])
    func removalReloadsSavedProtectionBeforeDeleting(_ marker: String) async throws {
        let profile = try protectedProfile()
        let manager = makeManager(profileId: profile.id, fingerprint: profile.name)
        let store = MockTunnelPreferences(managers: [manager], protectionMarkerOnLoad: marker)
        let strategy = try await makePreparedStrategy(profile: profile, store: store)

        if marker == NETunnelProtection.requireVPN.rawValue {
            await #expect(throws: NETunnelStrategy.ProtectionError.removalRequiresDisablingProtection) {
                try await strategy.remove(profileId: profile.id)
            }
        } else {
            await #expect(throws: NETunnelProtectionError.invalidConfiguration) {
                try await strategy.remove(profileId: profile.id)
            }
        }
        #expect(await store.actions == [.loadAll, .load(profile.id)])
        #expect(await store.savedManagers.isEmpty)
    }

    @Test
    func removalRechecksDevicePolicyAfterLoading() async throws {
        let policy = MutableProtection()
        let loadGate = PreferenceGate()
        let profile = try protectedProfile()
        let manager = makeManager(profileId: profile.id, fingerprint: profile.name)
        let store = MockTunnelPreferences(managers: [manager], loadGate: loadGate)
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { policy.read() })
        let removal = Task {
            try await strategy.remove(profileId: profile.id)
        }
        await loadGate.waitUntilEntered()
        policy.set(.requireVPN)
        await loadGate.open()
        await #expect(throws: NETunnelStrategy.ProtectionError.removalRequiresDisablingProtection) {
            try await removal.value
        }
        #expect(await store.actions == [.loadAll, .load(profile.id)])
    }

    @Test
    func canceledRemovalNeverDeletesAfterLoading() async throws {
        let loadGate = PreferenceGate()
        let profile = try protectedProfile()
        let manager = makeManager(profileId: profile.id, fingerprint: profile.name)
        let store = MockTunnelPreferences(managers: [manager], loadGate: loadGate)
        let strategy = try await makePreparedStrategy(profile: profile, store: store)
        let removal = Task {
            try await strategy.remove(profileId: profile.id)
        }
        await loadGate.waitUntilEntered()
        removal.cancel()
        await loadGate.open()
        await #expect(throws: CancellationError.self) {
            try await removal.value
        }
        #expect(await store.actions == [.loadAll, .load(profile.id)])
    }

    @Test
    func policyChangeWhileLoadingRejectsSaveBeforeMutation() async throws {
        let policy = MutableProtection()
        let loadGate = PreferenceGate()
        let store = MockTunnelPreferences(loadGate: loadGate)
        let strategy = makeStrategy(preferences: store.preferences, protection: { policy.read() })
        let profile = try Profile.Builder(name: "Normal").build()
        let save = Task {
            try await strategy.save(profile, forConnecting: false, options: nil)
        }
        await loadGate.waitUntilEntered()
        policy.set(.requireVPN)
        await loadGate.open()
        await #expect(throws: NETunnelStrategy.ProtectionError.policyChangedDuringOperation) {
            try await save.value
        }
        #expect(await store.savedManagers.isEmpty)
        #expect(await store.actions == [.loadAll, .load(nil)])
    }

    @Test
    func policyChangeWhileLoadingRejectsDisconnectBeforeDisablingOnDemand() async throws {
        let policy = MutableProtection()
        let loadGate = PreferenceGate()
        let profile = try protectedProfile()
        let manager = makeManager(
            profileId: profile.id,
            fingerprint: profile.name,
            status: .disconnected,
            isOnDemandEnabled: true
        )
        let store = MockTunnelPreferences(managers: [manager], loadGate: loadGate)
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { policy.read() })
        let disconnect = Task {
            try await strategy.disconnect(from: profile.id)
        }
        await loadGate.waitUntilEntered()
        policy.set(.requireVPN)
        await loadGate.open()
        await #expect(throws: NETunnelStrategy.ProtectionError.policyChangedDuringOperation) {
            try await disconnect.value
        }
        #expect(manager.isOnDemandEnabled)
        #expect(await store.savedManagers.isEmpty)
        #expect(await store.actions == [.loadAll, .load(profile.id)])
    }

    @Test
    func serializedDevicePolicyMutationWaitsForPreferenceSave() async throws {
        let policy = MutableProtection()
        let saveGate = PreferenceGate()
        let store = MockTunnelPreferences(saveGate: saveGate)
        let strategy = makeStrategy(preferences: store.preferences, protection: { policy.read() })
        let profile = try Profile.Builder(name: "Normal").build()
        let save = Task {
            try await strategy.save(profile, forConnecting: false, options: nil)
        }
        await saveGate.waitUntilEntered()
        let changePolicy = Task {
            try await strategy.withDevicePolicyMutation {
                policy.set(.requireVPN)
            }
        }
        for _ in 0..<10 { await Task.yield() }
        #expect(policy.read() == .disabled)
        await saveGate.open()
        try await save.value
        try await changePolicy.value
        #expect(policy.read() == .requireVPN)
        #expect(await store.actions == [.loadAll, .load(nil), .save(profile.id)])
    }

    @Test
    func disabledStrategyCannotDowngradeStrictCoderOutput() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences()
        let coder = ProviderNEProtocolCoder(
            .global,
            tunnelBundleIdentifier: bundleIdentifier,
            coder: BasicProfileCoder(),
            uid: 100,
            protection: { .requireVPN }
        )
        let strategy = NETunnelStrategy(
            bundleIdentifier: bundleIdentifier,
            source: AsyncStream { $0.finish() },
            coder: coder,
            preferences: store.preferences,
            protection: { .disabled },
            fingerprint: { $0.name }
        )
        await #expect(throws: NETunnelStrategy.ProtectionError.policyChangedDuringOperation) {
            try await strategy.save(profile, forConnecting: false, options: nil)
        }
        #expect(await store.actions == [.loadAll])
    }
    @Test
    func strictManagerRejectsDisconnectRemovalAndReconfigurationWithoutPreferenceWrites() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: profile.id,
            fingerprint: profile.name + ":Partout.RequireVPN:v1",
            status: .connected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )])
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { .requireVPN })

        await #expect(throws: NETunnelStrategy.ProtectionError.disconnectRequiresDisablingProtection) {
            try await strategy.disconnect(from: profile.id)
        }
        await #expect(throws: NETunnelStrategy.ProtectionError.removalRequiresDisablingProtection) {
            try await strategy.uninstall(profileId: profile.id)
        }
        var changed = profile.builder()
        changed.name = "Changed"
        let replacement = try changed.build()
        await #expect(throws: NETunnelStrategy.ProtectionError.reconfigurationRequiresDisablingProtection) {
            try await strategy.save(replacement, forConnecting: false, options: nil)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test
    func savedProtectionSurvivesDisabledDevicePolicyUntilExplicitRelease() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: profile.id,
            fingerprint: profile.name,
            status: .disconnected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )])
        let strategy = try await makePreparedStrategy(profile: profile, store: store)

        await #expect(throws: NETunnelStrategy.ProtectionError.disconnectRequiresDisablingProtection) {
            try await strategy.disconnect(from: profile.id)
        }
        await #expect(throws: NETunnelStrategy.ProtectionError.removalRequiresDisablingProtection) {
            try await strategy.remove(profileId: profile.id)
        }
        try await strategy.allowUnprotectedInternet(from: profile.id)
        let saved = try #require(await store.savedManagers.last)
        #expect(!saved.isOnDemandEnabled)
        let proto = try #require(saved.protocolConfiguration)
        #expect(try NETunnelProtection(protocolConfiguration: proto) == .disabled)
    }

    @Test(arguments: [
        "includeAllNetworks", "disconnectOnSleep", "excludeLocalNetworks", "excludeAPNs",
        "excludeCellularServices", "excludeDeviceCommunication", "isEnabled", "isOnDemandEnabled",
        "disconnectRule", "interface", "ssid", "dnsSearchDomain", "dnsServer", "probeURL"
    ])
    func strictReconnectRejectsWeakenedSavedConfiguration(_ setting: String) async throws {
        guard #available(macOS 26, iOS 26, *) else { return }
        let profile = try protectedProfile()
        let manager = makeManager(
            profileId: profile.id,
            fingerprint: profile.name + ":Partout.RequireVPN:v1",
            status: .disconnected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )
        let proto = try #require(manager.protocolConfiguration as? NETunnelProviderProtocol)
        let rule = try #require(manager.onDemandRules?.first)
#if !os(tvOS)
        switch setting {
        case "includeAllNetworks": proto.includeAllNetworks = false
        case "disconnectOnSleep": proto.disconnectOnSleep = true
        case "excludeLocalNetworks": proto.excludeLocalNetworks = true
        case "excludeAPNs": proto.excludeAPNs = true
        case "excludeCellularServices": proto.excludeCellularServices = true
        case "excludeDeviceCommunication": proto.excludeDeviceCommunication = true
        case "isEnabled": manager.isEnabled = false
        case "isOnDemandEnabled": manager.isOnDemandEnabled = false
        case "disconnectRule": manager.onDemandRules = [NEOnDemandRuleDisconnect()]
        case "interface": rule.interfaceTypeMatch = .wiFi
        case "ssid": rule.ssidMatch = ["Trusted Wi-Fi"]
        case "dnsSearchDomain": rule.dnsSearchDomainMatch = ["example.test"]
        case "dnsServer": rule.dnsServerAddressMatch = ["192.0.2.53"]
        case "probeURL": rule.probeURL = URL(string: "https://example.test/probe")
        default: Issue.record("Unknown weakening")
        }
        manager.protocolConfiguration = proto
        if !["disconnectRule"].contains(setting) {
            manager.onDemandRules = [rule]
        }
#endif
        let store = MockTunnelPreferences(managers: [manager])
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { .requireVPN })
        await #expect(throws: NETunnelStrategy.ProtectionError.savedConfigurationDoesNotMeetPolicy) {
            try await strategy.install(profile, connect: true, options: nil)
        }
        #expect(await store.savedManagers.isEmpty)
        #expect(await store.actions == [.loadAll, .load(profile.id)])
    }

    @Test
    func strictReconnectReloadsAndRetainsVerifiedConfiguration() async throws {
        let profile = try protectedProfile()
        let manager = makeManager(
            profileId: profile.id,
            fingerprint: profile.name + ":Partout.RequireVPN:v1",
            status: .disconnected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )
        let store = MockTunnelPreferences(managers: [manager])
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { .requireVPN })
        try await strategy.install(profile, connect: true, options: nil)
        #expect((manager.connection as? TestVPNConnection)?.startCount == 1)
        #expect(await store.savedManagers.isEmpty)
        #expect(await store.actions == [.loadAll, .load(profile.id)])
    }

    @Test
    func sourceSnapshotCannotForgetProtectedManagerDeletedFromProfiles() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: profile.id,
            fingerprint: profile.name + ":Partout.RequireVPN:v1",
            status: .connected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )])
        let (source, continuation) = AsyncStream.makeStream(of: ProfilesEvent.self)
        let strategy = NETunnelStrategy(
            bundleIdentifier: bundleIdentifier,
            source: source,
            coder: protocolCoder,
            preferences: store.preferences,
            protection: { .requireVPN },
            fingerprint: { $0.name }
        )
        try await strategy.prepare(purge: false)
        continuation.yield(.snapshot([]))
        continuation.finish()
        await store.waitForActionCount(1)
        await #expect(throws: NETunnelStrategy.ProtectionError.disconnectRequiresDisablingProtection) {
            try await strategy.disconnect(from: profile.id)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test
    func invalidSavedMarkerPreventsRemoval() async throws {
        let profile = try protectedProfile()
        let manager = makeManager(profileId: profile.id, fingerprint: profile.name)
        let proto = try #require(manager.protocolConfiguration as? NETunnelProviderProtocol)
        proto.providerConfiguration?[NETunnelProtection.configurationKey] = "corrupt"
        let store = MockTunnelPreferences(managers: [manager])
        let strategy = try await makePreparedStrategy(profile: profile, store: store)
        await #expect(throws: NETunnelProtectionError.invalidConfiguration) {
            try await strategy.remove(profileId: profile.id)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test
    func explicitReleaseRequiresDisabledDevicePolicy() async throws {
        let store = MockTunnelPreferences()
        let strategy = makeStrategy(preferences: store.preferences, protection: { .requireVPN })
        await #expect(throws: NETunnelStrategy.ProtectionError.devicePolicyStillRequiresVPN) {
            try await strategy.allowUnprotectedInternet(from: Profile.ID())
        }
        #expect(await store.actions.isEmpty)
    }

    @Test
    func protectionReadFailurePreventsPreferenceMutation() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences()
        let strategy = makeStrategy(preferences: store.preferences, protection: {
            throw NETunnelProtectionError.invalidConfiguration
        })
        await #expect(throws: NETunnelProtectionError.invalidConfiguration) {
            try await strategy.install(profile, connect: true, options: nil)
        }
        #expect(await store.actions.isEmpty)
    }

    @Test
    func switchingProtectedProfileIsRejectedBeforeDisconnect() async throws {
        let current = try protectedProfile()
        let replacement = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: current.id,
            fingerprint: current.name + ":Partout.RequireVPN:v1",
            status: .connected,
            isOnDemandEnabled: true,
            protection: .requireVPN
        )])
        let strategy = try await makePreparedStrategy(profile: current, store: store, protection: { .requireVPN })
        await #expect(throws: NETunnelStrategy.ProtectionError.profileSwitchRequiresDisablingProtection) {
            try await strategy.install(replacement, connect: true, options: nil)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test
    func sourceReconciliationCannotArmArbitraryProfile() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences()
        let strategy = makeStrategy(preferences: store.preferences, protection: { .requireVPN })
        await #expect(throws: NETunnelStrategy.ProtectionError.reconfigurationRequiresDisablingProtection) {
            try await strategy.save(profile, forConnecting: false, options: nil)
        }
        #expect(await store.actions == [.loadAll])
    }

    @Test
    func initialStrictConnectOverridesOnDemandRulesAndFingerprintsPolicy() async throws {
        let profile = try protectedProfile()
        let store = MockTunnelPreferences(managers: [makeManager(
            profileId: profile.id,
            fingerprint: profile.name,
            status: .disconnected
        )])
        let strategy = try await makePreparedStrategy(profile: profile, store: store, protection: { .requireVPN })
        try await strategy.install(profile, connect: true, options: nil)
        let manager = try #require(await store.savedManagers.last)
        #expect(manager.isEnabled)
        #expect(manager.isOnDemandEnabled)
        #expect(manager.onDemandRules?.count == 1)
        #expect(manager.onDemandRules?.first is NEOnDemandRuleConnect)
        #expect(manager.onDemandRules?.first?.interfaceTypeMatch == .any)
        let proto = try #require(manager.protocolConfiguration as? NETunnelProviderProtocol)
        #expect(try NETunnelProtection(protocolConfiguration: proto) == .requireVPN)
        #expect(proto.providerConfiguration?[fingerprintKey] as? String == profile.name + ":Partout.RequireVPN:v1")
    }

    private func protectedProfile() throws -> Profile {
        try Profile.Builder(
            name: "Protected",
            modules: [OpenVPNModule(
                id: UniqueID(),
                configuration: OpenVPNConfiguration(remotes: [try ExtendedEndpoint("192.0.2.1", .init(.udp, 1194))])
            )],
            activatingModules: true
        ).build()
    }
}

struct NETunnelStrategySnapshotTests {
    @Test
    func snapshotReconcilesStaleAndChangedManagersAndContinuesAfterFailures() async throws {
        let matching = try Profile.Builder(name: "matching").build()
        let changed = try Profile.Builder(name: "changed").build()
        let missingFingerprint = try Profile.Builder(name: "missing-fingerprint").build()
        let new = try Profile.Builder(name: "new").build()
        let stale = Profile.ID()
        let staleWithFailedRemoval = Profile.ID()

        let store = MockTunnelPreferences(
            managers: [
                makeManager(profileId: matching.id, fingerprint: matching.name),
                makeManager(profileId: changed.id, fingerprint: "old"),
                makeManager(profileId: missingFingerprint.id, fingerprint: nil),
                makeManager(profileId: stale, fingerprint: "stale"),
                makeManager(profileId: staleWithFailedRemoval, fingerprint: "stale-failure")
            ],
            saveFailures: [changed.id],
            removeFailures: [staleWithFailedRemoval]
        )
        let (source, continuation) = AsyncStream.makeStream(of: ProfilesEvent.self)
        let strategy = NETunnelStrategy(
            bundleIdentifier: bundleIdentifier,
            source: source,
            coder: protocolCoder,
            preferences: store.preferences,
            fingerprint: {
                $0.id == missingFingerprint.id ? nil : $0.name
            }
        )

        try await strategy.prepare(purge: false)
        try await strategy.prepare(purge: false)
        continuation.yield(.snapshot([matching, changed, missingFingerprint, new]))
        await store.waitForActionCount(7)

        try await strategy.uninstall(profileId: staleWithFailedRemoval)
        try await strategy.uninstall(profileId: matching.id)
        continuation.finish()

        let actions = await store.actions
        let savedIds = actions.compactMap(\.savedProfileId)
        let removedIds = actions.compactMap(\.removedProfileId)
        #expect(actions.filter(\.isLoadAll).count == 1)
        #expect(Set(savedIds) == [changed.id, missingFingerprint.id, new.id])
        #expect(!savedIds.contains(matching.id))
        #expect(!removedIds.contains(stale))
        #expect(!removedIds.contains(staleWithFailedRemoval))
        #expect(removedIds.filter { $0 == matching.id }.count == 1)
    }

    @Test
    func slowSnapshotDelaysFollowingSaveWithoutInterleaving() async throws {
        let snapshotProfile = try Profile.Builder(name: "snapshot").build()
        let explicitProfile = try Profile.Builder(name: "explicit").build()
        let loadAllGate = PreferenceGate()
        let store = MockTunnelPreferences(loadAllGate: loadAllGate)
        let (source, continuation) = AsyncStream.makeStream(of: ProfilesEvent.self)
        let strategy = NETunnelStrategy(
            bundleIdentifier: bundleIdentifier,
            source: source,
            coder: protocolCoder,
            preferences: store.preferences,
            fingerprint: { $0.name }
        )

        try await strategy.prepare(purge: false)
        continuation.yield(.snapshot([snapshotProfile]))
        await loadAllGate.waitUntilEntered()

        let saveTask = Task {
            try await strategy.save(explicitProfile, forConnecting: false, options: nil)
        }
        for _ in 0..<10 {
            await Task.yield()
        }
        #expect(await store.actions == [.loadAll])

        await loadAllGate.open()
        try await saveTask.value
        continuation.finish()

        #expect(await store.actions == [
            .loadAll,
            .load(nil), .save(snapshotProfile.id),
            .load(nil), .save(explicitProfile.id)
        ])
    }
}

struct NETunnelStrategyStatusTests {
    @Test
    func snapshotPreservesObservedStatus() {
        let profileId = Profile.ID()
        let deactivating = NETunnelManagerSnapshot(
            status: .disconnecting,
            isEnabled: true,
            isOnDemandEnabled: false,
            rank: .max,
            profileId: profileId,
        )
        let inactive = NETunnelManagerSnapshot(
            status: .disconnected,
            isEnabled: false,
            isOnDemandEnabled: false,
            rank: .min,
            profileId: profileId
        )

        #expect(deactivating.snapshot.status == .deactivating)
        #expect(deactivating.snapshot.isEnabled)
        #expect(inactive.snapshot.status == .inactive)
        #expect(!inactive.snapshot.isEnabled)
    }
}

// MARK: - Strategy factories

private let bundleIdentifier = "com.example.MyTunnel"

private var protocolCoder: ProviderNEProtocolCoder {
    ProviderNEProtocolCoder(
        .global,
        tunnelBundleIdentifier: bundleIdentifier,
        coder: BasicProfileCoder(),
        uid: 100
    )
}

private func makeStrategy(
    preferences: NETunnelPreferences,
    protection: @escaping @Sendable () throws -> NETunnelProtection = { .disabled }
) -> NETunnelStrategy {
    NETunnelStrategy(
        bundleIdentifier: bundleIdentifier,
        source: AsyncStream { $0.finish() },
        coder: protocolCoder,
        preferences: preferences,
        protection: protection,
        fingerprint: { $0.name }
    )
}

private func makePreparedStrategy(
    profile: Profile,
    store: MockTunnelPreferences,
    protection: @escaping @Sendable () throws -> NETunnelProtection = { .disabled }
) async throws -> NETunnelStrategy {
    let (source, continuation) = AsyncStream.makeStream(of: ProfilesEvent.self)
    let strategy = NETunnelStrategy(
        bundleIdentifier: bundleIdentifier,
        source: source,
        coder: protocolCoder,
        preferences: store.preferences,
        protection: protection,
        fingerprint: { $0.name }
    )
    try await strategy.prepare(purge: false)
    continuation.yield(.snapshot([profile]))
    continuation.finish()
    await store.waitForActionCount(1)
    return strategy
}

private func makeOnDemandProfile(isActive: Bool) throws -> Profile {
    let onDemand = OnDemandModule.Builder().build()
    return try Profile.Builder(
        modules: [onDemand],
        activeModulesIds: isActive ? [onDemand.id] : []
    ).build()
}

// MARK: - Preferences mock

private enum PreferenceFailure: Error {
    case loadAll
    case save
    case remove
}

private enum PreferenceAction: Equatable, Sendable {
    case loadAll
    case load(Profile.ID?)
    case save(Profile.ID?)
    case remove(Profile.ID?)

    var isLoadAll: Bool {
        guard case .loadAll = self else { return false }
        return true
    }

    var savedProfileId: Profile.ID? {
        guard case .save(let profileId) = self else { return nil }
        return profileId
    }

    var removedProfileId: Profile.ID? {
        guard case .remove(let profileId) = self else { return nil }
        return profileId
    }
}

private actor MockTunnelPreferences {
    var startCount: Int {
        managers.compactMap { ($0.connection as? TestVPNConnection)?.startCount }.reduce(0, +)
    }

    private let managers: [NETunnelProviderManager]
    private let isEnabledOnLoad: Bool?
    private let protectionMarkerOnLoad: String?
    private let loadMutation: (@Sendable (NETunnelProviderManager) -> Void)?
    private let loadAllGate: PreferenceGate?
    private var loadAllFailures: Int
    private let loadGate: PreferenceGate?
    private let saveGate: PreferenceGate?
    private let saveFailures: Set<Profile.ID>
    private let removeFailures: Set<Profile.ID>
    private var actionCountContinuations: [(Int, CheckedContinuation<Void, Never>)] = []

    private(set) var actions: [PreferenceAction] = []
    private(set) var savedManagers: [NETunnelProviderManager] = []

    init(
        managers: [NETunnelProviderManager] = [],
        isEnabledOnLoad: Bool? = nil,
        protectionMarkerOnLoad: String? = nil,
        loadMutation: (@Sendable (NETunnelProviderManager) -> Void)? = nil,
        loadAllGate: PreferenceGate? = nil,
        loadAllFailures: Int = 0,
        loadGate: PreferenceGate? = nil,
        saveGate: PreferenceGate? = nil,
        saveFailures: Set<Profile.ID> = [],
        removeFailures: Set<Profile.ID> = []
    ) {
        self.managers = managers
        self.isEnabledOnLoad = isEnabledOnLoad
        self.protectionMarkerOnLoad = protectionMarkerOnLoad
        self.loadMutation = loadMutation
        self.loadAllGate = loadAllGate
        self.loadAllFailures = loadAllFailures
        self.loadGate = loadGate
        self.saveGate = saveGate
        self.saveFailures = saveFailures
        self.removeFailures = removeFailures
    }

    nonisolated var preferences: NETunnelPreferences {
        NETunnelPreferences(
            loadAll: { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.performLoadAll().value
            },
            load: { [weak self] manager in
                guard let self else { throw CancellationError() }
                await self.performLoad(manager)
            },
            save: { [weak self] manager in
                guard let self else { throw CancellationError() }
                try await self.performSave(manager)
            },
            remove: { [weak self] manager in
                guard let self else { throw CancellationError() }
                try await self.performRemove(manager)
            }
        )
    }

    func waitForActionCount(_ count: Int) async {
        guard actions.count < count else { return }
        await withCheckedContinuation {
            actionCountContinuations.append((count, $0))
        }
    }

    private func performLoadAll() async throws -> SendableManagers {
        record(.loadAll)
        if loadAllFailures > 0 {
            loadAllFailures -= 1
            throw PreferenceFailure.loadAll
        }
        if let loadAllGate {
            await loadAllGate.wait()
        }
        return SendableManagers(managers)
    }

    private func performLoad(_ manager: NETunnelProviderManager) async {
        record(.load(manager.profileId))
        if let loadGate {
            await loadGate.wait()
        }
        if let isEnabledOnLoad {
            manager.isEnabled = isEnabledOnLoad
        }
        if let protectionMarkerOnLoad,
           let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
            var configuration = proto.providerConfiguration ?? [:]
            configuration[NETunnelProtection.configurationKey] = protectionMarkerOnLoad
            proto.providerConfiguration = configuration
            manager.protocolConfiguration = proto
        }
        loadMutation?(manager)
    }

    private func performSave(_ manager: NETunnelProviderManager) async throws {
        let profileId = manager.profileId
        savedManagers.append(manager)
        record(.save(profileId))
        if let saveGate {
            await saveGate.wait()
        }
        if let profileId, saveFailures.contains(profileId) {
            throw PreferenceFailure.save
        }
    }

    private func performRemove(_ manager: NETunnelProviderManager) throws {
        let profileId = manager.profileId
        record(.remove(profileId))
        if let profileId, removeFailures.contains(profileId) {
            throw PreferenceFailure.remove
        }
    }

    private func record(_ action: PreferenceAction) {
        actions.append(action)
        var remaining: [(Int, CheckedContinuation<Void, Never>)] = []
        for (count, continuation) in actionCountContinuations {
            if actions.count >= count {
                continuation.resume()
            } else {
                remaining.append((count, continuation))
            }
        }
        actionCountContinuations = remaining
    }
}

private struct SendableManagers: @unchecked Sendable {
    let value: [NETunnelProviderManager]

    init(_ value: [NETunnelProviderManager]) {
        self.value = value
    }
}

// Every policy read/write is protected by this lock, including from Sendable closures.
private final class MutableProtection: @unchecked Sendable {
    private let lock = NSLock()
    private var value = NETunnelProtection.disabled

    func read() -> NETunnelProtection {
        lock.withLock { value }
    }

    func set(_ policy: NETunnelProtection) {
        lock.withLock { value = policy }
    }
}

private actor PreferenceGate {
    private var isOpen = false
    private var isEntered = false
    private var entryContinuations: [CheckedContinuation<Void, Never>] = []
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        isEntered = true
        entryContinuations.forEach { $0.resume() }
        entryContinuations.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation {
            continuations.append($0)
        }
    }

    func waitUntilEntered() async {
        guard !isEntered else { return }
        await withCheckedContinuation {
            entryContinuations.append($0)
        }
    }

    func open() {
        isOpen = true
        continuations.forEach { $0.resume() }
        continuations.removeAll()
    }
}

// MARK: - Manager metadata

private let profileIdKey = "CustomProviderKey.profileId"
private let fingerprintKey = "CustomProviderKey.fingerprint"

private func makeManager(
    profileId: Profile.ID,
    fingerprint: String?,
    status: NEVPNStatus? = nil,
    isOnDemandEnabled: Bool = false,
    protection: NETunnelProtection = .disabled
) -> NETunnelProviderManager {
    let proto = NETunnelProviderProtocol()
    proto.providerBundleIdentifier = bundleIdentifier
    var providerConfiguration: [String: Any] = [profileIdKey: profileId.uuidString]
    providerConfiguration[fingerprintKey] = fingerprint
    if protection == .requireVPN {
        providerConfiguration[NETunnelProtection.configurationKey] = protection.rawValue
    }
    proto.providerConfiguration = providerConfiguration
    let manager = status.map(TestTunnelProviderManager.init) ?? NETunnelProviderManager()
    manager.protocolConfiguration = proto
    manager.isOnDemandEnabled = isOnDemandEnabled
    if protection == .requireVPN {
#if !os(tvOS)
        proto.includeAllNetworks = true
        proto.disconnectOnSleep = false
        proto.excludeLocalNetworks = false
        if #available(macOS 13.3, iOS 16.4, *) {
            proto.excludeAPNs = false
            proto.excludeCellularServices = false
        }
        if #available(macOS 14.4, iOS 17.4, *) {
            proto.excludeDeviceCommunication = false
        }
        manager.protocolConfiguration = proto
#endif
        manager.isEnabled = true
        manager.onDemandRules = [NEOnDemandRuleConnect()]
    }
    return manager
}

private final class TestTunnelProviderManager: NETunnelProviderManager {
    private let testConnection: NEVPNConnection

    init(status: NEVPNStatus) {
        testConnection = TestVPNConnection(status: status)
        super.init()
    }

    override var connection: NEVPNConnection {
        testConnection
    }
}

private final class TestVPNConnection: NEVPNConnection {
    private let testStatus: NEVPNStatus

    private(set) var startCount = 0

    init(status: NEVPNStatus) {
        testStatus = status
        super.init()
    }

    override var status: NEVPNStatus {
        testStatus
    }

    override func startVPNTunnel(options: [String: NSObject]? = nil) throws {
        startCount += 1
    }

    override func stopVPNTunnel() {}
}

private extension NETunnelProviderManager {
    var profileId: Profile.ID? {
        guard let proto = protocolConfiguration as? NETunnelProviderProtocol,
              let uuidString = proto.providerConfiguration?[profileIdKey] as? String else {
            return nil
        }
        return Profile.ID(uuidString: uuidString)
    }
}

private extension NETunnelProviderProtocol {
    var profileId: Profile.ID? {
        guard let uuidString = providerConfiguration?[profileIdKey] as? String else {
            return nil
        }
        return Profile.ID(uuidString: uuidString)
    }
}
#endif
