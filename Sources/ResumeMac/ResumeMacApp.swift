import SwiftUI

struct ResumeMacApp: App {
    @StateObject private var engine = Controller()
    var body: some Scene {
        Window("续航 · 集成候选", id:"integrated0411") {
            Dashboard(engine: engine)
                .frame(minWidth: 600, minHeight: 510)
        }.defaultSize(width: 660, height: 760)
    }
}
