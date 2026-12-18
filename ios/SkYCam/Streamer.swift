import Foundation

/// Отправка JPEG-кадров на ПК через WebSocket (ws://IP:8080/ws).
/// ПК отвечает на каждый кадр — так телефон не «заваливает» сеть.
final class Streamer: NSObject, ObservableObject, URLSessionWebSocketDelegate {
    enum State: Equatable {
        case idle, connecting, connected, retrying
    }

    @Published var state: State = .idle
    @Published var fpsOut = 0
    @Published var mbps: Double = 0
    @Published var serverName = ""

    private lazy var urlSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var openTask: URLSessionWebSocketTask?
    private var inflight = 0
    private var frames = 0
    private var bytes = 0
    private let maxInflight = 2

    private var host = ""
    private var port = 8080
    private var wantConnected = false
    private var statTimer: Timer?

    override init() {
        super.init()
        statTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tickStats() }
    }

    // MARK: управление (вызывать с главного потока)

    func connect(host: String, port: Int, name: String = "") {
        self.host = host.trimmingCharacters(in: .whitespaces)
        self.port = port
        serverName = name.isEmpty ? self.host : name
        wantConnected = true
        open()
    }

    func disconnect() {
        wantConnected = false
        lock.lock()
        let t = task
        task = nil
        openTask = nil
        lock.unlock()
        t?.cancel(with: .goingAway, reason: nil)
        state = .idle
    }

    /// Переподключиться, если связь пропала (например, после сворачивания).
    func reconnectIfNeeded() {
        lock.lock(); let alive = openTask != nil; lock.unlock()
        if wantConnected && !alive { open() }
    }

    private func open() {
        lock.lock()
        let old = task
        task = nil
        openTask = nil
        inflight = 0
        lock.unlock()
        old?.cancel(with: .goingAway, reason: nil)

        guard let url = URL(string: "ws://\(host):\(port)/ws") else { state = .idle; return }
        state = .connecting
        let t = urlSession.webSocketTask(with: url)
        t.maximumMessageSize = 20 * 1024 * 1024
        lock.lock(); task = t; lock.unlock()
        t.resume()
        receive(t)

        // таймаут подключения
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); let stuck = self.task === t && self.openTask == nil; self.lock.unlock()
            if stuck { self.dropped(t) }
        }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success:
                self.lock.lock()
                if self.task === t { self.inflight = max(0, self.inflight - 1) }
                self.lock.unlock()
                self.receive(t)
            case .failure:
                DispatchQueue.main.async { self.dropped(t) }
            }
        }
    }

    private func dropped(_ t: URLSessionWebSocketTask) {
        lock.lock()
        guard task === t else { lock.unlock(); return }
        task = nil
        openTask = nil
        lock.unlock()
        t.cancel(with: .goingAway, reason: nil)
        guard wantConnected else { state = .idle; return }
        state = .retrying
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, self.wantConnected else { return }
            self.lock.lock(); let busy = self.task != nil; self.lock.unlock()
            if !busy { self.open() }
        }
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        lock.lock()
        let current = task === webSocketTask
        if current { openTask = webSocketTask; inflight = 0 }
        lock.unlock()
        if current { DispatchQueue.main.async { self.state = .connected } }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        DispatchQueue.main.async { self.dropped(webSocketTask) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask else { return }
        DispatchQueue.main.async { self.dropped(ws) }
    }

    // MARK: кадры (вызывается из очереди камеры)

    func canSend() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return openTask != nil && inflight < maxInflight
    }

    func send(_ jpeg: Data) {
        lock.lock()
        guard let t = openTask, inflight < maxInflight else { lock.unlock(); return }
        inflight += 1
        frames += 1
        bytes += jpeg.count
        lock.unlock()
        t.send(.data(jpeg)) { [weak self] error in
            if error != nil { DispatchQueue.main.async { self?.dropped(t) } }
        }
    }

    private func tickStats() {
        lock.lock()
        let f = frames, b = bytes
        frames = 0; bytes = 0
        lock.unlock()
        fpsOut = f
        mbps = Double(b) * 8 / 1_000_000
    }
}
