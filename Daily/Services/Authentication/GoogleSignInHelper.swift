//
//  GoogleSignInHelper.swift
//  Daily
//
//  Created by Muhammadjon on 11/4/25.
//

import Foundation
#if canImport(GoogleSignIn)
import GoogleSignIn
import UIKit

final class GoogleSignInHelper {
    static let shared = GoogleSignInHelper()
    private init() {}

    static func signIn() async throws -> String {
        guard let rootViewController = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow?.rootViewController else {
            throw NSError(domain: "GoogleSignIn", code: -1, userInfo: [NSLocalizedDescriptionKey: "Could not find root view controller"])
        }

        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: rootViewController)

        guard let idToken = result.user.idToken?.tokenString else {
            throw NSError(domain: "GoogleSignIn", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to get ID token from Google"])
        }

        return idToken
    }

    /// Clear the local Google session so a new user signing in on the same
    /// device doesn't silently reuse the previous user's identity.
    func signOut() {
        GIDSignIn.sharedInstance.signOut()
    }
}
#else
// Placeholder when GoogleSignIn SDK is not available
final class GoogleSignInHelper {
    static let shared = GoogleSignInHelper()
    private init() {}

    static func signIn() async throws -> String {
        throw NSError(domain: "GoogleSignIn", code: -1, userInfo: [NSLocalizedDescriptionKey: "Google Sign-In SDK not added. Please add it via Swift Package Manager: https://github.com/google/GoogleSignIn-iOS"])
    }

    func signOut() {}
}
#endif
