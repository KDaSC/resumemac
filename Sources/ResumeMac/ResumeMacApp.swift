import AppKit
import ApplicationServices
import SwiftUI
import CodexWire

@main
enum Launcher {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--read-only-check") {
            do {
                let rpc = try RPC()
                let usage = try rpc.usage()
                let recent = try rpc.recentJobs()
                print("account=chatgpt windows=\(usage.windows.map(\.period).sorted()) resets=\(usage.windows.filter { $0.reset != nil }.count) recent=\(recent.count)")
                exit(0)
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
        }
        ResumeMacApp.main()
    }
}

struct ResumeMacApp: App {
    @StateObject private var engine = Controller()
    var body: some Scene {
        WindowGroup("续航") {
            Dashboard(engine: engine)
                .frame(minWidth: 600, minHeight: 510)
        }.defaultSize(width: 660, height: 650)
    }
}

struct Dashboard: View {
    @ObservedObject var engine: Controller
    @State private var link = ""
    @State private var detail = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                header
                quotaBoard
                selection
                controls
                if detail { preferences }
            }
            .padding(28).frame(maxWidth: 720)
        }
        .background {
            ZStack(alignment: .topTrailing) {
                Color(nsColor: .windowBackgroundColor)
                RadialGradient(colors:[Color.teal.opacity(0.22),.clear],center:.topTrailing,startRadius:0,endRadius:460)
                LinearGradient(colors:[Color.blue.opacity(0.045),.clear],startPoint:.bottomLeading,endPoint:.topTrailing)
            }
            .ignoresSafeArea()
        }
        .task { await engine.refresh() }
        .onChange(of: engine.selection) { _,_ in engine.selectedChanged() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("续航").font(.system(size:42,weight:.semibold,design:.default)).tracking(-2)
                Text("额度恢复，原任务继续。").foregroundStyle(.secondary)
            }
            Spacer()
            Label(engine.enabled ? "监听中" : "未开启",systemImage: engine.enabled ? "dot.radiowaves.left.and.right" : "pause.circle")
                .font(.system(size:12,weight:.semibold))
                .padding(.horizontal,12).padding(.vertical,8)
                .foregroundStyle(engine.enabled ? Color.teal : Color.secondary)
                .modifier(GlassCapsule())
        }
    }

    private var quotaBoard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(engine.account != nil ? "ChatGPT 已连接" : (engine.connecting ? "正在检测连接" : "尚未连接 ChatGPT"),systemImage:"person.crop.circle")
                    .font(.headline)
                Spacer()
                Button(engine.account == nil ? "连接 ChatGPT" : "刷新") {
                    if engine.account == nil { engine.login() }
                    else { Task { await engine.refresh() } }
                }.buttonStyle(.borderless).disabled(engine.running || engine.connecting)
            }
            HStack(spacing: 30) {
                quota("5 小时",period: 300)
                quota("每周",period:10_080)
            }
        }.padding(18).background(.regularMaterial,in: RoundedRectangle(cornerRadius:20))
    }

    private func quota(_ title: String, period: Int) -> some View {
        let q = engine.usage?.windows.first(where: { $0.period == period })
        return VStack(alignment:.leading,spacing: 7) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(q.map { "\(Int(100 - $0.used))%" } ?? "—").font(.system(size:30,weight:.medium,design:.monospaced))
            ProgressView(value:q.map { (100 - $0.used)/100 } ?? 0).tint(.teal)
            Text(q?.reset.map { "重置 " + $0.formatted(date:.abbreviated,time:.shortened) } ?? "等待读数")
                .font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("全部自动续跑", isOn:$engine.all).toggleStyle(.switch).disabled(engine.enabled)
            if !engine.all {
                Picker("原任务", selection:$engine.selection) {
                    Text("请选择").tag(nil as UUID?)
                    ForEach(engine.jobs) { job in Text(job.title).tag(Optional(job.id)) }
                    if let id = engine.selection,!engine.jobs.contains(where: { $0.id == id }) {
                        Text("指定对话 · " + id.uuidString.prefix(8)).tag(Optional(id))
                    }
                }.disabled(engine.enabled)
                HStack {
                    TextField("或粘贴原对话链接",text:$link).textFieldStyle(.roundedBorder)
                        .onSubmit { engine.pasteLink(link) }
                    Button("选定") { engine.pasteLink(link) }.disabled(link.isEmpty)
                }.disabled(engine.enabled)
            }
        }
    }

    private var controls: some View {
        VStack(alignment:.leading,spacing:13) {
            Text(engine.status).font(.headline).textSelection(.enabled)
            if let next = engine.next {
                Text("下次检查：" + next.formatted(date:.omitted,time:.shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(engine.enabled ? "暂停" : "开启") {
                    engine.enabled ? engine.pause() : engine.enable()
                }.buttonStyle(.borderedProminent).tint(.teal)
                 .disabled(!engine.enabled && (engine.running || engine.connecting || engine.usage == nil || engine.account == nil || (engine.selection == nil && !engine.all)))
                Button(detail ? "收起详情" : "待发内容与权限") { withAnimation(.easeInOut(duration:0.2)) { detail.toggle() } }
                    .buttonStyle(.borderless)
                Spacer()
            }
        }
    }

    private var preferences: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("为选中的任务留一条待发内容").font(.headline)
            if engine.all {
                Picker("待发内容所属任务",selection:$engine.selection) {
                    Text("请选择").tag(nil as UUID?)
                    ForEach(engine.jobs) { job in Text(job.title).tag(Optional(job.id)) }
                }
            }
            TextEditor(text:$engine.draft).font(.body).frame(minHeight:70,maxHeight:120)
                .scrollContentBackground(.hidden).padding(6)
                .background(Color(nsColor:.textBackgroundColor).opacity(0.65),in:RoundedRectangle(cornerRadius:9))
                .disabled(engine.selection == nil)
            HStack {
                Button("标记待发") { engine.saveDraft() }.disabled(engine.selection == nil)
                Button("请求辅助功能权限") {
                    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as NSString
                    _ = AXIsProcessTrustedWithOptions([key:true] as CFDictionary)
                }
            }
            Text("两边都有文字时不会发送。冲突和失败会发系统通知。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).background(.thinMaterial,in:RoundedRectangle(cornerRadius:16))
    }
}

private struct GlassCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular,in:.capsule)
        } else {
            content.background(.regularMaterial,in:Capsule())
        }
    }
}
