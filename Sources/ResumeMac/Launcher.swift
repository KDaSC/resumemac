import AppKit
import ApplicationServices
import SwiftUI
import CodexWire
import ResumeCore
import DesktopProbe

@main
enum Launcher {
    private static var lock: InstanceLock?

    static func readOnlyCheck(_ rpc: RPC, target: UUID?) throws -> String {
        let usage = try rpc.usage()
        if let issue = usage.account.keyIssue { throw Problem(issue + "，无法核实当前账号") }
        let recent = try rpc.recentJobs()
        let page = try rpc.candidates()
        let candidates = page.jobs.filter(\.resumable)
        var report = "batchCandidates=\(candidates.count) morePending=\(page.nextCursor != nil)"
        report += "\nwindows=\(usage.windows.map(\.period).sorted()) ordinaryAllowed=\(usage.ordinaryUsageAllowed.map(String.init) ?? "unknown") automaticSubmission=false resets=\(usage.windows.filter { $0.reset != nil }.count) recent=\(recent.count)"
        if let target {
            let job = try rpc.selectedJob(target)
            report += "\ntargetInRecent=\(recent.contains { $0.id == target })"
            report += " targetQuotaInterrupted=\(job.quotaInterrupted)"
            report += " targetInFirstBatch=\(candidates.contains { $0.id == target })"
        }
        guard try rpc.account() == usage.account else { throw Problem("检查期间账号变化，无法核实任务范围") }
        return report
    }

    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.dropFirst().first == "--observe-turn" {
            guard args.count == 3, let id = UUID(uuidString:args[2]) else {
                fputs("用法 --observe-turn UUID\n", stderr)
                exit(2)
            }
            do {
                let evidence = try RPC(timeout:5).turnEvidence(id)
                print("readOnly=true " + evidence.diagnostic)
                exit(0)
            } catch {
                fputs("未能取得同一账号和同一版本的回合证据，归属未确认。\n", stderr)
                exit(1)
            }
        }
        if args.dropFirst().first == "--inspect-desktop" {
            let countdown = args.count == 4 && args[3] == "--countdown"
            guard (args.count == 3 || countdown), let id = UUID(uuidString:args[2]) else {
                fputs("用法 --inspect-desktop UUID [--countdown]\n", stderr)
                exit(2)
            }
            DispatchQueue.global().async {
                print("readOnly=true writes=0 presses=0 clipboard=false")
                do {
                    if countdown {
                        print("倒计时 20 秒：请在 20 秒内切到指定聊天，点击输入框后保持空闲至少 9 秒；锁屏或睡眠会取消本次检查。")
                        fflush(stdout)
                        print(try Launcher.inspectAfterCountdown(
                            check: ConsoleGuard.watchCountdown(),
                            inspect: { try DesktopSignals.inspect(id: id) }))
                    } else {
                        print(try DesktopSignals.inspect(id:id))
                    }
                    exit(0)
                } catch let report as Report { print(report.message) }
                catch { print("暂停 · 无法核实原聊天或桌面证据") }
                exit(1)
            }
            RunLoop.main.run()
            exit(1)
        }
        if args.dropFirst().first == "--preview-resume" {
            guard args.count == 3 || (args.count == 4 && args[3] == "--wait"),
                  let id = UUID(uuidString:args[2]) else {
                fputs("用法 --preview-resume UUID [--wait]\n", stderr)
                exit(2)
            }
            DispatchQueue.global().async {
                print("readOnly=true writes=0 presses=0")
                do {
                    print(try ResumePreview.run(id:id,wait:args.count == 4))
                    exit(0)
                } catch let stop as ResumeWatch.Stop {
                    print("paused=\(stop)")
                } catch let report as Report {
                    print(report.message)
                } catch {
                    print("暂停 · 无法核实当前账号、额度或指定任务")
                }
                exit(1)
            }
            RunLoop.main.run()
            exit(1)
        }
        if args.dropFirst().contains(where: { $0.hasPrefix("--diagnose-link") }) {
            guard args.count == 3, args[1] == "--diagnose-link-with-clipboard",
                  let id = UUID(uuidString:args[2]), id.uuidString.lowercased() == args[2].lowercased() else {
                fputs("用法 --diagnose-link-with-clipboard <UUID>\n", stderr)
                exit(2)
            }
            do { lock = try InstanceLock() }
            catch {
                fputs("无法取得单实例锁，请先退出正在运行的续航。\n", stderr)
                exit(1)
            }
            fputs("请保持解锁，前 4 秒切回原聊天并停手。13 秒后核对，锁屏会取消本次检查。剪贴板须为空或仅含目标深度链接。复制可能留下剪贴板历史。不会填写或发送。\n", stderr)
            Task { @MainActor in
                switch await Controller().cliLinkResult(id:id) {
                case .success(let text):
                    print(text)
                    exit(0)
                case .failure(let report):
                    fputs(report.message + "\n", stderr)
                    exit(1)
                }
            }
            RunLoop.main.run()
            exit(1)
        }
        if args.dropFirst().first == "--diagnose-read-only" {
            guard args.count == 4, let id = UUID(uuidString:args[2]) else {
                fputs("用法 --diagnose-read-only <UUID> <marker>\n", stderr)
                exit(2)
            }
            let console = ConsoleGuard()
            if let stop = Preflight.initialStop(console) {
                print(stop.message)
                exit(0)
            }
            Task { @MainActor in
                print(await Controller().acceptance(id:id,suffix:args[3],console:console))
                exit(0)
            }
            RunLoop.main.run()
            exit(1)
        }
        if CommandLine.arguments.contains("--offline-check") {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let view = NSHostingView(rootView: Dashboard(engine: Controller(), offline:true)
                .frame(width:660,height:740))
            view.layoutSubtreeIfNeeded()
            guard view.fittingSize.width > 0, view.fittingSize.height > 0 else { exit(1) }
            print("dashboard=loaded rpc=off desktop=off submission=disabled")
            exit(0)
        }
        if args.contains("--read-only-check") {
            let target = args.count == 3 ? UUID(uuidString: args[2]) : nil
            guard args[1] == "--read-only-check", args.count == 2 || target != nil else {
                fputs("用法 --read-only-check [UUID]\n", stderr)
                exit(2)
            }
            do {
                print(try readOnlyCheck(RPC(), target: target))
                exit(0)
            } catch {
                let reason = error is Problem || error is WireTimeout || error is ThreadScopeError
                    ? error.localizedDescription : "只读检查失败，任务范围未确认"
                fputs(reason + "\n", stderr)
                exit(1)
            }
        }
        do { lock = try InstanceLock() }
        catch {
            let alert = NSAlert()
            alert.messageText = "无法开启续航"
            alert.informativeText = "已有续航窗口在运行，或本机无法创建防重复锁。不会启动第二个检测实例。"
            alert.runModal()
            exit(1)
        }
        ResumeMacApp.main()
    }

    static func inspectAfterCountdown(seconds: Int = 20,
                                      check: () throws -> Void,
                                      wait: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                                      inspect: () throws -> String) throws -> String {
        try check()
        for _ in 0..<seconds {
            wait(1)
            try check()
        }
        return try inspect()
    }
}
