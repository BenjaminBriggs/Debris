import Vapor

@main
enum Entrypoint {
    static func main() async throws {
        var env = try Environment.detect()
        try LoggingSystem.bootstrap(from: &env)

        let app = try await Application.make(env)
        do {
            try await configure(app)
            try await app.execute()
        } catch {
            app.logger.report(error: error)
            try? await app.asyncShutdown()
            // Exit, don't rethrow: an error thrown out of main is a runtime
            // trap — a crash report and a backtrace for what is usually a
            // configuration problem the line above already explains.
            exit(1)
        }
        try await app.asyncShutdown()
    }
}
