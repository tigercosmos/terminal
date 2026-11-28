//
//  RendererCheck.swift
//  TerminalLinux
//

import CGtk
import CheckSupport
import Foundation
import PaneGLRenderer
import TerminalSurface

/// Linear 0…1 RGB, as the frames are specified and the readback is judged.
typealias RGB = SIMD3<Double>

/// Walks `PaneGLRenderer` through known frames inside a real `GtkGLArea`,
/// reading each one back from the area's framebuffer before GTK takes it.
///
/// Each step draws one frame in the area's `render` signal and judges it
/// there, then schedules the next step's setup on the main queue and asks
/// for another render. A render GTK asks for on its own in between — a
/// resize, an expose — redraws the last frame and judges nothing.
final class RendererCheck {
    enum Step: String {
        case composite, translation, dirtyBefore, dirtyAfter, failedUpload, refusedUpload, grown
        case rerealized, abandoned, abandonedAlone, orphansCollected
        case imagesLayered, imagesScrolled, imageUndecodable, imageRefused, imagesOverBudget, imagesCapped
        case imagesDeleted, imagesReleased
        case performance, done
    }

    static let clearColor: UInt32 = 0x203040
    static let clear = RGB(32, 48, 64) / 255
    static let red = RGB(1, 0, 0)
    static let green = RGB(0, 1, 0)
    static let blue = RGB(0, 0, 1)
    static let white = RGB(1, 1, 1)
    static let yellow = RGB(1, 1, 0)
    static let magenta = RGB(1, 0, 1)
    static let orange = RGB(1, 0.5, 0)
    static let cyan = RGB(0, 1, 1)

    /// The grid the timing step draws: a wide window's worth of cells.
    static let gridColumns = 250
    static let gridRows = 80
    static let timedFrames = 60

    let renderer = PaneGLRenderer()
    let atlas = SyntheticAtlas(dimension: 64)
    var capturePath: String?
    var expectedScale: Int?
    /// Called once every step has run.
    var onFinish: (() -> Void)?

    private(set) var step = Step.composite {
        didSet { report.currentStep = step.rawValue }
    }
    let report = CheckReport()
    private(set) var timing: String?

    private let area: UnsafeMutablePointer<GtkGLArea>
    private let window: UnsafeMutablePointer<GtkWindow>
    /// Between a judged frame and the next step's setup.
    private var awaitingSetup = false
    private var lastFrame: SurfaceFrame?
    private var realizeCount = 0
    private var unrealizeCount = 0

    private var composite: [CellInstance] = []
    private var dirtyProbe: [CellInstance] = []
    private var failedUploadProbe: [CellInstance] = []
    private var refusedUploadProbe: [CellInstance] = []
    private var grown: [CellInstance] = []
    /// A step waiting for an image decode: run in the first render after
    /// `onImageReady` has been called `imageReadyCalls` times or more.
    private var continuation: (after: Int, body: (Target) throws -> Void)?
    private var imageReadyCalls = 0
    private var uploadTimes: [Double] = []
    private var translationTimes: [Double] = []
    private var finishedTimes: [Double] = []

    init(area: UnsafeMutablePointer<GtkGLArea>, window: UnsafeMutablePointer<GtkWindow>) {
        self.area = area
        self.window = window
        report.currentStep = step.rawValue
        paintAtlas()
        renderer.onImageReady = { [weak self] in
            guard let self else { return }
            imageReadyCalls += 1
            if continuation != nil { gtk_gl_area_queue_render(area) }
        }
    }

    var passed: Bool { step == .done && report.isClean }

    // MARK: - Signals

    func realize() {
        realizeCount += 1
        gtk_gl_area_make_current(area)
        if let error = gtk_gl_area_get_error(area) {
            return fail("realize: context error: \(String(cString: error.pointee.message))")
        }
        let context = gtk_gl_area_get_context(area)
        var major: Int32 = 0
        var minor: Int32 = 0
        gdk_gl_context_get_version(context, &major, &minor)
        let usesES = gdk_gl_context_get_use_es(context) != 0
        do {
            try renderer.prepare()
        } catch {
            fail("realize: prepare threw: \(error)")
            // Nothing can be drawn; no reason to wait out the timeout.
            return DispatchQueue.main.async { [self] in onFinish?() }
        }
        let info = renderer.contextInfo
        print("""
            [gl] realize #\(realizeCount): GdkGLContext \(String(describing: context)) — \
            \(usesES ? "GLES" : "GL") \(major).\(minor) — \(info?.versionString ?? "?") — \
            \(info?.renderer ?? "?") — instancing: \(info?.instancing ?? "?") — \
            max texture \(info?.maxTextureSize ?? 0)
            """)
    }

    func unrealize() {
        unrealizeCount += 1
        gtk_gl_area_make_current(area)
        if gtk_gl_area_get_error(area) == nil {
            renderer.release()
            print("[gl] unrealize #\(unrealizeCount): GL objects released")
        } else {
            renderer.abandon()
            print("[gl] unrealize #\(unrealizeCount): context unusable, GL objects abandoned")
        }
    }

    func render() -> Bool {
        guard renderer.isPrepared, step != .done else { return false }
        let widget = terminal_gtk_widget(area)
        let scale = Int(gtk_widget_get_scale_factor(widget))
        let size = CGSize(
            width: Int(gtk_widget_get_width(widget)), height: Int(gtk_widget_get_height(widget)))
        let target = Target(
            scale: scale, points: size,
            pixelWidth: Int(size.width) * scale, pixelHeight: Int(size.height) * scale)

        if awaitingSetup {
            if let lastFrame { try? draw(lastFrame, in: target) }
            return true
        }
        if let waiting = continuation {
            // A render GTK asked for before the decode ended — an expose —
            // redraws the last frame and judges nothing.
            guard imageReadyCalls >= waiting.after else {
                if let lastFrame { try? draw(lastFrame, in: target) }
                return true
            }
            continuation = nil
            do {
                try waiting.body(target)
            } catch {
                fail("\(step.rawValue), after a decode: \(error)")
                advance(to: next(after: step))
            }
            return true
        }
        do {
            try perform(step, in: target)
        } catch {
            fail("\(step.rawValue): \(error)")
            advance(to: next(after: step))
        }
        return true
    }

    // MARK: - Steps

    private struct Target {
        let scale: Int
        let points: CGSize
        let pixelWidth: Int
        let pixelHeight: Int
    }

    private func perform(_ step: Step, in target: Target) throws {
        switch step {
        case .composite:
            if let expectedScale, target.scale != expectedScale {
                fail("scale factor is \(target.scale), expected \(expectedScale)")
            }
            print("[check] drawing into \(target.pixelWidth)x\(target.pixelHeight) device px, "
                + "\(Int(target.points.width))x\(Int(target.points.height)) pt, scale \(target.scale)")
            composite = compositeInstances()
            let image = try drawAndRead(
                SurfaceFrame(instances: composite, clearColor: Self.clearColor, viewportSize: target.points),
                in: target)
            if let info = renderer.framebufferInfo {
                print("[gl] framebuffer: binding \(info.binding), "
                    + "sRGB-encoded \(info.isSRGBEncoded), GL_FRAMEBUFFER_SRGB \(info.srgbWritesEnabled)")
                expect(info.binding != 0, "draws into GtkGLArea's framebuffer object, not 0")
                expect(!info.isSRGBEncoded, "colour attachment is linear (no sRGB encode on write)")
            }
            judgeComposite(image)
            if let capturePath { image.writePNG(to: capturePath) }
            advance(to: .translation)

        case .translation:
            // The same array, so the renderer can tell nothing but the
            // translation moved.
            let image = try drawAndRead(
                SurfaceFrame(
                    instances: composite, clearColor: Self.clearColor, viewportSize: target.points,
                    translation: CGPoint(x: 7, y: 13)),
                in: target)
            expect(renderer.lastFrame.uploadedInstanceBytes == 0,
                "translation-only frame uploads no instances "
                    + "(uploaded \(renderer.lastFrame.uploadedInstanceBytes) bytes)")
            probe(image, "translated red", at: (22, 28), Self.red)
            probe(image, "translated red left edge, outside", at: (16.75, 33), Self.clear)
            probe(image, "translated red left edge, inside", at: (17.25, 33), Self.red)
            probe(image, "old red position now clear", at: (12, 20), Self.clear)
            probe(image, "translated green overlap", at: (47, 53), Self.green)
            probe(image, "translated colour glyph, opaque half", at: (131, 129), Self.green)
            advance(to: .dirtyBefore)

        case .dirtyBefore:
            dirtyProbe = dirtyProbeInstances()
            let image = try drawAndRead(frame(dirtyProbe, target), in: target)
            probe(image, "dirty-row region before update", at: (26, 188), Self.clear)
            probe(image, "decoy region before update", at: (76, 188), Self.clear)
            advance(to: .dirtyAfter) { [self] in
                atlas.fill(x: 0, y: 32, width: 16, height: 8, bgra: (255, 255, 255, 255))
                // Written but never reported: must not reach the texture.
                atlas.fill(x: 0, y: 48, width: 16, height: 8, bgra: (255, 255, 255, 255), marksDirty: false)
            }

        case .dirtyAfter:
            let image = try drawAndRead(frame(dirtyProbe, target), in: target)
            let stats = renderer.lastFrame
            expect(stats.uploadedAtlasRows == 32..<40 && !stats.allocatedAtlasTexture,
                "uploads exactly the dirty rows 32..<40 (uploaded \(String(describing: stats.uploadedAtlasRows)), "
                    + "allocated \(stats.allocatedAtlasTexture))")
            probe(image, "dirty-row region after update", at: (26, 188), Self.orange)
            probe(image, "unreported region stays stale", at: (76, 188), Self.clear)
            advance(to: .failedUpload) { [self] in
                atlas.fill(x: 0, y: 56, width: 16, height: 8, bgra: (255, 255, 255, 255))
            }

        case .failedUpload:
            // Uploads that fail on the atlas — pixels short, or larger than a
            // texture may be — must leave its dirty rows for the next one.
            failedUploadProbe = failedUploadProbeInstances()
            atlas.truncatesPixels = true
            expectDrawFails(frame(failedUploadProbe, target), in: target, "a short pixel buffer")
            atlas.truncatesPixels = false
            if let maximum = renderer.contextInfo?.maxTextureSize {
                atlas.reportedDimension = maximum + 1
                expectDrawFails(frame(failedUploadProbe, target), in: target, "an atlas past the texture limit")
                atlas.reportedDimension = nil
            }
            let image = try drawAndRead(frame(failedUploadProbe, target), in: target)
            let stats = renderer.lastFrame
            expect(stats.uploadedAtlasRows == 56..<64 && !stats.allocatedAtlasTexture,
                "after failed uploads, uploads the rows dirtied before them, 56..<64 "
                    + "(uploaded \(String(describing: stats.uploadedAtlasRows)), "
                    + "allocated \(stats.allocatedAtlasTexture))")
            probe(image, "region dirtied before a failed upload", at: (26, 228), Self.orange)
            advance(to: .refusedUpload) { [self] in
                atlas.fill(x: 32, y: 40, width: 16, height: 8, bgra: (255, 255, 255, 255))
            }

        case .refusedUpload:
            // The driver itself refusing the upload, after the dirty rows
            // are taken. A pixel-unpack buffer far smaller than the rows
            // makes `glTexSubImage2D` read past its end, which GL rejects
            // with GL_INVALID_OPERATION — the same position a
            // GL_OUT_OF_MEMORY leaves the renderer in. Release builds do
            // not validate frames, and must notice anyway.
            refusedUploadProbe = refusedUploadProbeInstances()
            var unpackBuffer: GLuint = 0
            epoxy_glGenBuffers!(1, &unpackBuffer)
            epoxy_glBindBuffer!(GLenum(GL_PIXEL_UNPACK_BUFFER), unpackBuffer)
            epoxy_glBufferData!(GLenum(GL_PIXEL_UNPACK_BUFFER), GLsizeiptr(4), nil, GLenum(GL_STREAM_DRAW))
            let validates = renderer.validatesFrames
            renderer.validatesFrames = false
            expectDrawFails(frame(refusedUploadProbe, target), in: target, "an upload the driver refuses")
            renderer.validatesFrames = validates
            epoxy_glBindBuffer!(GLenum(GL_PIXEL_UNPACK_BUFFER), 0)
            epoxy_glDeleteBuffers!(1, &unpackBuffer)
            let image = try drawAndRead(frame(refusedUploadProbe, target), in: target)
            let stats = renderer.lastFrame
            expect(stats.allocatedAtlasTexture && stats.uploadedAtlasRows == 0..<atlas.dimension,
                "after the driver refused an upload, the next frame sends the whole atlas again "
                    + "(uploaded \(String(describing: stats.uploadedAtlasRows)), "
                    + "allocated \(stats.allocatedAtlasTexture))")
            probe(image, "region dirtied before a refused upload", at: (26, 268), Self.orange)
            judgeComposite(try drawAndRead(frame(composite, target), in: target))
            advance(to: .grown) { [self] in
                atlas.grow(to: 128)
                // Premultiplied opaque magenta, BGRA.
                atlas.fill(x: 96, y: 96, width: 16, height: 16, bgra: (255, 0, 255, 255))
            }

        case .grown:
            grown = grownInstances()
            let first = try drawAndRead(grownFrame(target), in: target)
            let stats = renderer.lastFrame
            expect(stats.allocatedAtlasTexture && renderer.atlasTextureDimension == 128,
                "reallocates the texture at the new dimension "
                    + "(allocated \(stats.allocatedAtlasTexture), dimension \(renderer.atlasTextureDimension))")
            // Decoded off the main thread: the frame that first shows it
            // draws what is beneath, never stale or unwritten texels.
            expect(stats.requestedDecodes == 1 && stats.decodingImages == 1 && stats.uploadedImages == 0,
                "asks for the frame's one image to be decoded, and draws the frame without it "
                    + "(requested \(stats.requestedDecodes), uploaded \(stats.uploadedImages))")
            probe(first, "the image while it decodes: what is beneath it", at: (350, 260), Self.clear)
            try settle(grownFrame(target), in: target) { [self] image, settled in
                expect(settled.uploaded == 1 && renderer.imageTextureCount == 1,
                    "the decode done, a later frame uploads it (uploaded \(settled.uploaded) "
                        + "over \(settled.frames) frames)")
                judgeGrown(image, label: "grown atlas")
                advance(to: .rerealized) { [self] in
                    // Unparenting unrealizes the area, which destroys its GL
                    // context; parenting it again realizes a new one.
                    let widget = terminal_gtk_widget(area)
                    g_object_ref(widget)
                    gtk_window_set_child(window, nil)
                    gtk_window_set_child(window, widget)
                    g_object_unref(widget)
                }
            }

        case .rerealized:
            expect(realizeCount == 2 && unrealizeCount == 1,
                "area went through unrealize and a new realize "
                    + "(realized \(realizeCount)x, unrealized \(unrealizeCount)x)")
            expect(PaneGLRenderer.residentImageBytes == 0 && PaneGLRenderer.orphanedObjectCount == 0,
                "unrealize deleted every texture (\(PaneGLRenderer.residentImageBytes) bytes resident, "
                    + "\(PaneGLRenderer.orphanedObjectCount) objects left)")
            // The atlas reports no dirty rows: everything must come back
            // from the renderer noticing its texture is new.
            _ = try drawAndRead(grownFrame(target), in: target)
            let stats = renderer.lastFrame
            expect(stats.allocatedAtlasTexture && stats.uploadedInstanceBytes > 0,
                "new context re-uploads the whole atlas and the instances")
            try settle(grownFrame(target), in: target) { [self] image, settled in
                expect(settled.uploaded == 1 && renderer.imageTextureCount == 1,
                    "new context decodes and uploads the image again (uploaded \(settled.uploaded))")
                judgeGrown(image, label: "after new realize")
                advance(to: .abandoned)
            }

        case .abandoned:
            // A context lost without an unrealize: the objects are given up,
            // not forgotten — still counted — and deleted by the next
            // prepare in a context of the same display.
            let names = renderer.imageTextureNames
            renderer.abandon()
            expect(PaneGLRenderer.orphanedObjectCount == 5 && PaneGLRenderer.residentImageBytes == 16,
                "abandon gives up the atlas, the image, two buffers and the program, the image still "
                    + "counted (\(PaneGLRenderer.orphanedObjectCount) objects, "
                    + "\(PaneGLRenderer.residentImageBytes) bytes)")
            try renderer.prepare()
            expect(PaneGLRenderer.orphanedObjectCount == 0 && PaneGLRenderer.residentImageBytes == 0
                    && names.count == 1 && names.allSatisfy { epoxy_glIsTexture!($0) == 0 },
                "prepare deletes them in the shared namespace (\(PaneGLRenderer.orphanedObjectCount) left, "
                    + "\(PaneGLRenderer.residentImageBytes) bytes, texture deleted: "
                    + "\(names.map { epoxy_glIsTexture!($0) == 0 }))")
            // A renderer dropped without `release`: the next frame of any
            // renderer on the display deletes what it held.
            do {
                let dropped = PaneGLRenderer()
                try dropped.prepare()
            }
            expect(PaneGLRenderer.orphanedObjectCount == 4,
                "a renderer dropped unreleased leaves its objects for another "
                    + "(\(PaneGLRenderer.orphanedObjectCount) objects)")
            _ = try drawAndRead(grownFrame(target), in: target)
            expect(renderer.lastFrame.allocatedAtlasTexture, "prepare after abandon re-uploads the atlas")
            expect(renderer.lastFrame.deletedOrphans == 4 && PaneGLRenderer.orphanedObjectCount == 0,
                "and the next frame deletes the dropped renderer's (deleted \(renderer.lastFrame.deletedOrphans))")
            try settle(grownFrame(target), in: target) { [self] image, settled in
                expect(settled.uploaded == 1 && PaneGLRenderer.residentImageBytes == 16,
                    "prepare after abandon uploads the image again, and the budget counts it once "
                        + "(\(PaneGLRenderer.residentImageBytes) bytes resident)")
                judgeGrown(image, label: "after abandon and prepare")
                advance(to: .abandonedAlone)
            }

        case .abandonedAlone:
            // The last renderer on the display gives its objects up, and
            // none is left to prepare or draw there — the last pane gone.
            // Once the main loop's turn is over they are deleted through a
            // context made from the display, their bytes off the budget.
            let names = renderer.imageTextureNames
            let collected = PaneGLRenderer.collectedOrphanEvents
            renderer.abandon()
            expect(PaneGLRenderer.orphanedObjectCount == 5 && PaneGLRenderer.residentImageBytes == 16,
                "the last renderer's objects wait for the main loop's turn to end "
                    + "(\(PaneGLRenderer.orphanedObjectCount) objects, \(PaneGLRenderer.residentImageBytes) bytes)")
            advance(to: .orphansCollected) { [self] in
                expect(PaneGLRenderer.collectedOrphanEvents == collected + 1
                        && PaneGLRenderer.orphanedObjectCount == 0 && PaneGLRenderer.residentImageBytes == 0,
                    "with no renderer left on the display, its orphans are collected "
                        + "(\(PaneGLRenderer.orphanedObjectCount) objects, \(PaneGLRenderer.residentImageBytes) bytes)")
                // Seen from the area's own context, which shares the
                // namespace: really deleted, not only uncounted.
                gtk_gl_area_make_current(area)
                expect(names.count == 1 && names.allSatisfy { epoxy_glIsTexture!($0) == 0 },
                    "the image texture is deleted in the shared namespace "
                        + "(\(names.map { epoxy_glIsTexture!($0) == 0 }))")
                do {
                    try renderer.prepare()
                } catch {
                    fail("prepare after the orphans were collected threw: \(error)")
                }
                closeASecondDisplay()
                gtk_gl_area_make_current(area)
            }

        case .orphansCollected:
            try settle(grownFrame(target), in: target) { [self] image, settled in
                expect(settled.uploaded == 1 && PaneGLRenderer.residentImageBytes == 16,
                    "after the collection the image is uploaded again, counted once "
                        + "(\(PaneGLRenderer.residentImageBytes) bytes)")
                judgeGrown(image, label: "after the orphans were collected")
                advance(to: .imagesLayered)
            }

        case .imagesLayered, .imagesScrolled, .imageUndecodable, .imageRefused, .imagesOverBudget, .imagesCapped,
             .imagesDeleted, .imagesReleased:
            try performImageStep(step, in: target)

        case .performance:
            try performTimedFrame(in: target)
        case .done:
            break
        }
    }


    private func next(after step: Step) -> Step {
        switch step {
        case .composite: .translation
        case .translation: .dirtyBefore
        case .dirtyBefore: .dirtyAfter
        case .dirtyAfter: .failedUpload
        case .failedUpload: .refusedUpload
        case .refusedUpload: .grown
        case .grown: .rerealized
        case .rerealized: .abandoned
        case .abandoned: .abandonedAlone
        case .abandonedAlone: .orphansCollected
        case .orphansCollected: .imagesLayered
        case .imagesLayered: .imagesScrolled
        case .imagesScrolled: .imageUndecodable
        case .imageUndecodable: .imageRefused
        case .imageRefused: .imagesOverBudget
        case .imagesOverBudget: .imagesCapped
        case .imagesCapped: .imagesDeleted
        case .imagesDeleted: .imagesReleased
        case .imagesReleased: .performance
        case .performance, .done: .done
        }
    }

    /// The timing step: a 250×80 grid, one background and one glyph per cell.
    /// The first frames bring a fresh instance array each time, as a full
    /// redraw does; then frames that only move `translation`, as smooth
    /// scrolling does; then a few that wait for the GPU to finish.
    private func performTimedFrame(in target: Target) throws {
        let frameIndex = uploadTimes.count + translationTimes.count + finishedTimes.count
        let gridSize = CGSize(
            width: 20 + Double(Self.gridColumns) * 8, height: 16 + Double(Self.gridRows) * 16)
        let clock = ContinuousClock()
        if uploadTimes.count < Self.timedFrames {
            let instances = gridInstances(variant: frameIndex)
            let frame = SurfaceFrame(instances: instances, clearColor: Self.clearColor, viewportSize: gridSize)
            let elapsed = try clock.measure { try renderer.draw(frame, atlas: atlas, pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight) }
            uploadTimes.append(elapsed.milliseconds)
            lastFrame = frame
        } else if translationTimes.count < Self.timedFrames, let previous = lastFrame {
            var frame = previous
            frame.translation = CGPoint(x: 0, y: -Double(translationTimes.count) * 0.25)
            let elapsed = try clock.measure { try renderer.draw(frame, atlas: atlas, pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight) }
            translationTimes.append(elapsed.milliseconds)
        } else if finishedTimes.count < 10 {
            let frame = SurfaceFrame(
                instances: gridInstances(variant: frameIndex), clearColor: Self.clearColor,
                viewportSize: gridSize)
            let elapsed = try clock.measure {
                try renderer.draw(frame, atlas: atlas, pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight)
                epoxy_glFinish!()
            }
            finishedTimes.append(elapsed.milliseconds)
            lastFrame = frame
        }

        guard finishedTimes.count == 10 else {
            return advance(to: .performance)
        }
        let instanceCount = renderer.lastFrame.instanceCount
        let upload = Self.summary(uploadTimes)
        let translation = Self.summary(translationTimes)
        let finished = Self.summary(finishedTimes)
        timing = """
            \(instanceCount) instances (\(Self.gridColumns)x\(Self.gridRows) grid), CPU ms per draw — \
            new instances: \(upload.text); translation only: \(translation.text); \
            draw + glFinish: \(finished.text)
            """
        print("[timing] \(timing!)")
        expect(instanceCount == Self.gridColumns * Self.gridRows * 2, "timed frames drew the whole grid")
        // Half a 60 Hz frame, in a debug build — on a GPU. A software
        // rasterizer does the drawing itself on this thread, so there the
        // figure measures Mesa rather than this renderer (about 8 ms against
        // 0.4 ms on this machine's GPU), and a budget set for one would only
        // flake on the other.
        let rasterizer = epoxy_glGetString!(GLenum(GL_RENDERER)).map { String(cString: $0) } ?? "unknown"
        let isSoftware = ["llvmpipe", "softpipe", "swrast"].contains { rasterizer.contains($0) }
        print("[timing] rasterizer: \(rasterizer)")
        expect(
            upload.median < (isSoftware ? 40 : 8),
            "median CPU time per draw with new instances under \(isSoftware ? "40 ms on a software rasterizer" : "8 ms")"
        )
        advance(to: .done)
    }

    private static func summary(_ times: [Double]) -> (median: Double, text: String) {
        let sorted = times.sorted()
        let median = sorted[sorted.count / 2]
        let mean = times.reduce(0, +) / Double(times.count)
        let format = { (value: Double) in String(format: "%.3f", value) }
        return (median, "median \(format(median)), mean \(format(mean)), max \(format(sorted.last!)) (n=\(times.count))")
    }

    /// A second connection to the display, with two renderers prepared in
    /// contexts of its own: one gives its objects up while the other is
    /// still prepared there, so they wait for it — and then the display is
    /// closed, which takes them with it, and the renderer left on it lets
    /// go of its own without counting them anywhere. Runs between frames.
    private func closeASecondDisplay() {
        guard let name = gdk_display_get_name(gdk_display_get_default()),
              let second = gdk_display_open(name)
        else { return fail("could not open a second connection to the display") }
        var error: UnsafeMutablePointer<GError>?
        var contexts: [OpaquePointer] = []
        for _ in 0..<2 {
            guard let context = gdk_display_create_gl_context(second, &error),
                  gdk_gl_context_realize(context, &error) != 0
            else {
                fail("a GL context on the second connection: "
                    + (error.map { String(cString: $0.pointee.message) } ?? "none"))
                return
            }
            contexts.append(context)
        }
        let before = PaneGLRenderer.orphanedObjectCount
        var kept: PaneGLRenderer? = PaneGLRenderer()
        let given = PaneGLRenderer()
        do {
            gdk_gl_context_make_current(contexts[0])
            try kept?.prepare()
            gdk_gl_context_make_current(contexts[1])
            try given.prepare()
        } catch {
            return fail("prepare on the second connection threw: \(error)")
        }
        given.abandon()
        expect(PaneGLRenderer.orphanedObjectCount == before + 4,
            "on another display with a renderer still prepared there, the orphans wait for it "
                + "(\(PaneGLRenderer.orphanedObjectCount - before) objects)")
        gdk_gl_context_clear_current()
        for context in contexts { g_object_unref(UnsafeMutableRawPointer(context)) }
        gdk_display_close(second)
        expect(PaneGLRenderer.orphanedObjectCount == before,
            "closing the display gives its orphans up (\(PaneGLRenderer.orphanedObjectCount - before) left)")
        kept = nil
        expect(PaneGLRenderer.orphanedObjectCount == before,
            "and a renderer left on the closed display orphans nothing "
                + "(\(PaneGLRenderer.orphanedObjectCount - before) objects)")
    }

    /// Records the judged frame and moves on. The next step starts on the
    /// main queue — after `render` returns — so its setup (an atlas edit, a
    /// widget reparent) never runs inside GTK's snapshot.
    private func advance(to next: Step, setup: (() -> Void)? = nil) {
        awaitingSetup = true
        DispatchQueue.main.async { [self] in
            setup?()
            step = next
            awaitingSetup = false
            if next == .done {
                onFinish?()
            } else {
                gtk_gl_area_queue_render(area)
            }
        }
    }

    // MARK: - Kitty images

    /// What a frame drawn until its images settled did, over every draw.
    private struct Settled {
        var uploaded = 0
        var frames = 0
    }

    /// Runs `body` in the first render after the renderer's next
    /// `onImageReady`.
    private func awaitImageReady(_ body: @escaping (Target) throws -> Void) {
        continuation = (imageReadyCalls + 1, body)
    }

    /// Draws `frame`, and again after each decode ends, until no image of
    /// it is still being decoded or waiting to be uploaded; then judges the
    /// last draw, with what every draw uploaded.
    private func settle(
        _ frame: SurfaceFrame, in target: Target, soFar: Settled = Settled(),
        judge: @escaping (Readback, Settled) throws -> Void
    ) throws {
        let image = try drawAndRead(frame, in: target)
        var settled = soFar
        settled.uploaded += renderer.lastFrame.uploadedImages
        settled.frames += 1
        guard renderer.pendingImageCount > 0 else { return try judge(image, settled) }
        guard settled.frames < 40 else {
            fail("the frame's images never settled (\(renderer.pendingImageCount) pending)")
            return try judge(image, settled)
        }
        awaitImageReady { [self] target in try settle(frame, in: target, soFar: settled, judge: judge) }
    }

    /// Where the image steps draw: the lower right, which no glyph step uses.
    /// The clip stops 10 points short of the view's right and bottom edges,
    /// so a cut placement shows against plain clear colour.
    private func imageClip(_ target: Target) -> CGRect {
        CGRect(x: 0, y: 0, width: target.points.width - 10, height: target.points.height - 10)
    }

    /// A cell background over the image below the text, a "glyph" under the
    /// image above it, and a solid half under a translucent image.
    private func layeredInstances(_ target: Target) -> [CellInstance] {
        [
            solid(300, 210, 20, 20, Self.green),
            solid(Float(target.points.width) - 78, 152, 10, 10, Self.blue),
            solid(240, 240, 20, 40, Self.yellow),
        ]
    }

    private func layeredImages(_ target: Target) -> SurfaceImages {
        let right = Float(target.points.width) - 80
        let bottom = Float(target.points.height) - 30
        return SurfaceImages(
            belowText: [ImageFixtures.placement(ImageFixtures.quadrants, id: 2, 240, 150, 80, 80)],
            aboveText: [
                // The same image again: one texture serves both.
                ImageFixtures.placement(ImageFixtures.quadrants, id: 2, right, 150, 80, 80),
                ImageFixtures.placement(ImageFixtures.translucent, id: 3, 240, 240, 40, 40),
                ImageFixtures.placement(ImageFixtures.yellow, id: 4, 300, bottom, 40, 40),
            ],
            clip: imageClip(target))
    }

    private func performImageStep(_ step: Step, in target: Target) throws {
        let width = target.points.width
        let height = target.points.height
        switch step {
        case .imagesLayered:
            let layered = frame(layeredInstances(target), target, images: layeredImages(target))
            let first = try drawAndRead(layered, in: target)
            let firstStats = renderer.lastFrame
            expect(firstStats.requestedDecodes == 3 && firstStats.drawnImages == 0
                    && firstStats.freedImageTextures == 1,
                "the first frame asks for three decodes, draws none of them, and frees the grown frame's image "
                    + "(requested \(firstStats.requestedDecodes), drawn \(firstStats.drawnImages), "
                    + "freed \(firstStats.freedImageTextures))")
            probe(first, "while it decodes, the image below the text is not drawn", at: (250, 160), Self.clear)
            probe(first, "while it decodes, the glyph under the image above shows", at: (width - 73, 157), Self.blue)
            try settle(layered, in: target) { [self] image, settled in
                let stats = renderer.lastFrame
                expect(stats.drawnImages == 4 && settled.uploaded == 3,
                    "then draws four placements of three images, uploading each once "
                        + "(drawn \(stats.drawnImages), uploaded \(settled.uploaded) over \(settled.frames) frames)")
                expect(renderer.imageTextureCount == 3 && PaneGLRenderer.residentImageBytes == 48
                        && PaneGLRenderer.reservedImageBytes == 0,
                    "holds one 16-byte texture per image, and nothing reserved (\(renderer.imageTextureCount) "
                        + "textures, \(PaneGLRenderer.residentImageBytes) bytes, "
                        + "\(PaneGLRenderer.reservedImageBytes) reserved)")
                probe(image, "image below the text, uncovered", at: (250, 160), Self.red)
                probe(image, "image below the text, quadrant", at: (250, 220), Self.blue)
                probe(image, "cell background over the image below the text", at: (310, 220), Self.green)
                probe(image, "image above the text covers it", at: (width - 73, 157), Self.red)
                probe(image, "image above the text, inside the clip", at: (width - 15, 160), Self.green)
                probe(image, "image above the text, cut at the clip's right edge", at: (width - 5, 160), Self.clear)
                probe(image, "translucent image over a solid", at: (250, 260),
                    mix(Self.magenta, 128.0 / 255, over: Self.yellow))
                probe(image, "translucent image over the clear colour", at: (270, 260),
                    mix(Self.magenta, 128.0 / 255, over: Self.clear))
                probe(image, "image inside the clip's bottom edge", at: (320, height - 15), Self.yellow)
                probe(image, "image cut at the clip's bottom edge", at: (320, height - 5), Self.clear)
                if let capturePath {
                    image.writePNG(to: (capturePath as NSString).deletingPathExtension + "-images.png")
                }
                advance(to: .imagesScrolled)
            }

        case .imagesScrolled:
            // The same frame scrolled 13 points up: the images move with the
            // instances, nothing is uploaded again, and the clip stays put.
            var scrolled = frame(layeredInstances(target), target, images: layeredImages(target))
            scrolled.translation = CGPoint(x: 0, y: -13)
            let image = try drawAndRead(scrolled, in: target)
            let stats = renderer.lastFrame
            expect(stats.uploadedImages == 0 && stats.requestedDecodes == 0 && stats.freedImageTextures == 0
                    && stats.drawnImages == 4,
                "a scroll moves the images without decoding, uploading or freeing any "
                    + "(uploaded \(stats.uploadedImages), freed \(stats.freedImageTextures))")
            probe(image, "image below the text, scrolled", at: (250, 140), Self.red)
            probe(image, "below its scrolled bottom edge", at: (250, 220), Self.clear)
            probe(image, "cell background scrolled with it", at: (310, 207), Self.green)
            probe(image, "scrolled image inside the fixed clip", at: (320, height - 12), Self.yellow)
            probe(image, "scrolled image still cut at the clip", at: (320, height - 7), Self.clear)
            advance(to: .imageUndecodable)

        case .imageUndecodable:
            // A PNG whose header passes and whose data does not: nothing is
            // drawn for it, the frame goes on, and it is not tried again.
            let images = SurfaceImages(
                belowText: [ImageFixtures.placement(ImageFixtures.corrupted, id: 5, 240, 150, 80, 80)],
                aboveText: [ImageFixtures.placement(ImageFixtures.quadrants, id: 2, 320, 150, 80, 80)],
                clip: imageClip(target))
            let undecodable = frame(layeredInstances(target), target, images: images)
            try draw(undecodable, in: target)
            let first = renderer.lastFrame
            expect(first.requestedDecodes == 1 && first.drawnImages == 1 && first.freedImageTextures == 2,
                "the new image's decode is asked for, the other still draws, and the two images gone are freed "
                    + "(requested \(first.requestedDecodes), drawn \(first.drawnImages), "
                    + "freed \(first.freedImageTextures))")
            try settle(undecodable, in: target) { [self] _, settled in
                let image = try drawAndRead(undecodable, in: target)
                let again = renderer.lastFrame
                expect(again.failedImages == 1 && again.requestedDecodes == 0 && settled.uploaded == 0
                        && renderer.imageTextureCount == 1 && PaneGLRenderer.reservedImageBytes == 0,
                    "an undecodable image fails alone, is not tried again while it stays, and holds no budget "
                        + "(failed \(again.failedImages), requested \(again.requestedDecodes), "
                        + "\(PaneGLRenderer.reservedImageBytes) reserved)")
                probe(image, "undecodable image draws nothing", at: (250, 160), Self.clear)
                probe(image, "the frame's other image still draws", at: (330, 160), Self.red)
                advance(to: .imageRefused)
            }

        case .imageRefused:
            // The driver refusing the texture upload: a pixel-unpack buffer
            // far smaller than the image makes `glTexImage2D` read past its
            // end, which GL rejects — where GL_OUT_OF_MEMORY would leave it.
            // macOS tries again every frame; here after a backoff.
            let images = SurfaceImages(
                belowText: [], aboveText: [ImageFixtures.placement(ImageFixtures.cyan, id: 6, 240, 150, 80, 80)],
                clip: imageClip(target))
            let refusedFrame = frame([], target, images: images)
            try draw(refusedFrame, in: target)
            awaitImageReady { [self] target in
                var unpackBuffer: GLuint = 0
                epoxy_glGenBuffers!(1, &unpackBuffer)
                epoxy_glBindBuffer!(GLenum(GL_PIXEL_UNPACK_BUFFER), unpackBuffer)
                epoxy_glBufferData!(GLenum(GL_PIXEL_UNPACK_BUFFER), GLsizeiptr(4), nil, GLenum(GL_STREAM_DRAW))
                let refused = Result { try drawAndRead(refusedFrame, in: target) }
                epoxy_glBindBuffer!(GLenum(GL_PIXEL_UNPACK_BUFFER), 0)
                epoxy_glDeleteBuffers!(1, &unpackBuffer)
                let refusedAt = ContinuousClock.now
                let failed = renderer.lastFrame
                expect((try? refused.get()) != nil && failed.failedImages == 1 && renderer.imageTextureCount == 0
                        && renderer.refusedUploadCount == 1 && PaneGLRenderer.reservedImageBytes == 0,
                    "a refused upload draws the frame without the image, and keeps no texture and no pixels "
                        + "(threw: \((try? refused.get()) == nil), failed \(failed.failedImages))")
                if let image = try? refused.get() {
                    probe(image, "refused image draws nothing", at: (250, 160), Self.clear)
                }
                try draw(refusedFrame, in: target)
                expect(renderer.lastFrame.failedImages == 1 && renderer.lastFrame.requestedDecodes == 0,
                    "a refused image is not tried again in the very next frame")
                // The retry's own frame, asked for when its backoff is up.
                awaitImageReady { [self] target in
                    let waited = ContinuousClock.now - refusedAt
                    try draw(refusedFrame, in: target)
                    expect(renderer.lastFrame.requestedDecodes == 1 && waited >= .milliseconds(200),
                        "after its backoff the image is decoded again (\(waited))")
                    try settle(refusedFrame, in: target) { [self] image, settled in
                        expect(settled.uploaded == 1 && renderer.refusedUploadCount == 0,
                            "and uploads now that the driver accepts it")
                        probe(image, "the image, uploaded once the driver accepts it", at: (250, 160), Self.cyan)
                        advance(to: .imagesOverBudget)
                    }
                }
            }

        case .imagesOverBudget:
            // 40 bytes holds two of these 16-byte images, not three; images
            // being decoded hold their share from the start.
            let images = SurfaceImages(
                belowText: [],
                aboveText: [
                    ImageFixtures.placement(ImageFixtures.cyan, id: 6, 240, 150, 40, 40),
                    ImageFixtures.placement(ImageFixtures.quadrants, id: 2, 320, 150, 40, 40),
                    ImageFixtures.placement(ImageFixtures.yellow, id: 4, 300, 240, 40, 40),
                ],
                clip: imageClip(target))
            let budgetFrame = frame([], target, images: images)
            let budget = PaneGLRenderer.imageTextureBudget
            PaneGLRenderer.imageTextureBudget = 40
            try draw(budgetFrame, in: target)
            let first = renderer.lastFrame
            expect(first.imagesOverBudget == 1 && first.requestedDecodes == 1 && first.drawnImages == 1
                    && PaneGLRenderer.reservedImageBytes == 16,
                "the image past the budget, counting the one being decoded, is not even decoded "
                    + "(over \(first.imagesOverBudget), requested \(first.requestedDecodes), "
                    + "\(PaneGLRenderer.reservedImageBytes) reserved)")
            try settle(budgetFrame, in: target) { [self] image, _ in
                let stats = renderer.lastFrame
                expect(stats.imagesOverBudget == 1 && stats.drawnImages == 2 && PaneGLRenderer.residentImageBytes == 32,
                    "the image past the budget is left out, the others drawn "
                        + "(over \(stats.imagesOverBudget), drawn \(stats.drawnImages), "
                        + "\(PaneGLRenderer.residentImageBytes) bytes)")
                probe(image, "image within the budget", at: (245, 155), Self.cyan)
                probe(image, "image past the budget draws nothing", at: (320, 260), Self.clear)
                PaneGLRenderer.imageTextureBudget = budget
                try settle(budgetFrame, in: target) { [self] after, settled in
                    expect(settled.uploaded == 1 && renderer.lastFrame.imagesOverBudget == 0,
                        "with room again, the image left out is decoded and uploaded")
                    probe(after, "image uploaded once there is room", at: (320, 260), Self.yellow)
                    advance(to: .imagesCapped)
                }
            }

        case .imagesCapped:
            // 1,500 one-point placements of one image, row after row: the
            // last 1,024 are drawn, the first 476 left out.
            let count = 1_500
            let placements = (0..<count).map { index in
                ImageFixtures.placement(
                    ImageFixtures.yellow, id: 4, 240 + Float(index % 50), 150 + Float(index / 50), 1, 1)
            }
            let capped = frame([], target, images: SurfaceImages(
                belowText: [], aboveText: placements, clip: imageClip(target)))
            let clock = ContinuousClock()
            var image: Readback?
            let elapsed = try clock.measure { image = try drawAndRead(capped, in: target) }
            let stats = renderer.lastFrame
            expect(stats.drawnImages == PaneGLRenderer.maximumImagePlacements
                    && stats.placementsOverCap == count - PaneGLRenderer.maximumImagePlacements,
                "a frame of \(count) placements draws \(PaneGLRenderer.maximumImagePlacements) "
                    + "(drawn \(stats.drawnImages), left out \(stats.placementsOverCap), "
                    + "\(String(format: "%.3f", elapsed.milliseconds)) ms)")
            if let image {
                probe(image, "the first placements, left out", at: (240.5, 150.5), Self.clear)
                probe(image, "the last placement, on top, drawn", at: (289.5, 179.5), Self.yellow)
            }
            advance(to: .imagesDeleted)

        case .imagesDeleted:
            // The images deleted: every texture freed, and not a pixel of
            // them left behind.
            let held = renderer.imageTextureCount
            let image = try drawAndRead(frame(layeredInstances(target), target), in: target)
            let stats = renderer.lastFrame
            expect(held > 0 && stats.freedImageTextures == held && renderer.imageTextureCount == 0
                    && PaneGLRenderer.residentImageBytes == 0,
                "a frame without images frees every texture (freed \(stats.freedImageTextures) of \(held), "
                    + "\(PaneGLRenderer.residentImageBytes) bytes left)")
            probe(image, "where the image below the text was", at: (250, 160), Self.clear)
            probe(image, "the glyph the image above covered", at: (width - 73, 157), Self.blue)
            probe(image, "the cell background", at: (310, 220), Self.green)
            probe(image, "where the image above the text was", at: (width - 15, 160), Self.clear)
            advance(to: .imagesReleased)

        case .imagesReleased:
            // What a pane's close does: textures deleted at once, a decode
            // under way dropped — its result, when it comes, uploads nothing.
            let layered = frame(layeredInstances(target), target, images: layeredImages(target))
            try settle(layered, in: target) { [self] _, _ in
                let names = renderer.imageTextureNames
                let held = renderer.imageTextureCount
                renderer.releaseImages()
                expect(held == 3 && renderer.imageTextureCount == 0 && PaneGLRenderer.residentImageBytes == 0
                        && names.allSatisfy { epoxy_glIsTexture!($0) == 0 },
                    "releasing the images deletes every texture (\(held) held, "
                        + "\(PaneGLRenderer.residentImageBytes) bytes left)")
                let pending = frame([], target, images: SurfaceImages(
                    belowText: [], aboveText: [ImageFixtures.placement(ImageFixtures.cyan, id: 9, 240, 150, 40, 40)],
                    clip: imageClip(target)))
                try draw(pending, in: target)
                let asked = renderer.pendingImageCount
                renderer.releaseImages()
                expect(asked == 1 && renderer.pendingImageCount == 0 && PaneGLRenderer.reservedImageBytes == 0,
                    "and drops a decode under way, with its share of the budget (\(asked) pending)")
                // Long enough for the dropped decode to have finished.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
                    expect(renderer.imageTextureCount == 0 && renderer.pendingImageCount == 0
                            && PaneGLRenderer.reservedImageBytes == 0,
                        "whose result, when it ends, is thrown away")
                    advance(to: .performance)
                }
                awaitingSetup = true
            }

        default:
            break
        }
    }

    // MARK: - Frames

    private func frame(
        _ instances: [CellInstance], _ target: Target, images: SurfaceImages = .none
    ) -> SurfaceFrame {
        SurfaceFrame(instances: instances, clearColor: Self.clearColor, viewportSize: target.points, images: images)
    }

    /// The grown atlas's frame, with one image in a corner no glyph uses.
    private func grownFrame(_ target: Target) -> SurfaceFrame {
        frame(grown, target, images: SurfaceImages(
            belowText: [], aboveText: [ImageFixtures.placement(ImageFixtures.cyan, id: 1, 330, 240, 40, 40)],
            clip: CGRect(origin: .zero, size: target.points)))
    }

    private func draw(_ frame: SurfaceFrame, in target: Target) throws {
        try renderer.draw(frame, atlas: atlas, pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight)
        lastFrame = frame
    }

    /// Draws a frame the renderer must refuse, and records whether it did.
    private func expectDrawFails(_ frame: SurfaceFrame, in target: Target, _ cause: String) {
        do {
            try renderer.draw(frame, atlas: atlas, pixelWidth: target.pixelWidth, pixelHeight: target.pixelHeight)
            fail("draw with \(cause) succeeded")
        } catch {
            expect(true, "draw with \(cause) throws: \(error)")
        }
    }

    private func drawAndRead(_ frame: SurfaceFrame, in target: Target) throws -> Readback {
        try draw(frame, in: target)
        return Readback(width: target.pixelWidth, height: target.pixelHeight, scale: target.scale)
    }

    /// Texel blocks at known places, every value chosen so a wrong channel
    /// order, a missing un-premultiply or a flipped v shows as a wrong colour.
    private func paintAtlas() {
        // Coverage quadrants, 8×8 each: top-left full, top-right half,
        // bottom-left "black at full coverage" (a tinted glyph must ignore
        // RGB), bottom-right empty.
        atlas.fill(x: 0, y: 0, width: 8, height: 8, bgra: (255, 255, 255, 255))
        atlas.fill(x: 8, y: 0, width: 8, height: 8, bgra: (128, 128, 128, 128))
        atlas.fill(x: 0, y: 8, width: 8, height: 8, bgra: (0, 0, 0, 255))
        // A colour glyph: left half is straight (1, 0, 0.5) at alpha 128,
        // premultiplied; right half opaque green.
        atlas.fill(x: 16, y: 0, width: 8, height: 16, bgra: (64, 0, 128, 128))
        atlas.fill(x: 24, y: 0, width: 8, height: 16, bgra: (0, 255, 0, 255))
    }

    private func uv(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> (SIMD2<Float>, SIMD2<Float>) {
        let dimension = Float(atlas.dimension)
        return (SIMD2(Float(x), Float(y)) / dimension, SIMD2(Float(width), Float(height)) / dimension)
    }

    private func solid(_ x: Float, _ y: Float, _ width: Float, _ height: Float, _ color: RGB, alpha: Float = 1) -> CellInstance {
        CellInstance(
            origin: SIMD2(x, y), size: SIMD2(width, height),
            color: SIMD4(Float(color.x), Float(color.y), Float(color.z), alpha), kind: .solid)
    }

    private func textured(
        _ kind: CellInstance.Kind, _ x: Float, _ y: Float, _ width: Float, _ height: Float,
        texels: (Int, Int, Int, Int), color: SIMD4<Float>
    ) -> CellInstance {
        let (origin, size) = uv(texels.0, texels.1, texels.2, texels.3)
        return CellInstance(
            origin: SIMD2(x, y), size: SIMD2(width, height), color: color,
            uvOrigin: origin, uvSize: size, kind: kind)
    }

    private func compositeInstances() -> [CellInstance] {
        [
            solid(10, 10, 40, 40, Self.red),
            solid(30, 30, 40, 40, Self.green),
            solid(100, 10, 40, 40, Self.blue),
            solid(120, 10, 40, 40, Self.white, alpha: 0.5),
            solid(200, 10, 40, 40, Self.yellow),
            textured(.glyph, 10, 100, 32, 32, texels: (0, 0, 16, 16), color: SIMD4(1, 0.5, 0, 1)),
            textured(.glyph, 50, 100, 16, 16, texels: (0, 0, 8, 8), color: SIMD4(0, 1, 1, 0.5)),
            // Its colour must be ignored.
            textured(.colorGlyph, 100, 100, 32, 32, texels: (16, 0, 16, 16), color: SIMD4(0, 0, 1, 0.1)),
        ]
    }

    private func dirtyProbeInstances() -> [CellInstance] {
        [
            textured(.glyph, 10, 180, 32, 16, texels: (0, 32, 16, 8), color: SIMD4(1, 0.5, 0, 1)),
            textured(.glyph, 60, 180, 32, 16, texels: (0, 48, 16, 8), color: SIMD4(1, 0.5, 0, 1)),
        ]
    }

    private func failedUploadProbeInstances() -> [CellInstance] {
        [textured(.glyph, 10, 220, 32, 16, texels: (0, 56, 16, 8), color: SIMD4(1, 0.5, 0, 1))]
    }

    private func refusedUploadProbeInstances() -> [CellInstance] {
        [textured(.glyph, 10, 260, 32, 16, texels: (32, 40, 16, 8), color: SIMD4(1, 0.5, 0, 1))]
    }

    /// UVs recomputed against the grown atlas, as an instance builder does
    /// when the atlas generation moves.
    private func grownInstances() -> [CellInstance] {
        [
            textured(.glyph, 10, 100, 32, 32, texels: (0, 0, 16, 16), color: SIMD4(1, 0.5, 0, 1)),
            textured(.colorGlyph, 100, 100, 32, 32, texels: (96, 96, 16, 16), color: SIMD4(0, 0, 0, 1)),
            textured(.glyph, 10, 180, 32, 16, texels: (0, 32, 16, 8), color: SIMD4(1, 0.5, 0, 1)),
            textured(.glyph, 60, 180, 32, 16, texels: (0, 48, 16, 8), color: SIMD4(1, 0.5, 0, 1)),
        ]
    }

    private func gridInstances(variant: Int) -> [CellInstance] {
        var instances: [CellInstance] = []
        instances.reserveCapacity(Self.gridColumns * Self.gridRows * 2)
        let palette: [RGB] = [Self.clear, Self.blue, Self.green, Self.red, Self.magenta, Self.cyan, Self.yellow]
        let (glyphOrigin, glyphSize) = uv(0, 0, 8, 8)
        let (colorOrigin, colorSize) = uv(16, 0, 16, 16)
        for row in 0..<Self.gridRows {
            for column in 0..<Self.gridColumns {
                let x = 10 + Float(column) * 8
                let y = 8 + Float(row) * 16
                instances.append(solid(x, y, 8, 16, palette[(row + column + variant) % palette.count]))
                let isColor = (row * Self.gridColumns + column) % 10 == 0
                instances.append(CellInstance(
                    origin: SIMD2(x + 1, y + 2), size: SIMD2(6, 12), color: SIMD4(1, 1, 1, 1),
                    uvOrigin: isColor ? colorOrigin : glyphOrigin, uvSize: isColor ? colorSize : glyphSize,
                    kind: isColor ? .colorGlyph : .glyph))
            }
        }
        return instances
    }

    // MARK: - Judging

    private func judgeComposite(_ image: Readback) {
        probe(image, "clear colour", at: (5, 5), Self.clear)
        probe(image, "first solid", at: (15, 15), Self.red)
        probe(image, "first solid, right part", at: (45, 15), Self.red)
        probe(image, "first solid, bottom part", at: (15, 45), Self.red)
        probe(image, "later solid drawn over earlier", at: (40, 40), Self.green)
        probe(image, "later solid alone", at: (65, 65), Self.green)
        probe(image, "beside both solids", at: (60, 15), Self.clear)
        probe(image, "left edge, outside", at: (9.75, 20), Self.clear)
        probe(image, "left edge, inside", at: (10.25, 20), Self.red)
        probe(image, "right edge, inside", at: (49.75, 20), Self.red)
        probe(image, "right edge, outside", at: (50.25, 20), Self.clear)

        probe(image, "opaque blue", at: (110, 20), Self.blue)
        probe(image, "half-alpha white over blue", at: (130, 20), mix(Self.white, 0.5, over: Self.blue))
        probe(image, "half-alpha white over clear (alpha stays opaque)", at: (150, 20),
            mix(Self.white, 0.5, over: Self.clear))
        probe(image, "yellow solid", at: (220, 30), Self.yellow)

        probe(image, "tinted glyph, full coverage", at: (18, 108), Self.orange)
        probe(image, "tinted glyph, half coverage", at: (34, 108), mix(Self.orange, 128.0 / 255, over: Self.clear))
        probe(image, "tinted glyph ignores atlas RGB", at: (18, 124), Self.orange)
        probe(image, "tinted glyph, no coverage", at: (34, 124), Self.clear)
        probe(image, "tinted glyph, half-alpha tint", at: (58, 108), mix(Self.cyan, 0.5, over: Self.clear))

        probe(image, "colour glyph, premultiplied half alpha", at: (108, 116),
            mix(RGB(1, 0, 0.5), 128.0 / 255, over: Self.clear))
        probe(image, "colour glyph, opaque, ignores instance colour", at: (124, 116), Self.green)
    }

    private func judgeGrown(_ image: Readback, label: String) {
        probe(image, "\(label): old texels at new UVs", at: (18, 108), Self.orange)
        probe(image, "\(label): old empty texels", at: (34, 124), Self.clear)
        probe(image, "\(label): texels in the grown area", at: (116, 116), Self.magenta)
        probe(image, "\(label): dirty-row region", at: (26, 188), Self.orange)
        probe(image, "\(label): formerly unreported region, now uploaded", at: (76, 188), Self.orange)
        probe(image, "\(label): image", at: (350, 260), Self.cyan)
    }

    private func mix(_ source: RGB, _ alpha: Double, over destination: RGB) -> RGB {
        source * alpha + destination * (1 - alpha)
    }

    /// Compares the device pixel under a point (in points, y down) with the
    /// expected colour, allowing two steps of 8-bit rounding, and requires
    /// the framebuffer to have stayed opaque.
    private func probe(_ image: Readback, _ label: String, at point: (Double, Double), _ expected: RGB) {
        guard let pixel = image.pixel(x: point.0, y: point.1) else {
            return fail("\(label): (\(point.0), \(point.1)) is outside the framebuffer")
        }
        let want = SIMD3<Int>(
            Int((expected.x * 255).rounded()), Int((expected.y * 255).rounded()),
            Int((expected.z * 255).rounded()))
        let got = SIMD3<Int>(Int(pixel.x), Int(pixel.y), Int(pixel.z))
        let difference = got &- want
        let close = [difference.x, difference.y, difference.z].allSatisfy { abs($0) <= 2 }
        let opaque = pixel.w == 255
        let detail = "\(label) at (\(point.0), \(point.1)) pt: got \(got.x),\(got.y),\(got.z),\(pixel.w) "
            + "want \(want.x),\(want.y),\(want.z),255"
        expect(close && opaque, detail)
    }

    private func expect(_ condition: Bool, _ label: String) { report.expect(condition, label) }
    private func fail(_ message: String) { report.fail(message) }
}

/// The bound framebuffer as `glReadPixels` returns it: RGBA, bottom row first.
struct Readback {
    let width: Int
    let height: Int
    let scale: Int
    let rgba: [UInt8]

    /// Reads whatever framebuffer is bound — inside `render`, the area's.
    init(width: Int, height: Int, scale: Int) {
        self.width = width
        self.height = height
        self.scale = scale
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        epoxy_glPixelStorei!(GLenum(GL_PACK_ALIGNMENT), 1)
        rgba.withUnsafeMutableBytes { bytes in
            epoxy_glReadPixels!(
                0, 0, GLsizei(width), GLsizei(height), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE),
                bytes.baseAddress)
        }
        // GdkGLTexture's download path reads with GL's default pack state.
        epoxy_glPixelStorei!(GLenum(GL_PACK_ALIGNMENT), 4)
        self.rgba = rgba
    }

    /// The device pixel covering a point given in points, y down.
    func pixel(x: Double, y: Double) -> SIMD4<UInt8>? {
        let column = Int((x * Double(scale)).rounded(.down))
        let row = Int((y * Double(scale)).rounded(.down))
        guard column >= 0, column < width, row >= 0, row < height else { return nil }
        let index = ((height - 1 - row) * width + column) * 4
        return SIMD4(rgba[index], rgba[index + 1], rgba[index + 2], rgba[index + 3])
    }

    /// GL rows run bottom-up in RGBA; Cairo's ARGB32 is top-down BGRA.
    func writePNG(to path: String) {
        let surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, Int32(width), Int32(height))
        defer { cairo_surface_destroy(surface) }
        let stride = Int(cairo_image_surface_get_stride(surface))
        guard let data = cairo_image_surface_get_data(surface) else { return }
        for row in 0..<height {
            let source = (height - 1 - row) * width * 4
            for column in 0..<width {
                let from = source + column * 4
                let to = row * stride + column * 4
                data[to] = rgba[from + 2]
                data[to + 1] = rgba[from + 1]
                data[to + 2] = rgba[from]
                data[to + 3] = 255
            }
        }
        cairo_surface_mark_dirty(surface)
        let result = cairo_surface_write_to_png(surface, path)
        print("[check] wrote \(path): \(result == CAIRO_STATUS_SUCCESS ? "ok" : "failed")")
    }
}

private extension Duration {
    var milliseconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }
}
