import MetalKit
import SideARemoteShared
import SwiftUI
import UIKit
import os

/// The orb's shader, compiled once, when an orb first appears, while the main thread carries on.
@Observable
final class CallOrbGPU {
    nonisolated deinit {}

    enum Stage: Equatable { case waiting, compiling, ready, failed }

    static let shared = CallOrbGPU()
    static let pixelFormat = MTLPixelFormat.bgra8Unorm

    private(set) var stage = Stage.waiting
    @ObservationIgnored let device = MTLCreateSystemDefaultDevice()
    @ObservationIgnored private(set) var queue: MTLCommandQueue?
    @ObservationIgnored private(set) var pipeline: MTLRenderPipelineState?

    func prepare() {
        guard stage == .waiting else { return }
        guard let device, let queue = device.makeCommandQueue() else {
            RemoteLog.error(.app, "call orb: no GPU, so it is drawn without its shader")
            stage = .failed
            return
        }
        self.queue = queue
        stage = .compiling
        Task {
            do {
                let library = try await device.makeLibrary(source: CallOrbShader.source, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: CallOrbShader.vertex)
                descriptor.fragmentFunction = library.makeFunction(name: CallOrbShader.fragment)
                descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
                pipeline = try await device.makeRenderPipelineState(descriptor: descriptor)
                stage = .ready
            } catch {
                RemoteLog.error(.app, "call orb: its shader didn't compile, so it is drawn without it: \(error.localizedDescription)")
                stage = .failed
            }
        }
    }
}

/// The orb as the shader draws it, in a canvas wider than its square for the light round it.
struct CallOrbShaderView: View {
    let driver: CallOrbDriver
    let look: CallOrbLook
    let palettes: CallOrbPalettes
    let pacing: CallOrbPacing
    let still: Bool

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            CallOrbMetal(driver: driver, look: look, palettes: palettes, pacing: pacing, still: still, side: side)
                .frame(width: side * CallOrbScene.reach, height: side * CallOrbScene.reach)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .accessibilityHidden(true)
        }
    }
}

private struct CallOrbMetal: UIViewRepresentable {
    let driver: CallOrbDriver
    let look: CallOrbLook
    let palettes: CallOrbPalettes
    let pacing: CallOrbPacing
    let still: Bool
    let side: CGFloat

    func makeUIView(context: Context) -> CallOrbMetalView { CallOrbMetalView(driver: driver) }

    func updateUIView(_ view: CallOrbMetalView, context: Context) {
        view.update(look: look, palettes: palettes, pacing: pacing, still: still, side: side)
    }

    static func dismantleUIView(_ view: CallOrbMetalView, coordinator: ()) { view.halt() }
}

/// Draws a frame each time its display link fires while the orb moves, or once each time what it shows changes while
/// it doesn't, as it was when it stopped; nothing while it is out of the window's sight.
final class CallOrbMetalView: MTKView, MTKViewDelegate {
    nonisolated deinit {}

    private let driver: CallOrbDriver
    private var look = CallOrbLook(.listening)
    private var palettes: CallOrbPalettes?
    private var side: CGFloat = 0
    private var still = false
    private var full = true
    private var tiltWanted = false
    private var tilting = false
    /// When the last frame was drawn for.
    private var drawnFor = Date.now
    /// Stopped: the moment it stopped at, which every frame drawn until it moves again shows, so a frame drawn again
    /// doesn't move it.
    private var stoppedAt: Date?
    /// What it showed when last drawn while stopped. The screen round it is drawn again many times a second (each level
    /// that arrives, the clock): only a change to what it shows draws it again.
    private var shown: Shown?

    private struct Shown: Equatable {
        var look: CallOrbLook
        var palettes: CallOrbPalettes
        var still: Bool
        var side: CGFloat
        var full: Bool
    }

    #if DEBUG
    private let timing = CallOrbFrameTiming()
    /// When the last frame was drawn while it moved, to tell a stall of the app from one of a screen recording.
    private var lastDrawn = 0.0
    #endif

    /// Pixels to a point: no more than two, as it is all soft light and a third as many again would show nothing.
    static func scale(for display: CGFloat) -> CGFloat { min(display, 2) }

    init(driver: CallOrbDriver) {
        self.driver = driver
        super.init(frame: .zero, device: CallOrbGPU.shared.device)
        isOpaque = false
        backgroundColor = .clear
        colorPixelFormat = CallOrbGPU.pixelFormat
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        framebufferOnly = true
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        enableSetNeedsDisplay = true
        isPaused = true
        // Its colours are sRGB, as the rest of the screen's are.
        (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("CallOrbMetalView is made in code") }

    func update(look: CallOrbLook, palettes: CallOrbPalettes, pacing: CallOrbPacing, still: Bool, side: CGFloat) {
        self.look = look
        self.palettes = palettes
        self.still = still
        self.side = side
        full = pacing.full
        tiltWanted = pacing.tilts
        tilt(tiltWanted && window != nil)
        // Set only when they change: levels arrive a dozen times a second, and each set can restart the display link.
        let rate = Int(pacing.framesPerSecond)
        if preferredFramesPerSecond != rate { preferredFramesPerSecond = rate }
        if pacing.running {
            stoppedAt = nil
            shown = nil
            if isPaused {
                enableSetNeedsDisplay = false
                isPaused = false
            }
        } else {
            if !isPaused { isPaused = true }
            #if DEBUG
            lastDrawn = 0
            #endif
            enableSetNeedsDisplay = true
            if stoppedAt == nil { stoppedAt = drawnFor }
            let showing = Shown(look: look, palettes: palettes, still: still, side: side, full: full)
            if showing != shown {
                shown = showing
                setNeedsDisplay()
            }
        }
    }

    func halt() {
        isPaused = true
        tilt(false)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window { contentScaleFactor = Self.scale(for: window.traitCollection.displayScale) }
        tilt(tiltWanted && window != nil)
        if isPaused { setNeedsDisplay() }
    }

    private func tilt(_ on: Bool) {
        guard on != tilting else { return }
        tilting = on
        if on { CallOrbTilt.shared.start() } else { CallOrbTilt.shared.stop() }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if isPaused { setNeedsDisplay() }
    }

    func draw(in view: MTKView) {
        // Scrolled out of the window's sight, or the app gone to the background, where the GPU takes no work: nothing to
        // draw.
        guard let palettes, side > 0, let window, window.bounds.intersects(convert(bounds, to: window)),
              UIApplication.shared.applicationState != .background,
              let pipeline = CallOrbGPU.shared.pipeline, let queue = CallOrbGPU.shared.queue else { return }
        let started = CACurrentMediaTime()
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable, let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let date = stoppedAt ?? .now
        drawnFor = date
        let frame = driver.frame(at: date, look: look, still: still)
        let upright = window.windowScene?.effectiveGeometry.interfaceOrientation == .portrait
        let tilt = tilting ? CallOrbTilt.shared.offset(at: started, portrait: upright) : .zero
        var uniforms = CallOrbScene.uniforms(frame, palette: palettes.blend(frame.form), side: Double(side), scale: Double(contentScaleFactor),
                                             tilt: tilt, full: full)
        uniforms.frame.x = Float(drawableSize.width)
        uniforms.frame.y = Float(drawableSize.height)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CallOrbUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        #if DEBUG
        if CallOrbDebug.stats {
            timing.watch(buffer, cpu: CACurrentMediaTime() - started, size: "\(Int(drawableSize.width))px at \(contentScaleFactor)x, \(Int(side))pt")
            if !isPaused {
                let gap = started - lastDrawn
                if lastDrawn > 0, gap > 2.5 / Double(max(preferredFramesPerSecond, 1)) {
                    RemoteLog.log(.app, String(format: "call orb: a frame came %.0f ms after the one before", gap * 1000))
                }
                lastDrawn = started
            }
        }
        #endif
        buffer.present(drawable)
        buffer.commit()
    }
}

#if DEBUG
/// `--orb-stats`: frames, and the CPU's and GPU's time for each, averaged over two seconds, to the log.
final class CallOrbFrameTiming: Sendable {
    nonisolated deinit {}

    private struct Totals {
        var frames = 0
        var cpu = 0.0
        var gpu = 0.0
        var since = 0.0
    }

    private let totals = OSAllocatedUnfairLock(initialState: Totals())

    nonisolated func watch(_ buffer: MTLCommandBuffer, cpu: Double, size: String) {
        buffer.addCompletedHandler { [totals] done in
            let end = done.gpuEndTime, gpu = done.gpuEndTime - done.gpuStartTime
            let line: String? = totals.withLock { totals in
                totals.frames += 1
                totals.cpu += cpu
                totals.gpu += gpu
                if totals.since == 0 { totals.since = end }
                let span = end - totals.since
                guard span >= 2 else { return nil }
                let line = String(format: "call orb: %.1f frames a second, CPU %.3f ms and GPU %.3f ms a frame, ", Double(totals.frames) / span,
                                  totals.cpu / Double(totals.frames) * 1000, totals.gpu / Double(totals.frames) * 1000) + size
                totals = Totals()
                return line
            }
            if let line { RemoteLog.log(.app, line) }
        }
    }
}
#endif
