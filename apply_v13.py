#!/usr/bin/env python3
"""v13 changes (ours), applied after apply_features.py:

  1) App icon -> SG gold emblem (ICON_URL, verified 1024x1024 RGB PNG).
  2) Windows 11 only: the machine list drops Arch Linux; the saved machine is forced to "Win11";
     isLinux is always false.
  3) Branding: every visible string that said 虚拟机 / virtual machine is rewritten (Windows /
     运行状态 ...), the launcher title "Apple VM" -> "Windows 11 GPU".
  4) One-shot boot fix: once the WinKit helper is alive inside Windows, the app posts bootfix.ps1
     through Shared/agent_job.txt -> `bcdedit /set {default} bootstatuspolicy IgnoreAllFailures`,
     `recoveryenabled No`, `powercfg /h off`, HiberbootEnabled=0: Boot Manager stops showing the blue
     "Recovery - Your PC couldn't turn off properly / 0xc0000001" screen after the app was closed
     without shutting Windows down.  Result -> Documents/Shared/bootfix_result.txt.
  5) In-app update: Settings > 更新 > 检查更新 (reads version.txt of the gpu3d-latest release, compares
     with CFBundleShortVersionString) and a launch hook (env WINIOS_UPDATE_URL or argument
     --winios-update=URL) that hands the IPA URL to TrollStore (apple-magnifier://install?url=...).

Idempotent.  Usage: python3 apply_v13.py <src-root>
"""
import json
import pathlib
import sys
import time
import urllib.request

ICON_URL = "https://aka.doubaocdn.com/s/Zfsy7C2UCc"

# ---------------------------------------------------------------------------------------------
# guest script (pure ASCII; embedded into winios_bridge.m as a C string literal)
# ---------------------------------------------------------------------------------------------
BOOTFIX_PS1 = r'''# WindowsiOS bootfix.ps1: stop the blue "Recovery - Your PC couldn't turn off properly" (0xc0000001)
# screen that Boot Manager shows after the app was closed without shutting Windows down.
$ErrorActionPreference = 'Continue'
$u = 'http://10.0.2.4'
function PutLog($text) {
    try {
        $f = Join-Path $env:TEMP 'winios_bootfix_result.txt'
        [IO.File]::WriteAllText($f, $text)
        Invoke-WebRequest -UseBasicParsing -Method Put -Uri "$u/bootfix_result.txt" -InFile $f -TimeoutSec 15 | Out-Null
    } catch {}
}
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    try {
        Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "irm http://10.0.2.4/bootfix.ps1 | iex"' -ErrorAction Stop
    } catch {
        PutLog ("elevate_failed: " + $_.Exception.Message + "`r`nERROR: could not get administrator rights")
    }
    return
}
$o = New-Object System.Collections.Generic.List[string]
function Say($t) { $script:o.Add([string]$t); PutLog ($script:o -join "`r`n") }
try {
    Say ("admin=1 user=" + $env:USERNAME)
    $b = & bcdedit.exe /enum '{default}' 2>&1 | Out-String
    Say ("before: " + (($b -replace "\s+", " ").Trim()))
    $r1 = & bcdedit.exe /set '{default}' bootstatuspolicy IgnoreAllFailures 2>&1 | Out-String
    Say ("set bootstatuspolicy: " + ($r1 -replace "\s+", " ").Trim())
    $r2 = & bcdedit.exe /set '{default}' recoveryenabled No 2>&1 | Out-String
    Say ("set recoveryenabled: " + ($r2 -replace "\s+", " ").Trim())
    $r3 = & bcdedit.exe /set '{default}' bootmenupolicy Standard 2>&1 | Out-String
    Say ("set bootmenupolicy: " + ($r3 -replace "\s+", " ").Trim())
    $h = & powercfg.exe /h off 2>&1 | Out-String
    Say ("powercfg /h off: " + ($h -replace "\s+", " ").Trim())
    try {
        Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -Name HiberbootEnabled -Value 0 -Type DWord -ErrorAction Stop
        Say "fast startup off"
    } catch { Say ("fast startup: " + $_.Exception.Message) }
    $a = & bcdedit.exe /enum '{default}' 2>&1 | Out-String
    Say ("after: " + (($a -replace "\s+", " ").Trim()))
    Say "done"
} catch {
    Say ("ERROR: " + $_.Exception.Message)
}
'''

# ---------------------------------------------------------------------------------------------
# 1) winios_bridge.m: boot fix job
# ---------------------------------------------------------------------------------------------
BRIDGE_BOOTFIX = '''
/* ---- one-shot boot fix (ours): no more blue "Your PC couldn't turn off properly" screen ----------------
   After this build is installed, once the WinKit helper is alive inside Windows, publish bootfix.ps1 and
   post a job (agent_job.txt): bcdedit bootstatuspolicy ignoreallfailures + recoveryenabled No +
   powercfg /h off (no fast startup / hibernation) -> Boot Manager stops showing the 0xc0000001 recovery
   screen after the app was closed without shutting Windows down.  Result: Shared/bootfix_result.txt. */
static const char *kWiniosBootFixScript = ''' + json.dumps(BOOTFIX_PS1) + ''';
'''

BOOTFIX_METHOD = r'''
/* Guest job 3: one-shot boot fix (see kWiniosBootFixScript).  Called every diag tick while Windows runs. */
- (void)serviceBootFix {
    NSString *docs = [self documentsPath];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *sentPath = [docs stringByAppendingPathComponent:@"bootfix_sent.txt"];
    if ([fm fileExistsAtPath:sentPath]) return;
    NSString *shared = [docs stringByAppendingPathComponent:@"Shared"];
    [fm createDirectoryAtPath:shared withIntermediateDirectories:YES attributes:nil error:nil];
    NSDate *aliveDate = [fm attributesOfItemAtPath:[shared stringByAppendingPathComponent:@"agent_alive.txt"] error:nil][NSFileModificationDate];
    BOOL helperAlive = aliveDate && (CFAbsoluteTimeGetCurrent() - aliveDate.timeIntervalSinceReferenceDate) < 45.0;
    if (!helperAlive) return;
    [[NSString stringWithUTF8String:kWiniosBootFixScript] writeToFile:[shared stringByAppendingPathComponent:@"bootfix.ps1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *job = [NSString stringWithFormat:@"%@\r\npowershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -c \"irm http://10.0.2.4/bootfix.ps1 | iex\"\r\n", [[NSUUID UUID] UUIDString]];
    [job writeToFile:[shared stringByAppendingPathComponent:@"agent_job.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [@"sent\n" writeToFile:sentPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    fprintf(stderr, "winvm: bootfix: asked the WinKit helper to ignore boot failures / disable fast startup\n");
}

'''

BRIDGE_ANCHOR = "\n- (void)onDiagTickBackground {\n"
BRIDGE_CALL_OLD = "    if (_vmRunning && !winios_machine_is_linux()) [self serviceGuestJobs];\n"
BRIDGE_CALL_NEW = "    if (_vmRunning && !winios_machine_is_linux()) { [self serviceGuestJobs]; [self serviceBootFix]; }\n"

# ---------------------------------------------------------------------------------------------
# 2) VMViewModel.swift
# ---------------------------------------------------------------------------------------------
VM_MACHINE_OLD = '''    @Published var machine: String = UserDefaults.standard.string(forKey: "winios.machine") ?? "Win11" {
        didSet { UserDefaults.standard.set(machine, forKey: "winios.machine") }
    }
    var isLinux: Bool { machine == "Arch" }
    var machineTitle: String { isLinux ? "Arch Linux" : "Windows 11" }
'''

VM_MACHINE_NEW = '''    /* ours: only Windows 11 is offered; the Arch Linux entry is gone */
    @Published var machine: String = "Win11" {
        didSet { UserDefaults.standard.set(machine, forKey: "winios.machine") }
    }
    var isLinux: Bool { false }
    var machineTitle: String { "Windows 11" }
'''

VM_LIST_OLD = '''    static let machines = [MachineInfo(id: "Win11", title: "Windows 11", symbol: "square.grid.2x2.fill"),
                           MachineInfo(id: "Arch", title: "Arch Linux", symbol: "terminal.fill")]
'''

VM_LIST_NEW = '''    /* ours: only Windows 11 (Arch Linux removed) */
    static let machines = [MachineInfo(id: "Win11", title: "Windows 11", symbol: "square.grid.2x2.fill")]
'''

VM_INIT_OLD = '''        Task { @MainActor [weak self] in
            self?.onAppBecameActive()
        }
    }
'''

VM_INIT_NEW = '''        Task { @MainActor [weak self] in
            self?.onAppBecameActive()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            self?.handleLaunchUpdateRequest()
        }
    }
'''

VM_UPDATE_ANCHOR = "    func requestStikDebugJIT() {\n"

VM_UPDATE_SWIFT = r'''    // MARK: - 应用内更新（ours）：把新版 IPA 交给 TrollStore 安装

    @Published var updateStatus: String? = nil
    private var updateBgTask: UIBackgroundTaskIdentifier = .invalid

    /// 版本号（workflow 写入 CFBundleShortVersionString / CFBundleVersion，如 "13"）
    static var appVersionText: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "?"
    }
    static let updateManifestURL = "https://gh-proxy.com/https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/version.txt"
    static let updateManifestFallbackURL = "https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/version.txt"
    static let updateIPAURL = "https://gh-proxy.com/https://github.com/sg101101/WindowsiOS/releases/download/gpu3d-latest/Windows11GPU.ipa"

    nonisolated static func fetchUpdateText(_ urlString: String, completion: @escaping (String?) -> Void) {
        guard let url = URL(string: urlString) else { completion(nil); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { data, _, _ in
            completion(data.flatMap { String(data: $0, encoding: .utf8) })
        }.resume()
    }

    /// 设置 > 更新 > 检查更新
    func checkForUpdate() {
        updateStatus = L("正在检查更新…", "Checking for updates…")
        VMViewModel.fetchUpdateText(VMViewModel.updateManifestURL) { [weak self] text in
            if let s = text {
                Task { @MainActor [weak self] in self?.compareUpdate(s) }
            } else {
                VMViewModel.fetchUpdateText(VMViewModel.updateManifestFallbackURL) { [weak self] text2 in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let s2 = text2 { self.compareUpdate(s2) }
                        else { self.updateStatus = L("检查更新失败（网络不可用）。", "Update check failed (network unavailable).") }
                    }
                }
            }
        }
    }

    private func compareUpdate(_ text: String) {
        let remote = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let local = Int(VMViewModel.appVersionText.trimmingCharacters(in: .whitespaces)) ?? 0
        if remote > local {
            updateStatus = L("发现新版本 v\(remote)，正在交给 TrollStore…", "New version v\(remote) found; handing to TrollStore…")
            installUpdate(from: VMViewModel.updateIPAURL)
        } else if remote > 0 {
            updateStatus = L("已是最新版本（v\(local)）。", "Up to date (v\(local)).")
        } else {
            updateStatus = L("检查更新失败（返回内容无法识别）。", "Update check failed (bad manifest).")
        }
    }

    /// https 地址直接交给 TrollStore 下载安装；http 地址先下载到 Documents/update.ipa，
    /// 再由 App 内置的 127.0.0.1:18123 服务转给 TrollStore。
    func installUpdate(from urlString: String) {
        let lower = urlString.lowercased()
        if lower.hasPrefix("https://") {
            openTrollStoreInstall(urlString)
            return
        }
        guard let url = URL(string: urlString) else {
            updateStatus = L("更新地址无效。", "Bad update URL.")
            return
        }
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
                guard let tmp else {
                    self.updateStatus = L("下载失败：", "Download failed: ") + (err?.localizedDescription ?? "?")
                    return
                }
                do {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                    try fm.moveItem(at: tmp, to: dest)
                } catch {
                    self.updateStatus = L("保存失败：", "Save failed: ") + error.localizedDescription
                    return
                }
                self.openTrollStoreInstall("http://127.0.0.1:18123/update.ipa")
            }
        }.resume()
    }

    private func openTrollStoreInstall(_ urlString: String) {
        guard let inner = urlString.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let u = URL(string: "apple-magnifier://install?url=\(inner)") else { return }
        updateStatus = L("正在打开 TrollStore 安装…", "Opening TrollStore to install…")
        UIApplication.shared.open(u, options: [:]) { [weak self] ok in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !ok {
                    self.updateStatus = L("打不开 TrollStore（请确认已安装并开启 URL 方案）。",
                                          "Could not open TrollStore (make sure it is installed with URL scheme enabled).")
                }
            }
        }
    }

    /// 电脑端通过 DVT 注入环境变量 WINIOS_UPDATE_URL=<IPA 地址>（或启动参数 --winios-update=地址）时直接更新。
    func handleLaunchUpdateRequest() {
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

'''

# ---------------------------------------------------------------------------------------------
# 3) SessionView.swift
# ---------------------------------------------------------------------------------------------
# (old, new) plain substring pairs applied to SessionView.swift (and VMViewModel.swift)
TEXT_REPLACEMENTS_SV = [
    ('L("强制关闭虚拟机", "Force stop the VM")', 'L("强制关闭", "Force stop")'),
    ('Section(L("虚拟机", "Virtual machines")) {', 'Section(L("系统", "System")) {'),
    ('.navigationTitle("Apple VM")', '.navigationTitle("Windows 11 GPU")'),
    ('LabeledContent(L("虚拟机", "Machine"), value: vm.vmStatusText)', 'LabeledContent(L("运行状态", "State"), value: vm.vmStatusText)'),
    ('刷新率是全局设置，虚拟机下次启动时生效。', '刷新率是全局设置，Windows 下次启动时生效。'),
    ('期间虚拟机会重启一次。可以随时打开虚拟机画面查看。', '期间会自动重启一次。可以随时打开画面查看。'),
    ('虚拟机运行时不能改。', 'Windows 运行时不能改。'),
    ('Not while the virtual machine runs.', 'Not while Windows is running.'),
    ('给虚拟机的内存上限（Windows 和 Arch Linux 共用）。', '给 Windows 的内存上限。'),
    ('"The most memory the virtual machine gets (shared by Windows and Arch Linux). Automatic uses as much as the device allows',
     '"The most memory Windows gets. Automatic uses as much as the device allows'),
]

TEXT_REPLACEMENTS_VM = [
    ('L("虚拟机正在运行或正在导入。", "The machine is running or importing.")',
     'L("Windows 正在运行或正在导入。", "Windows is running or importing.")'),
    ('L("先关闭虚拟机再扩容。", "Shut the virtual machine down first.")',
     'L("先关闭 Windows 再扩容。", "Shut Windows down first.")'),
]

SV_UPDATE_SECTION_ANCHOR = '                Section(L("状态", "Status")) {\n'

SV_UPDATE_SECTION = '''                Section {
                    Button(L("检查更新", "Check for updates")) { vm.checkForUpdate() }
                    if let s = vm.updateStatus {
                        Text(s).font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text(L("更新", "Update"))
                } footer: {
                    Text(L("当前版本 v", "Version v") + VMViewModel.appVersionText
                         + L("。检查到新版本后会自动交给 TrollStore 安装。", ". A new version is handed to TrollStore to install."))
                }

'''


def fetch(url: str, tries: int = 3) -> bytes:
    last = None
    for i in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "curl/8.0"})
            with urllib.request.urlopen(req, timeout=60) as r:
                return r.read()
        except Exception as e:  # noqa: BLE001
            last = e
            time.sleep(1 + i)
    # fallback: curl (same CDN as ADAPT_URL / FEATURES_URL, which the workflow already pulls with curl)
    try:
        import subprocess
        import tempfile
        out = pathlib.Path(tempfile.gettempdir()) / "apply_v13_icon.png"
        r = subprocess.run(["curl", "-L", "--retry", "4", "-fsS", "-o", str(out), url],
                           capture_output=True, text=True)
        if r.returncode == 0 and out.is_file():
            return out.read_bytes()
        last = r.stderr
    except Exception as e:  # noqa: BLE001
        last = e
    raise SystemExit("download failed: %s: %s" % (url, last))


def patch_icon(root: pathlib.Path) -> None:
    dst = root / "ios/Sources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
    assert dst.parent.is_dir(), "AppIcon.appiconset not found"
    data = fetch(ICON_URL)
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "icon is not a PNG"
    w = int.from_bytes(data[16:20], "big")
    h = int.from_bytes(data[20:24], "big")
    depth, ctype = data[24], data[25]
    assert (w, h) == (1024, 1024), "icon is not 1024x1024: %dx%d" % (w, h)
    assert depth == 8 and ctype == 2, "icon must be 8-bit RGB without alpha (got depth %d type %d)" % (depth, ctype)
    dst.write_bytes(data)
    print("patched: AppIcon-1024.png <- SG emblem (%d bytes, %dx%d RGB)" % (len(data), w, h))


def patch_bridge(root: pathlib.Path) -> None:
    bridge = root / "ios/Sources/Native/winios_bridge.m"
    s = bridge.read_text(encoding="utf-8")
    if "kWiniosBootFixScript" not in s:
        assert s.count(BRIDGE_ANCHOR) == 1, "onDiagTickBackground anchor not unique"
        s = s.replace(BRIDGE_ANCHOR, BRIDGE_BOOTFIX + BOOTFIX_METHOD + BRIDGE_ANCHOR, 1)
        print("patched: bridge bootfix static + -serviceBootFix")
    else:
        print("already patched: bridge bootfix")
    if "[self serviceBootFix];" not in s:
        assert s.count(BRIDGE_CALL_OLD) == 1, "serviceGuestJobs call anchor not found"
        s = s.replace(BRIDGE_CALL_OLD, BRIDGE_CALL_NEW, 1)
        print("patched: onDiagTickBackground also calls serviceBootFix")
    else:
        print("already patched: serviceBootFix call")
    bridge.write_text(s, encoding="utf-8")


def patch_vm(root: pathlib.Path) -> None:
    vm = root / "ios/Sources/VMViewModel.swift"
    s = vm.read_text(encoding="utf-8")
    if "only Windows 11 is offered" not in s:
        assert s.count(VM_MACHINE_OLD) == 1, "VMViewModel machine block anchor not found"
        s = s.replace(VM_MACHINE_OLD, VM_MACHINE_NEW, 1)
        print("patched: VMViewModel machine forced to Win11, isLinux false")
    else:
        print("already patched: VMViewModel machine block")
    if "only Windows 11 (Arch Linux removed)" not in s:
        assert s.count(VM_LIST_OLD) == 1, "VMViewModel machines list anchor not found"
        s = s.replace(VM_LIST_OLD, VM_LIST_NEW, 1)
        print("patched: VMViewModel.machines -> Win11 only")
    else:
        print("already patched: VMViewModel machines list")
    for old, new in TEXT_REPLACEMENTS_VM:
        if old in s:
            s = s.replace(old, new)
            print("patched VMViewModel text: %s" % new[:40])
    if "handleLaunchUpdateRequest" not in s:
        assert s.count(VM_UPDATE_ANCHOR) == 1, "requestStikDebugJIT anchor not found"
        s = s.replace(VM_UPDATE_ANCHOR, VM_UPDATE_SWIFT + VM_UPDATE_ANCHOR, 1)
        assert s.count(VM_INIT_OLD) == 1, "VMViewModel init anchor not found"
        s = s.replace(VM_INIT_OLD, VM_INIT_NEW, 1)
        print("patched: VMViewModel in-app update (checkForUpdate / installUpdate / launch hook)")
    else:
        print("already patched: VMViewModel in-app update")
    vm.write_text(s, encoding="utf-8")


def patch_session(root: pathlib.Path) -> None:
    sv = root / "ios/Sources/SessionView.swift"
    s = sv.read_text(encoding="utf-8")
    for old, new in TEXT_REPLACEMENTS_SV:
        if old in s:
            s = s.replace(old, new)
            print("patched SessionView text: %s" % new[:44])
    if "checkForUpdate" not in s:
        assert s.count(SV_UPDATE_SECTION_ANCHOR) == 1, "Settings status section anchor not found"
        s = s.replace(SV_UPDATE_SECTION_ANCHOR, SV_UPDATE_SECTION + SV_UPDATE_SECTION_ANCHOR, 1)
        print("patched: SessionView Settings -> 更新 section")
    else:
        print("already patched: SessionView 更新 section")
    sv.write_text(s, encoding="utf-8")


def patch(root: str) -> int:
    root = pathlib.Path(root)
    patch_icon(root)
    patch_bridge(root)
    patch_vm(root)
    patch_session(root)
    # final check: no Chinese "虚拟机" left in the Swift UI sources
    left = 0
    for name in ("SessionView.swift", "VMViewModel.swift"):
        t = (root / "ios/Sources" / name).read_text(encoding="utf-8")
        left += t.count("虚拟机")
    assert left == 0, "still %d occurrences of 虚拟机 in Swift sources" % left
    print("check: 0 occurrences of 虚拟机 left in Swift UI sources")
    return 0


if __name__ == "__main__":
    sys.exit(patch(sys.argv[1] if len(sys.argv) > 1 else "."))
