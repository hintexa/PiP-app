import SwiftUI
import AVKit
import PhotosUI
import WebKit
import UniformTypeIdentifiers

@main
struct PiPViewerApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

final class Viewer: NSObject, ObservableObject, AVPictureInPictureControllerDelegate,
                    AVPictureInPictureSampleBufferPlaybackDelegate {
    let layer = AVSampleBufferDisplayLayer()
    @Published var pages: [UIImage] = []
    @Published var index = 0
    @Published var status = "Pick photos or a Word file"
    private var pip: AVPictureInPictureController?
    private var timebase: CMTimebase?
    private var loader: WordLoader?

    override init() {
        super.init()
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        layer.videoGravity = .resizeAspect
        CMTimebaseCreateWithSourceClock(allocator: nil, sourceClock: CMClockGetHostTimeClock(),
                                        timebaseOut: &timebase)
        layer.controlTimebase = timebase
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer, playbackDelegate: self)
        pip = AVPictureInPictureController(contentSource: source)
        pip?.delegate = self
    }

    func show(_ newPages: [UIImage]) {
        pages = newPages
        index = 0
        status = newPages.isEmpty ? "Nothing could be loaded" : ""
        draw()
    }

    func move(_ step: Int) {
        guard !pages.isEmpty else { return }
        index = min(max(index + step, 0), pages.count - 1)
        draw()
    }

    func startPiP() { pip?.startPictureInPicture() }

    func openWord(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("doc.docx")
        try? FileManager.default.removeItem(at: copy)
        do { try FileManager.default.copyItem(at: url, to: copy) }
        catch { status = "Could not open the file"; return }
        status = "Loading document..."
        loader = WordLoader(url: copy) { [weak self] in self?.show($0) }
    }

    private func draw() {
        guard pages.indices.contains(index) else { return }
        let image = pages[index]
        let scale = min(1, 1600 / max(image.size.width, image.size.height))
        let w = max(2, Int(image.size.width * scale) / 2 * 2)
        let h = max(2, Int(image.size.height * scale) / 2 * 2)

        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs, &buffer)
        guard let pb = buffer else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            UIColor.white.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: w, height: h))
            image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            UIGraphicsPopContext()
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb,
                                                     formatDescriptionOut: &format)
        guard let format else { return }
        let time = CMTime(seconds: Double(index) * 10 + 5, preferredTimescale: 600)
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: 1, preferredTimescale: 600),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if let timebase { CMTimebaseSetTime(timebase, time: time) }
        layer.flush()
        layer.enqueue(sample)
        pip?.invalidatePlaybackState()
    }

    // PiP window controls
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        c.invalidatePlaybackState()
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero,
                    duration: CMTime(seconds: Double(max(pages.count, 1)) * 10, preferredTimescale: 600))
    }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { true }
    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    didTransitionToRenderSize size: CMVideoDimensions) { draw() }
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) {
        move(interval.seconds > 0 ? 1 : -1)
        completion()
    }
}

// Turns a Word file into page images
final class WordLoader: NSObject, WKNavigationDelegate {
    private let web = WKWebView(frame: CGRect(x: -2000, y: 0, width: 612, height: 792))
    private let done: ([UIImage]) -> Void

    init(url: URL, done: @escaping ([UIImage]) -> Void) {
        self.done = done
        super.init()
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        scene?.windows.first?.addSubview(web)
        web.navigationDelegate = self
        web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.render() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish([]) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { finish([]) }

    private func render() {
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(web.viewPrintFormatter(), startingAtPageAt: 0)
        let paper = CGRect(x: 0, y: 0, width: 612, height: 792)
        renderer.setValue(paper, forKey: "paperRect")
        renderer.setValue(paper.insetBy(dx: 24, dy: 24), forKey: "printableRect")
        let images = (0..<min(renderer.numberOfPages, 50)).map { page in
            UIGraphicsImageRenderer(size: paper.size).image { ctx in
                UIColor.white.setFill()
                ctx.fill(paper)
                renderer.drawPage(at: page, in: paper)
            }
        }
        finish(images)
    }

    private func finish(_ images: [UIImage]) {
        web.removeFromSuperview()
        done(images)
    }
}

final class LayerView: UIView {
    var display: CALayer?
    override func layoutSubviews() {
        super.layoutSubviews()
        display?.frame = bounds
    }
}

struct Preview: UIViewRepresentable {
    let layer: CALayer
    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.display = layer
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ view: LayerView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var viewer = Viewer()
    @State private var picked: [PhotosPickerItem] = []
    @State private var importing = false

    var body: some View {
        VStack(spacing: 20) {
            Preview(layer: viewer.layer).frame(height: 420)
            Text(viewer.pages.isEmpty || !viewer.status.isEmpty
                 ? viewer.status : "\(viewer.index + 1) of \(viewer.pages.count)")
            HStack(spacing: 40) {
                Button("Back") { viewer.move(-1) }
                Button("Next") { viewer.move(1) }
            }
            PhotosPicker("Choose photos", selection: $picked, matching: .images)
            Button("Choose Word file") { importing = true }
            Button("Float it (PiP)") { viewer.startPiP() }
                .buttonStyle(.borderedProminent)
                .disabled(viewer.pages.isEmpty)
        }
        .padding()
        .onChange(of: picked) { items in
            Task { @MainActor in
                var images: [UIImage] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) { images.append(image) }
                }
                viewer.show(images)
            }
        }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: ["docx", "doc"].compactMap { UTType(filenameExtension: $0) }) { result in
            if case .success(let url) = result { viewer.openWord(url) }
        }
    }
}
