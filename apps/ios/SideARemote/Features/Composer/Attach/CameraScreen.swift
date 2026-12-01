import SwiftUI

/// The camera over everything, up at once and black until the session's first frame: starting capture takes hundreds of
/// milliseconds on a phone, so the session starts once the screen is showing and stops as it goes.
struct CameraScreen: View {
    let surface: AttachSurface
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var baseZoom: CGFloat = 1
    @State private var flashing = false

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                if let camera = surface.camera {
                    CameraSurface(camera: camera)
                        .frame(width: proxy.size.width, height: min(proxy.size.width * 4 / 3, proxy.size.height))
                        .overlay { Color.white.opacity(flashing ? 0.9 : 0).allowsHitTesting(false) }
                        .clipShape(.rect(cornerRadius: 20, style: .continuous))
                        .gesture(MagnifyGesture()
                            .onChanged { camera.setZoom(baseZoom * $0.magnification) }
                            .onEnded { _ in baseZoom = camera.zoom })
                        .transition(.opacity)
                    controls(camera)
                } else {
                    controls(nil)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: surface.camera == nil)
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .task { await surface.cameraAppeared() }
        .onDisappear { surface.cameraGone() }
    }

    private func controls(_ camera: CameraModel?) -> some View {
        VStack {
            HStack {
                glassButton("xmark", label: "Close camera") { surface.showsCamera = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if let camera, camera.hasFlash, !camera.front {
                    glassButton(camera.flash.symbol, label: "Flash, \(camera.flash.title)") { camera.cycleFlash() }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            Spacer()
            ZStack {
                shutter(camera)
                HStack {
                    Spacer()
                    if let camera, camera.canFlip {
                        glassButton("arrow.triangle.2.circlepath.camera", label: "Switch camera") { camera.flip() }
                    }
                }
                .padding(.horizontal, 22)
            }
            .padding(.bottom, 18)
        }
    }

    private func glassButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 46, height: 46)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }

    private func shutter(_ camera: CameraModel?) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.08)) { flashing = true }
            Task {
                try? await Task.sleep(for: .milliseconds(90))
                withAnimation(.easeOut(duration: 0.2)) { flashing = false }
            }
            surface.shutter()
        } label: {
            Circle()
                .fill(.white)
                .frame(width: 62, height: 62)
                .padding(5)
                .overlay { Circle().strokeBorder(.white, lineWidth: 3) }
                .shadow(color: .black.opacity(0.25), radius: 6)
        }
        .buttonStyle(ShutterStyle())
        .disabled(camera.map { $0.capturing || !$0.isLive } ?? true)
        .accessibilityLabel("Take photo")
    }
}

private struct ShutterStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
