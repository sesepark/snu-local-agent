import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers

// MARK: - 무엇을 무엇으로

/// The four kinds of conversion, which is how people actually think about this:
/// "이 사진들 PNG로", "이 영상 소리만", "이 발표자료 PDF로". Picking the family
/// first keeps each format list short enough to read.
enum ConversionFamily: String, CaseIterable, Identifiable, Sendable {
    case image
    case audio
    case video
    case document

    var id: String { rawValue }

    var title: String {
        switch self {
        case .image: "사진"
        case .audio: "오디오"
        case .video: "영상"
        case .document: "문서"
        }
    }

    var symbol: String {
        switch self {
        case .image: "photo"
        case .audio: "waveform"
        case .video: "film"
        case .document: "doc.richtext"
        }
    }

    var targets: [ConversionTarget] { ConversionTarget.allCases.filter { $0.family == self } }

    /// Which family a dropped file belongs to, so the screen can follow what was
    /// put in rather than making the user set the picker first.
    static func of(_ url: URL) -> ConversionFamily? {
        let ext = url.pathExtension.lowercased()
        if CompressionKind.imageExtensions.contains(ext) { return .image }
        if MediaImporter.videoExtensions.contains(ext) { return .video }
        if MediaImporter.audioExtensions.contains(ext) { return .audio }
        if ConversionTarget.documentInputs.contains(ext) { return .document }
        return nil
    }
}

enum ConversionTarget: String, CaseIterable, Identifiable, Sendable {
    case jpeg, png, heic, tiff, webp, imageToPDF
    case m4a, mp3, wav, aiff, flac
    case mp4, mov, gif, extractAudio
    case officeToPDF, pdfToText, pdfToImages

    var id: String { rawValue }

    var family: ConversionFamily {
        switch self {
        case .jpeg, .png, .heic, .tiff, .webp, .imageToPDF: .image
        case .m4a, .mp3, .wav, .aiff, .flac: .audio
        case .mp4, .mov, .gif, .extractAudio: .video
        case .officeToPDF, .pdfToText, .pdfToImages: .document
        }
    }

    var title: String {
        switch self {
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .heic: "HEIC"
        case .tiff: "TIFF"
        case .webp: "WebP"
        case .imageToPDF: "PDF (사진 한 장에 한 쪽)"
        case .m4a: "M4A (AAC)"
        case .mp3: "MP3"
        case .wav: "WAV"
        case .aiff: "AIFF"
        case .flac: "FLAC"
        case .mp4: "MP4 (H.264)"
        case .mov: "MOV"
        case .gif: "GIF"
        case .extractAudio: "소리만 빼기 (M4A)"
        case .officeToPDF: "PDF로"
        case .pdfToText: "텍스트로"
        case .pdfToImages: "쪽마다 PNG로"
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .png: "png"
        case .heic: "heic"
        case .tiff: "tiff"
        case .webp: "webp"
        case .imageToPDF, .officeToPDF: "pdf"
        case .m4a, .extractAudio: "m4a"
        case .mp3: "mp3"
        case .wav: "wav"
        case .aiff: "aiff"
        case .flac: "flac"
        case .mp4: "mp4"
        case .mov: "mov"
        case .gif: "gif"
        case .pdfToText: "txt"
        // A folder of pages rather than one file, so it has no extension at all.
        case .pdfToImages: ""
        }
    }

    /// Whether 화질 does anything for this target. PNG and TIFF are lossless,
    /// and a photo made into a PDF page keeps its pixels as they are.
    var usesQuality: Bool { [.jpeg, .heic, .webp].contains(self) }

    static let documentInputs: Set<String> = [
        "pdf", "docx", "doc", "pptx", "ppt", "xlsx", "xls",
        "odt", "odp", "ods", "rtf", "hwp", "hwpx", "txt", "md", "csv",
    ]

    static let officeInputs: Set<String> = [
        "docx", "doc", "pptx", "ppt", "xlsx", "xls",
        "odt", "odp", "ods", "rtf", "hwp", "hwpx", "txt", "md", "csv",
    ]

    /// What this particular conversion will accept, which is narrower than the
    /// family: `쪽마다 PNG로` only makes sense for a PDF.
    ///
    /// `텍스트로` also takes 한글 문서, because the app reads those itself
    /// (`HangulDocument`) and pulling the text out of a 강의계획서 is the single
    /// most useful thing it can do with one.
    var accepts: Set<String> {
        switch self {
        case .jpeg, .png, .heic, .tiff, .webp, .imageToPDF: CompressionKind.imageExtensions
        case .m4a, .mp3, .wav, .aiff, .flac: MediaImporter.audioExtensions.union(MediaImporter.videoExtensions)
        case .mp4, .mov, .gif, .extractAudio: MediaImporter.videoExtensions
        case .officeToPDF: Self.officeInputs
        case .pdfToText: HangulDocument.extensions.union(["pdf"])
        case .pdfToImages: ["pdf"]
        }
    }

    /// `nil` when nothing extra is needed. Anything else is a Homebrew or
    /// LibreOffice dependency the screen has to warn about before the user
    /// queues fifty files against it.
    ///
    /// This is the panel's advisory line, so it speaks about the conversion as a
    /// whole. Whether *this* file needs the missing thing is a separate question
    /// — a HWP goes through without LibreOffice — and that is
    /// `missingDependency(for:)` below, which is what actually blocks a job.
    var missingDependency: String? {
        switch self {
        case .webp where ImageOutputFormat.cwebpPath == nil:
            "WebP로 저장하려면 터미널에서 `brew install webp`를 실행해 주세요."
        case .mp3 where MediaImporter.ffmpegPath == nil,
             .mp4 where MediaImporter.ffmpegPath == nil,
             .mov where MediaImporter.ffmpegPath == nil,
             .gif where MediaImporter.ffmpegPath == nil:
            "이 변환에는 `brew install ffmpeg`가 필요합니다."
        case .officeToPDF where FileConverter.sofficePath == nil:
            PowerPointPDFExport.installed
                ? "PPTX는 PowerPoint로 변환합니다. DOCX·XLSX에는 LibreOffice가 필요합니다: `brew install --cask libreoffice`."
                : "지금 이 Mac에는 LibreOffice가 없어 DOCX·PPTX·XLSX는 넣어도 바뀌지 않습니다: `brew install --cask libreoffice`."
        default:
            nil
        }
    }

    /// The blocking version: what this one file cannot do without.
    func missingDependency(for source: URL) -> String? {
        if self == .officeToPDF, HangulDocument.isHangul(source) { return nil }
        if self == .officeToPDF, source.pathExtension.lowercased() == "pptx", PowerPointPDFExport.installed { return nil }
        return missingDependency
    }

    var detail: String {
        switch self {
        case .imageToPDF: "고른 사진을 한 장씩 PDF로 만듭니다. 여러 장을 한 PDF로 묶으려면 PDF 편집에서 합치세요."
        case .extractAudio: "영상에서 소리만 꺼내 M4A로 저장합니다. ffmpeg 없이 동작합니다."
        case .gif: "12fps · 긴 변 640px으로 줄여 만듭니다. 긴 영상은 GIF로 만들면 용량이 오히려 커집니다."
        case .officeToPDF: "PPTX는 설치된 PowerPoint로 내보내 줄 간격과 텍스트 상자 배치를 보존합니다. PowerPoint가 없으면 LibreOffice를 사용하며 배치가 달라질 수 있습니다. " + (FileConverter.hasHangulFilter
            ? "LibreOffice가 그대로 열어 PDF로 인쇄합니다. 한글 문서도 H2Orestart 필터로 서식째 읽습니다."
            : "DOCX·XLSX는 LibreOffice로 변환합니다. HWP·HWPX는 앱이 직접 읽지만, 다시 조판하므로 쪽 나눔과 서식이 원본과 달라집니다.")
        case .pdfToImages: "쪽마다 PNG를 만들어 폴더 하나로 돌려줍니다. 150dpi입니다."
        case .pdfToText: "PDF·HWP·HWPX에 들어 있는 글자를 그대로 꺼냅니다. 표는 칸을 탭으로 나눕니다. 스캔본은 글자가 없으므로 문서 인식을 쓰세요."
        case .flac: "무손실 압축입니다. WAV의 절반쯤 되는 용량으로 원음을 그대로 담습니다."
        default: ""
        }
    }
}

struct ConversionRequest: Sendable {
    var target: ConversionTarget = .jpeg
    var quality: Double = 0.9
}

// MARK: - 작업자

struct FileConverter: BatchToolWorker {
    let request: ConversionRequest
    var historySettings: String {
        request.target.usesQuality
            ? "\(request.target.title) · 화질 \(Int(request.quality * 100))%"
            : request.target.title
    }

    var accepts: Set<String> { request.target.accepts }

    /// LibreOffice runs one document at a time against the app's profile
    /// (`LibreOfficeQueue`), and there is only one hardware video encoder.
    /// Everything else scales.
    var concurrency: Int {
        switch request.target {
        case .officeToPDF, .mp4, .mov, .gif: 1
        default: 3
        }
    }

    var saveSuffix: String { "변환" }

    func outputExtension(for source: URL) -> String { request.target.fileExtension }

    static var sofficePath: String? {
        [
            "/Applications/LibreOffice.app/Contents/MacOS/soffice",
            "/opt/homebrew/bin/soffice",
            "/usr/local/bin/soffice",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Whether LibreOffice can read 한글 문서 on this Mac.
    ///
    /// Its own `hwpfilter` only handles HWP 3.0 from 1997, so every HWP 5.x and
    /// HWPX file needs the H2Orestart extension, which unpacks into one of these
    /// caches. `scripts/setup-hwp.sh` installs it along with the Java runtime it
    /// needs. Without it the app falls back to reading the document itself.
    ///
    /// The answer is cached because the conversion screen asks for it while
    /// drawing — walking an extension cache on every frame of a running batch is
    /// not something to do — and it is re-checked on a timer rather than kept
    /// forever, so running the setup script takes effect without a relaunch.
    static var hasHangulFilter: Bool {
        guard sofficePath != nil else { return false }
        return HangulFilterProbe.shared.installed()
    }

    private final class HangulFilterProbe: @unchecked Sendable {
        static let shared = HangulFilterProbe()
        private let lock = NSLock()
        private var answer: Bool?
        private var checked = Date.distantPast

        func installed() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            // A `true` never goes stale on its own; a `false` is worth asking
            // again in case the extension has just been installed.
            if let answer, answer || Date().timeIntervalSince(checked) < 30 { return answer }
            let found = FileConverter.hangulFilterInstalled
            answer = found
            checked = Date()
            return found
        }
    }

    /// The uncached walk. `hasHangulFilter` is the one to call.
    ///
    /// Only places a conversion actually loads extensions from: the app's own
    /// profile (`officeProfileURL`, where `scripts/setup-hwp.sh` installs it)
    /// and LibreOffice's bundled and shared folders. A copy in the user's own
    /// LibreOffice profile is invisible to the conversion, and counting it used
    /// to promise 원본 서식 while every 한글 문서 quietly fell back.
    static var hangulFilterInstalled: Bool {
        let roots = [
            officeProfileURL.appending(path: "user/uno_packages").path,
            "/Applications/LibreOffice.app/Contents/Resources/extensions",
            "/Applications/LibreOffice.app/Contents/share/extensions",
            "/Applications/LibreOffice.app/Contents/share/uno_packages",
        ]
        for root in roots {
            guard let walker = FileManager.default.enumerator(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            var examined = 0
            while let url = walker.nextObject() as? URL {
                examined += 1
                // The cache nests the extension a few levels down; stop before
                // walking a deep tree if something unexpected is in there.
                if examined > 4000 { break }
                if url.lastPathComponent.localizedCaseInsensitiveContains("h2orestart") { return true }
            }
        }
        return false
    }

    func inspect(_ source: URL) async throws -> ToolJobInfo {
        if let missing = request.target.missingDependency(for: source) { throw AgentError.processFailed(missing) }
        switch request.target.family {
        case .image:
            guard let size = UpscaleWorker.pixelSize(of: source) else {
                throw AgentError.processFailed("사진을 읽지 못했습니다: \(source.lastPathComponent)")
            }
            let megapixels = Double(size.width * size.height) / 1_000_000
            return ToolJobInfo(detail: "\(size.width)×\(size.height)", estimatedSeconds: megapixels / 40 + 0.05)
        case .audio, .video:
            let duration = try await AVURLAsset(url: source).load(.duration).seconds
            guard duration.isFinite, duration > 0 else {
                throw AgentError.processFailed("길이를 읽지 못했습니다: \(source.lastPathComponent)")
            }
            let rate: Double = switch request.target {
            case .mp4, .mov: 10
            case .gif: 4
            default: 60
            }
            return ToolJobInfo(detail: CompressionFormat.duration(duration), estimatedSeconds: duration / rate + 0.5)
        case .document:
            if HangulDocument.isHangul(source) {
                guard let format = HangulDocument.format(of: source) else {
                    throw AgentError.processFailed("한글 문서로 읽히지 않습니다: \(source.lastPathComponent)")
                }
                // Reading is milliseconds; the LibreOffice path is the slow one.
                let viaFilter = request.target == .officeToPDF && Self.hasHangulFilter
                return ToolJobInfo(detail: format.title, estimatedSeconds: viaFilter ? 5 : 0.6)
            }
            if request.target == .officeToPDF {
                return ToolJobInfo(detail: source.pathExtension.uppercased(), estimatedSeconds: 4)
            }
            guard let document = PDFDocument(url: source) else {
                throw AgentError.processFailed("PDF를 열지 못했습니다: \(source.lastPathComponent)")
            }
            let pages = document.pageCount
            let perPage = request.target == .pdfToImages ? 0.25 : 0.01
            return ToolJobInfo(detail: "\(pages)쪽", estimatedSeconds: Double(pages) * perPage + 0.2)
        }
    }

    func run(
        _ source: URL,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ToolOutcome {
        if let missing = request.target.missingDependency(for: source) { throw AgentError.processFailed(missing) }
        let before = CompressionWorkspace.fileSize(of: source)
        progress(0.05)
        var detail = ""
        var note: String?

        switch request.target {
        case .webp:
            // ImageIO decodes (HEIC included, rotation applied) and cwebp only
            // encodes: handed a HEIC directly, cwebp failed every time.
            let size = try await ImageCompressor.writeWebP(source, to: destination, quality: request.quality)
            detail = "\(size.width)×\(size.height) · WebP"
        case .jpeg, .png, .heic, .tiff:
            detail = try Self.convertImage(source, to: destination, target: request.target, quality: request.quality)
        case .imageToPDF:
            detail = try Self.imageToPDF(source, to: destination)
        case .m4a, .wav, .aiff, .flac, .extractAudio:
            detail = try await Self.convertAudio(source, to: destination, target: request.target, progress: progress)
        case .mp3:
            detail = try await Self.runFFmpeg(source, to: destination, arguments: { input, output in
                ["-hide_banner", "-loglevel", "error", "-y", "-i", input, "-vn",
                 "-c:a", "libmp3lame", "-q:a", "2", "-progress", "pipe:1", "-nostats", output]
            }, progress: progress)
        case .mp4:
            detail = try await Self.runFFmpeg(source, to: destination, arguments: { input, output in
                ["-hide_banner", "-loglevel", "error", "-y", "-i", input,
                 "-c:v", "h264_videotoolbox", "-q:v", "55", "-c:a", "aac", "-b:a", "128k",
                 "-movflags", "+faststart", "-progress", "pipe:1", "-nostats", output]
            }, progress: progress)
        case .mov:
            detail = try await Self.runFFmpeg(source, to: destination, arguments: { input, output in
                ["-hide_banner", "-loglevel", "error", "-y", "-i", input,
                 "-c:v", "h264_videotoolbox", "-q:v", "55", "-c:a", "aac", "-b:a", "128k",
                 "-progress", "pipe:1", "-nostats", output]
            }, progress: progress)
        case .gif:
            // One pass: `split` feeds the same frames to the palette generator and
            // to the encoder, so there is no temporary palette file to clean up.
            detail = try await Self.runFFmpeg(source, to: destination, arguments: { input, output in
                ["-hide_banner", "-loglevel", "error", "-y", "-i", input,
                 "-filter_complex",
                 "fps=12,scale=640:-1:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer",
                 "-loop", "0", "-progress", "pipe:1", "-nostats", output]
            }, progress: progress)
            note = "GIF는 색이 256개뿐이라 원본보다 커질 수 있습니다."
        case .officeToPDF:
            let converted = try await Self.documentToPDF(source, to: destination, progress: progress)
            detail = converted.detail
            note = converted.note
        case .pdfToText:
            detail = try Self.pdfToText(source, to: destination)
        case .pdfToImages:
            detail = try Self.pdfToImages(source, to: destination, progress: progress)
        }

        progress(1)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw AgentError.processFailed("변환 결과를 만들지 못했습니다.")
        }
        let after = Self.size(of: destination)
        return ToolOutcome(
            output: destination,
            detail: detail,
            headline: "\(CompressionFormat.bytes(before)) → \(CompressionFormat.bytes(after))",
            note: note
        )
    }

    /// A folder result has to be added up rather than stat-ed.
    static func size(of url: URL) -> Int {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else { return CompressionWorkspace.fileSize(of: url) }
        let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return children.reduce(0) { $0 + CompressionWorkspace.fileSize(of: $1) }
    }

    // MARK: 사진

    static func convertImage(_ source: URL, to destination: URL, target: ConversionTarget, quality: Double) throws -> String {
        guard let size = UpscaleWorker.pixelSize(of: source) else {
            throw AgentError.processFailed("사진을 읽지 못했습니다: \(source.lastPathComponent)")
        }
        guard target != .webp else {
            throw AgentError.processFailed("WebP는 이 경로로 만들지 않습니다.")
        }
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
        else { throw AgentError.processFailed("사진을 읽지 못했습니다: \(source.lastPathComponent)") }
        let type: UTType = switch target {
        case .png: .png
        case .heic: .heic
        case .tiff: .tiff
        default: .jpeg
        }
        guard let sink = CGImageDestinationCreateWithURL(destination as CFURL, type.identifier as CFString, 1, nil) else {
            throw AgentError.processFailed("결과 파일을 만들지 못했습니다.")
        }
        // The original metadata travels with the picture: a photo that loses its
        // shot date on a format change is a photo that falls out of order in the
        // Photos library.
        var properties = (CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]) ?? [:]
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(sink, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(sink) else {
            throw AgentError.processFailed("결과 파일을 저장하지 못했습니다.")
        }
        return "\(size.width)×\(size.height) · \(target.title)"
    }

    static func imageToPDF(_ source: URL, to destination: URL) throws -> String {
        guard let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)
              ] as CFDictionary)
        else { throw AgentError.processFailed("사진을 읽지 못했습니다: \(source.lastPathComponent)") }
        try ScanCorrectionWorker.write(image, to: destination, format: .pdf)
        return "\(image.width)×\(image.height) · 1쪽"
    }

    // MARK: 오디오

    static func convertAudio(
        _ source: URL, to destination: URL, target: ConversionTarget,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> String {
        let reader = try await AudioStreamReader(url: source)
        let settings = try audioSettings(target: target, sampleRate: reader.sampleRate, channels: reader.channelCount)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: reader.sampleRate,
            channels: AVAudioChannelCount(reader.channelCount), interleaved: true
        ) else { throw AgentError.processFailed("소리 형식을 만들지 못했습니다.") }
        let file = try AVAudioFile(forWriting: destination, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: true)

        var written = 0
        while let block = try reader.next() {
            try Task.checkCancellation()
            let frames = block.count / reader.channelCount
            guard frames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let destinationPointer = buffer.floatChannelData?[0]
            else { continue }
            buffer.frameLength = AVAudioFrameCount(frames)
            block.withUnsafeBufferPointer { destinationPointer.update(from: $0.baseAddress!, count: frames * reader.channelCount) }
            try file.write(from: buffer)
            written += frames
            if let expected = reader.frameCount, expected > 0 {
                progress(min(0.95, 0.05 + 0.9 * Double(written) / Double(expected)))
            }
        }
        let channels = reader.channelCount == 1 ? "모노" : "스테레오"
        return "\(Int(reader.sampleRate / 1000)) kHz \(channels) · \(CompressionFormat.duration(reader.duration))"
    }

    static func audioSettings(target: ConversionTarget, sampleRate: Double, channels: Int) throws -> [String: Any] {
        var settings: [String: Any] = [AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels]
        switch target {
        case .m4a, .extractAudio:
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            // See `AudioStreamWriter`: below 32 kHz the encoder rejects a named
            // bitrate outright, so it picks its own.
            if sampleRate >= 32_000 { settings[AVEncoderBitRateKey] = 128_000 * max(1, channels) }
        case .wav:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
            settings[AVLinearPCMIsBigEndianKey] = false
            settings[AVLinearPCMIsNonInterleaved] = false
        case .aiff:
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMBitDepthKey] = 16
            settings[AVLinearPCMIsFloatKey] = false
            // AIFF is the big-endian one; writing little-endian samples into it
            // produces a file that plays as loud static.
            settings[AVLinearPCMIsBigEndianKey] = true
            settings[AVLinearPCMIsNonInterleaved] = false
        case .flac:
            settings[AVFormatIDKey] = kAudioFormatFLAC
        default:
            throw AgentError.processFailed("이 형식은 여기서 처리하지 않습니다.")
        }
        return settings
    }

    // MARK: 영상

    static func runFFmpeg(
        _ source: URL, to destination: URL,
        arguments: (String, String) -> [String],
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> String {
        guard let ffmpeg = MediaImporter.ffmpegPath else {
            throw AgentError.processFailed("이 변환에는 `brew install ffmpeg`가 필요합니다.")
        }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        try await VideoCompressor.run(
            ffmpeg, arguments(source.path, destination.path), duration: duration
        ) { fraction, _ in
            progress(0.05 + 0.9 * fraction)
        }
        return CompressionFormat.duration(duration)
    }

    // MARK: 문서

    /// Any document to PDF, picking the best route this Mac can offer.
    ///
    /// 한글 문서 have two routes and the good one is optional, so the choice is
    /// made per file: LibreOffice with the H2Orestart filter keeps the original
    /// layout, and the reader built into the app keeps the content. If the
    /// LibreOffice route is installed but fails — a missing Java runtime is the
    /// usual reason, and it fails at conversion time, not at install time —
    /// falling back is better than handing the user an error about a document
    /// the app can perfectly well read.
    static func documentToPDF(
        _ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> (detail: String, note: String?) {
        if source.pathExtension.lowercased() == "pptx", PowerPointPDFExport.installed {
            progress(0.2)
            let detail = try await PowerPointPDFExport.shared.export(source, to: destination)
            progress(0.95)
            return (detail, nil)
        }
        guard HangulDocument.isHangul(source) else {
            let presentation = ["ppt", "pptx", "odp"].contains(source.pathExtension.lowercased())
            return (try await officeToPDF(source, to: destination, progress: progress),
                    presentation ? "LibreOffice로 변환했습니다. 원본과 줄 간격·텍스트 상자 배치가 다를 수 있습니다." : nil)
        }
        if hasHangulFilter {
            do {
                return (try await officeToPDF(source, to: destination, progress: progress), nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try? FileManager.default.removeItem(at: destination)
            }
        }
        let (detail, images) = try hangulToPDF(source, to: destination, progress: progress)
        var note = "앱이 직접 읽어 다시 조판했습니다. 쪽 나눔과 서식은 원본과 다릅니다."
        if images > 0 { note += " 그림 \(images)장을 함께 넣었습니다." }
        if !hasHangulFilter { note += " 원본 서식 그대로 필요하면 `\(ProjectRoot.setupCommand("setup-hwp.sh"))`를 실행하세요." }
        return (detail, note)
    }

    /// The route that needs nothing installed. See `HangulDocument`.
    static func hangulToPDF(
        _ source: URL, to destination: URL, paper: String = "A4",
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) throws -> (detail: String, images: Int) {
        let document = try HangulDocument.read(source)
        progress(0.6)
        guard !document.isEmpty else {
            throw AgentError.processFailed("한글 문서에 옮길 내용이 없습니다: \(source.lastPathComponent)")
        }
        try? FileManager.default.removeItem(at: destination)
        let pages = try document.write(to: destination, pageSize: PaperGeometry.size(for: paper))
        return ("\(document.format.title) → \(pages)쪽", document.imageCount)
    }

    /// LibreOffice writes `<stem>.pdf` into an output directory of its own
    /// choosing, so the conversion runs in a scratch folder and the result is
    /// validated before being atomically written into place afterwards.
    ///
    /// Runs go one at a time through `LibreOfficeQueue` against the profile the
    /// app owns (`officeProfileDirectory`). That profile is where
    /// `scripts/setup-hwp.sh` installs H2Orestart, so the filter is actually
    /// loaded, and a profile that already exists saves LibreOffice its
    /// first-start setup on every file.
    static func officeToPDF(_ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> String {
        guard let soffice = sofficePath else {
            throw AgentError.processFailed("문서를 PDF로 바꾸려면 LibreOffice가 필요합니다. `brew install --cask libreoffice` 후 다시 시도해 주세요.")
        }
        let presentation = try OfficePresentationGeometry.read(source)
        progress(0.2)
        let pages = try await LibreOfficeQueue.shared.run {
            try await convertWithLibreOffice(source, to: destination, soffice: soffice, presentation: presentation)
        }
        progress(0.95)
        return "\(pages)쪽"
    }

    /// One conversion, with one retry on a fresh, throwaway profile.
    ///
    /// LibreOffice sometimes aborts with `libc++abi: terminating due to uncaught
    /// exception …` — at times after the PDF is already written — so a non-zero
    /// exit is not taken as the answer until the output has been looked at. A
    /// result that fails validation (wrong slide count or size) is a real
    /// answer and is not retried.
    private static func convertWithLibreOffice(
        _ source: URL, to destination: URL, soffice: String, presentation: OfficePresentationGeometry?
    ) async throws -> Int {
        let fm = FileManager.default
        let scratchRoot = officeScratchRoot
        try fm.createDirectory(at: scratchRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stem = source.deletingPathExtension().lastPathComponent
        var diagnostic = ""
        // A 한글 문서 needs H2Orestart, which only the app's profile has; a
        // fresh profile cannot read it, and `documentToPDF` falls back anyway.
        let attempts = HangulDocument.isHangul(source) ? 1 : 2
        var tried = 0
        for attempt in 0 ..< attempts {
            tried += 1
            try Task.checkCancellation()
            // Its own folder under a root that holds nothing else, created
            // fresh (an existing one is an error, never adopted and deleted).
            let scratch = scratchRoot.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: scratch) }
            // The second try starts from nothing: a profile left half-written by
            // a crash is the usual reason the first one failed.
            let profile = attempt == 0 ? try officeProfileDirectory() : scratch.appending(path: "profile")
            let fontEnvironment = try officeFontEnvironment(in: scratch, soffice: soffice)
            let started = Date()
            do {
                let output = try await ProcessRunner().run(soffice, [
                    "--headless", "--norestore", "--invisible",
                    Self.officeProfileArgument(profile),
                    "--convert-to", OfficePDFExport.filter(for: source), "--outdir", scratch.path, source.path,
                ], environment: fontEnvironment, expectsStandardOutput: false, timeout: 300)
                diagnostic = String(decoding: output, as: UTF8.self)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                diagnostic = (error as? AgentError)?.errorDescription ?? error.localizedDescription
            }
            diagnostic = diagnostic.trimmingCharacters(in: .whitespacesAndNewlines)

            let produced = scratch.appending(path: "\(stem).pdf")
            if fm.fileExists(atPath: produced.path), let pdf = PDFDocument(url: produced), pdf.pageCount > 0 {
                try presentation?.validate(pdf)
                let pages = pdf.pageCount
                try Task.checkCancellation()
                // Validation and a failed final write must never destroy an earlier PDF.
                try Data(contentsOf: produced, options: .mappedIfSafe).write(to: destination, options: .atomic)
                return pages
            }
            // Five minutes already spent: a second five would only double the wait.
            if Date().timeIntervalSince(started) > 240 { break }
        }
        let crashed = diagnostic.contains("uncaught exception") || diagnostic.contains("terminating")
        let headline = crashed
            ? "LibreOffice가 변환 도중 비정상 종료했습니다: \(source.lastPathComponent)"
            : "LibreOffice가 이 문서를 PDF로 바꾸지 못했습니다: \(source.lastPathComponent)"
        let advice = (tried > 1 ? "새 설정으로 한 번 더 시도했지만 같았습니다. " : "")
            + "문서를 LibreOffice에서 직접 열어 손상되지 않았는지 확인해 주세요."
        throw AgentError.processFailed(headline + "\n" + advice
            + (diagnostic.isEmpty ? "" : "\n\(diagnostic.prefix(1500))"))
    }

    /// The LibreOffice user profile this app owns and every conversion uses.
    ///
    /// Not the user's own `~/Library/Application Support/LibreOffice` profile:
    /// a LibreOffice window open on that one would swallow the conversion. Also
    /// where `scripts/setup-hwp.sh` installs H2Orestart — keep the two in step.
    static var officeProfileURL: URL {
        // No trailing slash: this becomes the `-env:UserInstallation` URL.
        officeRoot.appending(path: "profile", directoryHint: .notDirectory)
    }

    /// Scratch folders for conversions in flight. A root of their own, so
    /// sweeping it can never reach a 형식 변환 result.
    static var officeScratchRoot: URL {
        officeRoot.appending(path: "scratch", directoryHint: .isDirectory)
    }

    /// Where the profile and the scratch folders live.
    ///
    /// `SEOUL_OFFICE_ROOT` moves both. Under the test runner they go to a
    /// folder of that process alone, so a test never shares a profile, a lock
    /// or a sweep with the app the user has open.
    static var officeRoot: URL {
        if let override = ProcessInfo.processInfo.environment["SEOUL_OFFICE_ROOT"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory.appending(
                path: "SeoulLocalAgent-OfficeTests-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "SeoulLocalAgent/LibreOffice", directoryHint: .isDirectory)
    }

    static func officeProfileDirectory() throws -> URL {
        let profile = officeProfileURL
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return profile
    }

    static func officeProfileArgument(_ profile: URL) -> String {
        // Bootstrap expects a URL, not a filesystem path. Unescaped spaces in
        // Application Support make LibreOffice abort during configuration startup.
        "-env:UserInstallation=\(profile.absoluteString)"
    }

    static func officeFontEnvironment(in scratch: URL, soffice: String) throws -> [String: String] {
        // macOS headless LibreOffice uses Fontconfig rather than CoreText. Its
        // bundled configuration only sees bundled Latin fonts unless we supply
        // font directories explicitly: Korean text can extract correctly while
        // every visible glyph is blank. Scope this configuration to this child.
        let fm = FileManager.default
        let resources = URL(fileURLWithPath: soffice).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/fonts/truetype")
        let directories = [
            "/System/Library/Fonts", "/Library/Fonts",
            fm.homeDirectoryForCurrentUser.appending(path: "Library/Fonts").path,
            "/System/Library/AssetsV2/com_apple_MobileAsset_Font8",
            "/Applications/Microsoft PowerPoint.app/Contents/Resources/DFonts",
            "/Applications/Microsoft Word.app/Contents/Resources/DFonts",
            "/Applications/Microsoft Excel.app/Contents/Resources/DFonts",
            resources.path,
        ].filter { fm.fileExists(atPath: $0) }
        let cache = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "SeoulLocalAgent/OfficeFonts", directoryHint: .isDirectory)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        func xml(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        let config = scratch.appending(path: "fonts.conf")
        let aliases = resources.appending(path: "fc_local.conf")
        let content = """
        <?xml version="1.0"?>
        <fontconfig>
        \(directories.map { "<dir>\(xml($0))</dir>" }.joined(separator: "\n"))
        <include ignore_missing="yes">\(xml(aliases.path))</include>
        \(OfficePDFExport.koreanFontAliases)
        <cachedir>\(xml(cache.path))</cachedir>
        </fontconfig>
        """
        try content.write(to: config, atomically: true, encoding: .utf8)
        return ["FONTCONFIG_FILE": config.path]
    }

    static func pdfToText(_ source: URL, to destination: URL) throws -> String {
        if HangulDocument.isHangul(source) {
            let document = try HangulDocument.read(source)
            let text = document.plainText
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentError.processFailed("글자가 들어 있지 않은 한글 문서입니다: \(source.lastPathComponent)")
            }
            try text.write(to: destination, atomically: true, encoding: .utf8)
            return "\(document.format.title) \(document.sectionCount)구역 · \(text.count)자"
        }
        guard let document = PDFDocument(url: source) else {
            throw AgentError.processFailed("PDF를 열지 못했습니다: \(source.lastPathComponent)")
        }
        let text = document.string ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentError.processFailed("글자가 들어 있지 않은 PDF입니다. 스캔본이라면 문서 인식을 쓰세요.")
        }
        try text.write(to: destination, atomically: true, encoding: .utf8)
        return "\(document.pageCount)쪽 · \(text.count)자"
    }

    /// 150 dpi, which is what a PDF page has to be rendered at before the text
    /// in a lecture slide stops looking soft.
    static func pdfToImages(_ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) throws -> String {
        guard let document = PDFDocument(url: source), document.pageCount > 0 else {
            throw AgentError.processFailed("PDF를 열지 못했습니다: \(source.lastPathComponent)")
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let scale = 150.0 / 72.0
        var written = 0
        for index in 0 ..< document.pageCount {
            try Task.checkCancellation()
            // Rotated pages render upright at their displayed size; see `PDFPageRenderer`.
            guard let page = document.page(at: index),
                  let image = PDFPageRenderer.render(page, scale: scale) else { continue }
            let target = destination.appending(path: String(format: "%03d.png", index + 1))
            try UpscaleWorker.write(image, to: target, format: .png)
            written += 1
            progress(0.05 + 0.9 * Double(index + 1) / Double(document.pageCount))
        }
        guard written > 0 else { throw AgentError.processFailed("쪽을 그리지 못했습니다.") }
        return "\(written)개 PNG"
    }
}

// MARK: - LibreOffice 줄 세우기

/// One LibreOffice at a time, across 형식 변환 and 프린트.
///
/// Every run shares the app's profile, and a second `soffice` started against
/// a profile in use does not convert anything: it hands the request to the
/// first instance and exits. An actor alone would let another run in while the
/// first awaits the process, hence the chained tail, as in `PowerPointPDFExport`.
actor LibreOfficeQueue {
    static let shared = LibreOfficeQueue()
    private var tail: Task<Void, Never>?
    private var sweptLeftovers = false

    func run<Value: Sendable>(_ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let previous = tail
        let sweep = !sweptLeftovers
        sweptLeftovers = true
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            if sweep { Self.removeLeftovers() }
            await Self.clearStaleLock()
            return try await work()
        }
        tail = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Scratch folders of runs the app did not live to clean up. Only from
    /// the scratch root, and only ones an hour old: a run in another copy of
    /// the app is never that old (two tries of five minutes at most).
    private static func removeLeftovers() {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: FileConverter.officeScratchRoot, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for child in children {
            guard let modified = try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff else { continue }
            try? fm.removeItem(at: child)
        }
    }

    /// A lock left by a killed run makes the next one stall. It is removed
    /// only when no `soffice` anywhere is running on this profile — this queue
    /// rules out our own, `ps` rules out everyone else's.
    private static func clearStaleLock() async {
        let profile = FileConverter.officeProfileURL
        let lock = profile.appending(path: ".lock")
        guard FileManager.default.fileExists(atPath: lock.path) else { return }
        guard let listing = try? await ProcessRunner().run("/bin/ps", ["-axww", "-o", "command="]) else { return }
        let commands = String(decoding: listing, as: UTF8.self)
        guard !commands.contains(FileConverter.officeProfileArgument(profile)) else { return }
        try? FileManager.default.removeItem(at: lock)
    }
}
