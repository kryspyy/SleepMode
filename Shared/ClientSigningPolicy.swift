import Foundation
import Security

enum ClientSigningPolicy {
    static let identifier = "local.sleepmode.app"
    static let pinKey = "SLEEPMODE_CLIENT_CDHASH"

    static func requirement(teamID: String?, pinnedHash: String?) -> String? {
        let identifierClause = "identifier \"\(identifier)\""
        if let teamID {
            guard teamID.utf8.count == 10,
                  teamID.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) })
            else { return nil }
            return "anchor apple generic and \(identifierClause) and certificate leaf[subject.OU] = \"\(teamID)\""
        }
        guard let pinnedHash, isValid(hash: pinnedHash) else { return nil }
        return "\(identifierClause) and cdhash H\"\(pinnedHash)\""
    }

    static func isValid(hash: String) -> Bool {
        hash.utf8.count == 40 && hash.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func currentCodeHash() -> String? {
        var running: SecCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], nil) == errSecSuccess else { return nil }
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code else { return nil }
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
              let info = information as? [CFString: Any],
              info[kSecCodeInfoIdentifier] as? String == identifier,
              let hash = info[kSecCodeInfoUnique] as? Data, hash.count == 20 else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}
