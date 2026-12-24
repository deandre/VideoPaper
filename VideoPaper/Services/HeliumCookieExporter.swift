//
//  HeliumCookieExporter.swift
//  VideoPaper
//

import Foundation
import CommonCrypto
import SQLite3

enum HeliumCookieError: LocalizedError, Sendable {
    case keychainAccessFailed
    case databaseOpenFailed(String)

    var errorDescription: String? {
        switch self {
        case .keychainAccessFailed:
            return "Could not access \"Helium Storage Key\" in macOS Keychain. Click Allow when macOS prompts for Keychain access."
        case .databaseOpenFailed(let detail):
            return "Could not read Helium Cookies database: \(detail)"
        }
    }
}

struct HeliumCookieExporter: Sendable {
    /// Exports decrypted YouTube / Google cookies from a Helium Chromium profile into a temporary
    /// Netscape-format cookies file for yt-dlp, using macOS Keychain's "Helium Storage Key".
    @concurrent
    static func exportYouTubeCookies(fromProfilePath profilePath: String, to outputURL: URL) async throws {
        let password = try readHeliumKeychainPassword()
        let key = deriveChromiumMacKey(password: password)

        let dbPath = URL(fileURLWithPath: profilePath).appending(path: "Cookies").path
        let netscapeText = try readAndFormatCookies(databasePath: dbPath, key: key)
        try netscapeText.data(using: .utf8)?.write(to: outputURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outputURL.path)
    }

    private static func readHeliumKeychainPassword() throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-w", "-a", "Helium", "-s", "Helium Storage Key"]

        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()

        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw HeliumCookieError.keychainAccessFailed
        }
        // Strip trailing newline
        var trimmed = data
        while trimmed.last == 0x0A || trimmed.last == 0x0D {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else {
            throw HeliumCookieError.keychainAccessFailed
        }
        return trimmed
    }

    static func deriveChromiumMacKey(password: Data) -> Data {
        let salt = Data("saltysalt".utf8)
        let keyLength = 16
        var derived = Data(count: keyLength)

        derived.withUnsafeMutableBytes { derivedPtr in
            password.withUnsafeBytes { passPtr in
                salt.withUnsafeBytes { saltPtr in
                    _ = CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.bindMemory(to: Int8.self).baseAddress,
                        password.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1003,
                        derivedPtr.bindMemory(to: UInt8.self).baseAddress,
                        keyLength
                    )
                }
            }
        }
        return derived
    }

    static func decryptChromiumMacCookie(_ encryptedValue: Data, key: Data, metaVersion: Int) -> String? {
        guard encryptedValue.count > 3 else { return nil }
        let prefix = encryptedValue.prefix(3)
        guard prefix == Data("v10".utf8) || prefix == Data("v11".utf8) else { return nil }

        let ciphertext = encryptedValue.dropFirst(3)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128) // 16 ASCII spaces
        let outputCapacity = ciphertext.count + kCCBlockSizeAES128
        var output = Data(count: outputCapacity)
        var numBytesDecrypted: size_t = 0

        let status = output.withUnsafeMutableBytes { outPtr in
            ciphertext.withUnsafeBytes { cipherPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            cipherPtr.baseAddress, ciphertext.count,
                            outPtr.baseAddress, outputCapacity,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else { return nil }
        let plaintext = output.prefix(numBytesDecrypted)

        // Chromium DB version >= 24 prepends a 32-byte SHA-256 hash of host_key before the cookie value
        let payload: Data
        if metaVersion >= 24 {
            guard plaintext.count >= 32 else { return nil }
            payload = Data(plaintext.dropFirst(32))
        } else {
            payload = Data(plaintext)
        }
        return String(data: payload, encoding: .utf8)
    }

    static func readAndFormatCookies(databasePath: String, key: Data) throws -> String {
        // Copy DB (+ wal/shm if present) to a temp file so we never contend with a running Helium browser
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appending(path: "VPHeliumDB-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let tempDB = tempDir.appending(path: "Cookies")
        try fm.copyItem(atPath: databasePath, toPath: tempDB.path)
        for suffix in ["-wal", "-shm"] {
            let sidecar = databasePath + suffix
            if fm.fileExists(atPath: sidecar) {
                try? fm.copyItem(atPath: sidecar, toPath: tempDB.path + suffix)
            }
        }

        var db: OpaquePointer?
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(tempDB.path, &db, openFlags, nil) == SQLITE_OK, let db else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let db { sqlite3_close(db) }
            throw HeliumCookieError.databaseOpenFailed(msg)
        }
        defer { sqlite3_close(db) }

        let metaVersion = readMetaVersion(db: db)

        let query = """
        SELECT host_key, path, is_secure, expires_utc, name, value, encrypted_value
        FROM cookies
        WHERE host_key LIKE '%youtube.com'
           OR host_key LIKE '%google.com'
           OR host_key LIKE '%googlevideo.com'
           OR host_key LIKE '%ytimg.com'
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw HeliumCookieError.databaseOpenFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var lines = ["# Netscape HTTP Cookie File", "# Generated ephemerally by VideoPaper"]

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let hostPtr = sqlite3_column_text(stmt, 0),
                  let pathPtr = sqlite3_column_text(stmt, 1),
                  let namePtr = sqlite3_column_text(stmt, 4) else {
                continue
            }
            let host = String(cString: hostPtr)
            let path = String(cString: pathPtr)
            let isSecure = sqlite3_column_int(stmt, 2) != 0
            let expiresUTC = sqlite3_column_int64(stmt, 3)
            let name = String(cString: namePtr)

            let plainValue = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let cookieValue: String
            if !plainValue.isEmpty {
                cookieValue = plainValue
            } else if let blobPtr = sqlite3_column_blob(stmt, 6) {
                let blobLen = Int(sqlite3_column_bytes(stmt, 6))
                let encrypted = Data(bytes: blobPtr, count: blobLen)
                guard let decrypted = decryptChromiumMacCookie(encrypted, key: key, metaVersion: metaVersion) else {
                    continue
                }
                cookieValue = decrypted
            } else {
                continue
            }

            // Convert Chrome/WebKit epoch (microseconds since 1601-01-01) to Unix seconds
            let unixExpiry: Int64
            if expiresUTC > 0 {
                unixExpiry = max(0, (expiresUTC / 1_000_000) - 11_644_473_600)
            } else {
                unixExpiry = 0
            }

            let includeSubdomains = host.hasPrefix(".") ? "TRUE" : "FALSE"
            let secureFlag = isSecure ? "TRUE" : "FALSE"
            lines.append("\(host)\t\(includeSubdomains)\t\(path)\t\(secureFlag)\t\(unixExpiry)\t\(name)\t\(cookieValue)")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private static func readMetaVersion(db: OpaquePointer) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            return 24
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW, let valPtr = sqlite3_column_text(stmt, 0) {
            return Int(String(cString: valPtr)) ?? 24
        }
        return 24
    }
}
