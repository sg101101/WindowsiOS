// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import SafariServices
import GameController
import SwiftUI
import UIKit

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.preferredBarTintColor = UIColor(red: 0.045, green: 0.058, blue: 0.096, alpha: 1.0)
        vc.preferredControlTintColor = UIColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 1.0)
        vc.dismissButtonStyle = .done
        return vc
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

enum PostureMode: String, CaseIterable {
    case auto = "Auto"
    case laptop = "Laptop"
    case fullScreen = "Studio"

    var iconName: String {
        switch self {
        case .auto: return "sparkles"
        case .laptop: return "laptopcomputer"
        case .fullScreen: return "ipad.landscape"
        }
    }
}

enum DeckLayout: String, CaseIterable {
    case split = "Split"
    case trackpad = "Trackpad"
    case keyboard = "Keyboard"

    var iconName: String {
        switch self {
        case .split: return "laptopcomputer"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .keyboard: return "keyboard"
        }
    }

    var next: DeckLayout {
        switch self {
        case .split: return .trackpad
        case .trackpad: return .keyboard
        case .keyboard: return .split
        }
    }
}

@MainActor
final class VMViewModel: ObservableObject {
    @Published var isJITLive: Bool = false
    @Published var isDebuggerAttached: Bool = false
    @Published var isVMRunning: Bool = false
    @Published var isUnpacking: Bool = false
    @Published var unpackProgress: Double = 0
    @Published var jitStatusText: String = "Checking JIT..."
    @Published var vmStatusText: String = "Initializing..."
    @Published var fbWidth: UInt32 = 0
    @Published var fbHeight: UInt32 = 0
    @Published var presentedFrames: UInt64 = 0
    @Published var availableMemoryMB: UInt64 = 0

    @Published var usbKeyboardReady: Bool = false
    @Published var usbTabletReady: Bool = false
    @Published var usbEventsDelivered: UInt64 = 0

    // iOS 27.1 UIHinge state (0 = unknown, 1 = closed, 2 = partiallyOpen, 3 = fullyOpen)
    @Published var hingeStatusRaw: Int = 0
    @Published var hingeAngleDegrees: Double? = nil

    @Published var postureMode: PostureMode = .auto
    @Published var deckLayout: DeckLayout = .split
    @Published var controlBarVisible: Bool = true
    @Published var trackpadMode: Bool = false
    @Published var rightClickArmed: Bool = false
    @Published var systemKeyboardVisible: Bool = false
    @Published var activeSafariURL: IdentifiableURL? = nil
    @Published var useSafariForOAuth: Bool = WinIOSBridge.shared.useSafariForGuestLinks
    @Published var hiDPIDisplay: Bool = WinIOSBridge.shared.hiDPIDisplay

    // MARK: Settings shown in the app
    /// false: the screen works like a trackpad. true: taps land where the finger is.
    @Published var directTouch: Bool = UserDefaults.standard.bool(forKey: "winios.directTouch") {
        didSet { UserDefaults.standard.set(directTouch, forKey: "winios.directTouch") }
    }
    @Published var showSettings: Bool = false
    /// Advanced: JIT code cache in MiB (0 = default, the largest) and the most guest RAM in MiB (0 = automatic).
    /// Both are fixed when JIT is acquired, so a change applies after the app is closed and opened again.
    /// Refresh rate of the machine's screen (all machines): any whole number from 30 to 120 (default 60).
    @Published var frameRate: Int = {
        let v = UserDefaults.standard.integer(forKey: "winios.fps")
        return v > 0 ? min(max(v, VMViewModel.frameRateMin), VMViewModel.frameRateMax)
            : min(120, UIScreen.main.maximumFramesPerSecond) /* v23: ProMotion (120 Hz) presenter by default */
    }() {
        didSet {
            UserDefaults.standard.set(frameRate, forKey: "winios.fps")
            WinIOSBridge.shared.setDisplayFrameRate(frameRate)
        }
    }
    static let frameRateMin = 30
    static var frameRateMax: Int { min(120, UIScreen.main.maximumFramesPerSecond) }
    static var frameRateChoices: [Int] { [30, 60, 120].filter { $0 <= UIScreen.main.maximumFramesPerSecond } }

    @Published var jitCacheMB: Int = UserDefaults.standard.integer(forKey: "winios.jitMB") {
        didSet { UserDefaults.standard.set(jitCacheMB, forKey: "winios.jitMB") }
    }
    @Published var ramLimitMB: Int = UserDefaults.standard.integer(forKey: "winios.ramMB") {
        didSet { UserDefaults.standard.set(ramLimitMB, forKey: "winios.ramMB") }
    }
    static let jitCacheChoices = [256, 384, 512, 640, 768]
    static let ramChoices = [2048, 3072, 4096, 6144, 8192, 10240, 12288, 14336, 16384]
    /// Start Windows as soon as JIT is on. Off by default: the app stays on its start page first, so
    /// settings can be changed before Windows boots.
    /// Command line only: Windows closes its desktop shell after logon and shows a console
    /// (needs the WinKit hook inside Windows); the on-screen keyboard opens by itself.
    /// The machine the launch page starts: "Win11" or "Arch" (Arch Linux ARM). Each has its own folder.
    /* ours: only Windows11SG is offered; the Arch Linux entry is gone */
    @Published var machine: String = "Win11" {
        didSet { UserDefaults.standard.set(machine, forKey: "winios.machine") }
    }
    var isLinux: Bool { false }
    var machineTitle: String { "Windows11SG" }

    @Published var autoStart: Bool = UserDefaults.standard.bool(forKey: "winios.autoStart") {
        didSet { UserDefaults.standard.set(autoStart, forKey: "winios.autoStart") }
    }
    /// A hardware keyboard is attached (Magic Keyboard, Bluetooth or USB).
    @Published var hardwareKeyboard: Bool = GCKeyboard.coalesced != nil
    private var keyboardObservers: [NSObjectProtocol] = []

    private func watchHardwareKeyboard() {
        let nc = NotificationCenter.default
        for name in [Notification.Name.GCKeyboardDidConnect, Notification.Name.GCKeyboardDidDisconnect] {
            keyboardObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.hardwareKeyboard = GCKeyboard.coalesced != nil
                    if self.hardwareKeyboard { self.systemKeyboardVisible = false } // typing goes straight through now
                }
            })
        }
    }
    @Published var gpu3DEnabled: Bool = VMViewModel.readGPU3DSwitch()
    @Published var cpuName: String = VMViewModel.readTextFile("cpu_name.txt")

    /// v18: while unsandboxed (container-required=false) FileManager's .documentDirectory is
    /// /var/mobile/Documents.  Resolve the app's real data container (metadata plist
    /// MCMMetadataIdentifier == bundle id) and keep using <container>/Documents so existing
    /// machines, the pairing file, update.ipa and logs stay where the bridge expects them.
    private static let resolvedDocumentsURL: URL = {
        let fm = FileManager.default
        let fallback = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let bid = Bundle.main.bundleIdentifier ?? "me.ammaar.windowsios"
        let base = URL(fileURLWithPath: "/private/var/mobile/Containers/Data/Application", isDirectory: true)
        if let entries = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
            for u in entries {
                let meta = u.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
                guard let d = try? Data(contentsOf: meta),
                      let pl = (try? PropertyListSerialization.propertyList(from: d, options: [], format: nil)) as? [String: Any],
                      let ident = pl["MCMMetadataIdentifier"] as? String, ident == bid else { continue }
                let docs = u.appendingPathComponent("Documents", isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: docs.path, isDirectory: &isDir), isDir.boolValue { return docs }
            }
        }
        return fallback
    }()

    static var documentsURL: URL { resolvedDocumentsURL }

    private static func readTextFile(_ name: String) -> String {
        let t = try? String(contentsOf: documentsURL.appendingPathComponent(name), encoding: .utf8)
        return (t ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Host 3D is on when Documents/gpu3d.on or Documents/Shared/gpu3d.on exists and does not say "off".
    static func readGPU3DSwitch() -> Bool {
        for name in ["gpu3d.on", "Shared/gpu3d.on"] {
            let url = documentsURL.appendingPathComponent(name)
            guard let t = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let v = t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !v.hasPrefix("off") && !v.hasPrefix("0") { return true }
        }
        return false
    }

    /// Takes effect the next time Windows starts.
    func setGPU3D(_ on: Bool) {
        let docs = VMViewModel.documentsURL
        try? FileManager.default.createDirectory(at: docs.appendingPathComponent("Shared"), withIntermediateDirectories: true)
        try? (on ? "on" : "off").write(to: docs.appendingPathComponent("gpu3d.on"), atomically: true, encoding: .utf8)
        // the copy Windows can write: only ever turn it off from here, so "off" really is off
        let shared = docs.appendingPathComponent("Shared/gpu3d.on")
        if !on && FileManager.default.fileExists(atPath: shared.path) {
            try? "off".write(to: shared, atomically: true, encoding: .utf8)
        }
        gpu3DEnabled = on
    }

    func saveCPUName() {
        let name = cpuName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = VMViewModel.documentsURL.appendingPathComponent("cpu_name.txt")
        if name.isEmpty { try? FileManager.default.removeItem(at: url) }
        else { try? name.write(to: url, atomically: true, encoding: .utf8) }
    }

    var hasMachineFiles: Bool { WinIOSBridge.shared.hasProvisionedMachine() }

    // MARK: One-tap Claude Code

    /// Installs Claude Code inside Windows: publishes the installer in the shared folder
    /// (http://10.0.2.4/ai.ps1) and types the one line that runs it — into the Run box on the desktop,
    /// or straight into the console in command-line-only mode. The installer asks in Windows which API
    /// to use (Anthropic, DeepSeek or any Anthropic-compatible address) and for the key; the app never sees it.
    /// True when the toolbar asked for something the in-Windows helper is not there to do.
    @Published var guestHelperMissing: Bool = false

    private static let claudeInstallLine = "powershell -ep bypass -noexit -c \"irm http://10.0.2.4/ai.ps1 | iex; ai\""

    /// The WinKit helper inside Windows (cli_setup.ps1) reports in every few seconds.
    private var guestHelperAlive: Bool {
        let f = VMViewModel.documentsURL.appendingPathComponent("Shared/agent_alive.txt")
        guard let d = (try? FileManager.default.attributesOfItem(atPath: f.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(d) < 40
    }

    private func publishClaudeInstaller() {
        let shared = VMViewModel.documentsURL.appendingPathComponent("Shared", isDirectory: true)
        try? FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try? VMViewModel.claudeInstallerScript.replacingOccurrences(of: "\n", with: "\r\n")
            .write(to: shared.appendingPathComponent("ai.ps1"), atomically: true, encoding: .ascii)
    }

    /// Toolbar > Claude Code: the helper inside Windows opens the installer in its own console window.
    /// Nothing is typed into Windows. Without the helper the user is told how to get it.
    func installClaudeCode() {
        guard isVMRunning else { return }
        guard guestHelperAlive else { guestHelperMissing = true; return }
        publishClaudeInstaller()
        let job = UUID().uuidString + "\r\n" + VMViewModel.claudeInstallLine + "\r\n"
        try? job.write(to: VMViewModel.documentsURL.appendingPathComponent("Shared/agent_job.txt"), atomically: true, encoding: .ascii)
        if !hardwareKeyboard { systemKeyboardVisible = true } // the API key is typed by hand
    }

    /// The fallback the user can choose when the helper is missing: the command typed by simulated keystrokes.
    func installClaudeCodeByTyping() {
        guard isVMRunning else { return }
        publishClaudeInstaller()
        try? ("!" + VMViewModel.claudeInstallLine)
            .write(to: VMViewModel.documentsURL.appendingPathComponent("type.request"), atomically: true, encoding: .utf8)
        if !hardwareKeyboard { systemKeyboardVisible = true }
    }

    static let claudeInstallerScript = #"""
# WindowsiOS: installs Claude Code and sets the API it talks to.  Run:  ai      (again any time to change the API or key)
function ai {
    $ErrorActionPreference = 'Continue'
    function Say($t, $c = 'Cyan') { Write-Host ''; Write-Host $t -ForegroundColor $c }
    function AskKey($what) {
        $s = Read-Host "  Type or paste your $what, then Enter (Enter alone = keep what is saved)" -AsSecureString
        $p = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($p).Trim() } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($p) }
    }
    $exe = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
    Say '=== Claude Code ===' 'Green'

    Say '[1/2] Install'
    if (Test-Path $exe) { Write-Host '  already installed' }
    else {
        Write-Host '  downloading from claude.ai (a few minutes: please wait)...'
        try { Invoke-Expression (Invoke-RestMethod 'https://claude.ai/install.ps1') } catch { Write-Host "  $_" -ForegroundColor Red }
        if (-not (Test-Path $exe)) { Write-Host '  the installer did not finish: check the network and tap the button again.' -ForegroundColor Red; return }
    }
    # "claude" from a folder every console already searches (a PATH change does not survive the app being swiped away)
    $apps = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'
    if (Test-Path $apps) { ('@"%USERPROFILE%\.local\bin\claude.exe" %*') | Out-File -Encoding ascii (Join-Path $apps 'claude.cmd') }

    Say '[2/2] Which API?'
    Write-Host '  1  Anthropic        (key from https://console.anthropic.com)'
    Write-Host '  2  DeepSeek         (key from https://platform.deepseek.com)'
    Write-Host '  3  Another address  (any Anthropic-compatible API: you type the address and the model name)'
    Write-Host '  Enter alone = leave the settings as they are'
    $c = (Read-Host '  Choice').Trim()
    if ($c -in '1', '2', '3') {
        $base = ''; $model = ''
        if ($c -eq '2') {
            $base = 'https://api.deepseek.com/anthropic'
            $model = (Read-Host '  Model name (Enter = deepseek-chat)').Trim(); if (-not $model) { $model = 'deepseek-chat' }
        } elseif ($c -eq '3') {
            $base = (Read-Host '  API address, e.g. https://example.com/anthropic').Trim()
            $model = (Read-Host '  Model name').Trim()
            if (-not $base) { Write-Host '  no address: nothing changed.' -ForegroundColor Yellow; return }
        }
        $key = AskKey 'API key'
        $dir = Join-Path $env:USERPROFILE '.claude'; $file = Join-Path $dir 'settings.json'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $cfg = $null
        if (Test-Path $file) { try { $cfg = Get-Content $file -Raw | ConvertFrom-Json } catch {} }
        if (-not $cfg) { $cfg = New-Object PSObject }
        $old = @{}
        if ($cfg.PSObject.Properties['env']) { $cfg.env.PSObject.Properties | ForEach-Object { $old[$_.Name] = $_.Value } }
        $savedKey = if ($old['ANTHROPIC_AUTH_TOKEN']) { $old['ANTHROPIC_AUTH_TOKEN'] } else { $old['ANTHROPIC_API_KEY'] }
        if (-not $key) { $key = $savedKey }
        foreach ($n in 'ANTHROPIC_BASE_URL', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_API_KEY', 'ANTHROPIC_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL',
                       'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC') { $old.Remove($n) }
        if ($base) {
            $old['ANTHROPIC_BASE_URL'] = $base
            if ($key) { $old['ANTHROPIC_AUTH_TOKEN'] = $key }
            if ($model) { foreach ($n in 'ANTHROPIC_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_OPUS_MODEL') { $old[$n] = $model } }
            $old['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'] = '1'
        } elseif ($key) { $old['ANTHROPIC_API_KEY'] = $key }
        $envObj = New-Object PSObject
        foreach ($n in ($old.Keys | Sort-Object)) { $envObj | Add-Member -NotePropertyName $n -NotePropertyValue $old[$n] }
        if ($cfg.PSObject.Properties['env']) { $cfg.env = $envObj } else { $cfg | Add-Member -NotePropertyName 'env' -NotePropertyValue $envObj }
        [IO.File]::WriteAllText($file, ($cfg | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding($false)))
        $key = $null
        Write-Host "  saved in $file" -ForegroundColor Green
        if (-not $old['ANTHROPIC_AUTH_TOKEN'] -and -not $old['ANTHROPIC_API_KEY']) { Write-Host '  no key saved yet: tap the button again to enter it.' -ForegroundColor Yellow }
    }
    Say '=== Done ===' 'Green'
    Write-Host 'Start it with:  claude        (in a new console window if this one says it cannot find it)'
    Write-Host 'Change the API or the key: tap the button again.'
}
"""#

    // MARK: Image import

    /// Non-nil while files are being copied in (shown on the launch page).
    @Published var importStatus: String? = nil
    @Published var importError: String? = nil

    /// Same folder the bridge boots from: Documents/Machines/Win11, or Documents itself for old layouts.
    private var machineDirectoryURL: URL { machineDirectory(for: machine) }

    func machineDirectory(for machine: String) -> URL {
        let docs = VMViewModel.documentsURL
        if machine == "Arch" {
            let alt = ProcessInfo.processInfo.environment["WINIOS_ARCH_DIR"] ?? ""  // testing: see winios_bridge.m
            let arch = docs.appendingPathComponent(alt.isEmpty ? "Machines/Arch" : alt, isDirectory: true)
            try? FileManager.default.createDirectory(at: arch, withIntermediateDirectories: true)
            return arch
        }
        let win11 = docs.appendingPathComponent("Machines/Win11", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: win11.appendingPathComponent("code.fd").path),
           fm.fileExists(atPath: docs.appendingPathComponent("code.fd").path) {
            return docs
        }
        try? fm.createDirectory(at: win11, withIntermediateDirectories: true)
        return win11
    }

    // MARK: The machine list

    struct MachineInfo: Identifiable {
        let id: String       // "Win11", "Arch"
        let title: String
        let symbol: String
    }
    /* ours: only Windows11SG (Arch Linux removed) */
    static let machines = [MachineInfo(id: "Win11", title: "Windows11SG", symbol: "square.grid.2x2.fill")]

    /// One line under a machine's name in the list: running, being installed, ready, or not set up.
    func machineSubtitle(_ id: String) -> String {
        if id == machine && isVMRunning { return L("运行中", "Running") }
        if id == "Arch" && id == machine, archInstallStatus != nil { return L("正在安装", "Installing") }
        let dir = machineDirectory(for: id)
        let fm = FileManager.default
        let disk = ["windows11.img", "windows11.hvsparse"].first { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
        guard fm.fileExists(atPath: dir.appendingPathComponent("code.fd").path), let disk else {
            return L("未配置", "Not set up")
        }
        if let n = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(disk).path))?[.size] as? NSNumber,
           disk.hasSuffix(".img") {
            return L("已停止", "Stopped") + String(format: " · %.0f GB", n.doubleValue / Double(1 << 30))
        }
        return L("已停止", "Stopped")
    }

    // MARK: Deleting a machine

    static let machineFileNames = ["code.fd", "vars.fd", "windows11.img", "windows11.hvsparse", "drivers.img", "installer.img"]

    /// Bytes the chosen machine's files take on the device (sparse disks count only what is written).
    var machineFilesBytes: UInt64 {
        _ = diskSizeRevision
        let dir = machineDirectoryURL
        return VMViewModel.machineFileNames.reduce(0) { sum, name in
            let url = dir.appendingPathComponent(name)
            let used = (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0
            return sum + UInt64(max(0, used))
        }
    }

    var hasAnyMachineFiles: Bool {
        _ = diskSizeRevision
        let dir = machineDirectoryURL
        return VMViewModel.machineFileNames.contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    /// Deletes the chosen machine: its firmware, settings and disks (only these files, by name: an old
    /// layout keeps Windows directly in Documents). Cannot be undone.
    func deleteMachine() -> String? {
        guard !isVMRunning, !isUnpacking, importStatus == nil else { return L("Windows 正在运行或正在导入。", "Windows is running or importing.") }
        let dir = machineDirectoryURL
        var failed: [String] = []
        for name in VMViewModel.machineFileNames {
            let url = dir.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do { try FileManager.default.removeItem(at: url) } catch { failed.append(name) }
        }
        if isLinux {
            try? FileManager.default.removeItem(at: VMViewModel.documentsURL.appendingPathComponent("Shared/arch_install_status.txt"))
            archInstallStatus = nil
        }
        archInstallError = nil
        importError = nil
        diskSizeRevision += 1
        syncFromBridge()
        return failed.isEmpty ? nil : L("没能删除：", "Could not delete: ") + failed.joined(separator: ", ")
    }

    // MARK: System disk size

    static let diskSizeChoices = [16, 24, 32, 48, 64, 96, 128, 192, 256]
    /// Slider range for the system disk (GB): 100 GB ... 2 TB (ours).
    static let diskSizeMinGB = 100
    static let diskSizeMaxGB = 2048
    /// Bumped after a resize so views showing the size read it again.
    @Published var diskSizeRevision = 0

    /// Size of the machine's disk image (windows11.img), nil while there is none (or only the packed .hvsparse).
    var diskSizeBytes: UInt64? {
        _ = diskSizeRevision
        let url = machineDirectoryURL.appendingPathComponent("windows11.img")
        guard let n = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
        return n.uint64Value
    }

    /// Makes the disk image bigger (never smaller). The new space is a hole in the file: it takes no room
    /// on the device until the guest writes there. The guest still has to grow its partition and file
    /// system (Arch does it by itself at the next boot, winios-growroot; Windows: Disk Management, Extend Volume).
    func growDisk(toGB gb: Int) -> String? {
        guard !isVMRunning else { return L("先关闭 Windows 再扩容。", "Shut Windows down first.") }
        guard let cur = diskSizeBytes else { return L("没有找到系统盘。", "No system disk found.") }
        guard gb >= VMViewModel.diskSizeMinGB && gb <= VMViewModel.diskSizeMaxGB else {
            return L("容量需在 \(VMViewModel.diskSizeMinGB) GB 到 \(VMViewModel.diskSizeMaxGB) GB 之间。",
                     "Pick a size between \(VMViewModel.diskSizeMinGB) GB and \(VMViewModel.diskSizeMaxGB) GB.")
        }
        let target = UInt64(gb) << 30
        guard target > cur else { return L("只能扩大，不能缩小。", "A disk can only grow, not shrink.") }
        let path = machineDirectoryURL.appendingPathComponent("windows11.img").path
        if truncate(path, off_t(target)) != 0 {
            return L("扩容失败：", "Could not resize: ") + String(cString: strerror(errno))
        }
        /* ours: remember the request; at the next Windows start the app has the WinKit helper
           inside Windows extend C: to the end of the grown disk (see serviceGuestJobs). */
        try? "\(gb)\n".write(to: machineDirectoryURL.appendingPathComponent("disk_grow_pending.txt"), atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: machineDirectoryURL.appendingPathComponent("disk_grow_status.txt"))
        diskSizeRevision += 1
        return nil
    }

    /// Target size (GB) of a grow the guest still has to extend C: into; nil when nothing is pending.
    var diskGrowPendingGB: Int? {
        _ = diskSizeRevision
        guard let s = try? String(contentsOf: machineDirectoryURL.appendingPathComponent("disk_grow_pending.txt"), encoding: .utf8) else { return nil }
        return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// What the last Windows-side grow reported (disk_grow_status.txt written by the app from the
    /// WinKit helper's answer); nil when there is none.
    var diskGrowStatus: String? {
        _ = diskSizeRevision
        guard let s = try? String(contentsOf: machineDirectoryURL.appendingPathComponent("disk_grow_status.txt"), encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// The name a picked file is stored under, or nil when it is not a file the VM uses.
    static func importTarget(for url: URL) -> String? {
        let n = url.lastPathComponent.lowercased()
        if n.hasSuffix(".hvsparse") { return "windows11.hvsparse" }
        if n.hasSuffix(".fd") { return n.contains("vars") ? "vars.fd" : n.contains("code") ? "code.fd" : nil }
        if n.hasSuffix(".img") { return n.contains("driver") || n.contains("winkit") ? "drivers.img" : "windows11.img" }
        return nil
    }

    static func isDiskTarget(_ name: String) -> Bool { name == "windows11.hvsparse" || name == "windows11.img" }

    /// True when a Windows disk is already installed (importing another one replaces it).
    var hasWindowsDisk: Bool {
        let dir = machineDirectoryURL
        return ["windows11.img", "windows11.hvsparse"].contains {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
        }
    }

    func importFiles(_ urls: [URL]) {
        guard importStatus == nil, !isVMRunning, !isUnpacking else { return }
        let jobs = urls.compactMap { u in VMViewModel.importTarget(for: u).map { (u, $0) } }
        guard !jobs.isEmpty else {
            importError = L("没有可导入的文件。支持：code.fd、vars.fd、*.hvsparse、*.img（名字含 driver 的作为驱动盘）。",
                            "Nothing to import. Supported: code.fd, vars.fd, *.hvsparse, *.img (names containing \"driver\" become the driver disk).")
            return
        }
        let dir = machineDirectoryURL
        importError = nil
        importStatus = L("正在导入…", "Importing…")
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var failure: String? = nil
            for (i, (src, name)) in jobs.enumerated() {
                DispatchQueue.main.async {
                    self.importStatus = L("正在导入 \(name)（\(i + 1)/\(jobs.count)）…", "Importing \(name) (\(i + 1)/\(jobs.count))…")
                }
                let scoped = src.startAccessingSecurityScopedResource()
                defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                let dst = dir.appendingPathComponent(name)
                let tmp = dir.appendingPathComponent(name + ".importing")
                do {
                    try? fm.removeItem(at: tmp)
                    if src.standardizedFileURL.path != dst.standardizedFileURL.path {
                        try fm.copyItem(at: src, to: tmp)
                        // The new disk replaces the old one in either format.
                        if VMViewModel.isDiskTarget(name) {
                            try? fm.removeItem(at: dir.appendingPathComponent("windows11.img"))
                            try? fm.removeItem(at: dir.appendingPathComponent("windows11.hvsparse"))
                        }
                        try? fm.removeItem(at: dst)
                        try fm.moveItem(at: tmp, to: dst)
                    }
                } catch {
                    try? fm.removeItem(at: tmp)
                    failure = "\(name): \(error.localizedDescription)"
                    break
                }
            }
            DispatchQueue.main.async {
                self.importStatus = nil
                self.importError = failure
                self.objectWillChange.send()
            }
        }
    }

    /// What the running machine reports about the GPU (from the status file the app writes).
    var gpuStatusSummary: String {
        let t = (try? String(contentsOf: VMViewModel.documentsURL.appendingPathComponent("boot_status.txt"), encoding: .utf8)) ?? ""
        guard let line = t.split(separator: "\n").first(where: { $0.hasPrefix("gpu:") }) else { return "-" }
        if line.contains("3d=on") { return line.contains("metal") ? "3D (Metal)" : "3D" }
        if line.contains("driver_ok=1") { return "2D" }
        return "Basic"
    }

    func sendTaskManager() {
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe0), NSNumber(value: 0xe1)], key: 0x29)
    }

    private var didAutoLaunchAttempt = false
    private var oauthPollTimer: Timer? = nil

    init() {
        // before anything can acquire JIT: the sizes it will use
        var jitMb = UInt32(max(0, UserDefaults.standard.integer(forKey: "winios.jitMB")))
        /* v23: WINIOS_JIT_MB (launch env) overrides the stored JIT cache size for A/B tests */
        if let js = ProcessInfo.processInfo.environment["WINIOS_JIT_MB"], let jv = UInt32(js), jv >= 128 { jitMb = jv }
        winios_jit_configure(jitMb, UInt32(max(0, UserDefaults.standard.integer(forKey: "winios.ramMB"))))
        let bridge = WinIOSBridge.shared
        bridge.installTrapGuard()
        bridge.setDisplayFrameRate(frameRate)
        bridge.onStateChanged = { [weak self] in
            Task { @MainActor in
                self?.syncFromBridge()
            }
        }
        syncFromBridge()
        startOAuthPoller()
        watchHardwareKeyboard()
        Task { @MainActor [weak self] in
            self?.onAppBecameActive()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.handleLaunchUpdateRequest()
            self?.startUpdateAutoCheck()
        }
    }

    private func startOAuthPoller() {
        oauthPollTimer?.invalidate()
        oauthPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let b = WinIOSBridge.shared
                if b.takeGuestOAuthDone() {
                    if self.activeSafariURL != nil {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        self.activeSafariURL = nil
                    }
                }
                if let urlStr = b.takeGuestOpenURL(), let u = URL(string: urlStr) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.activeSafariURL = IdentifiableURL(url: u)
                }
            }
        }
    }

    /// Native-pixel Windows resolution (sharp; set Windows scaling to ~200%). Applies at the next Windows boot.
    func toggleHiDPIDisplay() {
        hiDPIDisplay.toggle()
        WinIOSBridge.shared.hiDPIDisplay = hiDPIDisplay
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func toggleOAuthBrowserMode() {
        useSafariForOAuth.toggle()
        WinIOSBridge.shared.useSafariForGuestLinks = useSafariForOAuth
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func isLaptopLayoutActive(for size: CGSize) -> Bool {
        switch postureMode {
        case .laptop:
            return true
        case .fullScreen:
            return false
        case .auto:
            // Hardware hinge folded into laptop posture (partiallyOpen == 2, or live hinge angle 30°..166°)
            if hingeStatusRaw == 2 {
                return true
            }
            if let deg = hingeAngleDegrees {
                return deg >= 30.0 && deg <= 166.0
            }
            // Fallback when UIHinge hasn't reported yet: portrait inner screen defaults to Laptop
            let isUnfoldedInner = max(size.width, size.height) > 780 && min(size.width, size.height) > 580
            if hingeStatusRaw == 0 && isUnfoldedInner && size.height > size.width {
                return true
            }
            return false
        }
    }

    func updateHinge(statusRaw: Int, angleDegrees: Double?, viewportSize: CGSize) {
        let wasPartiallyOpen = (hingeStatusRaw == 2)
        hingeStatusRaw = statusRaw
        hingeAngleDegrees = angleDegrees
        if postureMode == .auto && statusRaw == 2 && !wasPartiallyOpen {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        }
    }

    func cyclePostureMode(viewportSize: CGSize) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch postureMode {
        case .auto:
            postureMode = .laptop
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        case .laptop:
            postureMode = .fullScreen
        case .fullScreen:
            postureMode = .auto
        }
    }

    func launchGuestEdgeBrowser() {
        // Win+R -> "msedge" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            let msedgeHids: [UInt8] = [0x10, 0x16, 0x08, 0x07, 0x0a, 0x08, 0x28] // m s e d g e Enter
            for (idx, code) in msedgeHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.045) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestPaint() {
        // Win+R -> "mspaint" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // m s p a i n t Enter
            let paintHids: [UInt8] = [0x10, 0x16, 0x13, 0x04, 0x0c, 0x11, 0x17, 0x28]
            for (idx, code) in paintHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.042) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    // MARK: Installing Arch Linux (the machine installs itself: winios_bridge.m, scripts/arch/installer)

    /// The running installation's last report ("<percent> <message>" or "error ..."), nil when none is under way.
    @Published var archInstallStatus: String? = nil
    @Published var archInstallError: String? = nil
    static let archInstallSizes = [16, 32, 64, 128]

    var archInstallPercent: Double? {
        guard let s = archInstallStatus, let n = Double(s.split(separator: " ").first ?? "") else { return nil }
        return min(1, max(0, n / 100))
    }
    var archInstallMessage: String {
        guard let s = archInstallStatus else { return "" }
        if s.hasPrefix("error") { return s }
        return s.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init) ?? s
    }

    /// A blank system disk of sizeGB, the firmware and the installer disk, then start: the installer
    /// downloads Arch Linux ARM (about 0.8 GB), the first boot the desktop and GPU drivers (about 1.5 GB).
    func installArch(sizeGB: Int) {
        archInstallError = nil
        if let e = WinIOSBridge.shared.prepareArchInstall(withSizeGB: UInt(sizeGB)) {
            archInstallError = e
            return
        }
        diskSizeRevision += 1
        syncFromBridge()
        startOrRetry()
    }

    func syncFromBridge() {
        let b = WinIOSBridge.shared
        isJITLive = b.isJITLive
        isDebuggerAttached = b.isDebuggerAttached
        let wasRunning = isVMRunning
        isVMRunning = b.isVMRunning
        if isLinux {
            archInstallStatus = b.archInstallPending() ? b.archInstallStatus() : nil
            // The installer powers the machine off once the base system is on the disk: start it again
            // for the first boot, which installs the desktop.
            if wasRunning && !isVMRunning, let p = archInstallPercent, p >= 0.75, p < 1,
               !(archInstallStatus ?? "").hasPrefix("error") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.startOrRetry() }
            }
        }
        if isVMRunning && !wasRunning && isLinux && !hardwareKeyboard { systemKeyboardVisible = true }
        isUnpacking = b.isUnpacking
        unpackProgress = b.unpackProgress
        jitStatusText = b.jitStatusText
        vmStatusText = b.vmStatusText
        fbWidth = b.framebufferWidth
        fbHeight = b.framebufferHeight
        presentedFrames = b.presentedFrames
        availableMemoryMB = b.availableMemoryMB
        usbKeyboardReady = b.usbKeyboardReady
        usbTabletReady = b.usbTabletReady
        usbEventsDelivered = b.usbEventsDelivered
    }

    func onAppBecameActive() {
        refreshPairingFileState()
        let b = WinIOSBridge.shared
        if !b.isJITLive && b.isDebuggerAttached {
            _ = b.tryAcquireJIT(true)
        }
        syncFromBridge()
        /* ours (v14): JIT 未开启时，自动让 TrollStore 的 root helper 给本进程 enable-jit */
        if !b.isJITLive && !b.isDebuggerAttached && !b.isVMRunning {
            autoEnableJITWithHelperIfNeeded()
        }
        let shouldAuto = autoStart || ProcessInfo.processInfo.environment["WINIOS_AUTOSTART"] == "1"
        if shouldAuto && b.isJITLive && !b.isVMRunning && !b.isUnpacking && b.hasProvisionedMachine() && !didAutoLaunchAttempt {
            didAutoLaunchAttempt = true
            b.prepareAndStart(with: nil)
            syncFromBridge()
        }
        autoCheckForUpdateIfDue()
    }

    func startOrRetry() {
        didAutoLaunchAttempt = true
        WinIOSBridge.shared.prepareAndStart(with: nil)
        syncFromBridge()
    }

    // MARK: - 应用内更新（ours, v14）：自己下载新版 IPA，再调 TrollStore 的 root helper 直接安装；
    //         启动 / 回到前台 / 每 5 分钟自动检查；电脑端可用 WINIOS_UPDATE_URL 远程推送

    @Published var updateStatus: String? = nil
    private var updateBgTask: UIBackgroundTaskIdentifier = .invalid
    private var updateTimer: Timer? = nil
    private var autoUpdateInFlight = false
    private var lastAutoUpdateCheck: TimeInterval = 0
    private var installInFlight = false

    /// 版本号（workflow 写入 CFBundleShortVersionString / CFBundleVersion，如 "14"）
    static var appVersionText: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }
    static let updateManifestURL = "https://gh-proxy.com/https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/version.txt"
    static let updateManifestFallbackURL = "https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/version.txt"
    static let updateIPAURL = "https://gh-proxy.com/https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/Windows11GPU.ipa"
    static let updateIPAFallbackURL = "https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/Windows11GPU.ipa"

    nonisolated static func fetchUpdateText(_ urlString: String, completion: @escaping (String?) -> Void) {
        guard let url = URL(string: urlString) else { completion(nil); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            completion(data.flatMap { String(data: $0, encoding: .utf8) })
        }.resume()
    }

    /// "rc=<n>\n<输出>" -> <n>
    nonisolated static func helperReturnCode(_ r: String) -> Int {
        guard r.hasPrefix("rc=") else { return -1 }
        let first = r.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? r
        return Int(first.dropFirst(3)) ?? -1
    }

    /// 启动后调用：马上查一次，之后每 5 分钟查一次（回到前台时也会补查，5 分钟内不重复）。
    func startUpdateAutoCheck() {
        autoCheckForUpdateIfDue()
        updateTimer?.invalidate()
        updateTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.autoCheckForUpdateIfDue() }
        }
    }

    func autoCheckForUpdateIfDue() {
        guard !autoUpdateInFlight, !installInFlight else { return }
        let now = Date().timeIntervalSince1970
        if now - lastAutoUpdateCheck < 300 { return }
        lastAutoUpdateCheck = now
        autoUpdateInFlight = true
        VMViewModel.fetchUpdateText(VMViewModel.updateManifestURL) { [weak self] text in
            if let s = text {
                Task { @MainActor [weak self] in
                    self?.autoUpdateInFlight = false
                    self?.compareUpdate(s, manual: false)
                }
            } else {
                VMViewModel.fetchUpdateText(VMViewModel.updateManifestFallbackURL) { [weak self] text2 in
                    Task { @MainActor [weak self] in
                        self?.autoUpdateInFlight = false
                        if let s2 = text2 { self?.compareUpdate(s2, manual: false) }
                    }
                }
            }
        }
    }

    /// 设置 > 更新 > 检查更新（手动）
    func checkForUpdate() {
        updateStatus = L("正在检查更新…", "Checking for updates…")
        VMViewModel.fetchUpdateText(VMViewModel.updateManifestURL) { [weak self] text in
            if let s = text {
                Task { @MainActor [weak self] in self?.compareUpdate(s, manual: true) }
            } else {
                VMViewModel.fetchUpdateText(VMViewModel.updateManifestFallbackURL) { [weak self] text2 in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let s2 = text2 { self.compareUpdate(s2, manual: true) }
                        else { self.updateStatus = L("检查更新失败（网络不可用）。", "Update check failed (network unavailable).") }
                    }
                }
            }
        }
    }

    private func compareUpdate(_ text: String, manual: Bool) {
        let remote = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let local = Int(VMViewModel.appVersionText.trimmingCharacters(in: .whitespaces)) ?? 0
        if remote > local {
            if WinIOSBridge.shared.isVMRunning {
                updateStatus = L("发现新版本 v\(remote)：Windows 正在运行，关闭后自动更新。", "New version v\(remote) found: Windows is running; it updates after Windows is shut down.")
                return
            }
            updateStatus = L("发现新版本 v\(remote)，正在下载…", "New version v\(remote) found; downloading…")
            installUpdate(from: VMViewModel.updateIPAURL, fallback: VMViewModel.updateIPAFallbackURL, expected: remote)
        } else if remote > 0 {
            if manual { updateStatus = L("已是最新版本（v\(local)）。", "Up to date (v\(local)).") }
        } else if manual {
            updateStatus = L("检查更新失败（返回内容无法识别）。", "Update check failed (bad manifest).")
        }
    }

    /// 下载新版 IPA 到 Documents/update.ipa，再调用 TrollStore 的 root helper 直接安装（不再跳 TrollStore）。
    func installUpdate(from urlString: String, fallback: String? = nil, expected: Int = 0) {
        guard !installInFlight else { return }
        guard let url = URL(string: urlString) else {
            updateStatus = L("更新地址无效。", "Bad update URL.")
            return
        }
        installInFlight = true
        updateStatus = L("正在下载更新…", "Downloading update…")
        updateBgTask = UIApplication.shared.beginBackgroundTask(withName: "winios-update") { }
        let dest = VMViewModel.documentsURL.appendingPathComponent("update.ipa")
        URLSession.shared.downloadTask(with: url) { [weak self] tmp, _, err in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.updateBgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(self.updateBgTask)
                    self.updateBgTask = .invalid
                }
                var ok = false
                if let tmp {
                    do {
                        let fm = FileManager.default
                        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                        try fm.moveItem(at: tmp, to: dest)
                        let size = ((try? fm.attributesOfItem(atPath: dest.path))?[.size] as? NSNumber)?.uint64Value ?? 0
                        var head = Data()
                        if let fh = try? FileHandle(forReadingFrom: dest) {
                            head = fh.readData(ofLength: 2)
                            try? fh.close()
                        }
                        ok = size > 1_000_000 && head == Data([0x50, 0x4b])
                        if !ok { try? fm.removeItem(at: dest) }
                    } catch {
                        ok = false
                    }
                }
                if !ok {
                    self.installInFlight = false
                    if let fb = fallback {
                        self.installUpdate(from: fb, fallback: nil, expected: expected)
                    } else {
                        self.updateStatus = L("下载失败：", "Download failed: ") + (err?.localizedDescription ?? L("文件无效", "invalid file"))
                    }
                    return
                }
                self.installUpdateWithHelper(ipa: dest.path, expected: expected)
            }
        }.resume()
    }

    /// trollstorehelper install force <ipa>：以 root 直接覆盖安装；helper 会结束旧的 App 进程，重开即新版。
    private func installUpdateWithHelper(ipa: String, expected: Int) {
        updateStatus = L("正在安装新版本 v\(expected)…", "Installing v\(expected)…")
        try? "installing v\(expected)\n".write(to: VMViewModel.documentsURL.appendingPathComponent("update_state.txt"), atomically: true, encoding: .utf8)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = WinIOSBridge.shared.runTrollStoreHelper(["install", "force", ipa])
            let rc = VMViewModel.helperReturnCode(r)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.installInFlight = false
                if rc == 0 || rc == 182 {
                    self.updateStatus = L("新版本已安装，正在重新启动 App…", "Update installed; relaunching the app…")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { exit(0) }
                } else {
                    self.updateStatus = L("自动安装失败（helper 返回 \(rc)）：", "Auto install failed (helper returned \(rc)): ") + String(r.suffix(200))
                }
            }
        }
    }

    /// 上次自动更新装的版本提示（update_state.txt: "installing v14" -> "installed v14"）
    private func noteInstalledUpdateIfAny() {
        let url = VMViewModel.documentsURL.appendingPathComponent("update_state.txt")
        guard let st = try? String(contentsOf: url, encoding: .utf8), st.hasPrefix("installing") else { return }
        let v = VMViewModel.appVersionText
        try? "installed v\(v)\n".write(to: url, atomically: true, encoding: .utf8)
        updateStatus = L("已自动更新到 v\(v)。", "Updated to v\(v) automatically.")
    }

    /// 电脑端通过 DVT 注入环境变量 WINIOS_UPDATE_URL=<IPA 地址>（或启动参数 --winios-update=地址）时直接更新。
    func handleLaunchUpdateRequest() {
        noteInstalledUpdateIfAny()
        let env = ProcessInfo.processInfo.environment
        if let u = env["WINIOS_UPDATE_URL"], !u.isEmpty {
            installUpdate(from: u)
            return
        }
        for a in CommandLine.arguments where a.hasPrefix("--winios-update=") {
            installUpdate(from: String(a.dropFirst("--winios-update=".count)))
            return
        }
    }

    // MARK: - JIT 方式（ours, v15）：开屏 JIT 栏的「用 TrollStore 开启 JIT」和「内部 JIT」（配对文件）

    /// "" = 未选；"trollstore" = TrollStore 的 root helper enable-jit；"pairing" = 内部 JIT（配对文件）
    @Published var jitMethod: String = UserDefaults.standard.string(forKey: "winios.jitMethod") ?? "" {
        didSet { UserDefaults.standard.set(jitMethod, forKey: "winios.jitMethod") }
    }
    @Published var jitBusy: Bool = false
    @Published var jitActionStatus: String? = nil
    @Published var pairingFileName: String? = nil

    /// 配对文件位置：Documents/pairing.mobiledevicepairing（「加载配对文件…」写到这里），
    /// 或者电脑端用 AFC 推进 iPad「下载」目录的同名文件。
    static let pairingFilePath: String = documentsURL.appendingPathComponent("pairing.mobiledevicepairing").path
    static var pairingFileSearchPaths: [String] {
        [documentsURL.appendingPathComponent("pairing.mobiledevicepairing").path,
         documentsURL.appendingPathComponent("pairing.plist").path,
         "/var/mobile/Media/Downloads/pairing.mobiledevicepairing",
         "/var/mobile/Media/Downloads/pairing.plist"]
    }

    func refreshPairingFileState() {
        let fm = FileManager.default
        if let p = VMViewModel.pairingFileSearchPaths.first(where: { fm.fileExists(atPath: $0) }) {
            pairingFileName = (p as NSString).lastPathComponent
        } else {
            pairingFileName = nil
        }
    }

    /// 选配对文件（文件选择器）：校验后复制到 Documents/pairing.mobiledevicepairing。返回错误文字，成功返回 nil。
    func importPairingFile(_ url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return L("无法读取所选文件。", "Cannot read the chosen file.")
        }
        guard let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any],
              let hostID = dict["HostID"] as? String, !hostID.isEmpty,
              dict["HostCertificate"] != nil, dict["HostPrivateKey"] != nil else {
            return L("这不是有效的配对文件（需要 .mobiledevicepairing 或 .plist，含 HostID、HostCertificate、HostPrivateKey）。",
                     "Not a valid pairing file (needs a .mobiledevicepairing or .plist with HostID, HostCertificate, HostPrivateKey).")
        }
        do {
            try data.write(to: URL(fileURLWithPath: VMViewModel.pairingFilePath), options: .atomic)
        } catch {
            return L("保存配对文件失败：", "Could not save the pairing file: ") + error.localizedDescription
        }
        refreshPairingFileState()
        jitActionStatus = L("已加载配对文件：", "Pairing file loaded: ") + (pairingFileName ?? "")
        return nil
    }

    /// 开屏 JIT 栏：点「用 TrollStore 开启 JIT」/「内部 JIT」选中它（再点同一个 = 保持选中）。
    func selectJITMethod(_ m: String) {
        if jitMethod != m {
            jitMethod = m
            jitActionStatus = nil
        }
    }

    /// 开屏「启动 Windows11SG」：JIT 已开就直接启动；没开就按选中的 JIT 方式开启 JIT，成功后自动启动。
    func startFlow() {
        let b = WinIOSBridge.shared
        syncFromBridge()
        if b.isJITLive { startOrRetry(); return }
        if jitBusy { return }
        jitActionStatus = nil
        switch jitMethod {
        case "trollstore":
            enableJITViaTrollStoreThenStart()
        case "pairing":
            enableJITViaPairingThenStart()
        default:
            if b.isDebuggerAttached { waitForJITThenStart(attempt: 0) }
            else { startOrRetry() }
        }
    }

    private func enableJITViaTrollStoreThenStart() {
        jitBusy = true
        jitActionStatus = L("正在用 TrollStore 开启 JIT…", "Enabling JIT with TrollStore…")
        let bundleID = Bundle.main.bundleIdentifier ?? "me.ammaar.windowsios"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = WinIOSBridge.shared.runTrollStoreHelper(["enable-jit", bundleID])
            let rc = VMViewModel.helperReturnCode(r)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if rc != 0 {
                    self.jitActionStatus = L("TrollStore 开启 JIT 失败（rc=\(rc)）：", "TrollStore enable-jit failed (rc=\(rc)): ") + String(r.suffix(700))
                }
                self.waitForJITThenStart(attempt: 0)
            }
        }
    }

    private func enableJITViaPairingThenStart() {
        let fm = FileManager.default
        guard let path = VMViewModel.pairingFileSearchPaths.first(where: { fm.fileExists(atPath: $0) }) else {
            jitActionStatus = L("还没有加载配对文件：先点「加载配对文件…」选好文件。", "No pairing file loaded: tap “Load pairing file…” first.")
            return
        }
        jitBusy = true
        jitActionStatus = L("正在用配对文件开启内部 JIT…", "Enabling internal JIT with the pairing file…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = WinIOSBridge.shared.enableJIT(withPairingFile: path)
            let rc = VMViewModel.helperReturnCode(r)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if rc != 0 {
                    self.jitActionStatus = L("内部 JIT 失败：", "Internal JIT failed: ") + String(r.dropFirst(5))
                }
                self.waitForJITThenStart(attempt: 0)
            }
        }
    }

    /// 等调试器（CS_DEBUGGED）就绪 → tryAcquireJIT → JIT 生效后马上启动 Windows11SG。
    private func waitForJITThenStart(attempt: Int) {
        let b = WinIOSBridge.shared
        syncFromBridge()
        if b.isJITLive {
            jitBusy = false
            jitActionStatus = nil
            startOrRetry()
            return
        }
        if b.isDebuggerAttached {
            _ = b.tryAcquireJIT(true)
            syncFromBridge()
            if b.isJITLive {
                jitBusy = false
                jitActionStatus = nil
                startOrRetry()
                return
            }
        }
        if attempt < 24 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForJITThenStart(attempt: attempt + 1) }
        } else {
            jitBusy = false
            let cur = jitActionStatus ?? ""
            jitActionStatus = (cur.isEmpty ? "" : cur + "\n") + L("JIT 还没开启成功：请再点一次启动重试，或换另一种 JIT 方式。", "JIT did not turn on: tap Start again to retry, or use the other JIT method.")
        }
    }

    // MARK: - 自动开启 JIT（ours, v14）：TrollStore 的 root helper 给本进程 enable-jit（ptrace 附加/分离 → CS_DEBUGGED）

    private var helperJITAttempts = 0

    func autoEnableJITWithHelperIfNeeded() {
        let b = WinIOSBridge.shared
        guard !b.isJITLive, !b.isVMRunning, helperJITAttempts < 3 else { return }
        helperJITAttempts += 1
        let bundleID = Bundle.main.bundleIdentifier ?? "me.ammaar.windowsios"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = WinIOSBridge.shared.runTrollStoreHelper(["enable-jit", bundleID])
            let rc = VMViewModel.helperReturnCode(r)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if rc == 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.onAppBecameActive() }
                } else if self.helperJITAttempts < 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.onAppBecameActive() }
                }
            }
        }
    }

    func requestStikDebugJIT() {
        // v15：手动按钮统一走「用 TrollStore 开启 JIT」流程
        helperJITAttempts = 0
        autoEnableJITWithHelperIfNeeded()
    }

}
