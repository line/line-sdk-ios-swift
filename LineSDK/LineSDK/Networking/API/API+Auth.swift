//
//  API+Auth.swift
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

import Foundation

// MARK: - Auth API
extension API {
    
    /// Authentication-related APIs. Unlike other public APIs, methods in this type don't refresh 
    /// the access token automatically. Don't use these methods as a means of refreshing current 
    /// access tokens.
    ///
    public enum Auth {
        /// Refreshes the access token with `refreshToken`.
        ///
        /// - Parameters:
        ///   - queue: The callback queue that is used for `completion`. The default value is
        ///            `.currentMainOrAsync`. For more information, see `CallbackQueue`.
        ///   - completion: The completion closure to be invoked when the access token is refreshed.
        /// If the token refresh process finishes successfully, the refreshed access token will be
        /// automatically stored in the keychain for later use (if the keychain is temporarily unavailable,
        /// the token is kept in memory and stored later) and you will get a
        /// `.LineSDKAccessTokenDidUpdate` notification. Normally, you don't need to refresh the access token
        /// manually because any API call will attempt to refresh the access token if necessary.
        ///
        public static func refreshAccessToken(
            callbackQueue queue: CallbackQueue = .currentMainOrAsync,
            completionHandler completion: @escaping @Sendable (Result<AccessToken, LineSDKError>) -> Void)
        {
            guard let token = AccessTokenStore.shared.current else
            {
                queue.execute { completion(.failure(LineSDKError.requestFailed(reason: .lackOfAccessToken))) }
                return
            }
            let request = PostRefreshTokenRequest(
                channelID: LoginConfiguration.shared.channelID,
                refreshToken: token._refreshToken)
            Session.shared.send(request, callbackQueue: queue) { result in
                switch result {
                case .success(let newToken):
                    do {
                        let combinedToken = try AccessToken(token: newToken, currentIDTokenRaw: token.IDTokenRaw)
                        AccessTokenStore.shared.setCurrentToken(combinedToken)
                        completion(.success(combinedToken))
                    } catch {
                        completion(.failure(error.sdkError))
                    }
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }

        /// Refreshes the access token with `refreshToken`.
        ///
        /// - Returns: The refreshed access token if the refresh operation finishes successfully.
        /// - Throws: An `LineSDKError` if something wrong happens.
        ///
        /// If the token refresh process finishes successfully, the refreshed access token will be
        /// automatically stored in the keychain for later use (if the keychain is temporarily unavailable,
        /// the token is kept in memory and stored later) and you will get a
        /// `.LineSDKAccessTokenDidUpdate` notification. Normally, you don't need to refresh the access token
        /// manually because any API call will attempt to refresh the access token if necessary.
        public static func refreshAccessToken() async throws -> AccessToken {
            try await withCheckedThrowingContinuation { continuation in
                refreshAccessToken { continuation.resume(with: $0) }
            }
        }

        /// Revokes the access token.
        ///
        /// - Parameters:
        ///   - token: The access token to be revoked. Optional. If not specified, the current access token will
        ///            be revoked.
        ///   - queue: The callback queue that is used for `completion`. The default value is
        ///            `.currentMainOrAsync`. For more information, see `CallbackQueue`.
        ///   - completion: The completion closure to be invoked when the access token is revoked.
        ///
        /// The revoked token will be automatically removed from the keychain. If `token` has a `nil` value
        /// and the current access token does not exist, `completion` will be called with `.success`. The
        /// same applies when `token` has an invalid access token.
        ///
        /// After the access token is revoked, you cannot use it again to access the LINE Platform. You
        /// need to have the user authorize your app again to issue a new access token before accessing the
        /// LINE Platform.
        ///
        /// The `LineSDKAccessTokenDidRemove` notification is sent when the access token is removed from the device.
        public static func revokeAccessToken(
            _ token: String? = nil,
            callbackQueue queue: CallbackQueue = .currentMainOrAsync,
            completionHandler completion: @escaping @Sendable (Result<(), LineSDKError>) -> Void)
        {
            @Sendable func handleSuccessResult() {
                UserDefaultsValue.clear()
                let result = Result { try AccessTokenStore.shared.removeCurrentAccessToken() }
                completion(result)
            }

            guard let token = token ?? AccessTokenStore.shared.current?.value else {
                // No token input or found in store, just recognize it as success.
                queue.execute { completion(.success(())) }
                return
            }
            let request = PostRevokeTokenRequest(channelID: LoginConfiguration.shared.channelID, accessToken: token)
            Session.shared.send(request, callbackQueue: queue) { result in
                switch result {
                case .success(_):
                    handleSuccessResult()
                case .failure(let error):
                    if case .responseFailed(reason: .invalidHTTPStatusAPIError(let detail)) = error,
                       detail.code != 400
                    {
                        // We recognize response 400 as a success for revoking (since the token itself is invalid).
                        // For other status code, finish with the error.
                        completion(.failure(error))
                    } else {
                        Log.print(error.localizedDescription)
                        handleSuccessResult()
                    }
                }
            }
        }

        /// Revokes the access token.
        ///
        /// - Parameters:
        ///   - token: The access token to be revoked. Optional. If not specified, the current access token will
        ///            be revoked.
        /// - Throws: An `LineSDKError` if something wrong happens.
        ///
        /// The revoked token will be automatically removed from the keychain. If `token` has a `nil` value
        /// and the current access token does not exist, `completion` will be called with `.success`. The
        /// same applies when `token` has an invalid access token.
        ///
        /// After the access token is revoked, you cannot use it again to access the LINE Platform. You
        /// need to have the user authorize your app again to issue a new access token before accessing the
        /// LINE Platform.
        ///
        /// The `LineSDKAccessTokenDidRemove` notification is sent when the access token is removed from the device.
        public static func revokeAccessToken(_ token: String? = nil) async throws {
            try await withCheckedThrowingContinuation { continuation in
                revokeAccessToken(token) { continuation.resume(with: $0) }
            }
        }

        /// Revokes the refresh token and all its corresponding access tokens.
        ///
        /// - Parameters:
        ///   - refreshToken: The refresh token to be revoked. Optional. If not specified, the current refresh token will
        ///            be revoked.
        ///   - queue: The callback queue that is used for `completion`. The default value is
        ///            `.currentMainOrAsync`. For more information, see `CallbackQueue`.
        ///   - completion: The completion closure to be invoked when the access token is revoked.
        ///
        /// Do not pass an access token to the `refreshToken` parameter. To revoke an access token, use
        ///   `revokeAccessToken(_:callbackQueue:completionHandler:)` instead.
        ///
        /// The revoked token will be automatically removed from the keychain. If `refreshToken` has a `nil` value
        /// and the current refresh token does not exist, `completion` will be called with `.success`. The
        /// same applies when `refreshToken` has an invalid refresh token.
        ///
        /// This API will revoke the given refresh token and all its corresponding access tokens. Once these tokens are
        /// revoked, you can neither call an API protected by an access token or refresh the access token with the refresh
        /// token. To access the resource owner's content, you need to ask your users to authorize your app again.
        ///
        /// The `LineSDKAccessTokenDidRemove` notification is sent when the access token is removed from the device.
        public static func revokeRefreshToken(
            _ refreshToken: String? = nil,
            callbackQueue queue: CallbackQueue = .currentMainOrAsync,
            completionHandler completion: @escaping @Sendable (Result<(), LineSDKError>) -> Void)
        {
            @Sendable func handleSuccessResult() {
                UserDefaultsValue.clear()
                let result = Result { try AccessTokenStore.shared.removeCurrentAccessToken() }
                completion(result)
            }

            guard let refreshToken = refreshToken ?? AccessTokenStore.shared.current?._refreshToken else {
                // No token input or found in store, just recognize it as success.
                queue.execute { completion(.success(())) }
                return
            }
            let request = PostRevokeRefreshTokenRequest(
                channelID: LoginConfiguration.shared.channelID,
                refreshToken: refreshToken)
            Session.shared.send(request, callbackQueue: queue) { result in
                switch result {
                case .success(_):
                    handleSuccessResult()
                case .failure(let error):
                    if case .responseFailed(reason: .invalidHTTPStatusAPIError(let detail)) = error,
                       detail.code != 400
                    {
                        // We recognize response 400 as a success for revoking (since the token itself is invalid).
                        // For other status code, finish with the error.
                        completion(.failure(error))
                    } else {
                        Log.print(error.localizedDescription)
                        handleSuccessResult()
                    }
                }
            }
        }

        /// Revokes the refresh token and all its corresponding access tokens.
        ///
        /// - Parameters:
        ///   - refreshToken: The refresh token to be revoked. Optional. If not specified, the current refresh token will
        ///            be revoked.
        /// - Throws: An `LineSDKError` if something wrong happens.
        ///
        /// Do not pass an access token to the `refreshToken` parameter. To revoke an access token, use
        ///   `revokeAccessToken(_:callbackQueue:completionHandler:)` instead.
        ///
        /// The revoked token will be automatically removed from the keychain. If `refreshToken` has a `nil` value
        /// and the current refresh token does not exist, `completion` will be called with `.success`. The
        /// same applies when `refreshToken` has an invalid refresh token.
        ///
        /// This API will revoke the given refresh token and all its corresponding access tokens. Once these tokens are
        /// revoked, you can neither call an API protected by an access token or refresh the access token with the refresh
        /// token. To access the resource owner's content, you need to ask your users to authorize your app again.
        ///
        /// The `LineSDKAccessTokenDidRemove` notification is sent when the access token is removed from the device.
        public static func revokeRefreshToken(_ refreshToken: String? = nil) async throws {
            try await withCheckedThrowingContinuation { continuation in
                revokeRefreshToken(refreshToken) { continuation.resume(with: $0) }
            }
        }

        /// Verifies the access token.
        ///
        /// - Parameters:
        ///   - token: The access token to be verified. Optional. If not specified, the current access token
        ///            will be verified.
        ///   - queue: The callback queue that is used for `completion`. The default value is
        ///            `.currentMainOrAsync`. For more information, see `CallbackQueue`.
        ///   - completion: The completion closure to be invoked when the access token is verified.
        ///
        /// This method does not try to refresh the current access token when it is invalid or expired.
        /// Instead, if verification fails, it just returns the server response as an error to you.
        public static func verifyAccessToken(
            _ token: String? = nil,
            callbackQueue queue: CallbackQueue = .currentMainOrAsync,
            completionHandler completion: @escaping @Sendable (Result<AccessTokenVerifyResult, LineSDKError>) -> Void)
        {
            guard let token = token ?? AccessTokenStore.shared.current?.value else {
                queue.execute { completion(.failure(LineSDKError.requestFailed(reason: .lackOfAccessToken))) }
                return
            }
            let request = GetVerifyTokenRequest(accessToken: token)
            Session.shared.send(request, callbackQueue: queue, completionHandler: completion)
        }

        /// Verifies the access token.
        ///
        /// - Parameters:
        ///   - token: The access token to be verified. Optional. If not specified, the current access token
        ///            will be verified.
        /// - Returns: The verification result if the verification finishes successfully.
        /// - Throws: An `LineSDKError` if something wrong happens.
        ///
        /// This method does not try to refresh the current access token when it is invalid or expired.
        /// Instead, if verification fails, it just returns the server response as an error to you.
        public static func verifyAccessToken(_ token: String? = nil) async throws -> AccessTokenVerifyResult {
            try await withCheckedThrowingContinuation { continuation in
                verifyAccessToken(token) { continuation.resume(with: $0) }
            }
        }
    }
}
