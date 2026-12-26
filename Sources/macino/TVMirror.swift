import SwiftUI
import AppKit
import CoreGraphics
import ScreenCaptureKit

struct SharedDisplay: Identifiable {
    let id: CGDirectDisplayID
    let name: String
}

@MainActor
final class TVMirrorModel: ObservableObject {
    static let shared = TVMirrorModel()
    @Published var devices: [DLNADevice] = []
    @Published var selectedID = ""
    @Published var status = "Choose a TV to start sharing."
    @Published var busy = false
    @Published var sharing = false
    @Published var audio = true
    @Published var profileID = "m2ts-h264"
    @Published var displays: [SharedDisplay] = []
    @Published var displayID = CGMainDisplayID()
    @Published var screenAccess = CGPreflightScreenCaptureAccess()
    @Published var requestedAccess = false
    private let engine = MirrorEngine()

    private init() {
        engine.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle: self.sharing = false; self.status = "Sharing stopped."
            case .preparing(let message): self.sharing = true; self.status = message
            case .mirroring(let name): self.sharing = true; self.status = "Sharing to \(name)."
            case .failed(let message): self.sharing = false; self.status = message
            }
        }
    }

    var selected: DLNADevice? { devices.first { $0.uuid == selectedID } }
    func checkAccess() {
        let granted = CGPreflightScreenCaptureAccess()
        if granted != screenAccess { screenAccess = granted }
        if granted && displays.isEmpty { loadDisplays() }
    }
    func requestAccess() {
        requestedAccess = true
        screenAccess = CGRequestScreenCaptureAccess()
        if screenAccess { loadDisplays() }
        else { status = "Enable macino in Privacy & Security → Screen Recording. You may need to quit and reopen macino." }
    }
    func openScreenSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    func loadDisplays() {
        guard CGPreflightScreenCaptureAccess() else { return }
        Task {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return }
            displays = content.displays.enumerated().map { index, display in
                SharedDisplay(id: display.displayID, name: display.displayID == CGMainDisplayID() ? "Main display" : "Display \(index + 1)")
            }
            if !displays.contains(where: { $0.id == displayID }) { displayID = CGMainDisplayID() }
        }
    }
    func refresh() {
        guard !busy else { return }
        busy = true; status = "Searching for TVs…"
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                let devices = SSDP.discover(timeout: 3)
                return await withTaskGroup(of: DLNADevice.self, returning: [DLNADevice].self) { group in
                    for device in devices { group.addTask { SSDP.describe(device) } }
                    var described: [DLNADevice] = []
                    for await device in group { described.append(device) }
                    return described
                }
            }.value
            devices = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            if !devices.contains(where: { $0.uuid == selectedID }) { selectedID = devices.first?.uuid ?? "" }
            if found.isEmpty {
                status = "No compatible TV found. Check that your TV supports DLNA and both devices are on the same Wi-Fi, then search again."
            } else {
                let tvLabel = found.count == 1 ? "TV" : "TVs"
                let prompt = found.count == 1 ? "Choose it to start sharing." : "Choose one to start sharing."
                status = "Found \(found.count) compatible \(tvLabel). \(prompt)"
            }
            busy = false
        }
    }

    func start() {
        guard let selected else { status = "Choose a TV before you start."; return }
        guard MirrorEngine.findFFmpeg() != nil else {
            status = "TV sharing needs FFmpeg. Install it with Homebrew, then reopen macino."
            return
        }
        checkAccess()
        guard screenAccess else {
            status = "Allow macino in System Settings → Privacy & Security → Screen Recording, then reopen macino."
            return
        }
        let profile = MirrorProfile.by(id: profileID)
        guard displays.contains(where: { $0.id == displayID }) else {
            loadDisplays()
            status = "Choose a display after macino loads the available screens."
            return
        }
        engine.start(device: selected, profile: profile, captureAudio: audio, displayID: displayID)
    }
    func stop() { engine.stop(); sharing = false; status = "Sharing stopped." }
}

struct TVMirrorView: View {
    @StateObject private var model = TVMirrorModel.shared
    var body: some View {
        VStack(spacing: 14) {
            Card(title: "TV screen sharing", info: "Share your screen and optional system audio with a compatible DLNA TV on the same Wi-Fi. You'll need FFmpeg and Screen Recording access. macino captures system audio without an extra driver or changing your Mac's sound output. Protected content may appear black, and playback may have a short delay.") {
                HStack(spacing: 10) {
                    Image(systemName: "tv.and.mediabox.fill").font(.title2).foregroundStyle(.teal)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Mirror your Mac to a TV").font(.headline)
                        Text("Works with DLNA TVs over Wi-Fi—no Android TV required").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("Search for TVs again").disabled(model.busy || model.sharing)
                }
                if !model.devices.isEmpty {
                    Picker("TV", selection: $model.selectedID) {
                        ForEach(model.devices, id: \.uuid) { Text("\($0.name) • \($0.ip)").tag($0.uuid) }
                    }.disabled(model.sharing)
                }
                if !model.displays.isEmpty {
                    Picker("Share display", selection: $model.displayID) {
                        ForEach(model.displays) { Text($0.name).tag($0.id) }
                    }.disabled(model.sharing)
                }
                if !model.screenAccess {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Screen Recording access is needed for the picture and system sound.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Enable Screen Recording") { model.requestAccess() }
                            Button("Open Settings") { model.openScreenSettings() }
                        }
                        if model.requestedAccess {
                            Text("After granting access, quit and reopen macino if it still appears disabled.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Picker("Video format", selection: $model.profileID) {
                    ForEach(MirrorProfile.all, id: \.id) { Text($0.title).tag($0.id) }
                }.disabled(model.sharing)
                Toggle("Send system audio to TV", isOn: $model.audio).disabled(model.sharing)
                Text("The selected display and the Mac’s system sound are sent together. Play content on your Mac as usual.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(model.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    if model.sharing { Button("Stop sharing", role: .destructive) { model.stop() } }
                    else { Button { model.start() } label: { Label("Start sharing", systemImage: "play.rectangle") }.buttonStyle(.borderedProminent).tint(.teal).disabled(model.selected == nil || model.busy || !model.screenAccess) }
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                }
            }
        }.onAppear { if model.devices.isEmpty { model.refresh() }; model.checkAccess() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.checkAccess() }
    }
}
