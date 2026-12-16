import Leaf
import Vapor

/// The reader's light/dark choice. The dashboard follows the system theme
/// until the nav toggle picks one. The choice is a plain cookie (no session
/// data, no database row), read back by the `#theme()` Leaf tag into
/// `<html data-theme>`; styles.css does the rest.
enum DashboardTheme: String {
    case light, dark

    static let cookieName = "debris_theme"
    /// A year; every switch sets it afresh.
    static let cookieLifetime = 365 * 24 * 60 * 60

    /// The choice the request's cookie carries; nil means follow the system.
    init?(request: Request) {
        guard let value = request.cookies[Self.cookieName]?.string else { return nil }
        self.init(rawValue: value)
    }
}

/// POST /dashboard/theme — the nav's light/dark toggle.
struct ThemeController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        routes.post("theme", use: setTheme)
    }

    /// `theme` is light, dark or auto. Auto clears the cookie: the toggle
    /// sends it when the reader switches to the theme their system already
    /// uses, so the dashboard goes back to following the system. `back` is
    /// the page to return to — with `Referrer-Policy: no-referrer` the form
    /// has to say where it was posted from. CSRF-checked like logout.
    @Sendable
    func setTheme(_ req: Request) async throws -> Response {
        struct Form: Content {
            let csrfToken: String?
            let theme: String?
            let back: String?
        }
        let form = try? req.content.decode(Form.self)
        guard req.isValidCSRF(form?.csrfToken) else {
            throw Abort(.forbidden, reason: "Invalid CSRF token")
        }
        let secure = req.application.environment.isHardened
        let cookie: HTTPCookies.Value
        switch form?.theme {
        case let value? where DashboardTheme(rawValue: value) != nil:
            cookie = .init(
                string: value, maxAge: DashboardTheme.cookieLifetime,
                path: "/", isSecure: secure, isHTTPOnly: true, sameSite: .lax
            )
        case "auto":
            cookie = .init(
                string: "", expires: Date(timeIntervalSince1970: 0), maxAge: 0,
                path: "/", isSecure: secure, isHTTPOnly: true, sameSite: .lax
            )
        default:
            throw Abort(.badRequest, reason: "Unknown theme")
        }
        let response = req.redirect(to: Self.returnPath(form?.back))
        response.cookies[DashboardTheme.cookieName] = cookie
        return response
    }

    /// `back` when it is a dashboard path on this host; otherwise the
    /// overview. Keeps the redirect from being pointed anywhere else, and
    /// from carrying anything but printable ASCII into the Location header:
    /// URLComponents accepts a raw CR/LF (it percent-encodes it when
    /// parsing), and the original string is what gets sent back.
    /// `#currentPath()` only ever renders a request's already-encoded path
    /// and query, which pass.
    static func returnPath(_ back: String?) -> String {
        guard
            let back, back.hasPrefix("/dashboard"),
            back.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }),
            let components = URLComponents(string: back),
            components.scheme == nil, components.host == nil,
            components.path == "/dashboard" || components.path.hasPrefix("/dashboard/")
        else { return "/dashboard" }
        return back
    }
}

/// `#theme()` — the reader's choice for `<html data-theme>`: "light",
/// "dark", or "auto" (follow the system).
struct ThemeTag: LeafTag {
    func render(_ ctx: LeafContext) throws -> LeafData {
        .string(ctx.request.flatMap(DashboardTheme.init(request:))?.rawValue ?? "auto")
    }
}

/// `#currentPath()` — the page's path and query, for the theme toggle's
/// `back` field. Empty on a page rendered in answer to a POST (a form
/// error, the show-once key page): that page can't be returned to, so the
/// layout leaves the toggle out rather than navigate away from it and lose
/// what it shows. Escaped like any tag output.
struct CurrentPathTag: LeafTag {
    func render(_ ctx: LeafContext) throws -> LeafData {
        guard let request = ctx.request, request.method == .GET else {
            return .string("")
        }
        let url = request.url
        return .string(url.query.map { "\(url.path)?\($0)" } ?? url.path)
    }
}
