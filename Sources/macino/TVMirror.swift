import SwiftUI
import AppKit
import CoreGraphics
import ScreenCaptureKit

enum TVSoundRoute: String, CaseIterable {
    case tvOnly = "TV only"
    case both = "Mac and TV"
}

/// The system picker grants access to the display the user explicitly selects.
private final class TVDisplayPicker: NSObject, SCContentSharingPickerObserver {
    var selected: ((SCContentFilter?, String?) -> Void)?
    func present() {
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = .singleDisplay
        picker.configuration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present(using: .display)
    }
    private func finish(_ filter: SCContentFilter?, error: String? = nil) {
        DispatchQueue.main.async { [self] in
            let picker = SCContentSharingPicker.shared
            picker.remove(self)
            picker.isActive = false
            let callback = selected; selected = nil
            callback?(filter, error)
        }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) { finish(filter) }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) { finish(nil) }
    func contentSharingPickerStartDidFailWithError(_ error: Error) { finish(nil, error: error.localizedDescription) }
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
    @Published var soundRoute: TVSoundRoute = TVSoundRoute(rawValue: UserDefaults.standard.string(forKey: "tvSoundRoute") ?? "") ?? .tvOnly {
        didSet { UserDefaults.standard.set(soundRoute.rawValue, forKey: "tvSoundRoute") }
    }
    @Published var audioNotice: String?
    private var playing = false
    @Published var profileID = "m2ts-h264" {
        didSet {
            if !availableFrameRates.contains(frameRate) { frameRate = .fps25 }
        }
    }
    @Published var frameRate = MirrorFrameRate(rawValue: UserDefaults.standard.integer(forKey: "tvFrameRate")) ?? .fps25 {
        didSet { UserDefaults.standard.set(frameRate.rawValue, forKey: "tvFrameRate") }
    }
    var availableFrameRates: [MirrorFrameRate] { MirrorProfile.by(id: profileID).frameRates }
    @Published var picking = false
    @Published var displayChosen = false
    private let picker = TVDisplayPicker()
    private var displayFilter: SCContentFilter?
    private var fallback: (device: DLNADevice, filter: SCContentFilter)?
    private let engine = MirrorEngine()

    private init() {
        engine.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle:
                self.releaseLocalAudio()
                self.fallback = nil; self.sharing = false; self.status = "Sharing stopped."
            case .preparing(let message): self.sharing = true; self.status = message
            case .mirroring(let name):
                self.playing = true
                self.fallback = nil
                self.sharing = true; self.status = "Sharing to \(name)."
                self.applySoundRoute()
            case .failed(let message):
                self.releaseLocalAudio()
                if message.contains("received data but didn't confirm playback"), let fallback = self.fallback {
                    self.fallback = nil
                    self.profileID = "m2ts-h264"
                    self.sharing = true
                    self.status = "The TV rejected that format. Trying H.264 / MPEG-TS…"
                    self.engine.start(device: fallback.device, profile: .by(id: "m2ts-h264"),
                                      captureAudio: self.audio, filter: fallback.filter, frameRate: self.frameRate)
                } else {
                    self.fallback = nil
                    self.sharing = false; self.status = message
                }
            }
        }
    }

    private func releaseLocalAudio() {
        playing = false
        TVLocalAudio.shared.restore()
        audioNotice = nil
    }

    func applySoundRoute() {
        guard playing, audio, soundRoute == .tvOnly else {
            TVLocalAudio.shared.restore()
            audioNotice = nil
            return
        }
        audioNotice = TVLocalAudio.shared.silence() ? nil :
            "This output device can't be muted by macino. Sound may still play on the Mac."
    }

    var selected: DLNADevice? { devices.first { $0.uuid == selectedID } }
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

    func chooseDisplay() {
        guard !picking, !sharing else { return }
        picking = true
        status = "Choose the display to share in the macOS picker."
        picker.selected = { [weak self] filter, error in
            Task { @MainActor in
                guard let self else { return }
                self.picking = false
                if let filter {
                    self.displayFilter = filter
                    self.displayChosen = true
                    self.status = "Display selected. Choose a TV and start sharing."
                } else if let error {
                    self.status = "macOS couldn't open the display picker: \(error)"
                } else {
                    self.status = "Display selection canceled."
                }
            }
        }
        picker.present()
    }
    func start() {
        guard !picking, let selected else { status = "Choose a TV before you start."; return }
        guard MirrorEngine.findFFmpeg() != nil else {
            status = "TV sharing needs FFmpeg. Install it with Homebrew, then reopen macino."
            return
        }
        guard let displayFilter else { chooseDisplay(); return }
        // Some Samsung renderers advertise MPEG-2 profiles they cannot play
        // from a live source. Retry once with the widely supported TS profile.
        if selected.name.localizedCaseInsensitiveContains("Samsung") && profileID != "m2ts-h264" {
            fallback = (selected, displayFilter)
        } else { fallback = nil }
        engine.start(device: selected, profile: MirrorProfile.by(id: profileID), captureAudio: audio, filter: displayFilter, frameRate: frameRate)
        self.displayFilter = nil
        displayChosen = false
    }
    func stop() {
        releaseLocalAudio()
        fallback = nil; engine.stop(); sharing = false; status = "Sharing stopped."
    }
}

struct TVMirrorView: View {
    @StateObject private var model = TVMirrorModel.shared
    var body: some View {
        VStack(spacing: 14) {
            Card(title: "TV screen sharing", info: "Share your screen and optional system audio with a compatible DLNA TV on the same Wi-Fi. You'll need FFmpeg and Screen Recording access. Choose where sound plays during sharing. macino restores the Mac's output when sharing stops. Protected content may appear black, and playback may have a short delay.") {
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
                Picker("Video format", selection: $model.profileID) {
                    ForEach(MirrorProfile.all, id: \.id) { Text($0.title).tag($0.id) }
                }.disabled(model.sharing)
                Picker("Frame rate", selection: $model.frameRate) {
                    ForEach(model.availableFrameRates, id: \.self) { rate in Text(rate.title).tag(rate) }
                }
                .disabled(model.sharing)
                .help("Higher frame rates need more encoding power and Wi-Fi bandwidth. Start with 25 fps for older TVs.")
                Toggle("Send system audio to TV", isOn: $model.audio).disabled(model.sharing)
                if model.audio {
                    Picker("Sound output", selection: $model.soundRoute) {
                        ForEach(TVSoundRoute.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .onChange(of: model.soundRoute) { _, _ in model.applySoundRoute() }
                }
                if let notice = model.audioNotice {
                    Text(notice).font(.caption).foregroundStyle(.orange)
                }
                if !model.sharing {
                    Button(model.displayChosen ? "Change display" : "Choose display") { model.chooseDisplay() }
                        .disabled(model.picking)
                }
                Text("Choose a display in the macOS picker. Play content on your Mac as usual.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(model.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    if model.sharing { Button("Stop sharing", role: .destructive) { model.stop() } }
                    else { Button { model.start() } label: { Label("Start sharing", systemImage: "play.rectangle") }.buttonStyle(.borderedProminent).tint(.teal).disabled(model.selected == nil || model.busy || model.picking) }
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                }
            }
        }.onAppear { if model.devices.isEmpty { model.refresh() } }
    }
}
