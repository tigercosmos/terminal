//
//  PaneGLRenderer.swift
//  TerminalLinux
//

import CGtk
import Foundation
import TerminalSurface

/// Draws a `SurfaceFrame` with OpenGL: the drawing half of the macOS
/// `TerminalMetalRenderer`.
///
/// One instanced draw call covers a frame. Quad corners are generated in the
/// vertex shader from `gl_VertexID`, so the only geometry uploaded is the
/// per-instance array, read straight out of `[CellInstance]` with offsets and
/// stride from `MemoryLayout`.
///
/// Every method expects the GL context it was prepared in to be current, and
/// runs on the main thread, where GTK emits `GtkGLArea`'s signals. The
/// renderer never binds a framebuffer: it draws into whichever one is bound
/// when `draw` is called — in a `GtkGLArea`, the area's own framebuffer object,
/// not framebuffer 0.
///
/// GL state. GTK 4.6 gives each `GtkGLArea` a context of its own that shares
/// only object names with GSK's renderer, so nothing set here can disturb how
/// GTK composites. What GTK's own code in the area's context relies on is
/// that no pixel-unpack buffer is bound and the pixel-store state is GL's
/// default (it allocates its render texture with `glTexImage2D(…, NULL)`, and
/// `GdkGLTexture` downloads with `glReadPixels`/`glGetTexImage`), which this
/// renderer never changes. Bindings, blending and the program it does change
/// are returned to GL's defaults at the end of every `draw`. The viewport is
/// left at the framebuffer's size, which is what GTK's own `resize` handler
/// sets; the scissor box is left where the last image clip put it, with the
/// scissor test off again, which is all GL's default means for it.
///
/// Kitty images are drawn the macOS renderer's way: one texture per image and
/// generation, deleted the first frame it is gone from, each placement one
/// quad sampling it. Unlike macOS, an image is not decoded inside the frame
/// that first shows it: the decode runs on `PaneImageDecodeQueue`'s worker,
/// that frame and any before the decode ends draw the cells beneath the
/// placement, and `onImageReady` asks for the frame that uploads it. A frame
/// draws at most `maximumImagePlacements` placements.
///
/// Textures are deleted, never only forgotten, whenever a context that can
/// reach them is current: GTK's contexts on a display share one object
/// namespace, so the textures a renderer could not delete — its own context
/// unusable — are deleted by the next renderer on that display to draw, or,
/// with none left prepared there, through a context made for it; they count
/// against the budget until then, or until the display closes.
public final class PaneGLRenderer {
    /// What the current context turned out to be. Set by `prepare`.
    public struct ContextInfo: Sendable {
        public let isES: Bool
        /// `epoxy_gl_version()`'s encoding: 32 for 3.2.
        public let version: Int
        /// Where per-instance attributes come from: core 3.3 or GLES 3.0, or
        /// `GL_ARB_instanced_arrays` on a 3.2 core context.
        public let instancing: String
        public let maxTextureSize: Int
        public let vendor: String
        public let renderer: String
        public let versionString: String
    }

    /// The framebuffer the first frame after `prepare` was drawn into.
    public struct FramebufferInfo: Sendable {
        /// The bound draw framebuffer: nonzero inside a `GtkGLArea`.
        public let binding: Int
        /// Whether its colour attachment stores sRGB-encoded values, in which
        /// case GL would convert every write.
        public let isSRGBEncoded: Bool
        /// Whether `GL_FRAMEBUFFER_SRGB` is enabled; desktop GL only.
        public let srgbWritesEnabled: Bool
    }

    /// What the last `draw` did, for checks and diagnostics.
    public struct FrameStatistics: Equatable, Sendable {
        public var instanceCount = 0
        /// Zero when the instance array was the one already on the GPU.
        public var uploadedInstanceBytes = 0
        /// The atlas rows sent to the texture; the whole atlas after an
        /// allocation.
        public var uploadedAtlasRows: Range<Int>?
        /// Whether the atlas texture was (re)allocated this frame.
        public var allocatedAtlasTexture = false
        /// Kitty placements drawn, below and above the text.
        public var drawnImages = 0
        /// Placements the frame carried past `maximumImagePlacements`, and
        /// so left out.
        public var placementsOverCap = 0
        /// Images uploaded this frame, each decoded since an earlier one.
        public var uploadedImages = 0
        /// Decodes asked for this frame.
        public var requestedDecodes = 0
        /// Placements not drawn because their image is still being decoded.
        public var decodingImages = 0
        /// Textures deleted this frame because their image left the frame.
        public var freedImageTextures = 0
        /// Objects other renderers could not delete, deleted this frame.
        public var deletedOrphans = 0
        /// Placements not drawn because their image would not decode — tried
        /// once while it stays in the frames — or would not upload, which is
        /// tried again after a backoff, a few times at most.
        public var failedImages = 0
        /// Placements not drawn because their image would take the image
        /// textures past `imageTextureBudget`; tried again every frame.
        public var imagesOverBudget = 0
    }

    /// What every renderer in the process may keep in Kitty image textures,
    /// in bytes of RGBA texels: 256 MiB. Textures live only while their image
    /// is in a pane's frame, so this bounds what is on screen at once, not
    /// what programs have stored — the bridge bounds that. An image that
    /// would go past it is not drawn, its cells showing what is beneath, until
    /// other images leave the screen; the check costs a PNG header read per
    /// frame, never a decode. Images being decoded, and decoded but not yet
    /// uploaded, hold their share of it from the moment they are asked for.
    public static var imageTextureBudget = 256 << 20
    /// Bytes in Kitty image textures across every renderer in the process,
    /// textures given up by a renderer that could not delete them included.
    public private(set) static var residentImageBytes = 0
    /// Bytes of the budget held for images being decoded or waiting to be
    /// uploaded, across every renderer.
    public private(set) static var reservedImageBytes = 0
    /// The largest image decoded, in bytes of RGBA: 64 MiB — 4096 × 4096,
    /// an 8K image is past it. The bridge stores images up to 128 MiB of
    /// pixels, and macOS draws any of those; here one at the ceiling costs
    /// its decode 128 MiB on the way (`PaneImageDecodeQueue`) and its
    /// texture 64 MiB, and an image past it is not drawn.
    public static let maximumImageBytes = 64 << 20
    /// The most Kitty placements one frame draws: `SurfaceImageCap`'s,
    /// one draw call each. Programs place images without limit, and macOS
    /// draws them all; the layout already keeps only this many
    /// (`KittyImageLayout`), and a frame built some other way that carries
    /// more is cut by the same rule — the last in draw order, the ones on
    /// top.
    public static let maximumImagePlacements = SurfaceImageCap.maximumPlacements

    /// GL objects a renderer let go of without deleting them. See `abandon`.
    private struct Orphans {
        var textures: [GLuint] = []
        var buffers: [GLuint] = []
        var programs: [GLuint] = []
        /// Image texture bytes among `textures`, still in
        /// `residentImageBytes` until they are deleted.
        var imageBytes = 0
        var count: Int { textures.count + buffers.count + programs.count }
    }

    /// The object namespace every GL context of one display shares — GTK
    /// 4.6 makes each share with that display's own context, made once and
    /// kept for the display's life — with what renderers gave up in it and
    /// how many renderers are prepared in it now.
    private final class ShareGroup {
        let display: OpaquePointer
        var orphans = Orphans()
        /// Renderers prepared in one of the display's contexts and not yet
        /// released, abandoned or dropped: the realized panes. While there
        /// is one, it deletes the orphans when it next prepares or draws.
        var prepared = 0
        /// The display was closed: its contexts are gone, and the driver
        /// freed whatever their namespace held.
        var isClosed = false
        var isCollectionScheduled = false

        init(display: OpaquePointer) {
            self.display = display
        }
    }
    /// By the display's address; a closed display's group leaves it.
    private static var shareGroups: [Int: ShareGroup] = [:]
    /// Objects waiting, across every display, for a context to delete them.
    public static var orphanedObjectCount: Int { shareGroups.values.reduce(0) { $0 + $1.orphans.count } }
    /// Moves on whenever image textures are deleted anywhere in the process:
    /// an upload that failed may succeed now that memory was freed.
    private static var imageMemoryFreedEvents = 0

    public private(set) var contextInfo: ContextInfo?
    public private(set) var framebufferInfo: FramebufferInfo?
    public private(set) var lastFrame = FrameStatistics()
    /// The atlas texture's current side, in texels; zero before the first
    /// upload.
    public private(set) var atlasTextureDimension = 0

    /// Whether `draw` checks `glGetError` after every frame and throws on an
    /// error. On by default in debug builds only: with NVIDIA's threaded
    /// optimization `glGetError` waits for the driver thread, which is a
    /// stall a release build should not pay every frame.
    public var validatesFrames: Bool = {
        #if DEBUG
        true
        #else
        false
        #endif
    }()

    public var isPrepared: Bool { program != 0 }

    private var program: GLuint = 0
    private var vertexArray: GLuint = 0
    private var instanceBuffer: GLuint = 0
    /// Bytes of storage behind `instanceBuffer`; only ever grows.
    private var instanceCapacity = 0
    private var atlasTexture: GLuint = 0
    private var viewportLocation: GLint = -1
    private var translationLocation: GLint = -1

    /// Kitty images draw from a vertex array of their own, whose attributes
    /// are pointed at one instance at a time: each image binds its own
    /// texture, and GL 3.2 has no base instance to start a draw part-way into
    /// an array.
    private var imageVertexArray: GLuint = 0
    private var imageBuffer: GLuint = 0
    private var imageBufferCapacity = 0
    private struct ImageTexture {
        let name: GLuint
        let bytes: Int
    }
    /// One texture per image and generation, as on macOS: uploaded once,
    /// deleted as soon as a frame no longer shows the image.
    private var imageTextures: [SurfaceImageKey: ImageTexture] = [:]
    /// Images that would not decode, kept while they stay in the frames so
    /// a broken one costs one attempt rather than one per frame.
    private var failedImageKeys: Set<SurfaceImageKey> = []
    /// Decodes asked for and not finished, each holding `bytes` of the
    /// budget.
    private var decodeRequests: [SurfaceImageKey: (ticket: PaneImageDecodeQueue.Ticket, bytes: Int)] = [:]
    /// Decoded images the next frame uploads, still holding their bytes.
    private var readyImages: [SurfaceImageKey: PaneImageDecoder.Image] = [:]
    /// Images whose upload the driver refused — `GL_OUT_OF_MEMORY`, most
    /// likely — and when to try again.
    private var uploadFailures: [SurfaceImageKey: UploadFailure] = [:]
    /// The namespace of the display whose contexts share this renderer's
    /// objects: set by `prepare` from the current context.
    private var shareGroup: ShareGroup?
    /// Whether this renderer counts in `shareGroup.prepared`.
    private var isCountedPrepared = false
    private let decodeQueue: PaneImageDecodeQueue

    /// Called on the main actor when a decode ends, or a refused upload may
    /// be tried again: the image needs a frame to be uploaded in. The pane
    /// asks for one.
    public var onImageReady: (@MainActor () -> Void)?

    /// The textures this renderer holds, and their bytes.
    public var imageTextureCount: Int { imageTextures.count }
    public var imageTextureBytes: Int { imageTextures.values.reduce(0) { $0 + $1.bytes } }
    /// The texture names, for a check that the driver really deleted them.
    public var imageTextureNames: [GLuint] { imageTextures.values.map(\.name) }
    /// Images asked to be decoded, or decoded and not yet uploaded.
    public var pendingImageCount: Int { decodeRequests.count + readyImages.count }
    /// Images whose refused upload is waiting for its next attempt.
    public var refusedUploadCount: Int { uploadFailures.count }

    private struct UploadFailure {
        var attempts: Int
        var lastAttempt: ContinuousClock.Instant
        /// `imageMemoryFreedEvents` when it failed.
        var freedMark: Int

        /// Each attempt waits twice as long as the one before, from a
        /// quarter second; textures freed anywhere since bring it forward,
        /// but never to less than a tenth of a second. Five attempts at
        /// most while the image stays in the frames: one that comes back
        /// after leaving them starts over.
        func allowsRetry(at now: ContinuousClock.Instant) -> Bool {
            guard attempts < PaneGLRenderer.maximumUploadAttempts else { return false }
            if now >= lastAttempt + Self.backoff(after: attempts) { return true }
            return freedMark != PaneGLRenderer.imageMemoryFreedEvents
                && now >= lastAttempt + PaneGLRenderer.minimumRetryInterval
        }

        static func backoff(after attempts: Int) -> Duration {
            .milliseconds(250 << min(max(attempts - 1, 0), 8))
        }
    }

    static let maximumUploadAttempts = 5
    static let minimumRetryInterval = Duration.milliseconds(100)

    /// The atlas whose pixels are in the texture. Weak so the renderer never
    /// keeps a replaced atlas alive; a different atlas means a full upload,
    /// since its dirty rows describe only its own history.
    private weak var uploadedAtlas: AnyObject?
    /// The array last copied into `instanceBuffer`, kept so a frame that
    /// carries the very same array — a smooth-scroll frame that only moved
    /// `translation` — skips the copy. Holding it is what makes the identity
    /// test sound: while this reference lives, the storage cannot be mutated
    /// in place, so equal storage means equal contents.
    private var uploadedInstances: [CellInstance] = []

    /// - Parameter decodeQueue: where images are decoded; the process's
    ///   shared queue unless a test brings its own.
    init(decodeQueue: PaneImageDecodeQueue) {
        self.decodeQueue = decodeQueue
    }

    public convenience init() {
        self.init(decodeQueue: .shared)
    }

    /// A renderer dropped without `release` — its area destroyed unrealized —
    /// must neither keep holding a share of the process's image budget nor
    /// leave its objects in the namespace with nobody to delete them: they
    /// go to the next renderer on its display, as in `abandon`.
    isolated deinit {
        dropImageWork()
        orphanObjects()
        uncountPrepared()
    }

    // MARK: - Lifetime

    /// Creates the program, the instance buffer and its vertex array, and the
    /// atlas texture in the current context. Call from `GtkGLArea::realize`
    /// after `gtk_gl_area_make_current`.
    ///
    /// Calling it again — a realize after a context was lost — first gives
    /// up the old objects as `abandon` does. Objects other renderers gave up
    /// on this context's display are deleted here, this one's own included.
    public func prepare() throws {
        if isPrepared || atlasTexture != 0 || instanceBuffer != 0 || !imageTextures.isEmpty {
            abandon()
        }
        drainErrors()
        shareGroup = Self.currentShareGroup()
        do {
            try createObjects()
        } catch {
            release()
            throw error
        }
        if let shareGroup {
            shareGroup.prepared += 1
            isCountedPrepared = true
        }
        deleteOrphans()
    }

    /// Deletes every GL object. The context `prepare` ran in must be current;
    /// call from `GtkGLArea::unrealize` after `gtk_gl_area_make_current`
    /// succeeds.
    public func release() {
        if atlasTexture != 0 { epoxy_glDeleteTextures!(1, &atlasTexture) }
        if instanceBuffer != 0 { epoxy_glDeleteBuffers!(1, &instanceBuffer) }
        if vertexArray != 0 { epoxy_glDeleteVertexArrays!(1, &vertexArray) }
        if imageBuffer != 0 { epoxy_glDeleteBuffers!(1, &imageBuffer) }
        if imageVertexArray != 0 { epoxy_glDeleteVertexArrays!(1, &imageVertexArray) }
        if program != 0 { epoxy_glDeleteProgram!(program) }
        releaseImages()
        deleteOrphans()
        forgetObjects()
    }

    /// Deletes every image texture and drops every decode, leaving the rest
    /// prepared: for a pane whose session has ended, so a dead pane left
    /// open holds none of the process's image budget. The context `prepare`
    /// ran in must be current. A later frame that shows images starts their
    /// decodes again.
    public func releaseImages() {
        var names = imageTextures.values.map(\.name)
        if !names.isEmpty {
            epoxy_glDeleteTextures!(GLsizei(names.count), &names)
            Self.residentImageBytes -= imageTextureBytes
            Self.imageMemoryFreedEvents += 1
        }
        imageTextures = [:]
        dropImageWork()
    }

    /// Lets go of every GL object without a single GL call, for a context
    /// that cannot be made current; `prepare` starts from nothing
    /// afterwards. Nothing is merely forgotten: the area's context shares
    /// its object namespace with every other GTK context on the display,
    /// which keeps the objects alive after this context is gone, so the
    /// textures, buffers and program go to the next renderer on the display
    /// to draw or prepare, which deletes them — the image textures counting
    /// against the budget until it does. Vertex arrays are the one kind no
    /// other context can reach; they go with this one.
    ///
    /// When no renderer is left prepared on the display to do that — the
    /// last pane gone, the window left with panels only — they are deleted
    /// once this turn of the main loop is over, through a context of the
    /// display's own made for it (`collectOrphans`); and when the display
    /// closes, they are given up with it (`displayClosed`).
    ///
    /// The display stands for the namespace because GTK 4.6 makes every GL
    /// context of a display share with that display's own, made once and
    /// kept for the display's life. A context GDK did not make has no
    /// display to go by: its objects are forgotten, and their bytes leave
    /// the budget, as before.
    public func abandon() {
        dropImageWork()
        orphanObjects()
        forgetObjects()
    }

    /// Drops decodes asked for and images decoded, returning their share of
    /// the budget; forgets which images failed, so each is tried afresh.
    private func dropImageWork() {
        for request in decodeRequests.values {
            decodeQueue.cancel(request.ticket)
            Self.reservedImageBytes -= request.bytes
        }
        decodeRequests = [:]
        for image in readyImages.values { Self.reservedImageBytes -= image.rgba.count }
        readyImages = [:]
        failedImageKeys = []
        uploadFailures = [:]
    }

    /// Hands this renderer's objects to its display's orphans, for whichever
    /// renderer on the display next has a context current. On a display
    /// already closed they went with it.
    private func orphanObjects() {
        let imageNames = imageTextures.values.map(\.name)
        let imageBytes = imageTextureBytes
        imageTextures = [:]
        guard let shareGroup, !shareGroup.isClosed else {
            Self.residentImageBytes -= imageBytes
            return
        }
        shareGroup.orphans.textures += imageNames + (atlasTexture != 0 ? [atlasTexture] : [])
        shareGroup.orphans.buffers += [instanceBuffer, imageBuffer].filter { $0 != 0 }
        if program != 0 { shareGroup.orphans.programs.append(program) }
        shareGroup.orphans.imageBytes += imageBytes
    }

    /// Takes this renderer out of its display's prepared ones; the last to
    /// go leaves the display's orphans to `collectOrphans`.
    private func uncountPrepared() {
        guard isCountedPrepared, let shareGroup else { return }
        isCountedPrepared = false
        shareGroup.prepared -= 1
        Self.scheduleCollection(shareGroup)
    }

    /// Deletes what renderers on this context's display gave up. The
    /// context must be current.
    private func deleteOrphans() {
        guard let shareGroup, shareGroup.orphans.count > 0 else { return }
        var orphans = shareGroup.orphans
        shareGroup.orphans = Orphans()
        Self.delete(&orphans)
        lastFrame.deletedOrphans += orphans.count
    }

    /// Deletes `orphans` in the current context, whose namespace they are
    /// in, and takes their bytes off the budget.
    private static func delete(_ orphans: inout Orphans) {
        if !orphans.textures.isEmpty {
            epoxy_glDeleteTextures!(GLsizei(orphans.textures.count), &orphans.textures)
        }
        if !orphans.buffers.isEmpty {
            epoxy_glDeleteBuffers!(GLsizei(orphans.buffers.count), &orphans.buffers)
        }
        for program in orphans.programs { epoxy_glDeleteProgram!(program) }
        residentImageBytes -= orphans.imageBytes
        if orphans.imageBytes > 0 { imageMemoryFreedEvents += 1 }
    }

    /// Asks for `collectOrphans` once the main loop's current turn is over:
    /// never inside a GTK signal — an `unrealize` — whose context GTK
    /// expects to find current, and not at all if a renderer prepares on
    /// the display before then, which deletes them itself.
    private static func scheduleCollection(_ group: ShareGroup) {
        guard group.prepared == 0, group.orphans.count > 0, !group.isClosed, !group.isCollectionScheduled
        else { return }
        group.isCollectionScheduled = true
        DispatchQueue.main.async { collectOrphans(group) }
    }

    /// Deletes the orphans of a display no renderer is prepared on, through
    /// a GL context made from the display for the purpose — it shares the
    /// display's namespace as every GDK context does — and made current
    /// only for the deletion; the context current before is current again
    /// afterwards.
    ///
    /// If no such context can be made or made current — no GL left on the
    /// display — the objects are not deleted, but their bytes leave the
    /// budget all the same: the driver frees everything a namespace holds
    /// with the display's last context, and the budget is there to bound
    /// what can be held, which no frame of this process can add to them.
    private static func collectOrphans(_ group: ShareGroup) {
        group.isCollectionScheduled = false
        guard group.prepared == 0, group.orphans.count > 0, !group.isClosed else { return }
        var orphans = group.orphans
        group.orphans = Orphans()
        if !withContext(of: group.display, { delete(&orphans) }) {
            residentImageBytes -= orphans.imageBytes
            if orphans.imageBytes > 0 { imageMemoryFreedEvents += 1 }
        }
        collectedOrphanEvents += 1
    }

    /// How many times `collectOrphans` let go of a display's orphans, for
    /// the check.
    public private(set) static var collectedOrphanEvents = 0

    /// Runs `body` with a new context of `display` current, then makes the
    /// context that was current before current again. False, `body` not
    /// run, when no context could be made current.
    private static func withContext(of display: OpaquePointer, _ body: () -> Void) -> Bool {
        var error: UnsafeMutablePointer<GError>?
        guard let context = gdk_display_create_gl_context(display, &error) else {
            if let error { g_error_free(error) }
            return false
        }
        defer { g_object_unref(UnsafeMutableRawPointer(context)) }
        guard gdk_gl_context_realize(context, &error) != 0 else {
            if let error { g_error_free(error) }
            return false
        }
        // Held across the switch: being current is what kept it alive.
        let previous = gdk_gl_context_get_current()
        if let previous { g_object_ref(UnsafeMutableRawPointer(previous)) }
        defer {
            if let previous {
                gdk_gl_context_make_current(previous)
                g_object_unref(UnsafeMutableRawPointer(previous))
            } else {
                gdk_gl_context_clear_current()
            }
        }
        gdk_gl_context_make_current(context)
        guard gdk_gl_context_get_current() == context else { return false }
        body()
        return true
    }

    /// The namespace of the current GDK context's display; the first time
    /// a display is seen, its group is made and told of the display's
    /// closing.
    private static func currentShareGroup() -> ShareGroup? {
        guard let context = gdk_gl_context_get_current(), let display = gdk_gl_context_get_display(context)
        else { return nil }
        let key = Int(bitPattern: UnsafeRawPointer(display))
        if let group = shareGroups[key] { return group }
        let group = ShareGroup(display: display)
        shareGroups[key] = group
        g_signal_connect_data(
            UnsafeMutableRawPointer(display), "closed", unsafeBitCast(displayClosedThunk, to: GCallback.self),
            nil, nil, GConnectFlags(0)
        )
        return group
    }

    private static let displayClosedThunk: @convention(c) (OpaquePointer?, gboolean, gpointer?) -> Void = {
        display, _, _ in
        guard let display else { return }
        MainActor.assumeIsolated { PaneGLRenderer.displayClosed(display) }
    }

    /// A display closed: its contexts are gone, and with the last of them
    /// the driver freed every object their namespace held, orphans
    /// included. Their bytes leave the budget, and the group leaves the
    /// table — a renderer still holding it gives its objects up without
    /// counting them, and a display opened later at the same address is a
    /// namespace of its own.
    static func displayClosed(_ display: OpaquePointer) {
        guard let group = shareGroups.removeValue(forKey: Int(bitPattern: UnsafeRawPointer(display))) else { return }
        group.isClosed = true
        residentImageBytes -= group.orphans.imageBytes
        if group.orphans.imageBytes > 0 { imageMemoryFreedEvents += 1 }
        group.orphans = Orphans()
    }

    private func forgetObjects() {
        uncountPrepared()
        program = 0
        vertexArray = 0
        instanceBuffer = 0
        instanceCapacity = 0
        atlasTexture = 0
        atlasTextureDimension = 0
        uploadedAtlas = nil
        uploadedInstances = []
        imageVertexArray = 0
        imageBuffer = 0
        imageBufferCapacity = 0
        imageTextures = [:]
        shareGroup = nil
        viewportLocation = -1
        translationLocation = -1
        contextInfo = nil
        framebufferInfo = nil
    }

    private func createObjects() throws {
        let isES = !epoxy_is_desktop_gl()
        let version = Int(epoxy_gl_version())
        let divisor: @convention(c) (GLuint, GLuint) -> Void
        let instancing: String
        if isES {
            // GLES 3.0 has instanced attributes, gl_VertexID and integer
            // attributes in core; GLES 2 has none of them.
            guard version >= 30 else {
                throw PaneGLRendererError.unsupportedContext(
                    "GLES \(version / 10).\(version % 10): the pane needs GLES 3.0")
            }
            divisor = epoxy_glVertexAttribDivisor!
            instancing = "core (GLES 3.0)"
        } else {
            // GLSL 1.50 needs 3.2. Instanced arrays are core from 3.3; GTK
            // 4.6 hands back 3.2 core, which needs the ARB extension.
            guard version >= 32 else {
                throw PaneGLRendererError.unsupportedContext(
                    "OpenGL \(version / 10).\(version % 10): the pane needs 3.2 core")
            }
            if version >= 33 {
                divisor = epoxy_glVertexAttribDivisor!
                instancing = "core (3.3)"
            } else if epoxy_has_gl_extension("GL_ARB_instanced_arrays") {
                divisor = epoxy_glVertexAttribDivisorARB!
                instancing = "GL_ARB_instanced_arrays"
            } else {
                throw PaneGLRendererError.unsupportedContext(
                    "OpenGL \(version / 10).\(version % 10) without GL_ARB_instanced_arrays")
            }
        }
        var maxTextureSize: GLint = 0
        epoxy_glGetIntegerv!(GLenum(GL_MAX_TEXTURE_SIZE), &maxTextureSize)
        contextInfo = ContextInfo(
            isES: isES, version: version, instancing: instancing,
            maxTextureSize: Int(maxTextureSize),
            vendor: Self.string(GL_VENDOR), renderer: Self.string(GL_RENDERER),
            versionString: Self.string(GL_VERSION)
        )

        program = try PaneGLShaders.makeProgram(isES: isES)
        viewportLocation = epoxy_glGetUniformLocation!(program, "viewport")
        translationLocation = epoxy_glGetUniformLocation!(program, "translation")
        epoxy_glUseProgram!(program)
        epoxy_glUniform1i!(epoxy_glGetUniformLocation!(program, "atlas"), 0)
        epoxy_glUseProgram!(0)

        epoxy_glGenVertexArrays!(1, &vertexArray)
        epoxy_glGenBuffers!(1, &instanceBuffer)
        epoxy_glGenVertexArrays!(1, &imageVertexArray)
        epoxy_glGenBuffers!(1, &imageBuffer)
        for (array, buffer) in [(vertexArray, instanceBuffer), (imageVertexArray, imageBuffer)] {
            epoxy_glBindVertexArray!(array)
            epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), buffer)
            for attribute in PaneGLShaders.Attribute.allCases {
                epoxy_glEnableVertexAttribArray!(attribute.rawValue)
                divisor(attribute.rawValue, 1)
            }
            try pointAttributes(atInstance: 0)
        }
        // The vertex array keeps each attribute's buffer; neither binding
        // needs to outlive setup.
        epoxy_glBindVertexArray!(0)
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), 0)

        epoxy_glGenTextures!(1, &atlasTexture)
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), atlasTexture)
        // The Metal sampler: linear, clamped. The atlas has no mipmaps, and a
        // base-only texture must say so to be complete under every filter.
        for parameter in [GL_TEXTURE_MIN_FILTER, GL_TEXTURE_MAG_FILTER] {
            epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(parameter), GL_LINEAR)
        }
        for parameter in [GL_TEXTURE_WRAP_S, GL_TEXTURE_WRAP_T] {
            epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(parameter), GL_CLAMP_TO_EDGE)
        }
        epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAX_LEVEL), 0)
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)

        try checkError("prepare")
    }

    /// Points every attribute of the bound vertex array at instance `index`
    /// of the buffer bound to `GL_ARRAY_BUFFER`. The divisors and enables are
    /// vertex-array state that survives this.
    private func pointAttributes(atInstance index: Int) throws {
        let stride = MemoryLayout<CellInstance>.stride
        for attribute in PaneGLShaders.Attribute.allCases {
            let (keyPath, components) = Self.field(of: attribute)
            guard let offset = MemoryLayout<CellInstance>.offset(of: keyPath) else {
                throw PaneGLRendererError.instanceLayout(
                    "CellInstance.\(attribute) has no stored offset")
            }
            let pointer = UnsafeRawPointer(bitPattern: index * stride + offset)
            if attribute == .kind {
                // The integer path: a float attribute would turn the kind
                // into its bit pattern's float value.
                epoxy_glVertexAttribIPointer!(
                    attribute.rawValue, components, GLenum(GL_UNSIGNED_INT), GLsizei(stride), pointer)
            } else {
                epoxy_glVertexAttribPointer!(
                    attribute.rawValue, components, GLenum(GL_FLOAT), GLboolean(GL_FALSE),
                    GLsizei(stride), pointer)
            }
        }
    }

    /// The `CellInstance` field behind each attribute, and its component count.
    private static func field(
        of attribute: PaneGLShaders.Attribute
    ) -> (PartialKeyPath<CellInstance>, GLint) {
        switch attribute {
        case .origin: (\CellInstance.origin, 2)
        case .size: (\CellInstance.size, 2)
        case .color: (\CellInstance.color, 4)
        case .uvOrigin: (\CellInstance.uvOrigin, 2)
        case .uvSize: (\CellInstance.uvSize, 2)
        case .kind: (\CellInstance.kind, 1)
        }
    }

    // MARK: - Frame

    /// Clears to `frame.clearColor` and draws every instance, back to front.
    ///
    /// - Parameters:
    ///   - atlas: Uploaded first. Its dirty rows are taken (and so cleared)
    ///     every frame, even when the whole texture is re-sent.
    ///   - pixelWidth, pixelHeight: The bound framebuffer's size in device
    ///     pixels — the `GtkGLArea::resize` arguments, or the widget's size
    ///     times its scale factor. `frame.viewportSize` stays in points; the
    ///     ratio between the two is the scale.
    public func draw(
        _ frame: SurfaceFrame, atlas: any GlyphAtlasPixels, pixelWidth: Int, pixelHeight: Int
    ) throws {
        guard isPrepared else { throw PaneGLRendererError.notPrepared }
        if validatesFrames { drainErrors() }
        if framebufferInfo == nil { probeFramebuffer() }
        lastFrame = FrameStatistics(instanceCount: frame.instances.count)
        if shareGroup?.orphans.count ?? 0 > 0 { deleteOrphans() }

        try uploadAtlas(atlas)
        uploadInstances(frame.instances)
        // A text-only frame of a pane that never showed an image pays this
        // one test and nothing else.
        var images = DrawableImages()
        if !frame.images.isEmpty || hasImageState {
            images = prepareImages(frame.images)
        }

        epoxy_glViewport!(0, 0, GLsizei(pixelWidth), GLsizei(pixelHeight))
        // GtkGLArea sets the depth test before every render; quads at one
        // depth must never be tested against a depth buffer nobody clears.
        epoxy_glDisable!(GLenum(GL_DEPTH_TEST))
        // Opaque, like the Metal pass's clear: the framebuffer's alpha stays
        // 1 under every blend below.
        let clear = frame.clearColor
        epoxy_glClearColor!(
            Float((clear >> 16) & 0xff) / 255, Float((clear >> 8) & 0xff) / 255,
            Float(clear & 0xff) / 255, 1
        )
        epoxy_glClear!(GLbitfield(GL_COLOR_BUFFER_BIT))

        let viewport = frame.viewportSize
        if !frame.instances.isEmpty || !images.isEmpty, viewport.width > 0, viewport.height > 0 {
            epoxy_glUseProgram!(program)
            epoxy_glUniform2f!(viewportLocation, Float(viewport.width), Float(viewport.height))
            epoxy_glUniform2f!(
                translationLocation, Float(frame.translation.x), Float(frame.translation.y))
            epoxy_glActiveTexture!(GLenum(GL_TEXTURE0))

            // Straight alpha for colour. Alpha takes the source as is, so an
            // opaque framebuffer stays exactly opaque — the macOS pipeline's
            // reason: multiplying coverage into alpha a second time thins
            // antialiased edges wherever the frame is composited by alpha.
            epoxy_glEnable!(GLenum(GL_BLEND))
            epoxy_glBlendEquation!(GLenum(GL_FUNC_ADD))
            epoxy_glBlendFuncSeparate!(
                GLenum(GL_SRC_ALPHA), GLenum(GL_ONE_MINUS_SRC_ALPHA),
                GLenum(GL_ONE), GLenum(GL_ONE_MINUS_SRC_ALPHA)
            )
            // The macOS order: images under the text, every instance, then
            // images over it.
            try drawImages(images.belowText, clip: frame.images.clip, frame: frame,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight)
            if !frame.instances.isEmpty {
                epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), atlasTexture)
                epoxy_glBindVertexArray!(vertexArray)
                epoxy_glDrawArraysInstanced!(
                    GLenum(GL_TRIANGLES), 0, 6, GLsizei(frame.instances.count))
            }
            try drawImages(images.aboveText, clip: frame.images.clip, frame: frame,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight)

            epoxy_glDisable!(GLenum(GL_BLEND))
            epoxy_glBlendFunc!(GLenum(GL_ONE), GLenum(GL_ZERO))
            epoxy_glBindVertexArray!(0)
            epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)
            epoxy_glUseProgram!(0)
        }

        if validatesFrames { try checkError("draw") }
    }

    /// Keeps the texture in step with the atlas: allocated at its dimension,
    /// reallocated when that changes, and otherwise sent only its dirty rows.
    ///
    /// Everything that can make the upload fail is checked before the dirty
    /// rows are taken. Taking them clears them, so a failure after that would
    /// lose them: a retry would see nothing dirty, and unless it reallocated
    /// the texture, the glyphs just rasterized would never reach it.
    ///
    /// The driver can still refuse the upload itself — `GL_OUT_OF_MEMORY`
    /// for a grown atlas — after the rows are taken. So the error is read
    /// after every upload, in every build: uploads come only with new glyphs
    /// or a grown atlas, so this `glGetError` is not the per-frame stall
    /// `validatesFrames` avoids. A refused upload forgets what the texture
    /// holds, and the next frame allocates it again and sends the whole
    /// atlas — one attempt per frame, never a retry within one.
    private func uploadAtlas(_ atlas: any GlyphAtlasPixels) throws {
        let dimension = atlas.dimension
        guard dimension > 0 else { return }
        if let contextInfo, dimension > contextInfo.maxTextureSize {
            throw PaneGLRendererError.atlasTooLarge(
                dimension: dimension, maximum: contextInfo.maxTextureSize)
        }
        let rowBytes = dimension * 4
        let available = atlas.withPixels { $0.baseAddress == nil ? 0 : $0.count }
        guard available >= rowBytes * dimension else {
            throw PaneGLRendererError.atlasPixelsShort(
                expected: rowBytes * dimension, actual: available)
        }

        let dirtyRows = atlas.takeDirtyRows()
        let allocates = dimension != atlasTextureDimension || uploadedAtlas !== atlas
        let rows: Range<Int>
        if allocates {
            rows = 0..<dimension
        } else if let dirtyRows {
            rows = dirtyRows.clamped(to: 0..<dimension)
            guard !rows.isEmpty else { return }
        } else {
            return
        }

        // So the error read below is this upload's, not GTK's or a caller's.
        drainErrors()
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), atlasTexture)
        // Uploaded as RGBA bytes and swizzled in the shader: GLES has no BGRA
        // upload format, and one path is one path tested. Rows are
        // `dimension * 4` bytes, a multiple of the default unpack alignment,
        // so the pixel-store state stays GL's default throughout.
        //
        // The length was checked above. It is checked again because this
        // closure is where the base address comes from, not because it can
        // change between the two calls.
        let shortfall: Int? = atlas.withPixels { pixels in
            guard pixels.count >= rowBytes * dimension, let base = pixels.baseAddress else {
                return pixels.count
            }
            if allocates {
                epoxy_glTexImage2D!(
                    GLenum(GL_TEXTURE_2D), 0, GL_RGBA8, GLsizei(dimension), GLsizei(dimension), 0,
                    GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), base
                )
            } else {
                epoxy_glTexSubImage2D!(
                    GLenum(GL_TEXTURE_2D), 0, 0, GLint(rows.lowerBound),
                    GLsizei(dimension), GLsizei(rows.count),
                    GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), base + rows.lowerBound * rowBytes
                )
            }
            return nil
        }
        let error = epoxy_glGetError!()
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)
        if let shortfall {
            throw PaneGLRendererError.atlasPixelsShort(
                expected: rowBytes * dimension, actual: shortfall)
        }
        guard error == GLenum(GL_NO_ERROR) else {
            atlasTextureDimension = 0
            uploadedAtlas = nil
            drainErrors()
            throw PaneGLRendererError.glError(code: error, stage: "atlas upload")
        }

        if allocates {
            atlasTextureDimension = dimension
            uploadedAtlas = atlas
            lastFrame.allocatedAtlasTexture = true
        }
        lastFrame.uploadedAtlasRows = rows
    }

    /// Copies the instances into the one instance buffer, which only grows.
    ///
    /// Each upload first orphans the buffer's storage — `glBufferData` with
    /// no data at the same size — so the driver can hand back fresh memory
    /// while the GPU may still be reading the previous frame's, instead of
    /// stalling `glBufferSubData` until it finishes. The buffer object, its
    /// vertex array and the capacity stay; the driver recycles the storage.
    private func uploadInstances(_ instances: [CellInstance]) {
        guard !instances.isEmpty else { return }
        if Self.sharesStorage(instances, uploadedInstances) { return }

        let bytes = instances.count * MemoryLayout<CellInstance>.stride
        if bytes > instanceCapacity {
            // Headroom, so a window being dragged larger grows the buffer a
            // handful of times rather than on every frame.
            instanceCapacity = max(bytes, instanceCapacity + instanceCapacity / 2)
        }
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), instanceBuffer)
        epoxy_glBufferData!(
            GLenum(GL_ARRAY_BUFFER), GLsizeiptr(instanceCapacity), nil, GLenum(GL_STREAM_DRAW))
        instances.withUnsafeBytes { raw in
            epoxy_glBufferSubData!(GLenum(GL_ARRAY_BUFFER), 0, GLsizeiptr(bytes), raw.baseAddress)
        }
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), 0)
        uploadedInstances = instances
        lastFrame.uploadedInstanceBytes = bytes
    }

    // MARK: - Kitty images

    /// The placements a frame can draw, each as its instance's index in
    /// `imageBuffer` and the texture it samples.
    private struct DrawableImages {
        var belowText: [(instance: Int, texture: GLuint)] = []
        var aboveText: [(instance: Int, texture: GLuint)] = []
        var isEmpty: Bool { belowText.isEmpty && aboveText.isEmpty }
    }

    /// Whether anything about images is held from earlier frames: what a
    /// frame without images still has to let go of.
    private var hasImageState: Bool {
        !imageTextures.isEmpty || !failedImageKeys.isEmpty || !decodeRequests.isEmpty
            || !readyImages.isEmpty || !uploadFailures.isEmpty
    }

    /// Brings the image textures in step with the frame: textures of images
    /// it no longer shows are deleted first, so their bytes are free for the
    /// ones it does, and their decodes dropped; then, in draw order, each
    /// image decoded since the last frame is uploaded, and each image
    /// without a texture or a decode under way has one asked for. A
    /// placement whose image is not uploaded yet, fails, or does not fit the
    /// budget is left out and draws nothing.
    private func prepareImages(_ images: SurfaceImages) -> DrawableImages {
        // At most `maximumImagePlacements`, chosen as the layout chose them
        // (`SurfaceImageCap`): the last in draw order — below the text, then
        // above it — so the ones on top. Placements carry no key to tell
        // duplicates by here, so each counts as its own, and those kept are
        // one run at the end, from `kept.first` on.
        var below = images.belowText[...]
        var above = images.aboveText[...]
        let count = below.count + above.count
        if count > Self.maximumImagePlacements {
            let kept = SurfaceImageCap.drawnIndices(count: count, limit: Self.maximumImagePlacements) { $0 }
            let first = kept.first ?? count
            below = below.dropFirst(min(first, below.count))
            above = above.dropFirst(max(0, first - images.belowText.count))
            lastFrame.placementsOverCap = count - kept.count
        }
        var shown = Set<SurfaceImageKey>()
        for placement in below { shown.insert(placement.key) }
        for placement in above { shown.insert(placement.key) }

        var freed: [GLuint] = []
        for (key, texture) in imageTextures where !shown.contains(key) {
            freed.append(texture.name)
            Self.residentImageBytes -= texture.bytes
            imageTextures[key] = nil
        }
        if !freed.isEmpty {
            epoxy_glDeleteTextures!(GLsizei(freed.count), &freed)
            Self.imageMemoryFreedEvents += 1
        }
        lastFrame.freedImageTextures = freed.count
        for (key, request) in decodeRequests where !shown.contains(key) {
            decodeQueue.cancel(request.ticket)
            Self.reservedImageBytes -= request.bytes
            decodeRequests[key] = nil
        }
        for (key, image) in readyImages where !shown.contains(key) {
            Self.reservedImageBytes -= image.rgba.count
            readyImages[key] = nil
        }
        failedImageKeys.formIntersection(shown)
        uploadFailures = uploadFailures.filter { shown.contains($0.key) }

        var drawable = DrawableImages()
        var instances: [CellInstance] = []
        let now = ContinuousClock.now
        for (placements, isBelow) in [(below, true), (above, false)] {
            for placement in placements {
                guard let texture = imageTexture(for: placement, now: now) else { continue }
                if isBelow {
                    drawable.belowText.append((instances.count, texture))
                } else {
                    drawable.aboveText.append((instances.count, texture))
                }
                instances.append(CellInstance(
                    origin: placement.origin, size: placement.size, color: SIMD4(repeating: 1),
                    uvOrigin: placement.uvOrigin, uvSize: placement.uvSize, kind: .image
                ))
            }
        }
        lastFrame.drawnImages = instances.count
        guard !instances.isEmpty else { return drawable }

        // A handful of instances in practice, `maximumImagePlacements` at
        // most: orphaned and sent whole each frame that has any, rather than
        // tracked like the cells'.
        let bytes = instances.count * MemoryLayout<CellInstance>.stride
        imageBufferCapacity = max(imageBufferCapacity, bytes)
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), imageBuffer)
        epoxy_glBufferData!(
            GLenum(GL_ARRAY_BUFFER), GLsizeiptr(imageBufferCapacity), nil, GLenum(GL_STREAM_DRAW))
        instances.withUnsafeBytes { raw in
            epoxy_glBufferSubData!(GLenum(GL_ARRAY_BUFFER), 0, GLsizeiptr(bytes), raw.baseAddress)
        }
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), 0)
        return drawable
    }

    /// The texture for a placement's image: uploaded now if its decode has
    /// finished, its decode asked for if none is under way. Nil until it is
    /// uploaded, and while it is failed or over the budget.
    private func imageTexture(for placement: SurfaceImagePlacement, now: ContinuousClock.Instant) -> GLuint? {
        let key = placement.key
        if let texture = imageTextures[key] { return texture.name }
        if let image = readyImages.removeValue(forKey: key) {
            Self.reservedImageBytes -= image.rgba.count
            return upload(image, key: key, now: now)
        }
        guard decodeRequests[key] == nil else {
            lastFrame.decodingImages += 1
            return nil
        }
        guard !failedImageKeys.contains(key), uploadFailures[key]?.allowsRetry(at: now) ?? true else {
            lastFrame.failedImages += 1
            return nil
        }
        let maximumSide = min(contextInfo?.maxTextureSize ?? 0, Self.maximumImageSide)
        let limits = PaneImageDecoder.Limits(
            maximumSide: maximumSide, maximumBytes: min(Self.maximumImageBytes, Self.imageTextureBudget)
        )
        let header: PaneImageDecoder.Header
        switch PaneImageDecoder.validate(
            placement.png, reportedWidth: placement.pixelWidth, reportedHeight: placement.pixelHeight,
            limits: limits
        ) {
        case .success(let valid): header = valid
        case .failure: return failImage(key)
        }
        let bytes = header.width * header.height * 4
        guard Self.residentImageBytes + Self.reservedImageBytes + bytes <= Self.imageTextureBudget else {
            lastFrame.imagesOverBudget += 1
            return nil
        }
        Self.reservedImageBytes += bytes
        let ticket = decodeQueue.enqueue(
            placement.png, width: header.width, height: header.height, limits: limits
        ) { [weak self] ticket, result in
            self?.decodeFinished(key, ticket: ticket, result: result)
        }
        decodeRequests[key] = (ticket, bytes)
        lastFrame.requestedDecodes += 1
        lastFrame.decodingImages += 1
        return nil
    }

    /// A decode asked for by `imageTexture` ended. A result whose request
    /// was dropped meanwhile — the image left the frames, the pane closed —
    /// is thrown away; its bytes went back with the request.
    private func decodeFinished(
        _ key: SurfaceImageKey, ticket: PaneImageDecodeQueue.Ticket,
        result: Result<PaneImageDecoder.Image, PaneImageDecoder.Failure>
    ) {
        guard let request = decodeRequests[key], request.ticket == ticket else { return }
        decodeRequests[key] = nil
        switch result {
        case .success(let image) where image.rgba.count == request.bytes:
            // The bytes reserved for the decode stay held until the upload.
            readyImages[key] = image
        case .success, .failure:
            Self.reservedImageBytes -= request.bytes
            failedImageKeys.insert(key)
        }
        onImageReady?()
    }

    /// Uploads a decoded image as its texture. A refused upload is tried
    /// again later, decoded afresh, as `UploadFailure` paces it; a frame is
    /// asked for when the next attempt is due.
    private func upload(_ image: PaneImageDecoder.Image, key: SurfaceImageKey, now: ContinuousClock.Instant) -> GLuint? {
        // So the error read below is this upload's alone. An upload is once
        // per image, so this `glGetError` is not a per-frame stall.
        drainErrors()
        var name: GLuint = 0
        epoxy_glGenTextures!(1, &name)
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), name)
        // The atlas's sampler, as on macOS: linear, clamped, no mipmaps.
        for parameter in [GL_TEXTURE_MIN_FILTER, GL_TEXTURE_MAG_FILTER] {
            epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(parameter), GL_LINEAR)
        }
        for parameter in [GL_TEXTURE_WRAP_S, GL_TEXTURE_WRAP_T] {
            epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(parameter), GL_CLAMP_TO_EDGE)
        }
        epoxy_glTexParameteri!(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAX_LEVEL), 0)
        // Rows are `width * 4` bytes, so GL's default unpack alignment holds.
        image.rgba.withUnsafeBytes { pixels in
            epoxy_glTexImage2D!(
                GLenum(GL_TEXTURE_2D), 0, GL_RGBA8, GLsizei(image.width), GLsizei(image.height), 0,
                GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), pixels.baseAddress
            )
        }
        let error = epoxy_glGetError!()
        epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), 0)
        guard error == GLenum(GL_NO_ERROR) else {
            // GL_OUT_OF_MEMORY, most likely. The frame goes on without it,
            // and the decoded pixels go: they wait for no retry.
            epoxy_glDeleteTextures!(1, &name)
            drainErrors()
            var failure = uploadFailures[key]
                ?? UploadFailure(attempts: 0, lastAttempt: now, freedMark: Self.imageMemoryFreedEvents)
            failure.attempts += 1
            failure.lastAttempt = now
            failure.freedMark = Self.imageMemoryFreedEvents
            uploadFailures[key] = failure
            lastFrame.failedImages += 1
            if failure.attempts < Self.maximumUploadAttempts {
                // A frame when the next attempt is due, in case nothing else
                // asks for one; one that comes sooner tries sooner only if
                // textures were freed meanwhile.
                let delay = UploadFailure.backoff(after: failure.attempts).components
                let seconds = Double(delay.seconds) + Double(delay.attoseconds) / 1e18
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.uploadFailures[key] != nil else { return }
                        self.onImageReady?()
                    }
                }
            }
            return nil
        }
        let bytes = image.rgba.count
        imageTextures[key] = ImageTexture(name: name, bytes: bytes)
        uploadFailures[key] = nil
        Self.residentImageBytes += bytes
        lastFrame.uploadedImages += 1
        return name
    }

    private func failImage(_ key: SurfaceImageKey) -> GLuint? {
        failedImageKeys.insert(key)
        lastFrame.failedImages += 1
        return nil
    }

    /// The bridge's own cap on a Kitty image's side.
    private static let maximumImageSide = 32_768

    /// Draws image instances one at a time, each with its texture, cut to
    /// the frame's image clip. Expects the program, blending and texture
    /// unit 0 set up by `draw`.
    private func drawImages(
        _ images: [(instance: Int, texture: GLuint)], clip: CGRect, frame: SurfaceFrame,
        pixelWidth: Int, pixelHeight: Int
    ) throws {
        // Inside the framebuffer first: a null or infinite rectangle has no
        // integer edges to round to.
        let bounds = CGRect(origin: .zero, size: frame.viewportSize).intersection(clip)
        guard !images.isEmpty, !bounds.isNull, !bounds.isEmpty else { return }
        // Points to device pixels, rounded so a pixel is inside when its
        // centre is, as rasterization decides it; GL's window origin is the
        // bottom-left.
        let scaleX = CGFloat(pixelWidth) / frame.viewportSize.width
        let scaleY = CGFloat(pixelHeight) / frame.viewportSize.height
        let left = Int((bounds.minX * scaleX).rounded())
        let right = Int((bounds.maxX * scaleX).rounded())
        let top = Int((bounds.minY * scaleY).rounded())
        let bottom = Int((bounds.maxY * scaleY).rounded())
        guard right > left, bottom > top else { return }
        epoxy_glEnable!(GLenum(GL_SCISSOR_TEST))
        epoxy_glScissor!(
            GLint(left), GLint(pixelHeight - bottom), GLsizei(right - left), GLsizei(bottom - top))

        epoxy_glBindVertexArray!(imageVertexArray)
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), imageBuffer)
        for image in images {
            try pointAttributes(atInstance: image.instance)
            epoxy_glBindTexture!(GLenum(GL_TEXTURE_2D), image.texture)
            epoxy_glDrawArraysInstanced!(GLenum(GL_TRIANGLES), 0, 6, 1)
        }
        epoxy_glBindBuffer!(GLenum(GL_ARRAY_BUFFER), 0)
        epoxy_glBindVertexArray!(0)
        epoxy_glDisable!(GLenum(GL_SCISSOR_TEST))
    }

    private static func sharesStorage(_ lhs: [CellInstance], _ rhs: [CellInstance]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    // MARK: - Diagnostics

    /// Records what the bound framebuffer is. GtkGLArea's colour attachment
    /// on GTK 4.6 is a plain `GL_RGBA8` texture, so writes land unconverted —
    /// the Metal layer's `bgra8Unorm` — and nothing here needs changing. The
    /// probe is kept so a stack where that stops being true says so.
    private func probeFramebuffer() {
        var binding: GLint = 0
        epoxy_glGetIntegerv!(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &binding)
        let isES = contextInfo?.isES ?? false
        let attachment = binding != 0
            ? GL_COLOR_ATTACHMENT0 : (isES ? GL_BACK : GL_BACK_LEFT)
        var encoding: GLint = 0
        epoxy_glGetFramebufferAttachmentParameteriv!(
            GLenum(GL_DRAW_FRAMEBUFFER), GLenum(attachment),
            GLenum(GL_FRAMEBUFFER_ATTACHMENT_COLOR_ENCODING), &encoding
        )
        let srgbWrites = !isES && epoxy_glIsEnabled!(GLenum(GL_FRAMEBUFFER_SRGB)) != 0
        framebufferInfo = FramebufferInfo(
            binding: Int(binding), isSRGBEncoded: encoding == GL_SRGB,
            srgbWritesEnabled: srgbWrites
        )
    }

    /// Clears errors raised before this renderer's calls — GTK's own, or a
    /// caller's — so `checkError` blames only what happened here.
    private func drainErrors() {
        // Bounded: a context that is gone can report an error forever.
        for _ in 0..<16 {
            if epoxy_glGetError!() == GLenum(GL_NO_ERROR) { return }
        }
    }

    private func checkError(_ stage: String) throws {
        let error = epoxy_glGetError!()
        guard error == GLenum(GL_NO_ERROR) else {
            drainErrors()
            throw PaneGLRendererError.glError(code: error, stage: stage)
        }
    }

    private static func string(_ name: Int32) -> String {
        epoxy_glGetString!(GLenum(name)).map { String(cString: $0) } ?? "?"
    }
}

/// Why the renderer could not prepare or draw. Each case carries what a log
/// line needs to act on it; a shader failure carries the driver's whole log.
public enum PaneGLRendererError: Error, CustomStringConvertible {
    case unsupportedContext(String)
    case shaderCompilation(stage: String, log: String)
    case programLink(log: String)
    case instanceLayout(String)
    case atlasTooLarge(dimension: Int, maximum: Int)
    case atlasPixelsShort(expected: Int, actual: Int)
    case notPrepared
    case glError(code: GLenum, stage: String)

    public var description: String {
        switch self {
        case .unsupportedContext(let detail):
            "unsupported GL context: \(detail)"
        case .shaderCompilation(let stage, let log):
            "\(stage) shader failed to compile:\n\(log)"
        case .programLink(let log):
            "program failed to link:\n\(log)"
        case .instanceLayout(let detail):
            "instance layout: \(detail)"
        case .atlasTooLarge(let dimension, let maximum):
            "atlas of \(dimension) texels exceeds GL_MAX_TEXTURE_SIZE \(maximum)"
        case .atlasPixelsShort(let expected, let actual):
            "atlas handed over \(actual) bytes, expected \(expected)"
        case .notPrepared:
            "draw called before prepare, or after release"
        case .glError(let code, let stage):
            "GL error 0x\(String(code, radix: 16)) in \(stage)"
        }
    }
}
