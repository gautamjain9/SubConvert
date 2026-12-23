import AppKit
import AVFoundation
import Foundation
import Speech

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Format: String, CaseIterable, Identifiable {
    case srt, vtt, mp4, burned, captioned, small, mkv, mov, webm, mp3, m4a, flac
    var id: String { rawValue }
    var ext: String { [.small, .captioned, .burned].contains(self) ? "mp4" : rawValue }
    var label: String {
        switch self {
        case .srt: "Subtitles (.srt)"
        case .vtt: "Subtitles for the web (.vtt)"
        case .mp4: "MP4 video"
        case .burned: "MP4 with subtitles burned into the picture"
        case .captioned: "MP4 with subtitles you can turn off"
        case .small: "MP4 video, smaller file"
        case .mkv: "MKV video"
        case .mov: "MOV video"
        case .webm: "WebM video"
        case .mp3: "MP3 audio"
        case .m4a: "M4A audio"
        case .flac: "FLAC audio"
        }
    }
    var hint: String {
        switch self {
        case .srt, .vtt: "Saves the subtitle tracks inside the file. If there are none, writes subtitles from the speech, on this Mac."
        case .captioned: "Adds a subtitle track the player can show or hide. Uses an .srt with the same name next to the video, or writes one from speech."
        case .mp4: "Plays in every browser and on phones. Copies the video without quality loss when browsers can play it, otherwise re-encodes it."
        case .burned: "The words become part of the picture, so they show everywhere and can't be turned off. Uses an .srt with the same name next to the video, the subtitles inside it, or the speech."
        case .small: "Re-encodes to HEVC to save space. Some quality is lost, and some browsers can't play it."
        case .mkv: "Copies the video and subtitles without quality loss."
        case .mov: "For QuickTime, Final Cut and iMovie. Copies without quality loss when it can."
        case .webm: "Open format for the web. Slow for long videos."
        case .mp3, .m4a, .flac: "Saves only the sound."
        }
    }
    var isSubtitle: Bool { self == .srt || self == .vtt }
    var isAudio: Bool { [.mp3, .m4a, .flac].contains(self) }
}

struct Media: Decodable {
    struct Stream: Decodable {
        let index: Int
        let codec_name: String?
        let codec_type: String?
        let pix_fmt: String?
        let color_transfer: String?
        let width: Int?
        let height: Int?
        let sample_aspect_ratio: String?
        let side_data_list: [SideData]?
        let tags: [String: String]?
        let disposition: [String: Int]?
        struct SideData: Decodable { let rotation: Double? }

        /// A name rather than a code, because files use two codes for some languages (ger and deu).
        var language: String { Media.name(tags?["language"] ?? "und") }
        var isHDR: Bool { ["smpte2084", "arib-std-b67"].contains(color_transfer) }
        var isForDeaf: Bool {
            disposition?["hearing_impaired"] == 1 || ["SDH", "CC"].contains { (tags?["title"] ?? "").uppercased().contains($0) }
        }
        /// The size shown on screen: turned upright, with square pixels and even sides.
        var shown: (width: Int, height: Int) {
            let ratio = (sample_aspect_ratio ?? "").split(separator: ":").compactMap { Double($0) }
            let square = ratio.count == 2 && ratio[0] > 0 && ratio[1] > 0 ? ratio[0] / ratio[1] : 1
            let w = max(Int(Double(width ?? 2) * square) / 2 * 2, 2), h = max((height ?? 2) / 2 * 2, 2)
            let turned = side_data_list?.contains { abs($0.rotation ?? 0).truncatingRemainder(dividingBy: 180) == 90 } == true
            return turned ? (h, w) : (w, h)
        }
    }
    struct Container: Decodable { let duration: String? }
    var streams: [Stream]
    let format: Container

    private func usable(_ type: String) -> [Stream] {
        // Streams ffmpeg can't identify (e.g. iPhone spatial audio) can't be converted.
        streams.filter { $0.codec_type == type && !["none", "unknown", nil].contains($0.codec_name) }
    }
    var video: Stream? { usable("video").first { $0.disposition?["attached_pic"] != 1 } }
    var audio: [Stream] { usable("audio") }
    /// The track a player would pick, so commentary isn't used by mistake.
    var mainAudio: Stream? { audio.first { $0.disposition?["default"] == 1 } ?? audio.first }
    var textSubs: [Stream] { usable("subtitle").filter { !Self.imageSubs.contains($0.codec_name!) } }
    var imageSubs: [Stream] { usable("subtitle").filter { Self.imageSubs.contains($0.codec_name!) } }
    /// MKV can hold most picture subtitles, but not xsub or teletext.
    var mkvImageSubs: [Stream] { imageSubs.filter { !["xsub", "dvb_teletext"].contains($0.codec_name!) } }
    static func name(_ code: String) -> String { Locale.current.localizedString(forLanguageCode: code) ?? code }
    /// Drops other languages, unless that would leave none, and puts the main sound first because browsers play the first.
    func keeping(audio: String?, subs: String?) -> Media {
        func keep(_ all: [Stream], _ language: String?) -> [Stream] {
            let some = all.filter { $0.language == language }
            return some.isEmpty ? all : some
        }
        let sound = keep(self.audio, audio), main = sound.first { $0.disposition?["default"] == 1 } ?? sound.first
        var copy = self
        copy.streams = (video.map { [$0] } ?? []) + (main.map { [$0] } ?? []) + sound.filter { $0.index != main?.index }
            + keep(textSubs, subs) + keep(imageSubs, subs)
        return copy
    }
    var duration: Double { Double(format.duration ?? "") ?? 0 }
    static let imageSubs: Set = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "dvb_teletext"]
}

struct Cue: Equatable { var start, end: Double; var text: String }

struct Outcome { let files: [URL]; let note: String }

struct Options: Equatable {
    var folder: URL?
    var locale = Locale(identifier: "en_US")
    var speechOnly = false
    /// Language names as in `Media.Stream.language`. nil keeps them all.
    var audio: String?
    var subs: String?
}

typealias Report = @Sendable (String, Double?) -> Void

enum Engine {
    static func tool(_ name: String) throws -> URL {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] where FileManager.default.isExecutableFile(atPath: "\(dir)/\(name)") {
            return URL(fileURLWithPath: "\(dir)/\(name)")
        }
        throw Failure("ffmpeg is missing. Install it with: brew install ffmpeg")
    }

    /// Runs a tool, passing each stdout line to `onLine`. Stops the tool if the task is cancelled.
    static func run(_ name: String, _ args: [String], onLine: (String) -> Void) async throws {
        let process = Process(), out = Pipe()
        process.executableURL = try tool(name)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        // stderr goes to a file so a chatty input can't fill a pipe and hang ffmpeg.
        let log = tempFile("log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        process.standardError = try FileHandle(forWritingTo: log)
        // waitUntilExit() can miss the exit and hang off the main thread, so wait on the handler instead.
        let (exited, exit) = AsyncStream<Never>.makeStream()
        process.terminationHandler = { _ in exit.finish() }
        try Task.checkCancellation()
        try process.run()
        watch(process.processIdentifier, unfinished: args.filter { $0.hasPrefix("/") && $0.contains("/.SubConvert-") })
        await withTaskCancellationHandler {
            do { for try await line in out.fileHandleForReading.bytes.lines { onLine(line) } } catch {}
            // Unstructured so cancelling still waits for the tool to stop.
            await Task { for await _ in exited {} }.value
        } onCancel: {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        }
        try Task.checkCancellation()
        if process.terminationStatus != 0 {
            let text = String(decoding: (try? Data(contentsOf: log)) ?? Data(), as: UTF8.self)
            throw Failure(text.split(separator: "\n").suffix(3).joined(separator: "\n").ifEmpty("\(name) failed"))
        }
    }

    /// If the app crashes or is force-quit, stops the tool and deletes its half-written files.
    static func watch(_ tool: Int32, unfinished: [String]) {
        let script = #"app=$1 tool=$2; shift 2; while kill -0 $tool; do kill -0 $app || kill -9 $tool; sleep 2; done; kill -0 $app || rm -f -- "$@""#
        let guardian = Process()
        guardian.executableURL = URL(fileURLWithPath: "/bin/sh")
        guardian.arguments = ["-c", script, "sh", "\(getpid())", "\(tool)"] + unfinished
        guardian.standardInput = FileHandle.nullDevice
        guardian.standardOutput = FileHandle.nullDevice
        guardian.standardError = FileHandle.nullDevice
        try? guardian.run()
    }

    static func ffmpeg(_ input: URL, _ args: [String], adding extra: [String] = [], duration: Double, status: String, _ report: Report) async throws {
        let base = ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-i", input.path] + extra
        try await run("ffmpeg", base + args) { line in
            if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)), duration > 0 {
                report(status, min(max(us / 1_000_000 / duration, 0), 1))
            }
        }
    }

    static func probe(_ url: URL) async throws -> Media {
        var json = ""
        do {
            try await run("ffprobe", ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path]) { json += $0 + "\n" }
        } catch let error as Failure where error.message.contains("Invalid data") {
            throw Failure("This file can't be read. It may be damaged or not a video.")
        }
        return try JSONDecoder().decode(Media.self, from: Data(json.utf8))
    }

    static func convert(_ input: URL, to format: Format, _ options: Options, report: @escaping Report) async throws -> Outcome {
        report("Reading file", nil)
        let media = try await probe(input).keeping(audio: options.audio, subs: options.subs)
        let folder = options.folder ?? input.deletingLastPathComponent()
        let stem = input.deletingPathExtension().lastPathComponent
        if format.isSubtitle { return try await subtitles(input, media, format, folder, stem, options, report) }

        var added: [String] = [], made: URL?, addedNote = "", language: String?
        defer { if let made { try? FileManager.default.removeItem(at: made) } }
        if format == .burned {
            guard let video = media.video else { throw Failure("This file has no video track.") }
            let (cues, note) = try await cuesToBurn(input, media, options, report)
            let pictures = tempFile("pictures")
            made = pictures
            added = ["-f", "concat", "-safe", "0", "-i", try draw(cues, video.shown.width, video.shown.height, in: pictures, report).path]
            addedNote = ". " + note
        }
        if format == .captioned {
            guard media.video != nil else { throw Failure("This file has no video track.") }
            let beside = input.deletingPathExtension().appendingPathExtension("srt")
            if !options.speechOnly, FileManager.default.fileExists(atPath: beside.path) {
                added = ["-i", beside.path]
                addedNote = ". Added \(beside.lastPathComponent)"
            } else if options.speechOnly || media.textSubs.isEmpty {
                guard let audio = media.mainAudio else { throw Failure("This file has no sound to make subtitles from, and no .srt with the same name beside it.") }
                let cues = try await transcribe(input, audio.index, media.duration, options.locale, report)
                let file = tempFile("srt")
                made = file
                added = ["-i", file.path]
                try text(cues, .srt).write(to: file, atomically: true, encoding: .utf8)
                addedNote = ". Subtitles written from speech, check for mistakes"
                language = options.locale.language.languageCode?.identifier(.alpha3)
            } else {
                addedNote = ". Kept the subtitles already in the file"
            }
        }

        let (args, note) = try arguments(media, format, addingSubtitles: format == .captioned && !added.isEmpty, language)
        let part = partial(folder, format.ext)
        defer { try? FileManager.default.removeItem(at: part) }
        try await ffmpeg(input, args + [part.path], adding: added, duration: media.duration, status: "Converting", report)
        return Outcome(files: [try finish(part, folder, stem, format.ext)], note: note + addedNote)
    }

    // MARK: Conversion

    static func arguments(_ media: Media, _ format: Format, addingSubtitles: Bool = false, _ language: String? = nil) throws -> ([String], String) {
        if format.isAudio {
            guard let audio = media.mainAudio else { throw Failure("This file has no sound to save.") }
            let codec: [String] = switch format {
            case .mp3: ["-c:a", "libmp3lame", "-q:a", "2"]
            case .m4a: audio.codec_name == "aac" ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
            default: ["-c:a", "flac"]
            }
            return (["-map", "0:\(audio.index)"] + codec, "")
        }

        guard let video = media.video else { throw Failure("This file has no video track.") }
        var args = format == .burned ? ["-map", "[burned]"] : ["-map", "0:\(video.index)"], note: String
        let codec = video.codec_name!, pixels = video.pix_fmt ?? ""
        let deep = pixels.contains("10") || pixels.contains("12") || pixels.contains("16")
        // The only video every browser plays. Many can't play HEVC, or H.264 above 8-bit.
        let webSafe = codec == "h264" && ["yuv420p", "yuvj420p"].contains(pixels)
        let web = [.mp4, .captioned, .burned].contains(format)
        let copy = switch format {
        case .mp4, .captioned: webSafe
        case .mov: webSafe || ["hevc", "prores"].contains(codec)
        case .mkv: true
        case .webm: ["vp8", "vp9", "av1"].contains(codec)
        default: false
        }
        // Encoders need even dimensions.
        let even = "scale=trunc(iw/2)*2:trunc(ih/2)*2,format="
        if copy {
            args += ["-c:v", "copy"]
            note = "Video copied, no quality loss"
        } else if format == .webm {
            args += ["-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-row-mt", "1", "-cpu-used", "4",
                     "-vf", even + (deep ? "yuv420p10le" : "yuv420p")]
            note = "Video re-encoded"
        } else {
            // 10-bit and HDR video keeps its depth only in HEVC.
            let hevc = format == .small || (deep && !web)
            args += ["-c:v", hevc ? "hevc_videotoolbox" : "h264_videotoolbox", "-allow_sw", "1", "-q:v", format == .small ? "50" : "65"]
            var filter = even + (hevc && deep ? "p010le" : "nv12")
            if web && video.isHDR {
                // Without this, HDR colours look grey and washed out.
                args += ["-init_hw_device", "videotoolbox=vt", "-filter_hw_device", "vt"]
                filter = "format=p010le,hwupload,scale_vt=color_matrix=bt709:color_primaries=bt709:color_transfer=bt709,hwdownload,format=p010le," + filter
            }
            if format == .burned {
                let (w, h) = video.shown
                args += ["-filter_complex", "[0:\(video.index)]\(filter),scale=\(w):\(h),setsar=1,format=yuv420p[video];[video][1:v]overlay=0:H-h,format=nv12[burned]"]
            } else {
                args += ["-vf", filter]
            }
            if hevc { args += ["-tag:v", "hvc1"] }
            note = web ? "Video re-encoded so browsers can play it" : "Video re-encoded"
        }
        if copy && codec == "hevc" && format != .mkv { args += ["-tag:v", "hvc1"] }

        for (n, audio) in media.audio.enumerated() {
            let name = audio.codec_name!
            args += ["-map", "0:\(audio.index)"]
            switch format {
            case .webm:
                args += ["opus", "vorbis"].contains(name) ? ["-c:a:\(n)", "copy"] : ["-c:a:\(n)", "libopus", "-b:a:\(n)", "128k", "-ac:a:\(n)", "2"]
            case .mkv:
                args += ["-c:a:\(n)", name.hasPrefix("pcm_") ? "flac" : "copy"]
            case .mov where ["ac3", "eac3", "alac", "pcm_s16le", "pcm_s24le"].contains(name):
                args += ["-c:a:\(n)", "copy"]
            default:
                // Browsers play Dolby and other film sound silently, so only AAC and MP3 are kept as they are.
                args += ["aac", "mp3"].contains(name) ? ["-c:a:\(n)", "copy"] : ["-c:a:\(n)", "aac", "-b:a:\(n)", "192k", "-ac:a:\(n)", "2"]
            }
        }

        // Burned-in subtitles would show twice if the file also kept them as a track.
        let subs = format == .burned ? [] : format == .mkv ? media.textSubs + media.mkvImageSubs : media.textSubs
        if addingSubtitles {
            args += ["-map", "1:s:0", "-c:s:0", "mov_text", "-disposition:s:0", "default"]
            if let language { args += ["-metadata:s:s:0", "language=\(language)"] }
        }
        for (n, sub) in zip(addingSubtitles ? 1... : 0..., subs) {
            let native = ["subrip", "ass", "webvtt"].contains(sub.codec_name!) || Media.imageSubs.contains(sub.codec_name!)
            let target = switch format {
            case .mkv: native ? "copy" : "srt"
            case .webm: "webvtt"
            default: "mov_text"
            }
            args += ["-map", "0:\(sub.index)", "-c:s:\(n)", target]
        }
        if format == .mkv && media.mkvImageSubs.count < media.imageSubs.count { note += ". Some picture subtitles left out, MKV can't hold them" }
        if !media.imageSubs.isEmpty && format != .mkv { note += ". Picture subtitles left out, use MKV to keep them" }
        return (args, note)
    }

    // MARK: Subtitles

    static func subtitles(_ input: URL, _ media: Media, _ format: Format, _ folder: URL, _ stem: String, _ options: Options, _ report: @escaping Report) async throws -> Outcome {
        let tracks = (options.speechOnly ? [] : media.textSubs).map { Track(stream: $0, part: partial(folder, format.ext)) }
        defer { for t in tracks { try? FileManager.default.removeItem(at: t.part) } }
        if !tracks.isEmpty {
            var filled = try await extract(input, media, tracks, report)
            if options.subs != nil, let one = best(filled) { filled = [one] }
            if !filled.isEmpty {
                let files = try filled.map { t in
                    // Tags come from the file, so keep only letters before using one in a filename.
                    let lang = (t.stream.tags?["language"] ?? "").filter { $0.isASCII && $0.isLetter }
                    return try finish(t.part, folder, filled.count > 1 && !lang.isEmpty && lang != "und" ? "\(stem).\(lang)" : stem, format.ext)
                }
                return Outcome(files: files, note: files.count == 1 ? "Extracted from the file" : "\(files.count) tracks extracted from the file")
            }
        }

        guard let audio = media.mainAudio else { throw Failure("This file has no text subtitles and no sound to make them from.") }
        let cues = try await transcribe(input, audio.index, media.duration, options.locale, report)
        let part = partial(folder, format.ext)
        defer { try? FileManager.default.removeItem(at: part) }
        try text(cues, format).write(to: part, atomically: false, encoding: .utf8)
        return Outcome(files: [try finish(part, folder, stem, format.ext)], note: "Written from speech, check for mistakes")
    }

    struct Track { let stream: Media.Stream, part: URL; var lines = 0 }

    /// Saves the tracks in one pass, so a huge file is read only once. Returns the ones with something in them.
    static func extract(_ input: URL, _ media: Media, _ tracks: [Track], _ report: @escaping Report) async throws -> [Track] {
        let args = tracks.flatMap { ["-map", "0:\($0.stream.index)", "-c:s", $0.part.pathExtension == "vtt" ? "webvtt" : "srt", $0.part.path] }
        try await ffmpeg(input, args, duration: media.duration, status: "Extracting subtitles", report)
        return tracks.map { track in
            var track = track
            track.lines = ((try? String(contentsOf: track.part, encoding: .utf8)) ?? "").components(separatedBy: "-->").count - 1
            return track
        }.filter { $0.lines > 0 }
    }

    /// The fullest track, since some hold only signs or foreign lines. Avoids sound descriptions when there is a full one without them.
    static func best(_ tracks: [Track]) -> Track? {
        let most = tracks.map(\.lines).max() ?? 0
        let full = tracks.filter { $0.lines * 10 >= most * 6 }
        let plain = full.filter { !$0.stream.isForDeaf }
        return (plain.isEmpty ? full : plain).max { $0.lines < $1.lines }
    }

    static func cuesToBurn(_ input: URL, _ media: Media, _ options: Options, _ report: @escaping Report) async throws -> ([Cue], String) {
        let beside = input.deletingPathExtension().appendingPathExtension("srt")
        // A language the person picked wins over a file that happens to sit beside the video.
        let picked = options.subs != nil && media.textSubs.contains { $0.language == options.subs }
        if !options.speechOnly {
            if !picked, FileManager.default.fileExists(atPath: beside.path) {
                let data = try Data(contentsOf: beside)
                let found = parse(String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? "")
                guard !found.isEmpty else { throw Failure("\(beside.lastPathComponent) has no subtitles that can be read.") }
                return (found, "Burned in \(beside.lastPathComponent)")
            }
            let mine = Media.name(Locale.current.language.languageCode?.identifier ?? "en")
            let tracks = media.keeping(audio: nil, subs: picked ? options.subs : mine).textSubs.map { Track(stream: $0, part: tempFile("srt")) }
            defer { for t in tracks { try? FileManager.default.removeItem(at: t.part) } }
            if !tracks.isEmpty, let track = best(try await extract(input, media, tracks, report)) {
                return (parse(try String(contentsOf: track.part, encoding: .utf8)), "Burned in subtitles: \(track.stream.language)")
            }
        }
        guard let audio = media.mainAudio else { throw Failure("This file has no text subtitles, no .srt with the same name beside it, and no sound to make them from.") }
        return (try await transcribe(input, audio.index, media.duration, options.locale, report), "Burned in subtitles written from speech, check for mistakes")
    }

    // MARK: Burning in

    static func parse(_ srt: String) -> [Cue] {
        func seconds(_ s: Substring) -> Double? {
            let parts = s.trimmingCharacters(in: .whitespaces).split(separator: " ").first?.replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) } ?? []
            return parts.count == 3 && !parts.contains(nil) ? parts[0]! * 3600 + parts[1]! * 60 + parts[2]! : nil
        }
        var out: [Cue] = [], reading = false
        for line in srt.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines) {
            if let arrow = line.range(of: "-->"), let start = seconds(line[..<arrow.lowerBound]), let end = seconds(line[arrow.upperBound...]) {
                out.append(Cue(start: start, end: end, text: ""))
                reading = true
            } else if line.trimmed.isEmpty {
                reading = false
            } else if reading {
                // shortcut: drops italics, colours and positions, draw them if someone misses them.
                out[out.count - 1].text += "\n" + line.replacingOccurrences(of: #"<[^>]*>|\{\\[^}]*\}"#, with: "", options: .regularExpression)
            }
        }
        return out.map { Cue(start: $0.start, end: $0.end, text: $0.text.trimmed) }.filter { !$0.text.isEmpty && $0.end > $0.start }
    }

    /// What is on screen from start to end, with gaps as empty text and overlapping subtitles stacked.
    static func timeline(_ cues: [Cue]) -> [(text: String, ms: Int)] {
        let timed = cues.map { (from: Int(($0.start * 1000).rounded()), to: Int(($0.end * 1000).rounded()), text: $0.text) }
        let edges = Set([0] + timed.flatMap { [$0.from, $0.to] }).sorted()
        return zip(edges, edges.dropFirst()).map { from, to in
            var lines: [String] = []
            for cue in timed where cue.from <= from && cue.to >= to && !lines.contains(cue.text) { lines.append(cue.text) }
            return (lines.joined(separator: "\n"), to - from)
        } + [("", 1000)]
    }

    /// Draws each subtitle as a see-through picture and returns the list ffmpeg lays over the video.
    /// Homebrew's ffmpeg can't draw text itself, and macOS shapes Hindi, Arabic and others correctly.
    static func draw(_ cues: [Cue], _ width: Int, _ height: Int, in folder: URL, _ report: Report) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var list = "ffconcat version 1.0\n", names: [String: String] = [:]
        let parts = timeline(cues)
        for (n, part) in parts.enumerated() {
            try Task.checkCancellation()
            if names[part.text] == nil {
                let name = "\(names.count).png"
                try autoreleasepool { try picture(part.text, width, height).write(to: folder.appendingPathComponent(name)) }
                names[part.text] = name
                report("Drawing subtitles", Double(n) / Double(parts.count))
            }
            list += "file \(names[part.text]!)\noption framerate 1000\nduration \(part.ms)ms\n"
        }
        let url = folder.appendingPathComponent("list.txt")
        try list.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// The bottom 40% of the screen, clear except for the words.
    static func picture(_ text: String, _ width: Int, _ height: Int) throws -> Data {
        let strip = max(height * 2 / 5, 1), margin = Double(height) * 0.05
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: strip, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Failure("Couldn't draw the subtitles.") }
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        var size = min(Double(height) * 0.052, Double(width) * 0.05)
        func words(_ extra: [NSAttributedString.Key: Any]) -> NSAttributedString {
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold), .paragraphStyle: centred].merging(extra) { $1 })
        }
        let room = NSSize(width: Double(width) * 0.9, height: .infinity), how: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        while size > 6, words([:]).boundingRect(with: room, options: how).height > Double(strip) - margin { size *= 0.9 }
        let box = NSRect(x: Double(width) * 0.05, y: margin, width: room.width, height: ceil(words([:]).boundingRect(with: room, options: how).height))

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.setLineJoin(.round)
        words([.strokeColor: NSColor.black, .strokeWidth: 16]).draw(with: box, options: how)
        words([.foregroundColor: NSColor.white]).draw(with: box, options: how)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Couldn't draw the subtitles.") }
        return png
    }

    // MARK: Speech

    static func transcribe(_ input: URL, _ stream: Int, _ duration: Double, _ locale: Locale, _ report: @escaping Report) async throws -> [Cue] {
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            report("Downloading language from Apple (first time only)", nil)
            try await request.downloadAndInstall()
        }
        let wav = tempFile("wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        // first_pts=0 pads late-starting audio so subtitle times match the video.
        try await ffmpeg(input, ["-map", "0:\(stream)", "-af", "aresample=async=1:first_pts=0", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", wav.path],
                         duration: duration, status: "Reading sound", report)

        report("Listening to speech", 0)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let words = Task {
            var words: [Cue] = []
            for try await result in transcriber.results {
                for run in result.text.runs {
                    let text = String(result.text[run.range].characters)
                    if let range = run.audioTimeRange {
                        words.append(Cue(start: range.start.seconds, end: range.end.seconds, text: text))
                    } else if !words.isEmpty {
                        words[words.count - 1].text += text
                    }
                }
                // Results are separate phrases; make sure their words don't run together.
                if !words.isEmpty, result.text.characters.last?.isWhitespace == false, locale.usesSpaces { words[words.count - 1].text += " " }
                if duration > 0 { report("Listening to speech", min(result.range.end.seconds / duration, 1)) }
            }
            return words
        }
        return try await withTaskCancellationHandler {
            do {
                if let end = try await analyzer.analyzeSequence(from: AVAudioFile(forReading: wav)) {
                    try await analyzer.finalizeAndFinish(through: end)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                let found = try await words.value
                try Task.checkCancellation()
                let made = cues(found, spaced: locale.usesSpaces)
                guard !made.isEmpty else { throw Failure("No speech was recognised. Check that the spoken language is right.") }
                return made
            } catch {
                words.cancel()
                await analyzer.cancelAndFinishNow()
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { Task { await analyzer.cancelAndFinishNow() } }
    }

    /// Groups timed words into readable subtitles: at most two lines or 7 seconds (Netflix's limits), split at pauses and sentence ends.
    static func cues(_ words: [Cue], spaced: Bool = true) -> [Cue] {
        let line = spaced ? 42 : 16
        var out: [Cue] = []
        for word in words where !word.text.trimmed.isEmpty {
            if let last = out.last {
                let text = last.text.trimmed
                let sentenceEnded = text.count >= 20 && ".?!。？！।".contains(text.last!)
                if !sentenceEnded, word.start - last.end < 0.8, word.end - last.start <= 7, (last.text + word.text).trimmed.count <= line * 2 {
                    out[out.count - 1].text += word.text
                    out[out.count - 1].end = word.end
                    continue
                }
            }
            out.append(word)
        }
        for i in out.indices {
            // Keep very short lines up long enough to read, without overlapping the next one.
            let limit = i + 1 < out.count ? out[i + 1].start : .infinity
            out[i].end = min(max(out[i].end, out[i].start + 1), max(limit, out[i].start))
            out[i].text = wrap(out[i].text.trimmed, line, spaced)
        }
        return out
    }

    /// Splits long text into two lines near the middle, at a space if the language has them.
    static func wrap(_ text: String, _ line: Int, _ spaced: Bool) -> String {
        guard text.count > line else { return text }
        let chars = Array(text), middle = chars.count / 2
        if !spaced { return String(chars[..<middle]) + "\n" + String(chars[middle...]) }
        guard let cut = chars.indices.filter({ chars[$0] == " " }).min(by: { abs($0 - middle) < abs($1 - middle) }) else { return text }
        return String(chars[..<cut]) + "\n" + String(chars[(cut + 1)...])
    }

    static func text(_ cues: [Cue], _ format: Format) -> String {
        let vtt = format == .vtt
        func stamp(_ s: Double) -> String {
            let ms = Int((s * 1000).rounded())
            return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, vtt ? "." : ",", ms % 1000)
        }
        return (vtt ? "WEBVTT\n\n" : "") + cues.enumerated().map { "\($0 + 1)\n\(stamp($1.start)) --> \(stamp($1.end))\n\($1.text)\n" }.joined(separator: "\n")
    }

    // MARK: Files

    static func tempFile(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SubConvert-\(UUID().uuidString).\(ext)")
    }
    static func partial(_ folder: URL, _ ext: String) -> URL {
        folder.appendingPathComponent(".SubConvert-\(UUID().uuidString).\(ext)")
    }
    /// Gives a finished file its real name. Never replaces an existing file.
    static func finish(_ part: URL, _ folder: URL, _ stem: String, _ ext: String) throws -> URL {
        var target = folder.appendingPathComponent("\(stem).\(ext)"), n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(stem) \(n).\(ext)")
            n += 1
        }
        try FileManager.default.moveItem(at: part, to: target)
        return target
    }

    static func selfTest() {
        let words = [Cue(start: 0, end: 0.4, text: "Hello "), Cue(start: 0.4, end: 0.9, text: "there."), Cue(start: 3, end: 3.2, text: "Next")]
        let made = cues(words)
        precondition(made == [Cue(start: 0, end: 1, text: "Hello there."), Cue(start: 3, end: 4, text: "Next")])
        precondition(text([Cue(start: 3661.5, end: 3662, text: "Hi")], .srt) == "1\n01:01:01,500 --> 01:01:02,000\nHi\n")
        let long = cues((0..<100).map { Cue(start: Double($0) * 0.3, end: Double($0) * 0.3 + 0.3, text: "word\($0) ") })
        precondition(long.allSatisfy { $0.text.count <= 84 && $0.end - $0.start <= 7.01 })
        precondition(zip(long, long.dropFirst()).allSatisfy { $0.end <= $1.start })

        let read = parse("1\r\n00:00:01,000 --> 00:00:03,000\r\n<i>Hi</i>\r\n{\\an8}you\r\n\r\n2\r\n00:00:02,000 --> 00:00:04,500\r\nनमस्ते\r\n")
        precondition(read == [Cue(start: 1, end: 3, text: "Hi\nyou"), Cue(start: 2, end: 4.5, text: "नमस्ते")])
        precondition(timeline(read).map(\.text) == ["", "Hi\nyou", "Hi\nyou\nनमस्ते", "नमस्ते", ""])
        precondition(timeline(read).map(\.ms) == [1000, 1000, 1000, 1500, 1000])

        // HEVC with Dolby sound played silently on the web, so MP4 must not copy either one.
        let film = try! JSONDecoder().decode(Media.self, from: Data(#"""
        {"format":{"duration":"9"},"streams":[
        {"index":0,"codec_type":"video","codec_name":"hevc","pix_fmt":"yuv420p10le","width":1080,"height":1921,"side_data_list":[{"rotation":-90}]},
        {"index":1,"codec_type":"audio","codec_name":"eac3","tags":{"language":"hin"},"disposition":{"default":1}},
        {"index":2,"codec_type":"audio","codec_name":"aac","tags":{"language":"eng"}},
        {"index":3,"codec_type":"subtitle","codec_name":"subrip","tags":{"language":"eng"}}]}
        """#.utf8))
        let web = try! arguments(film, .mp4).0, kept = try! arguments(film, .mkv).0
        precondition(web.contains("h264_videotoolbox") && web.contains("aac") && !web.contains("hvc1"))
        precondition(!kept.contains("h264_videotoolbox") && !kept.contains("aac"))
        precondition(film.keeping(audio: Media.name("eng"), subs: nil).audio.map(\.index) == [2] && film.keeping(audio: "none", subs: nil).audio.count == 2)
        precondition(film.video!.shown == (1920, 1080))
        let subs = [12, 523, 600].map { Track(stream: film.textSubs[0], part: tempFile("srt"), lines: $0) }
        precondition(best(subs)?.lines == 600)
        print("self-test passed")
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}
extension Locale {
    var usesSpaces: Bool { !["ja", "zh", "yue"].contains(language.languageCode?.identifier ?? "") }
}
