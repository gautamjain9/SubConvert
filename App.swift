import Speech
import SwiftUI

struct Job: Identifiable {
    enum State { case waiting, running(String, Double?), done(Outcome), failed(String) }
    let id = UUID()
    let url: URL
    var media: Media?
    var state = State.waiting
}

@MainActor final class Model: ObservableObject {
    static let shared = Model()
    @Published var jobs: [Job] = []
    @Published var format = Format.srt { didSet { reset() } }
    @Published var options = Options() {
        // Choosing a new folder shouldn't redo finished files.
        didSet {
            var old = oldValue
            old.folder = options.folder
            if options != old { reset() }
            UserDefaults.standard.set(options.audio, forKey: "audio")
            UserDefaults.standard.set(options.subs, forKey: "subs")
        }
    }
    @Published var locales: [Locale] = []
    // Window state lives here because @State needs full Xcode to compile.
    @Published var picking = false
    @Published var pickingFolder = false
    @Published var targeted = false
    @Published var task: Task<Void, Never>?
    private var reading: Task<Void, Never>?

    init() {
        options.audio = UserDefaults.standard.string(forKey: "audio")
        options.subs = UserDefaults.standard.string(forKey: "subs")
    }

    /// Languages to choose from. Empty when there is no choice to make.
    func languages(_ tracks: (Media) -> [Media.Stream]) -> [String] {
        let found = Set(jobs.compactMap(\.media).flatMap(tracks).map(\.language))
        return found.count > 1 ? found.sorted() : []
    }

    func loadLocales() async {
        // Runs again if the window is reopened; keep the chosen language.
        guard locales.isEmpty else { return }
        let all = await SpeechTranscriber.supportedLocales
        locales = all.sorted { name($0) < name($1) }
        if let mine = await SpeechTranscriber.supportedLocale(equivalentTo: .current) { options.locale = mine }
    }
    func name(_ l: Locale) -> String { Locale.current.localizedString(forIdentifier: l.identifier) ?? l.identifier }

    func add(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                // From a folder, take only videos, including those in folders inside it.
                let inside = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
                let videos = (inside?.allObjects as? [URL] ?? []).filter { Self.videoTypes.contains($0.pathExtension.lowercased()) }
                videos.sorted { $0.path < $1.path }.forEach(append)
            } else {
                append(url)
            }
        }
    }
    static let videoTypes: Set = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "ts", "mts", "m2ts", "3gp", "ogv", "vob", "mxf"]
    private func append(_ url: URL) {
        guard !jobs.contains(where: { $0.url == url }) else { return }
        jobs.append(Job(url: url))
        // One file at a time, so adding a big folder doesn't start hundreds of readers.
        reading = Task { [last = reading] in
            await last?.value
            let media = try? await Engine.probe(url)
            if let i = jobs.firstIndex(where: { $0.url == url }) { jobs[i].media = media }
        }
    }
    /// A new setting means every file can be converted again.
    func reset() { if task == nil { for i in jobs.indices { jobs[i].state = .waiting } } }
    func set(_ id: UUID, _ state: Job.State) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { jobs[i].state = state }
    }
    var pending: Bool { jobs.contains { switch $0.state { case .waiting, .failed: true; default: false } } }

    func start() {
        for job in jobs { if case .failed = job.state { set(job.id, .waiting) } }
        task = Task {
            // Keeps the Mac awake during long jobs.
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting")
            defer { ProcessInfo.processInfo.endActivity(awake); task = nil }
            while !Task.isCancelled, let job = jobs.first(where: { if case .waiting = $0.state { true } else { false } }) {
                set(job.id, .running("Starting", nil))
                do {
                    let result = try await Engine.convert(job.url, to: format, options) { status, progress in
                        Task { @MainActor in
                            if let now = self.jobs.first(where: { $0.id == job.id }), case .running = now.state { self.set(job.id, .running(status, progress)) }
                        }
                    }
                    set(job.id, .done(result))
                } catch {
                    set(job.id, Task.isCancelled ? .waiting : .failed(error.localizedDescription))
                }
            }
        }
    }
}

@MainActor func openSite() {
    let site = URL(string: "https://gautamjaincoder.github.io/Privateparty/")!
    // Safari can't stream a film to the other person, so prefer Chrome.
    if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
        NSWorkspace.shared.open([site], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    } else { NSWorkspace.shared.open(site) }
}

struct ContentView: View {
    @ObservedObject var model = Model.shared
    var running: Bool { model.task != nil }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("Convert to", selection: $model.format) {
                    ForEach(Format.allCases) { Text($0.label).tag($0) }
                }
                Text(model.format.hint).font(.callout).foregroundStyle(.secondary)
                let sounds = model.format.isSubtitle ? [] : model.languages(\.audio), subs = model.format.isAudio ? [] : model.languages(\.textSubs)
                if !sounds.isEmpty { languagePicker("Audio language", sounds, $model.options.audio, all: model.format.isAudio ? "Main one" : "All") }
                if !subs.isEmpty { languagePicker("Subtitle language", subs, $model.options.subs, all: model.format == .burned ? "Automatic" : "All") }
                if model.format.isSubtitle || model.format == .captioned || model.format == .burned {
                    Toggle("Always write from speech", isOn: $model.options.speechOnly)
                    Picker("Spoken language", selection: $model.options.locale) {
                        ForEach(model.locales, id: \.self) { Text(model.name($0)).tag($0) }
                    }
                }
                LabeledContent("Save to") {
                    Text(model.options.folder?.lastPathComponent ?? "Same folder as each file")
                    if model.options.folder != nil { Button("Reset") { model.options.folder = nil } }
                    Button("Choose…") { model.pickingFolder = true }
                        .fileImporter(isPresented: $model.pickingFolder, allowedContentTypes: [.folder]) { if let url = try? $0.get() { model.options.folder = url } }
                }
            }
            .formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
            .disabled(running)

            Group {
                if model.jobs.isEmpty {
                    ContentUnavailableView {
                        Label("Drop videos or folders here", systemImage: "film.stack")
                    } description: {
                        Text("MP4, MOV, MKV, AVI, WebM and most others, any size")
                    } actions: {
                        Button("Add Files…") { model.picking = true }
                    }
                } else {
                    List(model.jobs) { row($0) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { if model.targeted { RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3).padding(4) } }

            HStack {
                Button("Add Files…") { model.picking = true }
                Button("Clear") { model.jobs = [] }.disabled(running || model.jobs.isEmpty)
                Spacer()
                Button("Private Party", systemImage: "arrow.up.right.square") { openSite() }
                    .buttonStyle(.link)
                    .help("Opens the Private Party website, for watching films together")
                Spacer()
                if running {
                    Button("Stop", role: .cancel) { model.task?.cancel() }
                } else {
                    Button("Convert") { model.start() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!model.pending)
                }
            }
            .padding()
        }
        .frame(minWidth: 520, minHeight: 480)
        .dropDestination(for: URL.self) { urls, _ in model.add(urls); return true } isTargeted: { model.targeted = $0 }
        .fileImporter(isPresented: $model.picking, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true) { if let urls = try? $0.get() { model.add(urls) } }
        .task { await model.loadLocales() }
    }

    func languagePicker(_ title: String, _ names: [String], _ choice: Binding<String?>, all: String) -> some View {
        // A language remembered from other files shows as "All", which is how it is treated.
        Picker(title, selection: Binding { names.contains(choice.wrappedValue ?? "") ? choice.wrappedValue : nil } set: { choice.wrappedValue = $0 }) {
            Text(all).tag(String?.none)
            ForEach(names, id: \.self) { Text($0).tag(String?.some($0)) }
        }
    }

    @ViewBuilder func row(_ job: Job) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                switch job.state {
                case .waiting: Text("Ready").foregroundStyle(.secondary)
                case .running(let status, let progress):
                    ProgressView(value: progress) { Text(status + (progress.map { " \(Int($0 * 100))%" } ?? "")).foregroundStyle(.secondary) }
                        .progressViewStyle(.linear)
                case .done(let result): Label(result.note.ifEmpty("Done"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed(let why): Label(why, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).textSelection(.enabled)
                }
            }
            .font(.callout)
            Spacer()
            if case .done(let result) = job.state {
                if let film = result.files.first(where: { $0.pathExtension.lowercased() == "mp4" }) {
                    // A website can't be handed a file, so show it in Finder ready to drag in.
                    Button("Watch Together") {
                        NSWorkspace.shared.activateFileViewerSelecting([film])
                        openSite()
                    }
                    .help("Opens Private Party in your browser and shows this file in Finder, ready to drag in")
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(result.files) }
            }
        }
        .padding(.vertical, 4)
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    // Closing the window mid-job keeps converting; the Dock icon brings it back.
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { Model.shared.task == nil }
    // Files from Finder's Open With, or dropped on the app icon.
    func application(_ app: NSApplication, open urls: [URL]) { Model.shared.add(urls) }
    // Quitting mid-job stops ffmpeg and removes the half-written file first.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let task = Model.shared.task else { return .terminateNow }
        task.cancel()
        Task { await task.value; app.reply(toApplicationShouldTerminate: true) }
        // Don't let a stuck drive or download block quitting.
        Task { try? await Task.sleep(for: .seconds(10)); app.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct SubConvertApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene { Window("SubConvert", id: "main") { ContentView() }.defaultSize(width: 620, height: 620) }
}

@main enum Main {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--selftest") { return Engine.selfTest() }
        // SubConvert --run <format> [--speech] [--audio=English] [--subs=English] <file>...  uses the same engine as the window, for testing.
        if args.count > 3, args[1] == "--run", let format = Format(rawValue: args[2]) {
            func value(_ flag: String) -> String? { args.first { $0.hasPrefix(flag) }.map { String($0.dropFirst(flag.count)) } }
            let options = Options(speechOnly: args.contains("--speech"), audio: value("--audio="), subs: value("--subs="))
            Task {
                var failed = false
                for path in args.dropFirst(3) where !path.hasPrefix("--") {
                    do {
                        let r = try await Engine.convert(URL(fileURLWithPath: path), to: format, options) { _, _ in }
                        print("OK", r.files.map(\.lastPathComponent), r.note)
                    } catch { failed = true; print("FAIL", path, error.localizedDescription) }
                }
                exit(failed ? 1 : 0)
            }
            RunLoop.main.run()
        }
        SubConvertApp.main()
    }
}
