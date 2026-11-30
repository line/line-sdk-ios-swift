//
//  AccessTokenStoreTests.swift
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

import XCTest
import Security
@testable import LineSDK

@MainActor
class AccessTokenStoreTests: XCTestCase, Sendable {

    override func setUp() async throws {
        LoginManager.shared.setup(channelID: "123", universalLinkURL: nil)
        // Do not let a delayed retry run in the background of a test.
        AccessTokenStore.shared.persistenceRetryExecutor = { _, _ in }
        try? AccessTokenStore.shared.removeCurrentAccessToken()
    }

    override func tearDown() async throws {
        restoreKeychainFunctions()
        try? AccessTokenStore.shared.removeCurrentAccessToken()
        LoginManager.shared.resetForTesting()
    }

    private func makeToken(value: String) -> AccessToken {
        let data = """
        {
        "scope":"profile openid",
        "access_token":"\(value)",
        "token_type":"Bearer",
        "refresh_token":"refresh_\(value)",
        "expires_in":259200
        }
        """.data(using: .utf8)!
        return try! JSONDecoder().decode(AccessToken.self, from: data)
    }

    private func breakKeychainWriting(status: OSStatus = errSecNotAvailable) {
        KeychainStore.secItemUpdate = { _, _ in status }
        KeychainStore.secItemAdd = { _, _ in status }
    }

    private func restoreKeychainFunctions() {
        KeychainStore.secItemUpdate = SecItemUpdate
        KeychainStore.secItemAdd = SecItemAdd
        KeychainStore.secItemDelete = SecItemDelete
    }

    private func tokenInKeychain() -> AccessToken? {
        let store = AccessTokenStore.shared
        do {
            return try store.keychainStore.token(for: store.configuration, version: store.storeVersion)
        } catch {
            return nil
        }
    }

    // Makes lifecycle-triggered retries run synchronously so tests do not depend on background
    // dispatch timing. Delayed retries are ignored.
    private func useSynchronousRetryExecutor() {
        AccessTokenStore.shared.persistenceRetryExecutor = { delay, work in
            if delay == 0 { work() }
        }
    }

    private func assertPendingTokenIsStored(
        on name: Notification.Name, file: StaticString = #filePath, line: UInt = #line
    ) {
        useSynchronousRetryExecutor()
        let token = makeToken(value: "token1")

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending, file: file, line: line)

        restoreKeychainFunctions()
        NotificationCenter.default.post(name: name, object: nil)

        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending, file: file, line: line)
        XCTAssertEqual(tokenInKeychain(), token, file: file, line: line)
    }

    func testSetCurrentTokenStoresToKeychain() {
        let token = makeToken(value: "token1")
        AccessTokenStore.shared.setCurrentToken(token)

        XCTAssertEqual(AccessTokenStore.shared.current, token)
        XCTAssertEqual(tokenInKeychain(), token)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
    }

    func testKeychainFailureKeepsTokenInMemory() {
        let token = makeToken(value: "token1")

        expectation(forNotification: .LineSDKAccessTokenDidUpdate, object: nil) { notification in
            let newToken = notification.userInfo?[LineSDKNotificationKey.newAccessToken] as? AccessToken
            return newToken == token
        }
        expectation(forNotification: .LineSDKAccessTokenDidFailToPersist, object: nil) { notification in
            return notification.userInfo?[LineSDKNotificationKey.persistingError] is LineSDKError
        }

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)

        XCTAssertEqual(AccessTokenStore.shared.current, token)
        XCTAssertNil(tokenInKeychain())
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)

        waitForExpectations(timeout: 10, handler: nil)
    }

    func testPendingTokenIsStoredOnRetry() {
        let token = makeToken(value: "token1")

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)

        // Keychain is still broken. Retry keeps the pending state.
        AccessTokenStore.shared.retryPendingTokenPersistence()
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertNil(tokenInKeychain())

        restoreKeychainFunctions()
        AccessTokenStore.shared.retryPendingTokenPersistence()
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertEqual(tokenInKeychain(), token)
    }

    func testRetryFailurePostsDidFailToPersistNotification() {
        let token = makeToken(value: "token1")

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)

        expectation(forNotification: .LineSDKAccessTokenDidFailToPersist, object: nil) { notification in
            return notification.userInfo?[LineSDKNotificationKey.persistingError] is LineSDKError
        }
        AccessTokenStore.shared.retryPendingTokenPersistence()
        waitForExpectations(timeout: 10, handler: nil)
    }

    func testPendingTokenIsStoredWhenAppBecomesActive() {
        assertPendingTokenIsStored(on: UIApplication.didBecomeActiveNotification)
    }

    func testPendingTokenIsStoredWhenProtectedDataBecomesAvailable() {
        assertPendingTokenIsStored(on: UIApplication.protectedDataDidBecomeAvailableNotification)
    }

    func testPendingTokenIsStoredWhenAppWillResignActive() {
        assertPendingTokenIsStored(on: UIApplication.willResignActiveNotification)
    }

    func testPendingTokenIsStoredWhenAppEntersBackground() {
        assertPendingTokenIsStored(on: UIApplication.didEnterBackgroundNotification)
    }

    func testDelayedRetriesAreBounded() {
        var delays: [TimeInterval] = []
        AccessTokenStore.shared.persistenceRetryExecutor = { delay, work in
            delays.append(delay)
            work()
        }

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(makeToken(value: "token1"))

        XCTAssertEqual(delays, AccessTokenStore.persistenceRetryDelays)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)
    }

    func testDelayedRetryStoresPendingToken() {
        let token = makeToken(value: "token1")
        AccessTokenStore.shared.persistenceRetryExecutor = { _, work in
            MainActor.assumeIsolated { self.restoreKeychainFunctions() }
            work()
        }

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)

        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertEqual(tokenInKeychain(), token)
    }

    func testReadingCurrentTokenIsNotBlockedByKeychainAccess() {
        let token = makeToken(value: "token1")
        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        KeychainStore.secItemUpdate = { _, _ in
            entered.signal()
            release.wait()
            return errSecNotAvailable
        }

        let store = AccessTokenStore.shared
        let retried = expectation(description: "retry finishes")
        Thread.detachNewThread {
            store.retryPendingTokenPersistence()
            retried.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 30), .success)

        let read = expectation(description: "current is readable")
        Thread.detachNewThread {
            XCTAssertEqual(store.current, token)
            XCTAssertTrue(store.isTokenPersistencePending)
            read.fulfill()
        }
        wait(for: [read], timeout: 30)

        release.signal()
        wait(for: [retried], timeout: 30)
    }

    func testTokenChangedDuringKeychainAccessIsStored() {
        let token1 = makeToken(value: "token1")
        let token2 = makeToken(value: "token2")
        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token1)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        KeychainStore.secItemAdd = SecItemAdd
        nonisolated(unsafe) var blocked = false
        KeychainStore.secItemUpdate = { query, attributes in
            if !blocked {
                blocked = true
                entered.signal()
                release.wait()
            }
            return SecItemUpdate(query, attributes)
        }

        let store = AccessTokenStore.shared
        let finished = expectation(description: "both writings finish")
        finished.expectedFulfillmentCount = 2
        Thread.detachNewThread {
            store.retryPendingTokenPersistence()
            finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 30), .success)
        Thread.detachNewThread {
            store.setCurrentToken(token2)
            finished.fulfill()
        }
        let deadline = Date(timeIntervalSinceNow: 30)
        while store.current != token2 && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(store.current, token2)
        release.signal()
        wait(for: [finished], timeout: 30)

        XCTAssertFalse(store.isTokenPersistencePending)
        XCTAssertEqual(tokenInKeychain(), token2)
    }

    func testNewTokenOverridesPendingState() {
        let token1 = makeToken(value: "token1")
        let token2 = makeToken(value: "token2")

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token1)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)

        restoreKeychainFunctions()
        AccessTokenStore.shared.setCurrentToken(token2)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertEqual(AccessTokenStore.shared.current, token2)
        XCTAssertEqual(tokenInKeychain(), token2)
    }

    func testRemoveTokenClearsPendingState() {
        useSynchronousRetryExecutor()
        let token = makeToken(value: "token1")

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)

        restoreKeychainFunctions()
        try! AccessTokenStore.shared.removeCurrentAccessToken()

        XCTAssertNil(AccessTokenStore.shared.current)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)

        // A lifecycle event must not resurrect the removed token.
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertNil(tokenInKeychain())
    }

    func testRemovePendingTokenPostsDidRemoveNotification() {
        let token = makeToken(value: "token1")

        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)
        XCTAssertNil(tokenInKeychain())

        expectation(forNotification: .LineSDKAccessTokenDidRemove, object: nil, handler: nil)

        restoreKeychainFunctions()
        try! AccessTokenStore.shared.removeCurrentAccessToken()
        XCTAssertNil(AccessTokenStore.shared.current)

        waitForExpectations(timeout: 10, handler: nil)
    }

    func testRemoveTokenIsRetriedWhenKeychainIsUnavailable() {
        useSynchronousRetryExecutor()
        let oldToken = makeToken(value: "old")
        AccessTokenStore.shared.setCurrentToken(oldToken)
        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(makeToken(value: "new"))

        KeychainStore.secItemDelete = { _ in errSecNotAvailable }
        expectation(forNotification: .LineSDKAccessTokenDidRemove, object: nil, handler: nil)
        XCTAssertThrowsError(try AccessTokenStore.shared.removeCurrentAccessToken())
        waitForExpectations(timeout: 10, handler: nil)

        XCTAssertNil(AccessTokenStore.shared.current)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertEqual(tokenInKeychain(), oldToken)

        restoreKeychainFunctions()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertNil(tokenInKeychain())
    }

    func testNewTokenOverridesPendingRemoval() {
        useSynchronousRetryExecutor()
        AccessTokenStore.shared.setCurrentToken(makeToken(value: "old"))
        KeychainStore.secItemDelete = { _ in errSecNotAvailable }
        XCTAssertThrowsError(try AccessTokenStore.shared.removeCurrentAccessToken())

        restoreKeychainFunctions()
        let newToken = makeToken(value: "new")
        AccessTokenStore.shared.setCurrentToken(newToken)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(AccessTokenStore.shared.current, newToken)
        XCTAssertEqual(tokenInKeychain(), newToken)
    }

    func testResetStoresPendingToken() {
        let token = makeToken(value: "token1")
        breakKeychainWriting()
        AccessTokenStore.shared.setCurrentToken(token)

        restoreKeychainFunctions()
        LoginManager.shared.reset()
        LoginManager.shared.setup(channelID: "123", universalLinkURL: nil)

        XCTAssertEqual(AccessTokenStore.shared.current, token)
    }

    func testRetainedStoreDoesNotChangeKeychainAfterReset() {
        useSynchronousRetryExecutor()
        let oldStore = AccessTokenStore.shared
        breakKeychainWriting()
        oldStore.setCurrentToken(makeToken(value: "stale"))
        LoginManager.shared.reset()

        restoreKeychainFunctions()
        LoginManager.shared.setup(channelID: "123", universalLinkURL: nil)
        let token = makeToken(value: "fresh")
        AccessTokenStore.shared.setCurrentToken(token)

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        oldStore.retryPendingTokenPersistence()
        XCTAssertEqual(tokenInKeychain(), token)
    }

    func testLoginTokenIsStored() throws {
        let token = makeToken(value: "login")
        try AccessTokenStore.shared.setLoginToken(token)

        XCTAssertEqual(AccessTokenStore.shared.current, token)
        XCTAssertEqual(tokenInKeychain(), token)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
    }

    func testLoginTokenFailsWhenEntitlementIsMissing() {
        let oldToken = makeToken(value: "old")
        AccessTokenStore.shared.setCurrentToken(oldToken)

        let notUpdated = expectation(forNotification: .LineSDKAccessTokenDidUpdate, object: nil, handler: nil)
        notUpdated.isInverted = true

        breakKeychainWriting(status: errSecMissingEntitlement)
        XCTAssertThrowsError(try AccessTokenStore.shared.setLoginToken(makeToken(value: "login"))) { error in
            guard case .authorizeFailed(reason: .keychainOperation(let status)) = error as? LineSDKError else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertEqual(status, errSecMissingEntitlement)
        }

        // The previous state does not change.
        XCTAssertEqual(AccessTokenStore.shared.current, oldToken)
        XCTAssertEqual(tokenInKeychain(), oldToken)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
        wait(for: [notUpdated], timeout: 0.1)
    }

    func testLoginTokenIsKeptInMemoryWhenKeychainIsUnavailable() throws {
        useSynchronousRetryExecutor()
        let token = makeToken(value: "login")
        expectation(forNotification: .LineSDKAccessTokenDidFailToPersist, object: nil, handler: nil)

        breakKeychainWriting()
        try AccessTokenStore.shared.setLoginToken(token)
        waitForExpectations(timeout: 10, handler: nil)

        XCTAssertEqual(AccessTokenStore.shared.current, token)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)

        restoreKeychainFunctions()
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(AccessTokenStore.shared.isTokenPersistencePending)
        XCTAssertEqual(tokenInKeychain(), token)
    }

    func testLoginTokenOverridesPendingRemoval() throws {
        useSynchronousRetryExecutor()
        AccessTokenStore.shared.setCurrentToken(makeToken(value: "old"))
        KeychainStore.secItemDelete = { _ in errSecNotAvailable }
        XCTAssertThrowsError(try AccessTokenStore.shared.removeCurrentAccessToken())

        restoreKeychainFunctions()
        let token = makeToken(value: "login")
        try AccessTokenStore.shared.setLoginToken(token)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(tokenInKeychain(), token)
    }

    func testRefreshedTokenIsKeptInMemoryWhenEntitlementIsMissing() {
        let token = makeToken(value: "refreshed")
        breakKeychainWriting(status: errSecMissingEntitlement)
        AccessTokenStore.shared.setCurrentToken(token)

        // Dropping a refreshed token forces a re-login, because the previous refresh token can be consumed.
        XCTAssertEqual(AccessTokenStore.shared.current, token)
        XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)
    }

    func testLoginFlowFailsWhenEntitlementIsMissing() async {
        breakKeychainWriting(status: errSecMissingEntitlement)
        let result = await finishLogin()

        guard case .failure(let error) = result,
              case .authorizeFailed(reason: .keychainOperation(let status)) = error as? LineSDKError else {
            XCTFail("Unexpected result: \(result)")
            return
        }
        XCTAssertEqual(status, errSecMissingEntitlement)
        XCTAssertFalse(LoginManager.shared.isAuthorized)
    }

    func testLoginFlowSucceedsWhenKeychainIsUnavailable() async {
        breakKeychainWriting()
        let result = await finishLogin()

        guard case .success(let login) = result else {
            XCTFail("Unexpected result: \(result)")
            return
        }
        XCTAssertEqual(AccessTokenStore.shared.current, login.accessToken)
    }

    private func finishLogin() async -> Result<LoginResult, Error> {
        let delegate = SessionDelegateStub(stubs: [.init(data: GetUserProfileRequest.successData, responseCode: 200)])
        Session._shared = Session(configuration: LoginConfiguration.shared, delegate: delegate)

        let process = LoginProcess(
            configuration: LoginConfiguration.shared,
            scopes: [.profile],
            parameters: .init(),
            viewController: nil
        )
        do {
            let url = URL(string: "\(Constant.thirdPartyAppReturnURL)?code=123&state=\(process.processID)")!
            let response = try LoginProcessURLResponse(from: url, validatingWith: process.processID)
            return .success(try await LoginManager.shared.postLogin(
                token: makeProfileToken(), response: response, process: process
            ))
        } catch {
            return .failure(error)
        }
    }

    private func makeProfileToken() -> AccessToken {
        return try! JSONDecoder().decode(AccessToken.self, from: PostExchangeTokenRequest.successData)
    }

    func testRefreshFlowSucceedsWhenKeychainIsUnavailable() {
        let expect = expectation(description: "\(#file)_\(#line)")

        let delegate = SessionDelegateStub(stub: .init(string: PostRefreshTokenRequest.success, responseCode: 200))
        Session._shared = Session(configuration: LoginConfiguration.shared, delegate: delegate)

        let oldToken = makeToken(value: "old")
        AccessTokenStore.shared.setCurrentToken(oldToken)
        XCTAssertEqual(tokenInKeychain(), oldToken)

        breakKeychainWriting()

        let pipeline = RefreshTokenRedirector()
        let request = StubRequestSimple()
        let response = HTTPURLResponse.responseFromCode(401)

        try! pipeline.redirect(request: request, data: Data(), response: response) { action in
            switch action {
            case .restartWithout:
                MainActor.assumeIsolated {
                    // The refresh succeeds with the new token in memory, even though it cannot be persisted.
                    XCTAssertEqual(
                        AccessTokenStore.shared.current?.value, PostRefreshTokenRequest.successToken
                    )
                    XCTAssertTrue(AccessTokenStore.shared.isTokenPersistencePending)
                    // The keychain still holds the old token.
                    XCTAssertEqual(self.tokenInKeychain(), oldToken)
                }
            default:
                XCTFail("The request should be restarted even if the keychain writing fails.")
            }
            expect.fulfill()
        }
        waitForExpectations(timeout: 10, handler: nil)
    }
}
