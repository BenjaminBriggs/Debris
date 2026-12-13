import Vapor

extension Request {
    static let csrfSessionKey = "debris_csrf"

    /// The session's CSRF token, generated on first use. The login flow no
    /// longer needs it (there is no login form), but it guards the logout POST
    /// as defense-in-depth alongside the SameSite=Lax session cookie.
    func csrfToken() -> String {
        if let existing = session.data[Self.csrfSessionKey], existing.isEmpty == false {
            return existing
        }
        let token = [UInt8].random(count: 32).base64URLEncodedString()
        session.data[Self.csrfSessionKey] = token
        return token
    }

    /// Constant-time comparison of a submitted CSRF token against the session's,
    /// over fixed-length SHA-256 digests so neither timing nor length leaks.
    func isValidCSRF(_ submitted: String?) -> Bool {
        guard
            let submitted,
            let expected = session.data[Self.csrfSessionKey],
            expected.isEmpty == false
        else { return false }
        let lhs = SHA256.hash(data: Data(submitted.utf8))
        let rhs = SHA256.hash(data: Data(expected.utf8))
        var difference: UInt8 = 0
        for (l, r) in zip(lhs, rhs) { difference |= l ^ r }
        return difference == 0
    }
}
