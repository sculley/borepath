import Foundation

/// One OpenSSH first-contact question. Each launch gets a distinct approval.
public struct SSHHostKey: Identifiable, Equatable {
    public let id = UUID()
    public let host: String
    public let algorithm: String
    public let fingerprint: String
    let prompt: String

    init?(diagnostic: String, marker: String) {
        // Only consider a prompt framed by this attempt's askpass helper.
        let parts = diagnostic.components(separatedBy: marker)
        guard parts.count == 3 else { return nil }
        let lines = parts[1].components(separatedBy: "\n")
        let prefix = "The authenticity of host '"
        let suffix = "' can't be established."
        guard lines.count >= 3, lines[0].hasPrefix(prefix), lines[0].hasSuffix(suffix),
              lines.last?.trimmingCharacters(in: .whitespaces) ==
                "Are you sure you want to continue connecting (yes/no/[fingerprint])?" else {
            return nil
        }
        let host = String(lines[0].dropFirst(prefix.count).dropLast(suffix.count))
        // OpenSSH versions differ on the colon after "is" and the trailing period.
        let fields = lines[1].components(separatedBy: " key fingerprint is")
        guard fields.count == 2, !host.isEmpty,
              fields[0].range(of: #"^[A-Za-z0-9@._+-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        let fingerprint = fields[1].trimmingCharacters(in: CharacterSet(charactersIn: ": ."))
        guard fingerprint.range(of: #"^SHA256:[A-Za-z0-9+/]{43}$"#, options: .regularExpression) != nil else {
            return nil
        }
        self.host = host
        self.algorithm = fields[0]
        self.fingerprint = fingerprint
        self.prompt = parts[1]
    }
}
