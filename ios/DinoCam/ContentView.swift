import AVFoundation
import SwiftUI
import UIKit

// MARK: превью камеры

final class PreviewHost: UIView {
    var previewLayer: AVCaptureVideoPreviewLayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let l = previewLayer { layer.addSublayer(l) }
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer?.frame = bounds
        CATransaction.commit()
    }
}

struct CameraPreview: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer
    func makeUIView(context: Context) -> PreviewHost {
        let v = PreviewHost()
        v.backgroundColor = .black
        v.previewLayer = layer
        return v
    }
    func updateUIView(_ uiView: PreviewHost, context: Context) {}
}

// MARK: главный экран

struct ContentView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var streamer = Streamer()
    @StateObject private var discovery = Discovery()

    @AppStorage("host") private var host = ""
    @AppStorage("port") private var port = 8080
    @AppStorage("res") private var resRaw = Resolution.hd720.rawValue
    @AppStorage("fps") private var fps = 30
    @AppStorage("quality") private var quality = 0.7
    @AppStorage("mirror") private var mirror = false
    @AppStorage("autoDark") private var autoDark = false

    @State private var showSettings = false
    @State private var showControls = true
    @State private var pinchBase: CGFloat = 1
    @State private var darkScreen = false
    @State private var darkHint = false
    @State private var savedBrightness: CGFloat = 0.5
    @Environment(\.scenePhase) private var scenePhase

    private let accent = Color(red: 0.44, green: 0.86, blue: 0.55)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraPreview(layer: camera.previewLayer)
                .ignoresSafeArea()
                .gesture(
                    MagnificationGesture()
                        .onChanged { v in camera.setZoom(pinchBase * v) }
                        .onEnded { _ in pinchBase = camera.zoom }
                )
                .simultaneousGesture(TapGesture().onEnded { withAnimation(.easeInOut(duration: 0.2)) { showControls.toggle() } })

            if camera.denied { deniedView }

            VStack(spacing: 10) {
                topBar
                Spacer()
                if showControls {
                    zoomBar
                    bottomPanel.transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if darkScreen { darkOverlay }
        }
        .onAppear(perform: setup)
        .onChange(of: scenePhase) {
            if scenePhase == .active {
                UIApplication.shared.isIdleTimerDisabled = true
                camera.resume()
                streamer.reconnectIfNeeded()
            } else if scenePhase == .background, darkScreen {
                setDark(false)
            }
        }
        .onChange(of: streamer.state) {
            guard autoDark, streamer.state == .connected else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if autoDark && streamer.state == .connected && !darkScreen { setDark(true) }
            }
        }
        .onChange(of: resRaw) { camera.setResolution(Resolution(rawValue: resRaw) ?? .hd720) }
        .onChange(of: fps) { camera.setFPS(fps) }
        .onChange(of: quality) { camera.setQuality(quality) }
        .onChange(of: mirror) { camera.setMirror(mirror) }
        .sheet(isPresented: $showSettings) {
            SettingsView(resRaw: $resRaw, fps: $fps, quality: $quality, mirror: $mirror, autoDark: $autoDark, port: $port)
                .presentationDetents([.medium, .large])
        }
    }

    private func setup() {
        UIApplication.shared.isIdleTimerDisabled = true
        let s = streamer
        camera.canSend = { s.canSend() }
        camera.onJPEG = { s.send($0) }
        camera.start(resolution: Resolution(rawValue: resRaw) ?? .hd720, fps: fps, mirror: mirror, quality: quality)
        discovery.start()
    }

    // MARK: тёмный экран (экономия батареи)

    private var darkOverlay: some View {
        Color.black
            .ignoresSafeArea()
            .overlay(
                VStack(spacing: 8) {
                    Image(systemName: "moon.fill").font(.title2)
                    Text("Экран погашен — камера работает").font(.footnote)
                    Text("Коснись, чтобы вернуть").font(.caption2)
                }
                .foregroundStyle(Color.white.opacity(0.35))
                .opacity(darkHint ? 1 : 0)
            )
            .contentShape(Rectangle())
            .onTapGesture { setDark(false) }
            .transition(.opacity)
            .zIndex(10)
    }

    private func setDark(_ on: Bool) {
        if on {
            guard !darkScreen else { return }
            savedBrightness = UIScreen.main.brightness
            withAnimation(.easeInOut(duration: 0.3)) { darkScreen = true }
            darkHint = true
            UIScreen.main.brightness = 0
            camera.setPreviewEnabled(false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                withAnimation(.easeOut(duration: 1)) { darkHint = false }
            }
        } else {
            guard darkScreen else { return }
            UIScreen.main.brightness = savedBrightness
            camera.setPreviewEnabled(true)
            withAnimation(.easeInOut(duration: 0.3)) { darkScreen = false }
        }
    }

    // MARK: верхняя строка

    private var statusColor: Color {
        switch streamer.state {
        case .connected: return accent
        case .connecting, .retrying: return .orange
        case .idle: return .red
        }
    }

    private var statusText: String {
        switch streamer.state {
        case .idle: return "Не подключено"
        case .connecting: return "Подключение…"
        case .retrying: return "Нет связи, переподключаюсь…"
        case .connected: return "Стрим → \(streamer.serverName)"
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Circle().fill(statusColor).frame(width: 10, height: 10)
                .shadow(color: statusColor, radius: streamer.state == .connected ? 5 : 0)
            Text("skYCam").font(.headline)
            Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            if streamer.state == .connected {
                Text("\(streamer.fpsOut) к/с · \(String(format: "%.1f", streamer.mbps)) Мбит")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }

    // MARK: зум

    private var zoomBar: some View {
        HStack(spacing: 8) {
            ForEach(zoomPresets, id: \.self) { z in
                Button {
                    camera.setZoom(z); pinchBase = z
                } label: {
                    Text(z < 1 ? String(format: ".%.0f", z * 10) : String(format: "%.0f×", z))
                        .font(.caption.bold())
                        .frame(width: 40, height: 40)
                        .background(abs(camera.zoom - z) < 0.05 ? accent.opacity(0.9) : Color.black.opacity(0.5), in: Circle())
                        .foregroundStyle(abs(camera.zoom - z) < 0.05 ? Color.black : Color.white)
                }
            }
            if !zoomPresets.contains(where: { abs(camera.zoom - $0) < 0.05 }) {
                Text(String(format: "%.1f×", camera.zoom)).font(.caption.bold())
                    .padding(.horizontal, 10).frame(height: 40)
                    .background(accent.opacity(0.9), in: Capsule()).foregroundStyle(.black)
            }
        }
    }

    private var zoomPresets: [CGFloat] {
        var p: [CGFloat] = []
        if camera.minZoom < 0.9 { p.append(0.5) }
        p.append(1)
        if camera.maxZoom >= 2 { p.append(2) }
        if camera.maxZoom >= 4 { p.append(4) }
        return p
    }

    // MARK: нижняя панель

    private var bottomPanel: some View {
        VStack(spacing: 10) {
            if streamer.state == .idle {
                connectSection
            }
            HStack(spacing: 10) {
                Button {
                    if streamer.state == .idle {
                        guard !host.isEmpty else { return }
                        streamer.connect(host: host, port: port)
                    } else {
                        streamer.disconnect()
                    }
                } label: {
                    Label(streamer.state == .idle ? "Старт" : "Стоп",
                          systemImage: streamer.state == .idle ? "play.fill" : "stop.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(streamer.state == .idle ? accent : Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.black)
                }
                .disabled(streamer.state == .idle && host.isEmpty)

                iconButton("arrow.triangle.2.circlepath.camera") { camera.flip(); pinchBase = 1 }
                if camera.hasTorch {
                    iconButton(camera.torchOn ? "flashlight.on.fill" : "flashlight.off.fill", active: camera.torchOn) { camera.toggleTorch() }
                }
                iconButton("moon.fill") { setDark(true) }
                iconButton("gearshape.fill") { showSettings = true }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        .frame(maxWidth: 560)
    }

    private var connectSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if discovery.servers.isEmpty {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Ищу компьютер с программой skYCam…").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ForEach(discovery.servers) { s in
                    Button {
                        host = s.host
                        port = s.port
                        streamer.connect(host: s.host, port: s.port, name: s.name)
                    } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                            VStack(alignment: .leading) {
                                Text(s.name).font(.subheadline.bold())
                                Text("\(s.host):\(s.port)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                Image(systemName: "network").foregroundStyle(.secondary)
                TextField("или IP компьютера, напр. 192.168.1.10", text: $host)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { if !host.isEmpty { streamer.connect(host: host, port: port) } }
            }
            .padding(10)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func iconButton(_ name: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.title3)
                .frame(width: 48, height: 48)
                .background(active ? accent : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(active ? Color.black : Color.white)
        }
    }

    private var deniedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.fill").font(.largeTitle)
            Text("Нет доступа к камере").font(.headline)
            Text("Разреши его в Настройках → skYCam → Камера").font(.caption).foregroundStyle(.secondary)
            Button("Открыть настройки") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent).tint(accent).foregroundStyle(.black)
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

// MARK: настройки

struct SettingsView: View {
    @Binding var resRaw: String
    @Binding var fps: Int
    @Binding var quality: Double
    @Binding var mirror: Bool
    @Binding var autoDark: Bool
    @Binding var port: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Видео") {
                    Picker("Разрешение", selection: $resRaw) {
                        ForEach(Resolution.allCases) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Picker("Кадров в секунду", selection: $fps) {
                        ForEach([15, 24, 30, 60], id: \.self) { Text("\($0)").tag($0) }
                    }
                    VStack(alignment: .leading) {
                        Text("Качество: \(Int(quality * 100))%")
                        Slider(value: $quality, in: 0.4...0.95, step: 0.05)
                    }
                    Toggle("Отзеркалить картинку на ПК", isOn: $mirror)
                }
                Section {
                    Toggle("Гасить экран после старта", isOn: $autoDark)
                } header: {
                    Text("Батарея")
                } footer: {
                    Text("Через 5 секунд после подключения экран станет чёрным, а яркость — минимальной. Камера продолжит работать. Коснись экрана, чтобы вернуть. Сворачивать приложение нельзя — iOS выключает камеру в фоне.")
                }
                Section {
                    Stepper("Порт: \(port)", value: $port, in: 1024...65535)
                } header: {
                    Text("Подключение")
                } footer: {
                    Text("На компьютере должна быть запущена программа skYCam. Телефон и ПК — в одной Wi-Fi сети. Если тормозит — снизь разрешение или качество. 4K и 60 к/с сильно грузят Wi-Fi.")
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}
