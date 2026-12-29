import AppKit
import SwiftUI
import CodexWire
import ResumeCore

struct Dashboard: View {
    @ObservedObject var engine: Controller
    var offline = false
    @State private var link = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                header
                quotaBoard
                selection.disabled(engine.running || engine.connecting || engine.enabled)
                controls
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
        .task { if !offline { await engine.refresh() } }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("续航").font(.system(size:42,weight:.semibold,design:.default)).tracking(-2)
                Text("0.4.11 集成候选 · 只读检查，不填写或发送。").foregroundStyle(.secondary)
            }
            Spacer()
            Label(engine.enabled ? "只读检测中" : "未开启",systemImage: engine.enabled ? "dot.radiowaves.left.and.right" : "pause.circle")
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
                Button("刷新") {
                    Task { await engine.refresh() }
                }.buttonStyle(.borderless).disabled(engine.enabled || engine.running || engine.connecting)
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
            Toggle("检测全部任务", isOn:$engine.all).toggleStyle(.switch).disabled(engine.enabled)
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
                HStack(alignment:.top,spacing:12) {
                    Button("核对聊天链接") { engine.diagnoseLink() }
                        .disabled(offline || engine.selection == nil || engine.account == nil || engine.account?.keyIssue != nil)
                    Text("无需标题标记。剪贴板须为空或仅含目标深度链接。核对时会复制链接，可能留下剪贴板历史。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                HStack {
                    TextField("已有标题末尾的完整标记", text:$engine.marker)
                        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    Button("登记标记") { Task { await engine.register() } }
                        .disabled(engine.selection == nil || engine.marker.isEmpty || engine.account == nil)
                    Button("只读诊断") { engine.diagnose() }
                        .disabled(engine.registeredID == nil || engine.registeredID != engine.selection)
                }
                Text("开启只读监听无需标记，不会填写或发送。标记诊断要求标题以空格和唯一标记结尾。两种诊断都只查一次，前 4 秒切回原聊天并停手，13 秒后检查。锁屏会取消诊断。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var controls: some View {
        VStack(alignment:.leading,spacing:13) {
            Text(engine.status).font(.headline).textSelection(.enabled)
            Text("额度 · " + engine.quotaStatus)
            Text("任务 · " + engine.taskStatus).textSelection(.enabled)
            Text("桌面 · " + engine.desktopStatus)
                .textSelection(.enabled).padding(10).frame(maxWidth:.infinity,alignment:.leading)
                .background(Color.teal.opacity(0.09),in:RoundedRectangle(cornerRadius:10))
            if let checked = engine.lastCheck {
                Text("上次检查：" + checked.formatted(date:.abbreviated,time:.shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if engine.all, let due = engine.quotaDue {
                Text("额度复查：" + due.formatted(date:.abbreviated,time:.standard))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let next = engine.next {
                Text("下次检查：" + next.formatted(date:.abbreviated,time:.shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(engine.enabled ? "暂停" : "开启") {
                    engine.enabled ? engine.pause() : engine.enable()
                }.buttonStyle(.borderedProminent).tint(.teal)
                 .disabled(!engine.enabled && (engine.running || engine.connecting || engine.account == nil || (engine.selection == nil && !engine.all)))
                Spacer()
            }
        }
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
