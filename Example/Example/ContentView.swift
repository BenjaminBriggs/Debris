import SwiftUI
import Debris

@main struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
    
    init() {
        try? DebrisReporter.shared.start()
    }
}

struct ContentView: View {
    var body: some View {
        Text("Hello, world!")
            .padding()
            .onAppear {
                DebrisReporter.shared.addBreadcrumb("Main content shown")
            }
            .onAppear {
                DebrisReporter.shared.capture("None Fatel Error")
            }
    }
}

#Preview {
    ContentView()
}
