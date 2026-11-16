import Foundation
import os
import RDCore
import RDSecurity

/// This device's ScreenForge identity and the list of computers it has paired with.
/// The private key lives in the Keychain (file fallback for unsigned builds).
public enum ScreenForgeClientIdentity {
    private static let cache = OSAllocatedUnfairLock<(DeviceIdentity, any TrustStore)?>(initialState: nil)

    public static func current() throws -> (identity: DeviceIdentity, trust: any TrustStore) {
        if let cached = cache.withLock({ $0 }) { return cached }
        let directory = try AppPaths.supportDirectory(component: "Client")
        let store = FallbackIdentityStore(
            primary: KeychainIdentityStore(),
            fallback: FileIdentityStore(url: directory.appendingPathComponent("identity.json"))
        )
        let identity = try store.loadOrCreate(defaultName: DeviceIdentity.defaultDeviceName)
        let trust = FileTrustStore(url: directory.appendingPathComponent("trusted-computers.json"))
        cache.withLock { $0 = (identity, trust) }
        return (identity, trust)
    }
}
