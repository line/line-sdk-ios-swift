//
//  AccessTokenStore.swift
//
//  Copyright (c) 2016-present, LY Corporation. All rights reserved.
//
//  You are hereby granted a non-exclusive, worldwide, royalty-free license to use,
//  copy and distribute this software in source code or binary form for use
//  in connection with the web services and APIs provided by LY Corporation.
//
//  As with any software that integrates with the LY Corporation platform, your use of this software
//  is subject to the LINE Developers Agreement [http://terms2.line.me/LINE_Developers_Agreement].
//  This copyright notice shall be included in all copies or substantial portions of the software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
//  INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
//  IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
//  DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
//

import UIKit

extension Notification.Name {
    /// Sent when the LINE SDK detects that the current token has been updated. This means that the user has
    /// authorized your app and your app has obtained an access token. Normally, the new token is also stored
    /// in the keychain. If the keychain is temporarily unavailable, the token is kept in memory and the SDK
    /// retries to store it to the keychain later. The
    /// `object` property of the posted `Notification` object contains the new access token. The `userInfo`
    /// dictionary of the posted `Notification` object contains the new access token under the
    /// `LineSDKNotificationKey.newAccessToken` key. If an access token has previously existed, it will be under
    /// the `LineSDKNotificationKey.oldAccessToken` key.
    public static let LineSDKAccessTokenDidUpdate = Notification.Name("com.linecorp.linesdk.AccessTokenDidUpdate")
    
    /// Sent when the LINE SDK removes the current access token. This normally happens when you log out the
    /// user or call the `revokeToken` method. If the keychain is temporarily unavailable, the token is removed
    /// from memory and the SDK retries to remove it from the keychain later. An expired access token is not
    /// automatically removed since the access token is refreshed when it is used to make an API call.
    /// The `object` property of the posted `Notification` object contains the removed access token.
    public static let LineSDKAccessTokenDidRemove = Notification.Name("com.linecorp.linesdk.AccessTokenDidRemove")

    /// Sent when the LINE SDK fails to store the current access token to the keychain. This can happen when
    /// the keychain is temporarily unavailable (for example, `errSecNotAvailable`). The token is kept in
    /// memory and keeps working for the current session. The SDK retries the storing after a short delay, when
    /// the app becomes active or inactive, when it enters the background, and when protected data becomes
    /// available. This notification is sent again if a retry fails. It can be sent from any thread.
    /// The `object` property of the posted `Notification` object contains the access token which failed to
    /// be stored. The `userInfo` dictionary contains the underlying error under the
    /// `LineSDKNotificationKey.persistingError` key. Observe this notification if you want to log or report
    /// such failures.
    public static let LineSDKAccessTokenDidFailToPersist =
        Notification.Name("com.linecorp.linesdk.AccessTokenDidFailToPersist")
}

extension LineSDKNotificationKey {
    
    /// A user information key for an old access token value.
    public static let oldAccessToken = "oldAccessToken"

    /// A user information key for a new access token value.
    public static let newAccessToken = "newAccessToken"

    /// A user information key for the error which caused an access token persisting failure.
    public static let persistingError = "persistingError"
}

/// Represents the storage of an `AccessToken` object.
final public class AccessTokenStore: @unchecked Sendable {

    // In case we might do migration later on the token,
    // we need a way to identifier the token store version.
    
    /// All possible versions of current store. This could be used to make old token migration process smoother
    /// when major breaking release happens.
    enum Version {
        case auth2_1(JSONEncoder, JSONDecoder)
        
        /// A string representation of version.
        var value: String {
            switch self {
            case .auth2_1: return "auth2.1"
            }
        }
        
        /// Encoder used to encode token to data, which will be store in keychain.
        var encoder: JSONEncoder {
            switch self {
            case .auth2_1(let encoder, _): return encoder
            }
        }
        
        /// Decoder to decode keychain data to token.
        var decoder: JSONDecoder {
            switch self {
            case .auth2_1(_, let decoder): return decoder
            }
        }
        
        /// The type of corresponding `AccessToken`. It might vary with access token version bumping up.
        var tokenType: AccessTokenType.Type {
            switch self {
            case .auth2_1: return AccessToken.self
            }
        }
        
        /// Keychain service name of the token version.
        var keychainService: String {
            switch self {
            case .auth2_1:
                return "com.linecorp.linesdk.tokenstore.\(Bundle.main.bundleIdentifier ?? "")"
            }
        }
        
        /// Key for storing the token.
        func tokenKey(for configuration: LoginConfiguration) -> String {
            switch self {
            case .auth2_1:
                return "\(configuration.channelID)@\(value)"
            }
        }
    }
    
    enum Coder {
        static let encoderAuth2_1 = JSONEncoder()
        static let decoderAuth2_1 = JSONDecoder()
    }

    // This internal state is ensured safe by the lock in login manager.
    nonisolated(unsafe) static var _shared: AccessTokenStore?
    
    /// The shared instance of `AccessTokenStore`. Use this instance to access values in the token store of LINE SDK.
    /// Access this value after you setup the LINE SDK. Otherwise, your app will be trapped.
    public static var shared: AccessTokenStore {
        return guardSharedProperty(_shared)
    }
    
    let configuration: LoginConfiguration
    let keychainStore: KeychainStore
    
    let storeVersion: Version = .auth2_1(Coder.encoderAuth2_1, Coder.decoderAuth2_1)
    
    init(configuration: LoginConfiguration) {
        self.configuration = configuration

        let keychainStore = KeychainStore(service: storeVersion.keychainService)
        self.keychainStore = keychainStore
        do {
            current = try keychainStore.token(for: configuration, version: storeVersion)
        } catch {
            Log.print("Error happened during loading token from token store: \(error)")
            Log.print("LineSDK recovered from it but your user might need another authorization to Line SDK.")
        }
        setupTokenPersistenceRetryObservers()
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private let lock = NSLock()

    /// The `AccessToken` object currently in use.
    private(set) var _current: AccessToken?
    public var current: AccessToken? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _current
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _current = newValue
        }
    }

    // A keychain change which is not applied yet. The in-memory state is the source of truth.
    private enum PendingKeychainOperation: Equatable {
        case store(AccessToken)
        case remove
    }

    private struct KeychainOperationFailure {
        let operation: PendingKeychainOperation
        let error: Error
    }

    // Guarded by `lock`.
    private var _pendingOperation: PendingKeychainOperation?

    // Set when this store is replaced by `LoginManager.reset`. Guarded by `keychainLock`.
    private var invalidated = false

    // Serializes the keychain access. A keychain call can block when securityd is unresponsive, so it must not
    // run while `lock` is held. Otherwise, reading `current` blocks too. Acquire this lock before `lock`.
    private let keychainLock = NSLock()

    // Whether the latest change of the token is waiting for another attempt to reach the keychain.
    var isTokenPersistencePending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _pendingOperation != nil
    }

    private var lifecycleObservers: [NSObjectProtocol] = []

    // Delays of the retries which follow a failed change. After them, only lifecycle events trigger a retry.
    static let persistenceRetryDelays: [TimeInterval] = [1, 4]

    // Executes a retry after a delay, off the main thread by default. The expiring activity lets a retry finish
    // when the app is moving to the background. Tests replace this to control the execution.
    var persistenceRetryExecutor: (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, work in
        let perform: @Sendable () -> Void = {
            ProcessInfo.processInfo.performExpiringActivity(
                withReason: "com.linecorp.linesdk.tokenPersistence"
            ) { expired in
                if !expired { work() }
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: perform)
    }

    func setCurrentToken(_ token: AccessToken) {
        lock.lock()
        let old = _current
        guard old != token else {
            lock.unlock()
            return
        }
        // Change the memory first. If the keychain is temporarily unavailable (typically `errSecNotAvailable`
        // when securityd is unreachable), the current session continues with the new token and the consumed
        // refresh token is not sent again. The keychain writing will be retried later.
        _current = token
        _pendingOperation = .store(token)
        lock.unlock()

        let failure = performPendingKeychainOperation()
        notifyTokenUpdate(token, old: old, failure: failure)
    }

    // Stores a token from a new login. Compared to `setCurrentToken`, this fails when the entitlement error happens.
    // That error does not recover until the app relaunches, so a retry cannot store the token. A failed login keeps
    // the previous state. A refreshed token is not rejected, because the previous refresh token can be consumed.
    func setLoginToken(_ token: AccessToken) throws {
        keychainLock.lock()

        var failure: KeychainOperationFailure?
        do {
            if !invalidated {
                try keychainStore.set(token, configuration: configuration, version: storeVersion)
            }
        } catch {
            if isMissingEntitlementError(error) {
                keychainLock.unlock()
                logKeychainFailure(error)
                throw error
            }
            failure = KeychainOperationFailure(operation: .store(token), error: error)
        }

        lock.lock()
        let old = _current
        _current = token
        _pendingOperation = failure?.operation
        lock.unlock()

        keychainLock.unlock()

        notifyTokenUpdate(token, old: old, failure: failure)
    }

    private func isMissingEntitlementError(_ error: Error) -> Bool {
        guard let sdkError = error as? LineSDKError,
              case .authorizeFailed(reason: .keychainOperation(let status)) = sdkError else {
            return false
        }
        return status == errSecMissingEntitlement
    }

    private func notifyTokenUpdate(_ token: AccessToken, old: AccessToken?, failure: KeychainOperationFailure?) {
        if old != token {
            var userInfo = [LineSDKNotificationKey.newAccessToken: token]
            if let old = old {
                userInfo[LineSDKNotificationKey.oldAccessToken] = old
            }
            NotificationCenter.default.post(name: .LineSDKAccessTokenDidUpdate, object: token, userInfo: userInfo)
        }

        if let failure = failure {
            logKeychainFailure(failure.error)
            notifyPersistenceFailure(failure)
            scheduleRetry()
        }
    }

    // Retries the keychain change when a previous attempt failed.
    func retryPendingTokenPersistence() {
        guard isTokenPersistencePending else { return }
        if let failure = performPendingKeychainOperation() {
            Log.print("Retrying the pending keychain operation failed again: \(failure.error)")
            notifyPersistenceFailure(failure)
        }
    }

    // Makes a last attempt to apply the pending change, then stops this store from accessing the keychain.
    // Other objects can still hold this store. Without this, a later retry overwrites the data of a newer store.
    func invalidate() {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers = []

        keychainLock.lock()
        defer { keychainLock.unlock() }
        if let failure = performPendingKeychainOperationLocked() {
            Log.print("The pending keychain operation is discarded by reset: \(failure.error)")
        }
        invalidated = true
    }

    private func performPendingKeychainOperation() -> KeychainOperationFailure? {
        keychainLock.lock()
        defer { keychainLock.unlock() }
        return performPendingKeychainOperationLocked()
    }

    // Call this only when `keychainLock` is held.
    private func performPendingKeychainOperationLocked() -> KeychainOperationFailure? {
        guard !invalidated else { return nil }

        lock.lock()
        let pending = _pendingOperation
        lock.unlock()
        guard let operation = pending else { return nil }

        do {
            switch operation {
            case .store(let token):
                try keychainStore.set(token, configuration: configuration, version: storeVersion)
            case .remove:
                let key = storeVersion.tokenKey(for: configuration)
                if try keychainStore.contains(key) {
                    try keychainStore.remove(key)
                }
            }
        } catch {
            return KeychainOperationFailure(operation: operation, error: error)
        }

        // The token can change during the keychain access. Keep the newer operation in that case.
        lock.lock()
        if _pendingOperation == operation {
            _pendingOperation = nil
        }
        lock.unlock()
        return nil
    }

    private func notifyPersistenceFailure(_ failure: KeychainOperationFailure) {
        guard case .store(let token) = failure.operation else { return }
        NotificationCenter.default.post(
            name: .LineSDKAccessTokenDidFailToPersist,
            object: token,
            userInfo: [LineSDKNotificationKey.persistingError: failure.error]
        )
    }

    private func scheduleRetry(attempt: Int = 0) {
        guard attempt < Self.persistenceRetryDelays.count else { return }
        persistenceRetryExecutor(Self.persistenceRetryDelays[attempt]) { [weak self] in
            guard let self = self, self.isTokenPersistencePending else { return }
            self.retryPendingTokenPersistence()
            if self.isTokenPersistencePending {
                self.scheduleRetry(attempt: attempt + 1)
            }
        }
    }

    private func setupTokenPersistenceRetryObservers() {
        // The events for leaving the foreground are the last chance before the system terminates the app.
        let names: [Notification.Name] = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.protectedDataDidBecomeAvailableNotification,
            UIApplication.willResignActiveNotification,
            UIApplication.didEnterBackgroundNotification
        ]
        lifecycleObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                guard let self = self, self.isTokenPersistencePending else { return }
                self.persistenceRetryExecutor(0) { [weak self] in
                    self?.retryPendingTokenPersistence()
                }
            }
        }
    }

    private func logKeychainFailure(_ error: Error) {
        Task { @MainActor in
            let application = UIApplication.shared
            let state: String
            switch application.applicationState {
            case .active: state = "active"
            case .inactive: state = "inactive"
            case .background: state = "background"
            @unknown default: state = "unknown"
            }
            Log.print(
                "Changing token in keychain failed: \(error). " +
                "(applicationState: \(state), " +
                "isProtectedDataAvailable: \(application.isProtectedDataAvailable))"
            )
        }
    }

    // The in-memory token is always cleared. If the keychain operation fails, this method throws the error and
    // the removal is retried later. This prevents a revoked token from being used in the current session.
    func removeCurrentAccessToken() throws {
        lock.lock()
        let token = _current
        _current = nil
        _pendingOperation = .remove
        lock.unlock()

        let failure = performPendingKeychainOperation()

        if let token = token {
            NotificationCenter.default.post(name: .LineSDKAccessTokenDidRemove, object: token, userInfo: nil)
        }

        if let failure = failure {
            logKeychainFailure(failure.error)
            scheduleRetry()
            throw failure.error
        }
    }
}

extension KeychainStore {
    func set(_ token: AccessToken, configuration: LoginConfiguration, version: AccessTokenStore.Version) throws {
        let key = version.tokenKey(for: configuration)
        try set(token, for: key, using: version.encoder)
    }
    
    func token(for configuration: LoginConfiguration, version: AccessTokenStore.Version) throws -> AccessToken? {
        let key = version.tokenKey(for: configuration)
        return try value(for: key, using: version.decoder)
    }
}
