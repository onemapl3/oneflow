import CommonCrypto
import CryptoKit
import Foundation
import Security
import SQLite3
import SweetCookieKit

/// Keychain and Chromium cookie decryption helpers.
///
/// SweetCookieKit's `BrowserCookieKeychainAccessGate.withUserInteractionDisallowed` uses `LAContext.interactionNotAllowed`
/// and `kSecUseAuthenticationUIFail`, which macOS's legacy file-based login keychain can ignore during CSSM decrypt—blocking
/// background `scan` on a password prompt. `SecKeychainSetUserInteractionAllowed(false)` prevents prompts process-wide.
///
/// Also, when the user has already granted `/usr/bin/security` ("Always Allow") on a browser's Safe Storage item (common on
/// Macs where Chrome Safe Storage was previously approved), checking the item's decrypt ACL without decrypting lets us read
/// the password via `/usr/bin/security` with zero prompts, even after `oneflow-logins` is rebuilt.
enum ChromiumKeychain {
    private static let securityCLI = "/usr/bin/security"

    /// Runs `body` with legacy keychain UI prompts explicitly enabled or disabled, restoring the prior state afterwards.
    static func withUserInteraction<T>(allowed: Bool, _ body: () throws -> T) rethrows -> T {
        var previous = DarwinBoolean(true)
        let hadPrevious = SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess
        _ = SecKeychainSetUserInteractionAllowed(allowed)
        defer {
            if hadPrevious { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        }
        return try body()
    }

    /// Keychain `(service, account)` pairs for Chromium browsers, matching SweetCookieKit's BrowserCatalog.
    static func safeStorageLabels(for browser: Browser) -> [(service: String, account: String)] {
        switch browser {
        case .chrome, .chromeBeta, .chromeCanary, .chromeDev:
            return [("Chrome Safe Storage", "Chrome")]
        case .edge, .edgeBeta, .edgeCanary:
            return [("Microsoft Edge Safe Storage", "Microsoft Edge")]
        case .brave, .braveOrigin:
            return [("Brave Safe Storage", "Brave")]
        case .arc:
            return [("Arc Safe Storage", "Arc")]
        case .arcBeta:
            return [("Arc Safe Storage", "Arc Beta")]
        case .arcCanary:
            return [("Arc Safe Storage", "Arc Canary")]
        case .dia:
            return [("Dia Safe Storage", "Dia")]
        case .chatgptAtlas:
            return [
                ("ChatGPT Atlas Safe Storage", "ChatGPT Atlas"),
                ("ChatGPT Atlas Safe Storage", "com.openai.atlas"),
                ("com.openai.atlas Safe Storage", "com.openai.atlas"),
            ]
        case .chromium:
            return [("Chromium Safe Storage", "Chromium")]
        case .helium:
            return [
                ("Helium Storage Key", "Helium"),
                ("Helium Safe Storage", "Helium"),
                ("net.imput.helium Safe Storage", "net.imput.helium"),
            ]
        case .vivaldi:
            return [("Vivaldi Safe Storage", "Vivaldi")]
        case .yandex:
            return [("Yandex Safe Storage", "Yandex")]
        case .comet:
            return [("Comet Safe Storage", "Comet")]
        case .aside:
            return [("Aside Safe Storage", "Aside")]
        case .opera, .operaNeon:
            return [("Opera Safe Storage", "Opera")]
        case .egoLite:
            return [("ego safe storage", "ego")]
        default:
            return []
        }
    }

    /// Returns the first Safe Storage label whose keychain decrypt ACL already allows `/usr/bin/security` without a prompt.
    /// Reads only the item's ACL metadata (never decrypts the secret), so it never triggers a Keychain UI dialog.
    static func allowedSecurityLabel(for browser: Browser) -> (service: String, account: String)? {
        for label in self.safeStorageLabels(for: browser) {
            if self.securityCLIAllowed(service: label.service, account: label.account) {
                return label
            }
        }
        return nil
    }

    static func canReadViaSecurityCLI(browser: Browser) -> Bool {
        self.allowedSecurityLabel(for: browser) != nil
    }

    private static func securityCLIAllowed(service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnRef as String: true,
        ]
        var ref: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &ref) == errSecSuccess, let ref else { return false }
        let item = ref as! SecKeychainItem
        var access: SecAccess?
        guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access else { return false }
        var aclList: CFArray?
        guard SecAccessCopyACLList(access, &aclList) == errSecSuccess, let acls = aclList as? [SecACL] else { return false }
        for acl in acls {
            let auths = (SecACLCopyAuthorizations(acl) as? [String]) ?? []
            guard auths.contains("ACLAuthorizationDecrypt") else { continue }
            var appList: CFArray?
            var desc: CFString?
            var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &appList, &desc, &prompt) == errSecSuccess else { continue }
            // Bit 0 is kSecKeychainPromptRequirePassphase (Apple's original spelling).
            if (prompt.rawValue & 0x0001) != 0 { continue }
            if appList == nil { return true }
            if let apps = appList as? [SecTrustedApplication] {
                for app in apps {
                    var data: CFData?
                    if SecTrustedApplicationCopyData(app, &data) == errSecSuccess, let data = data as Data? {
                        let path = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                        if path == self.securityCLI { return true }
                    }
                }
            }
        }
        return false
    }

    /// Reads and decrypts a Chromium cookie database copy using the `/usr/bin/security`-accessible Safe Storage password.
    static func readCookiesViaSecurityCLI(db: URL, browser: Browser, platform: Platform) throws -> [StateCookie] {
        guard let label = self.allowedSecurityLabel(for: browser) else {
            throw Failure("security CLI is not authorized for \(browser.displayName)", code: "locked")
        }
        let raw = try Proc.run(
            self.securityCLI,
            ["find-generic-password", "-w", "-s", label.service, "-a", label.account],
            timeout: 8
        )
        let password = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !password.isEmpty else {
            throw Failure("empty Safe Storage key for \(browser.displayName)", code: "locked")
        }
        let key = try self.deriveKey(password: password)
        return try self.decryptCookies(db: db, key: key, platform: platform)
    }

    private static func deriveKey(password: String) throws -> Data {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let keyLength = key.count
        let status = key.withUnsafeMutableBytes { keyBytes in
            password.utf8CString.withUnsafeBytes { passBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBytes.bindMemory(to: Int8.self).baseAddress,
                        passBytes.count - 1,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1003,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress,
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw Failure("failed to derive Chromium cookie key", code: "unreadable") }
        return key
    }

    private static func decryptCookies(db sourceDB: URL, key: Data, platform: Platform) throws -> [StateCookie] {
        try Temp.withDirectory { dir in
            let copy = dir.appendingPathComponent("Cookies")
            try FileManager.default.copyItem(at: sourceDB, to: copy)
            for suffix in ["-wal", "-shm", "-journal"] {
                let side = URL(fileURLWithPath: sourceDB.path + suffix)
                if FileManager.default.fileExists(atPath: side.path) {
                    try? FileManager.default.copyItem(at: side, to: URL(fileURLWithPath: copy.path + suffix))
                }
            }

            var handle: OpaquePointer?
            guard sqlite3_open_v2(copy.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                defer { sqlite3_close(handle) }
                throw Failure("cannot open the cookie database copy", code: "unreadable")
            }
            defer { sqlite3_close(handle) }

            let version = self.databaseVersion(handle)
            let partitionFilter = version >= 15 ? "AND top_frame_site_key = ''" : ""
            let hasSameSite = sqlite3_table_column_metadata(handle, nil, "cookies", "samesite", nil, nil, nil, nil, nil) == SQLITE_OK
            let sameSiteCol = (version >= 15 || hasSameSite) ? "samesite" : "-1"
            let like = platform.domains.map { "host_key LIKE '%\($0)'" }.joined(separator: " OR ")
            let sql = """
            SELECT host_key, name, path, expires_utc, is_secure, is_httponly, value, encrypted_value, \(sameSiteCol)
            FROM cookies
            WHERE (\(like)) \(partitionFilter) AND \(sameSiteCol) IN (-1, 0, 1, 2, 3)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw Failure("unexpected cookie database layout", code: "unreadable")
            }
            defer { sqlite3_finalize(stmt) }

            var out: [StateCookie] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let hostPtr = sqlite3_column_text(stmt, 0),
                      let namePtr = sqlite3_column_text(stmt, 1),
                      let pathPtr = sqlite3_column_text(stmt, 2) else { continue }
                let hostKey = String(cString: hostPtr)
                guard platform.owns(host: hostKey) else { continue }
                let name = String(cString: namePtr)
                let path = String(cString: pathPtr)
                let expiresUTC = sqlite3_column_int64(stmt, 3)
                let isSecure = sqlite3_column_int(stmt, 4) != 0
                let isHTTPOnly = sqlite3_column_int(stmt, 5) != 0
                let sameSite: String? = switch sqlite3_column_int(stmt, 8) {
                case 0: "None"
                case 2: "Strict"
                default: "Lax"
                }

                let plain: String? = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, 6).map { String(cString: $0) }
                let enc: Data? = {
                    guard sqlite3_column_type(stmt, 7) != SQLITE_NULL, let bytes = sqlite3_column_blob(stmt, 7) else { return nil }
                    let count = Int(sqlite3_column_bytes(stmt, 7))
                    return count > 0 ? Data(bytes: bytes, count: count) : nil
                }()

                let value: String
                if let plain, !plain.isEmpty {
                    value = plain
                } else if let enc, let decrypted = self.decryptValue(enc, key: key, hostKey: hostKey, databaseVersion: version) {
                    value = decrypted
                } else {
                    continue
                }

                let expires: Double = expiresUTC > 0 ? (Double(expiresUTC) / 1_000_000.0 - 11_644_473_600.0) : -1
                out.append(StateCookie(
                    name: name, value: value, domain: hostKey, path: path,
                    expires: expires, httpOnly: isHTTPOnly, secure: isSecure, sameSite: sameSite
                ))
            }
            return out
        }
    }

    private static func databaseVersion(_ db: OpaquePointer?) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    private static func decryptValue(_ encrypted: Data, key: Data, hostKey: String, databaseVersion: Int) -> String? {
        guard encrypted.count > 3, String(data: encrypted.prefix(3), encoding: .utf8) == "v10" else { return nil }
        let ciphertext = Data(encrypted.dropFirst(3))
        guard !ciphertext.isEmpty, ciphertext.count.isMultiple(of: kCCBlockSizeAES128) else { return nil }
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var outLength: size_t = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outBytes in
            ciphertext.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress, ciphertext.count,
                            outBytes.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLength
        let payload: Data
        if databaseVersion >= 24 {
            let expectedHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
            guard out.starts(with: expectedHash) else { return nil }
            payload = Data(out.dropFirst(expectedHash.count))
        } else {
            payload = out
        }
        return String(data: payload, encoding: .utf8)
    }
}
