import AppKit

// 供独立 AppKit 运行器加载。SwiftPM 的后台测试进程不一定能成为键盘窗口。
@_cdecl("HostDockInputProbeStart")
func startInputProbe() {
    Task { @MainActor in
        do {
            switch ProcessInfo.processInfo.environment["HOSTDOCK_INPUT_PROBE"] {
            case "split": try await splitHeaderRoutesNextKeyToClickedSession()
            case "mode": try await workspaceModeButtonsSwitchTheRealSessionOnceAndKeepBothFileTrees()
            case "drag": try await savedSidebarDragsUseHandleNameAndFilteredRows()
            default: exit(2)
            }
            print("OK")
            exit(0)
        } catch { print("FAIL", error); exit(1) }
    }
}
