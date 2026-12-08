// Video Loader – generates the value for "web.adminPasswordHash" in Config/Config.json.
//
//   swift Web/tools/hash-password.swift            enter the password twice
//   swift Web/tools/hash-password.swift --random   generate a random strong password
//
// Format: pbkdf2-sha256$600000$<salt base64>$<hash base64>  (PBKDF2-HMAC-SHA256, 16-byte salt, 32-byte hash)
import Foundation
import CommonCrypto

let iterations: UInt32 = 600_000

func readSecret(_ prompt: String) -> String {
    var buf = [CChar](repeating: 0, count: 1024)
    guard let p = readpassphrase(prompt, &buf, buf.count, 0) else {
        FileHandle.standardError.write("Cancelled.\n".data(using: .utf8)!)
        exit(1)
    }
    return String(cString: p)
}

func randomPassword() -> String {
    // 24 characters from an alphabet without easily confused characters ≈ 137 bits.
    let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
    var out = ""
    for i in 0..<24 {
        if i > 0 && i % 6 == 0 { out.append("-") }
        var r: UInt32 = 0
        repeat {
            precondition(SecRandomCopyBytes(kSecRandomDefault, 4, &r) == errSecSuccess)
        } while r >= UInt32.max - (UInt32.max % UInt32(alphabet.count))
        out.append(alphabet[Int(r % UInt32(alphabet.count))])
    }
    return out
}

let password: String
if CommandLine.arguments.dropFirst().first == "--random" {
    password = randomPassword()
    print("New password (store it in your password manager, it is not saved anywhere):\n\n    \(password)\n")
} else {
    let a = readSecret("Password: ")
    let b = readSecret("Repeat: ")
    guard a == b else {
        FileHandle.standardError.write("The entries do not match.\n".data(using: .utf8)!)
        exit(1)
    }
    guard !a.isEmpty else {
        FileHandle.standardError.write("Empty password.\n".data(using: .utf8)!)
        exit(1)
    }
    if a.count < 16 {
        FileHandle.standardError.write("WARNING: the password has only \(a.count) characters. Use at least 16 characters (or --random).\n".data(using: .utf8)!)
    }
    password = a
}

var salt = [UInt8](repeating: 0, count: 16)
precondition(SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess)
var hash = [UInt8](repeating: 0, count: 32)
let pw = Array(password.precomposedStringWithCanonicalMapping.utf8)
let status = pw.withUnsafeBufferPointer { p in
    p.baseAddress!.withMemoryRebound(to: CChar.self, capacity: pw.count) { cp in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), cp, pw.count, salt, salt.count,
                             CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &hash, hash.count)
    }
}
precondition(status == kCCSuccess)
print("For Config/Config.json, key \"web.adminPasswordHash\":\n")
print("pbkdf2-sha256$\(iterations)$\(Data(salt).base64EncodedString())$\(Data(hash).base64EncodedString())")
