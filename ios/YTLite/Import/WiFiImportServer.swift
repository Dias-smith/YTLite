import Darwin
import Foundation
import Network

/// Lightweight LAN HTTP server for browser → phone music upload.
@MainActor
final class WiFiImportServer: ObservableObject {
    static let shared = WiFiImportServer()

    @Published private(set) var isRunning = false
    @Published private(set) var listenURL: URL?
    @Published private(set) var lastError: String?
    /// Successfully ingested tracks this session (upload accepted + import OK).
    @Published private(set) var importedCount: Int = 0
    @Published private(set) var failedCount: Int = 0

    /// Return `true` when the file was ingested into the library.
    var onFileReceived: ((Data, String) async -> Bool)?

    private var listener: NWListener?
    private let port: UInt16 = 8787
    private let bonjourType = "_ytlite-import._tcp"

    private init() {}

    func start() {
        stop()
        lastError = nil
        importedCount = 0
        failedCount = 0
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.includePeerToPeer = true

            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            // Advertising Bonjour is required for the iOS Local Network permission prompt.
            listener.service = NWListener.Service(name: "Mixtube Import", type: bonjourType)
            listener.newConnectionHandler = { [weak self] connection in
                // Connection I/O stays off the main actor; only UI state hops back.
                Self.accept(connection) { request in
                    await self?.handleRequest(request, connection: connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.refreshListenURL()
                        if self.listenURL == nil {
                            self.lastError = L("import.wifi.no_wifi_ip")
                        }
                    case .failed(let error):
                        self.lastError = error.localizedDescription
                        self.isRunning = false
                        self.listenURL = nil
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            listener.start(queue: DispatchQueue(label: "ytlite.wifi.import", qos: .userInitiated))
            self.listener = listener
            // IP can appear slightly after Wi‑Fi is up.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                if self.isRunning { self.refreshListenURL() }
            }
        } catch {
            lastError = error.localizedDescription
            isRunning = false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        listenURL = nil
    }

    private func refreshListenURL() {
        if let ip = Self.primaryLANAddress() {
            listenURL = URL(string: "http://\(ip):\(port)/")
            lastError = nil
        } else {
            listenURL = nil
        }
    }

    private nonisolated static func accept(
        _ connection: NWConnection,
        onRequest: @escaping @Sendable (HTTPRequest) async -> Void
    ) {
        connection.start(queue: DispatchQueue(label: "ytlite.wifi.conn", qos: .userInitiated))
        readHTTP(connection: connection, buffer: Data(), onRequest: onRequest)
    }

    /// Read until a full HTTP request is buffered, then respond.
    /// Important: do **not** wait for TCP EOF — browsers keep connections open waiting for the response.
    private nonisolated static func readHTTP(
        connection: NWConnection,
        buffer: Data,
        onRequest: @escaping @Sendable (HTTPRequest) async -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
            if error != nil {
                connection.cancel()
                return
            }
            var next = buffer
            if let data, !data.isEmpty {
                next.append(data)
            }

            if let request = tryParseHTTPRequest(next) {
                Task {
                    await onRequest(request)
                }
                return
            }

            if isComplete {
                connection.cancel()
                return
            }
            if next.count > 200 * 1024 * 1024 {
                connection.cancel()
                return
            }
            readHTTP(connection: connection, buffer: next, onRequest: onRequest)
        }
    }

    struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: String
        let body: Data
    }

    nonisolated static func tryParseHTTPRequest(_ raw: Data) -> HTTPRequest? {
        guard let headerEnd = raw.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = raw.subdata(in: raw.startIndex..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])

        let contentLength: Int = {
            for line in lines.dropFirst() {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    let value = lower.dropFirst("content-length:".count)
                        .trimmingCharacters(in: .whitespaces)
                    return Int(value) ?? 0
                }
            }
            return 0
        }()

        let bodyStart = headerEnd.upperBound
        let available = raw.distance(from: bodyStart, to: raw.endIndex)
        guard available >= contentLength else { return nil }
        let bodyEnd = raw.index(bodyStart, offsetBy: contentLength)
        let body = raw.subdata(in: bodyStart..<bodyEnd)
        return HTTPRequest(method: method, path: path, headers: headerText, body: body)
    }

    private func handleRequest(_ request: HTTPRequest, connection: NWConnection) async {
        let pathOnly = request.path.split(separator: "?").first.map(String.init) ?? request.path
        if request.method == "GET", pathOnly == "/" || pathOnly.hasPrefix("/index") {
            respond(connection, status: 200, reason: "OK", contentType: "text/html; charset=utf-8", body: Data(Self.uploadHTML.utf8))
            return
        }

        if request.method == "POST", pathOnly.hasPrefix("/upload") {
            if let file = parseMultipart(body: request.body, headers: request.headers) {
                let ok = await onFileReceived?(file.data, file.filename) ?? false
                if ok {
                    importedCount += 1
                    respond(connection, status: 200, reason: "OK", contentType: "text/plain; charset=utf-8", body: Data("OK".utf8))
                } else {
                    failedCount += 1
                    respond(connection, status: 500, reason: "Import Failed", contentType: "text/plain; charset=utf-8", body: Data("Import failed".utf8))
                }
            } else {
                respond(connection, status: 400, reason: "Bad Request", body: Data("No file".utf8))
            }
            return
        }

        respond(connection, status: 404, reason: "Not Found", body: Data("Not Found".utf8))
    }

    private nonisolated func respond(
        _ connection: NWConnection,
        status: Int,
        reason: String,
        contentType: String = "text/plain; charset=utf-8",
        body: Data
    ) {
        let header = """
        HTTP/1.1 \(status) \(reason)\r
        Content-Type: \(contentType)\r
        Content-Length: \(body.count)\r
        Connection: close\r
        Access-Control-Allow-Origin: *\r
        \r

        """
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private struct UploadedFile {
        let filename: String
        let data: Data
    }

    private func parseMultipart(body: Data, headers: String) -> UploadedFile? {
        let lower = headers.lowercased()
        guard let boundaryRange = lower.range(of: "boundary=") else { return nil }
        var boundary = String(headers[boundaryRange.upperBound...])
            .split(whereSeparator: { $0.isNewline || $0 == ";" })
            .first
            .map(String.init) ?? ""
        boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\" \t"))
        guard !boundary.isEmpty else { return nil }

        let marker = Data("--\(boundary)".utf8)
        guard let first = body.range(of: marker) else { return nil }
        var cursor = first.upperBound
        if body[cursor..<body.endIndex].starts(with: Data("\r\n".utf8)) {
            cursor = body.index(cursor, offsetBy: 2)
        }
        guard let nextBoundary = body.range(of: marker, in: cursor..<body.endIndex) else { return nil }
        let part = body.subdata(in: cursor..<nextBoundary.lowerBound)
        guard let partHeaderEnd = part.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let partHeaders = String(data: part.subdata(in: part.startIndex..<partHeaderEnd.lowerBound), encoding: .utf8) ?? ""
        var fileData = part.subdata(in: partHeaderEnd.upperBound..<part.endIndex)
        if fileData.count >= 2, fileData.suffix(2) == Data("\r\n".utf8) {
            fileData.removeLast(2)
        }
        var filename = "upload.bin"
        if let nameRange = partHeaders.range(of: "filename=\"", options: .caseInsensitive) {
            let rest = partHeaders[nameRange.upperBound...]
            if let end = rest.firstIndex(of: "\"") {
                filename = String(rest[..<end])
            }
        }
        // Prefer first file part if multiple; skip non-file fields.
        if !partHeaders.lowercased().contains("filename=") {
            // Try next part recursively by slicing remaining body.
            let restStart = nextBoundary.lowerBound
            if restStart < body.endIndex {
                return parseMultipart(body: body.subdata(in: restStart..<body.endIndex), headers: headers)
            }
            return nil
        }
        return UploadedFile(filename: filename, data: fileData)
    }

    private static let uploadHTML = #"""
    <!doctype html>
    <html lang="en"><head>
    <meta charset="utf-8"/>
    <meta name="viewport" content="width=device-width,initial-scale=1"/>
    <title>Mixtube Wi‑Fi Import</title>
    <style>
      :root { color-scheme: dark; }
      * { box-sizing: border-box; }
      body {
        font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
        background: #111; color: #eee;
        padding: 24px; max-width: 640px; margin: 0 auto;
      }
      h1 { margin: 0 0 8px; font-size: 28px; }
      .sub { color: #aaa; margin: 0 0 20px; line-height: 1.4; }
      .box {
        border: 2px dashed #555; border-radius: 14px;
        padding: 28px 20px; text-align: center; background: #1a1a1a;
      }
      .box.drag { border-color: #f97316; background: #22180f; }
      #file { display: none; }
      .pick {
        display: inline-block; margin-top: 8px; padding: 12px 18px;
        border-radius: 10px; background: #f97316; color: #111;
        font-weight: 700; cursor: pointer; border: 0;
      }
      .summary { margin: 18px 0 8px; color: #bbb; font-size: 14px; }
      #list { list-style: none; padding: 0; margin: 0; display: grid; gap: 10px; }
      .row {
        background: #1c1c1c; border: 1px solid #2a2a2a; border-radius: 12px;
        padding: 12px 14px;
      }
      .top { display: flex; justify-content: space-between; gap: 12px; align-items: baseline; }
      .name {
        font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
      }
      .meta { color: #888; font-size: 12px; flex-shrink: 0; }
      .bar {
        margin-top: 10px; height: 8px; border-radius: 999px; background: #333; overflow: hidden;
      }
      .fill {
        height: 100%; width: 0%; border-radius: 999px; background: #f97316;
        transition: width .12s linear;
      }
      .fill.done { background: #22c55e; }
      .fill.fail { background: #ef4444; width: 100% !important; }
      .status { margin-top: 8px; font-size: 12px; color: #aaa; }
      .status.ok { color: #86efac; }
      .status.err { color: #fca5a5; }
      .status.run { color: #fdba74; }
    </style>
    </head><body>
    <h1>Mixtube</h1>
    <p class="sub">Choose audio files to import onto this phone. Progress for each track appears below.</p>
    <div class="box" id="drop">
      <div>Drop files here or</div>
      <label class="pick" for="file">Select files</label>
      <input id="file" type="file" accept="audio/*,video/mp4,video/quicktime,.mp3,.m4a,.flac,.wav,.aac,.ogg,.opus" multiple/>
    </div>
    <div class="summary" id="summary">No files yet.</div>
    <ul id="list"></ul>
    <script>
    const input = document.getElementById('file');
    const listEl = document.getElementById('list');
    const summaryEl = document.getElementById('summary');
    const drop = document.getElementById('drop');
    const queue = [];
    let running = false;

    function fmtSize(n) {
      if (n < 1024) return n + ' B';
      if (n < 1024 * 1024) return (n / 1024).toFixed(1) + ' KB';
      return (n / (1024 * 1024)).toFixed(1) + ' MB';
    }

    function updateSummary() {
      const total = queue.length;
      const done = queue.filter(i => i.state === 'done').length;
      const fail = queue.filter(i => i.state === 'fail').length;
      const active = queue.filter(i => i.state === 'uploading' || i.state === 'pending').length;
      if (!total) { summaryEl.textContent = 'No files yet.'; return; }
      summaryEl.textContent = total + ' track(s) · ' + done + ' imported · ' + fail + ' failed · ' + active + ' in progress';
    }

    function renderItem(item) {
      const pct = Math.max(0, Math.min(100, Math.round(item.progress || 0)));
      let statusText = 'Waiting…';
      let statusClass = '';
      let fillClass = 'fill';
      if (item.state === 'uploading') {
        statusText = 'Uploading ' + pct + '%';
        statusClass = 'run';
      } else if (item.state === 'done') {
        statusText = 'Imported';
        statusClass = 'ok';
        fillClass = 'fill done';
      } else if (item.state === 'fail') {
        statusText = item.error || 'Failed';
        statusClass = 'err';
        fillClass = 'fill fail';
      }
      item.row.innerHTML =
        '<div class="top"><div class="name"></div><div class="meta"></div></div>' +
        '<div class="bar"><div class="' + fillClass + '" style="width:' + (item.state === 'fail' ? 100 : pct) + '%"></div></div>' +
        '<div class="status ' + statusClass + '"></div>';
      item.row.querySelector('.name').textContent = item.file.name;
      item.row.querySelector('.meta').textContent = fmtSize(item.file.size);
      item.row.querySelector('.status').textContent = statusText;
    }

    function enqueue(files) {
      const arr = [...files].filter(Boolean);
      if (!arr.length) return;
      for (const file of arr) {
        const row = document.createElement('li');
        row.className = 'row';
        listEl.appendChild(row);
        const item = { file, row, state: 'pending', progress: 0, error: '' };
        queue.push(item);
        renderItem(item);
      }
      updateSummary();
      pump();
    }

    function uploadOne(item) {
      return new Promise((resolve) => {
        item.state = 'uploading';
        item.progress = 0;
        renderItem(item);
        updateSummary();
        const fd = new FormData();
        fd.append('file', item.file, item.file.name);
        const xhr = new XMLHttpRequest();
        xhr.open('POST', '/upload');
        xhr.upload.onprogress = (ev) => {
          if (!ev.lengthComputable) return;
          item.progress = (ev.loaded / ev.total) * 100;
          renderItem(item);
        };
        xhr.onload = () => {
          if (xhr.status >= 200 && xhr.status < 300) {
            item.state = 'done';
            item.progress = 100;
          } else {
            item.state = 'fail';
            item.error = 'Server error ' + xhr.status;
          }
          renderItem(item);
          updateSummary();
          resolve();
        };
        xhr.onerror = () => {
          item.state = 'fail';
          item.error = 'Network error';
          renderItem(item);
          updateSummary();
          resolve();
        };
        xhr.send(fd);
      });
    }

    async function pump() {
      if (running) return;
      running = true;
      while (true) {
        const next = queue.find(i => i.state === 'pending');
        if (!next) break;
        await uploadOne(next);
      }
      running = false;
      updateSummary();
    }

    input.addEventListener('change', () => {
      enqueue(input.files);
      input.value = '';
    });

    ;['dragenter','dragover'].forEach(type => {
      drop.addEventListener(type, (e) => {
        e.preventDefault(); e.stopPropagation();
        drop.classList.add('drag');
      });
    });
    ;['dragleave','drop'].forEach(type => {
      drop.addEventListener(type, (e) => {
        e.preventDefault(); e.stopPropagation();
        drop.classList.remove('drag');
      });
    });
    drop.addEventListener('drop', (e) => {
      enqueue(e.dataTransfer && e.dataTransfer.files);
    });
    </script>
    </body></html>
    """#

    /// Prefer Wi‑Fi (en0), then other en* / bridge / personal hotspot interfaces.
    static func primaryLANAddress() -> String? {
        var candidates: [(priority: Int, ip: String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = ptr.pointee
            let flags = Int32(interface.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else {
                continue
            }
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: interface.ifa_name)
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostname)
            guard !ip.hasPrefix("127."), !ip.hasPrefix("169.254.") else { continue }
            let priority: Int
            if name == "en0" { priority = 0 }
            else if name.hasPrefix("en") { priority = 1 }
            else if name.hasPrefix("bridge") || name.hasPrefix("ap") { priority = 2 }
            else { priority = 3 }
            candidates.append((priority, ip))
        }
        return candidates.sorted { $0.priority < $1.priority }.first?.ip
    }
}

/// One finished Mac save file offered to Mixtube on iPhone. Not used by the system share sheet.
struct MacSaveTrackRecord: Codable, Identifiable, Equatable, Sendable {
    var id: String { videoId }
    let videoId: String
    let title: String
    let artist: String
    let durationSeconds: Int
    let byteCount: Int64
    let fileExtension: String
    let hasCover: Bool
}

private struct MacSaveTrackListBody: Codable {
    let tracks: [MacSaveTrackRecord]
}

struct MacSaveDownloadRequest: Codable, Equatable, Sendable {
    let videoId: String
    let title: String
    let artist: String
    let durationSeconds: Int
    let thumbnailURL: String?
}

struct MacSaveDownloadStatus: Codable, Equatable, Sendable {
    let videoId: String
    let state: String
    /// 0...1 while the Mac is saving the file. Omitted by older peers.
    var fraction: Double? = nil
    /// 0...1 of the file the Mac has already handed to the phone. Omitted until that send starts.
    var sentFraction: Double? = nil

    init(videoId: String, state: String, fraction: Double? = nil, sentFraction: Double? = nil) {
        self.videoId = videoId
        self.state = state
        self.fraction = fraction
        self.sentFraction = sentFraction
    }

    private enum CodingKeys: String, CodingKey {
        case videoId, state, fraction, sentFraction
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        videoId = try container.decode(String.self, forKey: .videoId)
        state = try container.decode(String.self, forKey: .state)
        fraction = try container.decodeIfPresent(Double.self, forKey: .fraction)
        sentFraction = try container.decodeIfPresent(Double.self, forKey: .sentFraction)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(videoId, forKey: .videoId)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(fraction, forKey: .fraction)
        try container.encodeIfPresent(sentFraction, forKey: .sentFraction)
    }
}

private struct MacSaveDownloadRequestBody: Codable {
    let tracks: [MacSaveDownloadRequest]
}

private struct MacSaveDownloadStatusBody: Codable {
    let items: [MacSaveDownloadStatus]
}

private struct MacSavePairRequest: Codable {
    let code: String
}

private struct MacSavePairResponse: Codable {
    let token: String
}

enum MacSaveProbe {
    static let tag = "YTLite.MacSave"
    private static let lock = NSLock()
    /// Last printed percent for each stage, so one transfer does not silence another.
    private static var lastLoggedPercent: [String: Int] = [:]
    private static var lastLogAt: [String: TimeInterval] = [:]

    static func reset(_ stage: String? = nil) {
        #if DEBUG
        lock.lock()
        if let stage {
            lastLoggedPercent.removeValue(forKey: stage)
            lastLogAt.removeValue(forKey: stage)
        } else {
            lastLoggedPercent.removeAll()
            lastLogAt.removeAll()
        }
        lock.unlock()
        #endif
    }

    static func log(_ stage: String, _ detail: String = "") {
        #if DEBUG
        let suffix = detail.isEmpty ? "" : " \(detail)"
        print("[\(tag)] [\(stage)]\(suffix)")
        #endif
    }

    /// Repeats a stage at most once per interval. Used for polls that would otherwise print every tick.
    static func logThrottled(_ stage: String, _ detail: String = "", interval: TimeInterval = 2) {
        #if DEBUG
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        let previous = lastLogAt[stage] ?? -.infinity
        let should = now - previous >= interval
        if should { lastLogAt[stage] = now }
        lock.unlock()
        guard should else { return }
        log(stage, detail)
        #endif
    }

    /// Logs the first sample, each +10%, and 100%. Avoids a line per socket chunk.
    static func logProgress(_ stage: String, received: Int64, total: Int64) {
        #if DEBUG
        let percent = total > 0 ? Int((Double(received) * 100 / Double(total)).rounded()) : -1
        logPercent(stage, percent, step: 10, detail: "received=\(received) total=\(total) pct=\(percent)")
        #endif
    }

    /// Logs the first sample, each +5%, and 100% of a 0...1 progress value.
    static func logFraction(_ stage: String, _ fraction: Double, detail: String = "") {
        #if DEBUG
        let percent = Int((min(1, max(0, fraction)) * 100).rounded())
        let extra = detail.isEmpty ? "" : " \(detail)"
        logPercent(stage, percent, step: 5, detail: "pct=\(percent)\(extra)")
        #endif
    }

    private static func logPercent(_ stage: String, _ percent: Int, step: Int, detail: String) {
        #if DEBUG
        lock.lock()
        let previous = lastLoggedPercent[stage] ?? -1
        let should = percent < 0 || previous < 0 || percent >= 100 || percent >= previous + step
        if should { lastLoggedPercent[stage] = percent }
        lock.unlock()
        guard should else { return }
        log(stage, detail)
        #endif
    }
}

enum MacSaveTransferError: Error {
    case unauthorized
    case failed
    case unreachable
}

enum MacSaveLink {
    static let uriPrefix = "mac-save:"
    static let legacyURIPrefix = "mac-cache:"

    static func uri(for videoId: String) -> String {
        uriPrefix + videoId
    }

    static func isTransferURI(_ uri: String?) -> Bool {
        remoteId(from: uri) != nil
    }

    static func remoteId(from uri: String?) -> String? {
        guard let uri, !uri.isEmpty else { return nil }
        if uri.hasPrefix(uriPrefix) {
            let id = String(uri.dropFirst(uriPrefix.count))
            return id.isEmpty ? nil : id
        }
        if uri.hasPrefix(legacyURIPrefix) {
            let id = String(uri.dropFirst(legacyURIPrefix.count))
            return id.isEmpty ? nil : id
        }
        return nil
    }

    static func payload(host: String, code: String) -> String {
        var parts = URLComponents()
        parts.scheme = "ytlite"
        parts.host = "mac-save"
        parts.queryItems = [
            URLQueryItem(name: "host", value: host),
            URLQueryItem(name: "port", value: String(MacSaveHTTP.port)),
            URLQueryItem(name: "code", value: code),
        ]
        return parts.string ?? ""
    }

    static func parse(_ raw: String) -> (host: String, code: String)? {
        guard let components = URLComponents(string: raw),
              components.scheme == "ytlite",
              components.host == "mac-save" || components.host == "mac-cache"
        else { return nil }
        let items = components.queryItems ?? []
        let host = items.first { $0.name == "host" }?.value ?? ""
        let code = items.first { $0.name == "code" }?.value ?? ""
        guard MacSaveHTTP.isIPv4(host),
              (4...8).contains(code.count),
              code.allSatisfy(\.isNumber)
        else { return nil }
        return (host, code)
    }
}

enum MacSaveHTTP {
    static let port: UInt16 = 8788

    static func isSafeTrackID(_ id: String) -> Bool {
        guard (6...64).contains(id.count) else { return false }
        return id.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
        }
    }

    static func isIPv4(_ raw: String) -> Bool {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard let value = Int(part), (0...255).contains(value), part.count <= 3 else { return false }
            return true
        }
    }

    static func peerParameters() -> NWParameters {
        let params = NWParameters.tcp
        // AWDL / peer-to-peer needs the restricted multicast entitlement.
        // Without it, Bonjour registration fails with kDNSServiceErr_NoAuth (-65555).
        // Mac and iPhone on the same Wi-Fi discover each other over infrastructure mDNS.
        params.includePeerToPeer = false
        params.allowLocalEndpointReuse = true
        return params
    }

    static func exchange(
        endpoint: NWEndpoint,
        requestData: Data,
        fileDestination: URL?,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> (status: Int, data: Data) {
        let connection = NWConnection(to: endpoint, using: peerParameters())
        let queue = DispatchQueue(label: "ytlite.mac-save.client")
        try await waitUntilReady(connection, queue: queue)
        defer { connection.cancel() }
        try await send(connection, data: requestData)
        return try await readResponse(connection, fileDestination: fileDestination, onProgress: onProgress)
    }

    static func requestData(method: String, path: String, token: String?, body: Data?) -> Data {
        var lines = [
            "\(method) \(path) HTTP/1.1",
            "Host: mixtube.local",
            "Connection: close",
        ]
        if let token {
            lines.append("Authorization: Bearer \(token)")
        }
        if let body {
            lines.append("Content-Type: application/json")
            lines.append("Content-Length: \(body.count)")
        }
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(Data("\r\n\r\n".utf8))
        if let body { data.append(body) }
        return data
    }

    private static let connectTimeout: TimeInterval = 4

    private static func waitUntilReady(_ connection: NWConnection, queue: DispatchQueue) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let gate = ResumeOnce()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + connectTimeout)
                timer.setEventHandler {
                    connection.cancel()
                    gate.run { continuation.resume(throwing: MacSaveTransferError.unreachable) }
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        timer.cancel()
                        gate.run { continuation.resume() }
                    case .failed(let error):
                        timer.cancel()
                        gate.run { continuation.resume(throwing: error) }
                    case .cancelled:
                        timer.cancel()
                        gate.run { continuation.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                timer.resume()
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func send(_ connection: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private static func receive(_ connection: NWConnection) async throws -> (Data?, Bool) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data?, Bool), Error>) in
                let gate = ResumeOnce()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .failed(let error):
                        gate.run { continuation.resume(throwing: error) }
                    case .cancelled:
                        gate.run { continuation.resume(returning: (nil, true)) }
                    default:
                        break
                    }
                }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    if let error {
                        gate.run { continuation.resume(throwing: error) }
                    } else {
                        gate.run { continuation.resume(returning: (data, isComplete)) }
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func readResponse(
        _ connection: NWConnection,
        fileDestination: URL?,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> (status: Int, data: Data) {
        let marker = Data("\r\n\r\n".utf8)
        var buffer = Data()
        var status = 0
        var contentLength = 0
        var headerParsed = false
        var body = Data()
        var receivedBody = 0
        var file: FileHandle?
        if let fileDestination {
            FileManager.default.createFile(atPath: fileDestination.path, contents: nil)
            file = try FileHandle(forWritingTo: fileDestination)
        }
        defer { try? file?.close() }
        MacSaveProbe.reset("rx")

        while true {
            try Task.checkCancellation()
            let (chunk, isComplete) = try await receive(connection)
            if let chunk, !chunk.isEmpty { buffer.append(chunk) }
            if !headerParsed, let headerEnd = buffer.range(of: marker) {
                let headerText = String(data: buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound), encoding: .utf8) ?? ""
                status = statusCode(from: headerText)
                contentLength = lengthValue(from: headerText)
                let statusLine = headerText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                MacSaveProbe.log(
                    "hdr",
                    "status=\(status) contentLength=\(contentLength) prefix=\(prefixCount(buffer, headerEnd: headerEnd)) line=\(statusLine)"
                )
                guard contentLength <= 512 * 1024 * 1024 else { throw MacSaveTransferError.failed }
                headerParsed = true
                let prefix = buffer.subdata(in: headerEnd.upperBound..<buffer.endIndex)
                buffer.removeAll(keepingCapacity: false)
                receivedBody += try appendBody(prefix, file: file, memory: &body)
                if contentLength > 0 {
                    onProgress?(Int64(receivedBody), Int64(contentLength))
                    MacSaveProbe.logProgress("rx", received: Int64(receivedBody), total: Int64(contentLength))
                } else {
                    MacSaveProbe.log("rx-skip", "contentLength=0 received=\(receivedBody)")
                }
            } else if headerParsed, !buffer.isEmpty {
                receivedBody += try appendBody(buffer, file: file, memory: &body)
                buffer.removeAll(keepingCapacity: false)
                if contentLength > 0 {
                    onProgress?(Int64(receivedBody), Int64(contentLength))
                    MacSaveProbe.logProgress("rx", received: Int64(receivedBody), total: Int64(contentLength))
                }
            } else if let chunk {
                MacSaveProbe.log("rx-hold", "chunk=\(chunk.count) headerParsed=\(headerParsed) complete=\(isComplete)")
            }
            if headerParsed, receivedBody >= contentLength { break }
            if isComplete {
                if headerParsed, receivedBody < contentLength {
                    throw MacSaveTransferError.failed
                }
                break
            }
        }
        return (status, body)
    }

    private static func appendBody(_ data: Data, file: FileHandle?, memory: inout Data) throws -> Int {
        guard !data.isEmpty else { return 0 }
        if let file {
            try file.write(contentsOf: data)
        } else {
            memory.append(data)
        }
        return data.count
    }

    private static func prefixCount(_ buffer: Data, headerEnd: Range<Data.Index>) -> Int {
        buffer.distance(from: headerEnd.upperBound, to: buffer.endIndex)
    }

    private static func statusCode(from header: String) -> Int {
        let line = header.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2 else { return 0 }
        return Int(parts[1]) ?? 0
    }

    private static func lengthValue(from header: String) -> Int {
        for line in header.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
            return Int(raw) ?? 0
        }
        return 0
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        guard first else { return }
        body()
    }
}

struct MacSaveActiveSend: Identifiable, Equatable {
    let id: UUID
    let videoId: String
    var sentBytes: Int64
    var totalBytes: Int64
}

#if targetEnvironment(macCatalyst)
/// Mac listens only while “Send to iPhone” is open. A pairing code is required before any file is sent.
@MainActor
final class MacSaveTransferServer: ObservableObject {
    static let shared = MacSaveTransferServer()

    @Published private(set) var pairingCode = ""
    @Published private(set) var listenAddress: String?
    @Published private(set) var activeSends: [MacSaveActiveSend] = []
    @Published private(set) var isRunning = false
    @Published private(set) var lastError: String?
    @Published private(set) var servedCount = 0
    @Published private(set) var connectedCount = 0
    /// Library used when the phone asks this Mac to download a catalog song.
    weak var downloadLibraryStore: LibraryStore?

    private var listener: NWListener?
    /// Bumped on every start and stop so a cancelled listener cannot publish a stale error.
    private var startGeneration = 0
    /// Bonjour is optional. A failed advertisement must not take down the TCP listener.
    private var publisher: NetService?
    private var legacyPublisher: NetService?
    private var token = ""
    private var tracks: [MacSaveTrackRecord] = []
    private var audioFiles: [String: URL] = [:]
    private var coverFiles: [String: URL] = [:]
    private var downloadRequests: [String: MacSaveDownloadRequest] = [:]
    private var downloadStates: [String: String] = [:]
    /// Host → last time that iPhone checked in. Each transfer is its own short connection, so presence is a heartbeat.
    private var connectedHosts: [String: Date] = [:]
    /// Hosts with a file send still in progress stay counted even if a heartbeat is late.
    private var transferHosts: [String: Int] = [:]
    private var presenceTimer: Timer?
    private let presenceTimeout: TimeInterval = 5
    private let bonjourType = "_mixtube-save._tcp."
    private let legacyBonjourType = "_mixtube-cache._tcp."

    private init() {}

    func start(tracks: [MacSaveTrackRecord], audio: [String: URL], covers: [String: URL]) {
        startGeneration += 1
        let generation = startGeneration
        let retiring = listener
        listener = nil
        retiring?.stateUpdateHandler = nil
        retiring?.cancel()
        presenceTimer?.invalidate()
        presenceTimer = nil
        publisher?.stop()
        legacyPublisher?.stop()
        publisher = nil
        legacyPublisher = nil
        self.tracks = tracks
        audioFiles = audio
        coverFiles = covers
        pairingCode = Self.freshPairingCode(avoiding: "")
        token = UUID().uuidString
        servedCount = 0
        lastError = nil
        MacSaveProbe.reset()
        listenAddress = nil
        isRunning = false
        activeSends = []
        connectedHosts = [:]
        transferHosts = [:]
        connectedCount = 0
        downloadRequests = [:]
        downloadStates = [:]
        MacSongSaveDownloads.onSettled = { [weak self] videoId, saved in
            self?.noteDownloadSettled(videoId: videoId, saved: saved)
        }
        // cancel() frees the port asynchronously. Binding again in the same turn raises EADDRINUSE.
        let delay: UInt64 = retiring == nil ? 0 : 250_000_000
        Task { @MainActor in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            self.openListener(generation: generation, attempt: 0)
        }
    }

    private func openListener(generation: Int, attempt: Int) {
        guard generation == startGeneration else { return }
        do {
            // Do not set `listener.service`. On this Mac, Bonjour registration returns
            // kDNSServiceErr_NoAuth (-65555) and that failure closes the whole listener.
            let listener = try NWListener(using: MacSaveHTTP.peerParameters(), on: NWEndpoint.Port(rawValue: MacSaveHTTP.port)!)
            listener.newConnectionHandler = { [weak self] connection in
                Self.accept(connection) { request in
                    await self?.handle(request, connection: connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, generation == self.startGeneration else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.lastError = nil
                        self.listenAddress = WiFiImportServer.primaryLANAddress()
                        if self.listenAddress == nil {
                            self.lastError = L("import.mac.no_address")
                        }
                        self.publishBonjour()
                        self.startPresenceTimer()
                    case .failed(let error):
                        self.handleListenerFailure(error, listener: listener, generation: generation, attempt: attempt)
                    case .cancelled:
                        if self.listener === listener {
                            self.isRunning = false
                        }
                    default:
                        break
                    }
                }
            }
            listener.start(queue: DispatchQueue(label: "ytlite.mac-save.listen", qos: .userInitiated))
            self.listener = listener
        } catch {
            handleListenerFailure(error, listener: nil, generation: generation, attempt: attempt)
        }
    }

    private func handleListenerFailure(_ error: Error, listener failed: NWListener?, generation: Int, attempt: Int) {
        guard generation == startGeneration else { return }
        failed?.stateUpdateHandler = nil
        failed?.cancel()
        if listener === failed {
            listener = nil
        }
        isRunning = false
        guard Self.isAddressInUse(error), attempt < 6 else {
            lastError = Self.isAddressInUse(error) ? L("import.mac.port_in_use") : error.localizedDescription
            return
        }
        lastError = nil
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.openListener(generation: generation, attempt: attempt + 1)
        }
    }

    private static func isAddressInUse(_ error: Error) -> Bool {
        if let nw = error as? NWError, case .posix(let code) = nw, code == .EADDRINUSE {
            return true
        }
        let text = error.localizedDescription.lowercased()
        return text.contains("address already in use") || text.contains("错误 48") || text.contains("error 48")
    }

    /// Phone sent catalog songs. Already stored files are offered immediately; the rest are downloaded.
    func enqueueDownloads(_ requests: [MacSaveDownloadRequest]) async -> [MacSaveDownloadStatus] {
        var accepted: [MacSaveDownloadRequest] = []
        var seen = Set<String>()
        for request in requests {
            let videoId = request.videoId
            guard seen.insert(videoId).inserted,
                  MacSaveHTTP.isSafeTrackID(videoId),
                  !LocalTrackID.isLocal(videoId)
            else { continue }
            downloadRequests[videoId] = request
            accepted.append(request)
        }
        // Open the list before any disk lookup, so the window is up when the phone taps Sync.
        let alreadyVisible = Set(accepted.map(\.videoId).filter { audioFiles[$0] != nil })
        if !accepted.isEmpty {
            MacPhoneSyncBoard.shared.present(accepted, ready: alreadyVisible)
        }
        var items: [MacSaveDownloadStatus] = []
        var toStart: [MacSaveDownloadRequest] = []
        for request in accepted {
            let videoId = request.videoId
            let alreadyOffered = audioFiles[videoId] != nil
            let stored = await PlaybackMediaStore.shared.localFileURL(videoId: videoId) != nil
            if alreadyOffered || stored {
                await attachSavedFile(videoId: videoId)
                downloadStates[videoId] = "ready"
                items.append(MacSaveDownloadStatus(videoId: videoId, state: "ready"))
                MacSaveProbe.log("enqueue", "id=\(videoId) state=ready stored=\(stored ? 1 : 0) title=\(request.title)")
                if !alreadyVisible.contains(videoId) {
                    MacPhoneSyncBoard.shared.noteDownloaded(videoId)
                }
            } else if downloadStates[videoId] == "queued" {
                items.append(MacSaveDownloadStatus(videoId: videoId, state: "queued"))
                MacSaveProbe.log("enqueue", "id=\(videoId) state=already-queued title=\(request.title)")
            } else {
                downloadStates[videoId] = "queued"
                toStart.append(request)
                items.append(MacSaveDownloadStatus(videoId: videoId, state: "queued"))
                MacSaveProbe.log("enqueue", "id=\(videoId) state=queued title=\(request.title)")
            }
        }
        let store = downloadLibraryStore
        for request in toStart {
            MacSongSaveDownloads.start(
                videoId: request.videoId,
                thumbnailURL: request.thumbnailURL.flatMap(URL.init(string:)),
                libraryStore: store
            )
        }
        return items
    }

    func noteDownloadSettled(videoId: String, saved: Bool) {
        guard downloadRequests[videoId] != nil || downloadStates[videoId] != nil else { return }
        MacSaveProbe.log("download-settled", "id=\(videoId) saved=\(saved ? 1 : 0)")
        if saved {
            MacPhoneSyncBoard.shared.noteDownloaded(videoId)
            Task { await self.attachSavedFile(videoId: videoId) }
        } else if audioFiles[videoId] == nil {
            downloadStates[videoId] = "failed"
            MacPhoneSyncBoard.shared.noteDownloadFailed(videoId)
        }
    }

    private func statusItems() -> [MacSaveDownloadStatus] {
        let index = MacSavedMediaIndex.shared
        return downloadStates.keys.sorted().map { videoId in
            let ready = audioFiles[videoId] != nil
            let state = ready ? "ready" : (downloadStates[videoId] ?? "queued")
            let fraction: Double?
            if ready {
                fraction = 1
            } else if let live = index.fractions[videoId] {
                fraction = live
            } else if index.videoIds.contains(videoId) {
                // The file is saved but not offered yet. Keep the last step instead of dropping to 0.
                fraction = 0.99
            } else {
                fraction = nil
            }
            let sent = sendFraction(videoId)
            if let fraction {
                MacSaveProbe.logFraction("dl.\(videoId)", fraction, detail: "state=\(state)")
            } else if !ready {
                MacSaveProbe.logThrottled("dl.\(videoId)", "state=\(state) fraction=nil")
            }
            if let sent {
                MacSaveProbe.logFraction("tx.\(videoId)", sent, detail: "state=\(state)")
            }
            return MacSaveDownloadStatus(
                videoId: videoId,
                state: state,
                fraction: fraction,
                sentFraction: sent
            )
        }
    }

    private func sendFraction(_ videoId: String) -> Double? {
        guard let send = activeSends.first(where: { $0.videoId == videoId }), send.totalBytes > 0 else {
            return nil
        }
        return min(1, Double(send.sentBytes) / Double(send.totalBytes))
    }

    private func attachSavedFile(videoId: String) async {
        guard let file = await PlaybackMediaStore.shared.localFileURL(videoId: videoId) else {
            MacSaveProbe.log("offer-miss", "id=\(videoId) reason=no-file")
            return
        }
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard size > 0 else {
            MacSaveProbe.log("offer-miss", "id=\(videoId) reason=empty")
            return
        }
        let request = downloadRequests[videoId]
        let ext = file.pathExtension.isEmpty ? "m4a" : file.pathExtension.lowercased()
        let cover = PlaybackSavedCover.fileURL(videoId: videoId)
        let hasCover = FileManager.default.fileExists(atPath: cover.path)
        let record = MacSaveTrackRecord(
            videoId: videoId,
            title: request?.title.isEmpty == false ? request!.title : videoId,
            artist: request?.artist ?? "",
            durationSeconds: request?.durationSeconds ?? 0,
            byteCount: size,
            fileExtension: ext,
            hasCover: hasCover
        )
        if let index = tracks.firstIndex(where: { $0.videoId == videoId }) {
            tracks[index] = record
        } else {
            tracks.append(record)
        }
        audioFiles[videoId] = file
        if hasCover {
            coverFiles[videoId] = cover
        }
        downloadStates[videoId] = "ready"
        MacSaveProbe.log("offer", "id=\(videoId) bytes=\(size) ext=\(ext) cover=\(hasCover ? 1 : 0)")
    }

    /// Updates the songs a paired phone can list and download. Does not rebind the port or change the pairing code.
    func replaceOffer(tracks: [MacSaveTrackRecord], audio: [String: URL], covers: [String: URL]) {
        self.tracks = tracks
        audioFiles = audio
        coverFiles = covers
    }

    func stop() {
        startGeneration += 1
        MacSongSaveDownloads.onSettled = nil
        downloadRequests = [:]
        downloadStates = [:]
        presenceTimer?.invalidate()
        presenceTimer = nil
        publisher?.stop()
        legacyPublisher?.stop()
        publisher = nil
        legacyPublisher = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        isRunning = false
        listenAddress = nil
        activeSends = []
        connectedHosts = [:]
        transferHosts = [:]
        connectedCount = 0
        token = ""
        tracks = []
        audioFiles = [:]
        coverFiles = [:]
    }

    /// Replaces the code shown for a new pairing. Phones that already hold a token stay connected.
    func refreshPairingCode() {
        guard !token.isEmpty else { return }
        pairingCode = Self.freshPairingCode(avoiding: pairingCode)
    }

    private static func freshPairingCode(avoiding current: String) -> String {
        for _ in 0..<8 {
            let next = String(format: "%06d", Int.random(in: 0...999_999))
            if next != current { return next }
        }
        let bumped = ((Int(current) ?? 0) + 1) % 1_000_000
        return String(format: "%06d", bumped)
    }

    private func publishBonjour() {
        publisher?.stop()
        legacyPublisher?.stop()
        let service = NetService(
            domain: "local.",
            type: bonjourType,
            name: "Mixtube Mac",
            port: Int32(MacSaveHTTP.port)
        )
        service.includesPeerToPeer = false
        service.schedule(in: .main, forMode: .common)
        service.publish()
        publisher = service
        let legacy = NetService(
            domain: "local.",
            type: legacyBonjourType,
            name: "Mixtube Mac",
            port: Int32(MacSaveHTTP.port)
        )
        legacy.includesPeerToPeer = false
        legacy.schedule(in: .main, forMode: .common)
        legacy.publish()
        legacyPublisher = legacy
    }

    private nonisolated static func accept(
        _ connection: NWConnection,
        onRequest: @escaping @Sendable (WiFiImportServer.HTTPRequest) async -> Void
    ) {
        connection.start(queue: DispatchQueue(label: "ytlite.mac-save.conn", qos: .userInitiated))
        readHTTP(connection: connection, buffer: Data(), onRequest: onRequest)
    }

    private nonisolated static func readHTTP(
        connection: NWConnection,
        buffer: Data,
        onRequest: @escaping @Sendable (WiFiImportServer.HTTPRequest) async -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, isComplete, error in
            if error != nil {
                connection.cancel()
                return
            }
            var next = buffer
            if let data, !data.isEmpty { next.append(data) }
            if let request = WiFiImportServer.tryParseHTTPRequest(next) {
                Task { await onRequest(request) }
                return
            }
            if isComplete || next.count > 2 * 1024 * 1024 {
                connection.cancel()
                return
            }
            readHTTP(connection: connection, buffer: next, onRequest: onRequest)
        }
    }

    private func handle(_ request: WiFiImportServer.HTTPRequest, connection: NWConnection) {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        let parts = path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        if request.method == "POST", parts == ["v1", "pair"] {
            let code = (try? JSONDecoder().decode(MacSavePairRequest.self, from: request.body))?.code
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard code == pairingCode, !token.isEmpty,
                  let body = try? JSONEncoder().encode(MacSavePairResponse(token: token))
            else {
                Self.respond(connection, status: 401, body: Data("{}".utf8))
                return
            }
            noteConnected(connection)
            Self.respond(connection, status: 200, type: "application/json", body: body)
            return
        }

        guard bearer(request.headers) == token, !token.isEmpty else {
            Self.respond(connection, status: 401, body: Data("{}".utf8))
            return
        }
        if request.method == "POST", parts == ["v1", "leave"] {
            noteLeft(connection)
            Self.respond(connection, status: 200, body: Data("{}".utf8))
            return
        }
        noteConnected(connection)
        if request.method == "POST", parts == ["v1", "ping"] {
            Self.respond(connection, status: 200, body: Data("{}".utf8))
            return
        }
        if request.method == "POST", parts == ["v1", "downloads"] {
            let decoded = try? JSONDecoder().decode(MacSaveDownloadRequestBody.self, from: request.body)
            let requested = decoded?.tracks ?? []
            Task { @MainActor in
                let items = await self.enqueueDownloads(requested)
                let body = (try? JSONEncoder().encode(MacSaveDownloadStatusBody(items: items))) ?? Data("{}".utf8)
                Self.respond(connection, status: 200, type: "application/json", body: body)
            }
            return
        }
        if request.method == "GET", parts == ["v1", "downloads"] {
            let body = (try? JSONEncoder().encode(MacSaveDownloadStatusBody(items: statusItems()))) ?? Data("{}".utf8)
            Self.respond(connection, status: 200, type: "application/json", body: body)
            return
        }
        if request.method == "GET", parts == ["v1", "tracks"],
           let body = try? JSONEncoder().encode(MacSaveTrackListBody(tracks: tracks)) {
            Self.respond(connection, status: 200, type: "application/json", body: body)
            return
        }
        if request.method == "GET", parts.count == 4, parts[0] == "v1", parts[1] == "tracks",
           MacSaveHTTP.isSafeTrackID(parts[2]) {
            let videoId = parts[2]
            if parts[3] == "audio", let url = audioFiles[videoId] {
                let record = tracks.first { $0.videoId == videoId }
                let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                    ?? record?.byteCount
                    ?? 0
                let sendID = UUID()
                let host = Self.remoteHost(connection)
                activeSends.append(
                    MacSaveActiveSend(id: sendID, videoId: videoId, sentBytes: 0, totalBytes: fileSize)
                )
                let started = Self.respondFile(
                    connection,
                    url: url,
                    type: Self.audioType(for: url),
                    onProgress: { sent in
                        Task { @MainActor [weak self] in
                            guard let self, let index = self.activeSends.firstIndex(where: { $0.id == sendID }) else { return }
                            self.activeSends[index].sentBytes = sent
                            let total = self.activeSends[index].totalBytes
                            MacPhoneSyncBoard.shared.noteSyncProgress(videoId: videoId, sent: sent, total: total)
                        }
                    },
                    onFinished: { [weak self] in
                        Task { @MainActor in
                            guard let self else { return }
                            MacPhoneSyncBoard.shared.noteTransferred(videoId)
                            self.noteTransferEnded(host)
                            self.activeSends.removeAll { $0.id == sendID }
                            self.servedCount += 1
                        }
                    },
                    onFailure: { [weak self] in
                        Task { @MainActor in
                            self?.noteTransferEnded(host)
                            self?.activeSends.removeAll { $0.id == sendID }
                        }
                    }
                )
                if started {
                    noteTransferBegan(host)
                } else {
                    activeSends.removeAll { $0.id == sendID }
                }
                return
            }
            if parts[3] == "cover", let url = coverFiles[videoId] {
                Self.respondFile(connection, url: url, type: "image/jpeg", onFinished: {})
                return
            }
        }
        Self.respond(connection, status: 404, body: Data())
    }

    private func startPresenceTimer() {
        presenceTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.prunePresence()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        presenceTimer = timer
    }

    /// Drops phones that closed, crashed, or left the network without a final leave message.
    private func prunePresence() {
        let cutoff = Date().addingTimeInterval(-presenceTimeout)
        let kept = connectedHosts.filter { host, seen in
            transferHosts[host] != nil || seen > cutoff
        }
        guard kept.count != connectedHosts.count else { return }
        connectedHosts = kept
        connectedCount = connectedHosts.count
    }

    private func noteConnected(_ connection: NWConnection) {
        guard let host = Self.remoteHost(connection) else { return }
        let inserted = connectedHosts[host] == nil
        connectedHosts[host] = Date()
        if inserted { connectedCount = connectedHosts.count }
    }

    private func noteLeft(_ connection: NWConnection) {
        guard let host = Self.remoteHost(connection) else { return }
        transferHosts.removeValue(forKey: host)
        guard connectedHosts.removeValue(forKey: host) != nil else { return }
        connectedCount = connectedHosts.count
    }

    private func noteTransferBegan(_ host: String?) {
        guard let host else { return }
        transferHosts[host, default: 0] += 1
        if connectedHosts[host] == nil {
            connectedHosts[host] = Date()
            connectedCount = connectedHosts.count
        } else {
            connectedHosts[host] = Date()
        }
    }

    private func noteTransferEnded(_ host: String?) {
        guard let host else { return }
        let next = (transferHosts[host] ?? 0) - 1
        if next > 0 {
            transferHosts[host] = next
        } else {
            transferHosts.removeValue(forKey: host)
        }
    }

    private nonisolated static func remoteHost(_ connection: NWConnection) -> String? {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case let .hostPort(host, _) = endpoint else { return nil }
        let text = "\(host)"
        return text.isEmpty ? nil : text
    }

    private func bearer(_ headers: String) -> String? {
        for line in headers.split(separator: "\r\n") {
            let lower = line.lowercased()
            guard lower.hasPrefix("authorization:") else { continue }
            let value = line.dropFirst("authorization:".count).trimmingCharacters(in: .whitespaces)
            guard value.lowercased().hasPrefix("bearer ") else { return nil }
            return String(value.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func audioType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp3": return "audio/mpeg"
        case "m4a", "mp4", "aac": return "audio/mp4"
        default: return "application/octet-stream"
        }
    }

    private nonisolated static func respond(
        _ connection: NWConnection,
        status: Int,
        type: String = "application/json",
        body: Data
    ) {
        let reason = status == 200 ? "OK" : (status == 401 ? "Unauthorized" : "Not Found")
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    @discardableResult
    private nonisolated static func respondFile(
        _ connection: NWConnection,
        url: URL,
        type: String,
        onProgress: (@Sendable (Int64) -> Void)? = nil,
        onFinished: @escaping @Sendable () -> Void,
        onFailure: @escaping @Sendable () -> Void = {}
    ) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            respond(connection, status: 404, body: Data())
            return false
        }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: 0)
        let header = Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(size)\r\nConnection: close\r\n\r\n".utf8)
        let sender = FileSender(
            connection: connection,
            handle: handle,
            onProgress: onProgress,
            onFinished: onFinished,
            onFailure: onFailure
        )
        MacSaveProbe.log("tx-header", "bytes=\(size) type=\(type)")
        sender.send(next: header, readingFileAfter: true, countsAsFile: false)
        return true
    }
}

private final class FileSender: @unchecked Sendable {
    private let connection: NWConnection
    private let handle: FileHandle
    private let onProgress: (@Sendable (Int64) -> Void)?
    private let onFinished: @Sendable () -> Void
    private let onFailure: @Sendable () -> Void
    private let chunkSize = 64 * 1024
    private var fileBytes: Int64 = 0
    private var finished = false
    /// The send completion is async. Without this, the sender is released after the header is queued and the file is never read.
    private var selfRetain: FileSender?

    init(
        connection: NWConnection,
        handle: FileHandle,
        onProgress: (@Sendable (Int64) -> Void)?,
        onFinished: @escaping @Sendable () -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.handle = handle
        self.onProgress = onProgress
        self.onFinished = onFinished
        self.onFailure = onFailure
    }

    func send(next: Data, readingFileAfter: Bool, countsAsFile: Bool) {
        if selfRetain == nil { selfRetain = self }
        if next.isEmpty {
            finish()
            return
        }
        connection.send(content: next, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                MacSaveProbe.log("tx-fail", error.localizedDescription)
                try? self.handle.close()
                self.connection.cancel()
                self.onFailure()
                self.selfRetain = nil
                return
            }
            if countsAsFile {
                self.fileBytes += Int64(next.count)
                self.onProgress?(self.fileBytes)
            }
            guard readingFileAfter else {
                self.finish()
                return
            }
            let nextChunk = (try? self.handle.read(upToCount: self.chunkSize)) ?? Data()
            if countsAsFile == false {
                MacSaveProbe.log("tx-body", "first=\(nextChunk.count)")
            }
            self.send(next: nextChunk, readingFileAfter: !nextChunk.isEmpty, countsAsFile: true)
        })
    }

    /// FIN after the bytes are queued. `cancel()` alone sends a reset and the phone waits forever.
    private func finish() {
        guard !finished else { return }
        finished = true
        try? handle.close()
        MacSaveProbe.log("tx-done", "bytes=\(fileBytes)")
        connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.onFinished()
            self.connection.cancel()
            self.selfRetain = nil
        })
    }
}
#endif

#if !targetEnvironment(macCatalyst)
/// Phone-side Mac link. Survives leaving the transfer page and ends when the app backgrounds.
@MainActor
final class MacSaveLinkCenter: ObservableObject {
    static let shared = MacSaveLinkCenter()

    @Published private(set) var isConnected = false
    @Published var showsTransferPage = false
    /// Set while the track menu is still closing, so the transfer page opens after that sheet is gone.
    private var transferPageArmed = false
    /// Import or sync is running, so a missed heartbeat must not drop the link.
    var transferActive = false
    private(set) var session: MacSaveTransferSession?
    private var presenceTask: Task<Void, Never>?
    private var missedPings = 0

    private init() {}

    /// The menu sheet has to finish dismissing before another page can cover the player.
    func armTransferPageAfterMenuDismiss() {
        transferPageArmed = true
    }

    func openTransferPageIfArmed() {
        guard transferPageArmed else { return }
        transferPageArmed = false
        Task { @MainActor in
            showsTransferPage = true
        }
    }

    func adopt(_ session: MacSaveTransferSession) {
        self.session = session
        isConnected = true
        missedPings = 0
        MacSaveProbe.log("link", "adopt")
        startPresence()
    }

    func disconnect() {
        let current = session
        presenceTask?.cancel()
        presenceTask = nil
        session = nil
        isConnected = false
        missedPings = 0
        transferActive = false
        guard let current else { return }
        MacSaveProbe.log("link", "disconnect")
        Task { await current.leave() }
    }

    /// Home or the app switcher. The link does not survive the background.
    func disconnectForBackground() {
        let connected = isConnected
        let page = showsTransferPage
        MacSingleImportBoard.shared.dismiss()
        guard connected || page else { return }
        MacSaveProbe.log("link", "background page=\(page ? 1 : 0)")
        showsTransferPage = false
        disconnect()
    }

    private func startPresence() {
        presenceTask?.cancel()
        presenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self, let session = self.session else { return }
                let ok = await session.ping()
                if Task.isCancelled { return }
                if ok {
                    self.missedPings = 0
                } else {
                    self.missedPings += 1
                    if self.missedPings >= 3, !self.transferActive {
                        MacSaveProbe.log("link", "drop misses=\(self.missedPings)")
                        self.disconnect()
                        return
                    }
                    if self.missedPings >= 3 {
                        MacSaveProbe.logThrottled("link-miss", "transferActive=1 misses=\(self.missedPings)")
                    }
                }
            }
        }
    }
}

/// One song asked for from the rich menu. The Mac download keeps going if import is paused.
@MainActor
final class MacSingleImportBoard: ObservableObject {
    static let shared = MacSingleImportBoard()

    @Published private(set) var isPresented = false
    @Published private(set) var downloadFraction: Double = 0
    @Published private(set) var importFraction: Double = 0
    /// Eased 0...1 drawn on the single bar. The first half is the Mac download, the second half is the send.
    @Published private(set) var shownFraction: Double = 0
    @Published private(set) var importPaused = false
    @Published private(set) var importFinished = false
    @Published private(set) var failed = false

    private var task: Task<Void, Never>?
    private var pullTask: Task<Void, Error>?
    private var displayTask: Task<Void, Never>?
    private var displayGeneration = 0
    private var videoId = ""

    /// Pause and resume stay on the card while the job is still open. Close lives in the corner.
    var showsPauseResume: Bool { !importFinished && !failed }

    /// 100 only after the song is saved on the phone. Earlier samples stay at 99.
    var percent: Int {
        if importFinished { return 100 }
        return min(99, Int((shownFraction * 100).rounded()))
    }

    private init() {}

    func start(item: VideoItem, store: LibraryStore?) {
        task?.cancel()
        pullTask?.cancel()
        downloadFraction = 0
        importFraction = 0
        shownFraction = 0
        importPaused = false
        importFinished = false
        failed = false
        videoId = item.videoId
        isPresented = true
        MacSaveLinkCenter.shared.transferActive = true
        MacSaveProbe.reset("download")
        MacSaveProbe.reset("sent")
        MacSaveProbe.reset("pull")
        MacSaveProbe.reset("import")
        MacSaveProbe.log("board-start", "id=\(item.videoId) title=\(item.title)")
        startDisplay()
        task = Task { [weak self] in
            await self?.run(item: item, store: store)
        }
    }

    func primaryAction() {
        if importPaused {
            MacSaveProbe.log("board-resume", "id=\(videoId)")
            MacSaveProbe.reset("pull")
            MacSaveProbe.reset("sent")
            importPaused = false
            return
        }
        guard showsPauseResume else { return }
        MacSaveProbe.log(
            "board-pause",
            "id=\(videoId) download=\(Self.percentText(downloadFraction)) import=\(Self.percentText(importFraction))"
        )
        importPaused = true
        pullTask?.cancel()
    }

    func dismiss() {
        let wasPresented = isPresented
        if wasPresented {
            MacSaveProbe.log(
                "board-dismiss",
                "id=\(videoId) finished=\(importFinished ? 1 : 0) paused=\(importPaused ? 1 : 0) failed=\(failed ? 1 : 0) pct=\(percent)"
            )
        }
        task?.cancel()
        pullTask?.cancel()
        displayTask?.cancel()
        task = nil
        pullTask = nil
        displayTask = nil
        isPresented = false
        MacSaveLinkCenter.shared.transferActive = false
    }

    func noteImportProgress(_ fraction: Double) {
        guard !importPaused, !importFinished else { return }
        let next = min(0.99, max(0, fraction))
        guard next > importFraction else { return }
        importFraction = next
        MacSaveProbe.logFraction("import", importFraction, detail: "id=\(videoId)")
        kickDisplay()
    }

    private static func percentText(_ fraction: Double) -> String {
        "\(Int((min(1, max(0, fraction)) * 100).rounded()))"
    }

    /// Glides the bar toward the latest Mac sample so a polled value does not pop.
    /// Stops once the bar has caught the sample, and starts again when a new sample arrives.
    private func kickDisplay() {
        guard displayTask == nil else { return }
        startDisplay()
    }

    private func startDisplay() {
        displayTask?.cancel()
        displayGeneration += 1
        let generation = displayGeneration
        displayTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isPresented else { return }
                if self.importFinished {
                    if self.shownFraction != 1 { self.shownFraction = 1 }
                    break
                }
                let target = min(
                    0.99,
                    max(0, self.downloadFraction) * 0.5 + max(0, self.importFraction) * 0.5
                )
                let gap = target - self.shownFraction
                if gap <= 0.001 { break }
                self.shownFraction = self.shownFraction + gap * 0.35
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
            guard let self, self.displayGeneration == generation else { return }
            self.displayTask = nil
        }
    }

    private func run(item: VideoItem, store: LibraryStore?) async {
        guard let session = MacSaveLinkCenter.shared.session else {
            MacSaveProbe.log("board-fail", "id=\(item.videoId) reason=no-link")
            failed = true
            return
        }
        guard let store else {
            MacSaveProbe.log("board-fail", "id=\(item.videoId) reason=no-store")
            failed = true
            return
        }
        let request = MacSaveDownloadRequest(
            videoId: item.videoId,
            title: item.title,
            artist: item.channelName,
            durationSeconds: DurationFormat.seconds(from: item.durationText),
            thumbnailURL: item.thumbnailURL?.absoluteString
        )
        do {
            _ = try await session.requestDownloads([request])
            MacSaveProbe.log("board-requested", "id=\(item.videoId)")
        } catch {
            if Task.isCancelled { return }
            MacSaveProbe.log("board-request-fail", "id=\(item.videoId) \(error.localizedDescription)")
            failed = true
            return
        }
        while !Task.isCancelled {
            let started = Date()
            let snapshot = await downloadSnapshot(session, videoId: item.videoId)
            if snapshot.failed {
                MacSaveProbe.log("download-failed", "id=\(item.videoId)")
                failed = true
                return
            }
            if snapshot.ready {
                if downloadFraction < 1 {
                    MacSaveProbe.log("download-ready", "id=\(item.videoId)")
                }
                downloadFraction = 1
                kickDisplay()
            } else if snapshot.fraction > downloadFraction {
                downloadFraction = snapshot.fraction
                kickDisplay()
            }
            MacSaveProbe.logFraction("download", snapshot.fraction, detail: "id=\(item.videoId) ready=\(snapshot.ready ? 1 : 0)")
            if snapshot.ready, !importPaused {
                let paused = await pullAndIngest(item: item, session: session, store: store)
                if !paused { return }
            }
            let remain = 0.25 - Date().timeIntervalSince(started)
            if remain > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remain * 1_000_000_000))
            }
        }
    }

    private func downloadSnapshot(
        _ session: MacSaveTransferSession,
        videoId: String
    ) async -> (ready: Bool, failed: Bool, fraction: Double) {
        guard let items = try? await session.downloadStatuses() else {
            MacSaveProbe.logThrottled("download-poll", "id=\(videoId) status=unreachable")
            return (false, false, downloadFraction)
        }
        guard let item = items.first(where: { $0.videoId == videoId }) else {
            MacSaveProbe.logThrottled("download-poll", "id=\(videoId) status=missing items=\(items.count)")
            return (false, false, downloadFraction)
        }
        if item.state == "failed" { return (false, true, downloadFraction) }
        if item.state == "ready" { return (true, false, 1) }
        guard let fraction = item.fraction else { return (false, false, downloadFraction) }
        return (false, false, min(0.99, max(0, fraction)))
    }

    private func sentFraction(
        _ session: MacSaveTransferSession,
        videoId: String
    ) async -> Double? {
        guard let items = try? await session.downloadStatuses(),
              let item = items.first(where: { $0.videoId == videoId }),
              let sent = item.sentFraction
        else { return nil }
        return min(1, max(0, sent))
    }

    /// `true` when the phone import was paused and the caller should try again after resume.
    private func pullAndIngest(
        item: VideoItem,
        session: MacSaveTransferSession,
        store: LibraryStore
    ) async -> Bool {
        let listed = (try? await session.tracks()) ?? []
        let record = listed.first { $0.videoId == item.videoId }
        let rawExt = record?.fileExtension.filter { $0.isLetter || $0.isNumber } ?? "m4a"
        let ext = rawExt.isEmpty ? "m4a" : rawExt.lowercased()
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)
        MacSaveProbe.log("pull-start", "id=\(item.videoId) ext=\(ext)")
        let watch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let sent = await self?.sentFraction(session, videoId: item.videoId) {
                    MacSaveProbe.logFraction("sent", sent, detail: "id=\(item.videoId)")
                    self?.noteImportProgress(sent)
                } else {
                    MacSaveProbe.logThrottled("sent-miss", "id=\(item.videoId)")
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        let pull = Task { @MainActor in
            try await session.download(videoId: item.videoId, kind: "audio", to: audioURL) { received, total in
                if total > 0 {
                    let fraction = Double(received) / Double(total)
                    MacSaveProbe.logFraction("pull", fraction, detail: "id=\(item.videoId) received=\(received) total=\(total)")
                    Task { @MainActor in
                        MacSingleImportBoard.shared.noteImportProgress(fraction)
                    }
                } else {
                    MacSaveProbe.logThrottled("pull", "id=\(item.videoId) total=0 received=\(received)")
                }
            }
        }
        pullTask = pull
        do {
            try await pull.value
            watch.cancel()
        } catch {
            watch.cancel()
            try? FileManager.default.removeItem(at: audioURL)
            if Task.isCancelled {
                return false
            }
            if importPaused {
                MacSaveProbe.log("pull-stop", "id=\(item.videoId) paused=1")
                return true
            }
            MacSaveProbe.log("pull-fail", "id=\(item.videoId) \(error.localizedDescription)")
            failed = true
            return false
        }
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: audioURL)
            return false
        }
        if importPaused {
            MacSaveProbe.log("pull-stop", "id=\(item.videoId) paused=1")
            try? FileManager.default.removeItem(at: audioURL)
            return true
        }
        MacSaveProbe.log("ingest-start", "id=\(item.videoId) title=\(item.title)")
        do {
            let uri = MacSaveLink.uri(for: item.videoId)
            let result = try await ImportIngestService.shared.ingestFileURL(
                audioURL,
                sourceKind: .mac,
                store: store,
                titleHint: item.title,
                artistHint: item.channelName,
                remoteURI: uri,
                saveEligible: false
            )
            if let row = store.track(id: result.trackId),
               row.remoteURI == nil || row.remoteURI?.isEmpty == true {
                row.remoteURI = uri
                store.saveLocalOnly()
            }
            await attachCover(videoId: item.videoId, trackId: result.trackId, session: session, store: store)
            importFraction = 1
            importFinished = true
            shownFraction = 1
            MacSaveProbe.log("board-done", "id=\(item.videoId) track=\(result.trackId)")
        } catch {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: audioURL)
                return false
            }
            MacSaveProbe.log("ingest-fail", "id=\(item.videoId) \(error.localizedDescription)")
            failed = true
        }
        try? FileManager.default.removeItem(at: audioURL)
        return false
    }

    private func attachCover(
        videoId: String,
        trackId: String,
        session: MacSaveTransferSession,
        store: LibraryStore
    ) async {
        guard ImportIngestService.shared.coverNeedsReplacement(trackId: trackId) else {
            MacSaveProbe.log("cover", "id=\(videoId) skip=present")
            return
        }
        let coverURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("jpg")
        defer { try? FileManager.default.removeItem(at: coverURL) }
        let downloaded = (try? await session.download(videoId: videoId, kind: "cover", to: coverURL)) != nil
        let data = downloaded ? (try? Data(contentsOf: coverURL)) : nil
        if let data, !data.isEmpty, !ImportIngestService.jpegDataIsNearlyBlank(data) {
            try? ImportIngestService.shared.attachCover(
                trackId: trackId,
                jpeg: data,
                store: store,
                overwrite: true
            )
            MacSaveProbe.log("cover", "id=\(videoId) attached=1 bytes=\(data.count)")
        } else {
            MacSaveProbe.log("cover", "id=\(videoId) attached=0 downloaded=\(downloaded ? 1 : 0)")
        }
        await ImportIngestService.shared.fillCoverIfBlank(trackId: trackId, store: store)
    }
}

@MainActor
final class MacSaveTransferBrowser: ObservableObject {
    struct Device: Identifiable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }

    @Published private(set) var devices: [Device] = []
    @Published private(set) var lastError: String?
    private var browser: NWBrowser?
    private var legacyBrowser: NWBrowser?
    private var currentDevices: [Device] = []
    private var legacyDevices: [Device] = []

    func start() {
        stop()
        browser = makeBrowser(type: "_mixtube-save._tcp", label: "ytlite.mac-save.browse") { [weak self] found in
            self?.currentDevices = found
            self?.publishDevices()
        }
        legacyBrowser = makeBrowser(type: "_mixtube-cache._tcp", label: "ytlite.mac-save.browse.legacy") { [weak self] found in
            self?.legacyDevices = found
            self?.publishDevices()
        }
    }

    func stop() {
        browser?.cancel()
        browser = nil
        legacyBrowser?.cancel()
        legacyBrowser = nil
        currentDevices = []
        legacyDevices = []
    }

    private func makeBrowser(
        type: String,
        label: String,
        onFound: @escaping @MainActor ([Device]) -> Void
    ) -> NWBrowser {
        let browser = NWBrowser(
            for: .bonjour(type: type, domain: nil),
            using: MacSaveHTTP.peerParameters()
        )
        browser.browseResultsChangedHandler = { results, _ in
            let found: [Device] = results.compactMap { result in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                return Device(id: name, name: name, endpoint: result.endpoint)
            }
            Task { @MainActor in
                onFound(found)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case let .failed(error) = state {
                Task { @MainActor in
                    self?.lastError = error.localizedDescription
                }
            }
        }
        browser.start(queue: DispatchQueue(label: label))
        return browser
    }

    private func publishDevices() {
        var merged: [Device] = []
        var seen = Set<String>()
        for device in currentDevices + legacyDevices where seen.insert(device.id).inserted {
            merged.append(device)
        }
        devices = merged
    }
}

struct MacSaveTransferSession {
    let endpoint: NWEndpoint
    let token: String

    static func pair(endpoint: NWEndpoint, code: String) async throws -> MacSaveTransferSession {
        let body = try JSONEncoder().encode(MacSavePairRequest(code: code))
        let request = MacSaveHTTP.requestData(method: "POST", path: "/v1/pair", token: nil, body: body)
        let (status, data) = try await MacSaveHTTP.exchange(
            endpoint: endpoint,
            requestData: request,
            fileDestination: nil
        )
        guard status == 200, let decoded = try? JSONDecoder().decode(MacSavePairResponse.self, from: data) else {
            throw MacSaveTransferError.unauthorized
        }
        return MacSaveTransferSession(endpoint: endpoint, token: decoded.token)
    }

    func tracks() async throws -> [MacSaveTrackRecord] {
        let request = MacSaveHTTP.requestData(method: "GET", path: "/v1/tracks", token: token, body: nil)
        let (status, data) = try await MacSaveHTTP.exchange(
            endpoint: endpoint,
            requestData: request,
            fileDestination: nil
        )
        guard status == 200, let decoded = try? JSONDecoder().decode(MacSaveTrackListBody.self, from: data) else {
            throw status == 401 ? MacSaveTransferError.unauthorized : MacSaveTransferError.failed
        }
        return decoded.tracks
    }

    func requestDownloads(_ tracks: [MacSaveDownloadRequest]) async throws -> [MacSaveDownloadStatus] {
        let body = try JSONEncoder().encode(MacSaveDownloadRequestBody(tracks: tracks))
        let request = MacSaveHTTP.requestData(method: "POST", path: "/v1/downloads", token: token, body: body)
        return try await downloadStatus(request)
    }

    func downloadStatuses() async throws -> [MacSaveDownloadStatus] {
        let request = MacSaveHTTP.requestData(method: "GET", path: "/v1/downloads", token: token, body: nil)
        return try await downloadStatus(request)
    }

    private func downloadStatus(_ request: Data) async throws -> [MacSaveDownloadStatus] {
        let (status, data) = try await MacSaveHTTP.exchange(
            endpoint: endpoint,
            requestData: request,
            fileDestination: nil
        )
        guard status == 200, let decoded = try? JSONDecoder().decode(MacSaveDownloadStatusBody.self, from: data) else {
            throw status == 401 ? MacSaveTransferError.unauthorized : MacSaveTransferError.failed
        }
        return decoded.items
    }

    /// Keeps the Mac's connected-device count. `false` means the Mac did not answer.
    func ping() async -> Bool {
        let request = MacSaveHTTP.requestData(method: "POST", path: "/v1/ping", token: token, body: Data())
        guard let (status, _) = try? await MacSaveHTTP.exchange(
            endpoint: endpoint,
            requestData: request,
            fileDestination: nil
        ) else { return false }
        return status == 200
    }

    /// Tells the Mac this phone has left so the count drops immediately.
    func leave() async {
        let request = MacSaveHTTP.requestData(method: "POST", path: "/v1/leave", token: token, body: Data())
        _ = try? await MacSaveHTTP.exchange(endpoint: endpoint, requestData: request, fileDestination: nil)
    }

    func download(
        videoId: String,
        kind: String,
        to destination: URL,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let request = MacSaveHTTP.requestData(
            method: "GET",
            path: "/v1/tracks/\(videoId)/\(kind)",
            token: token,
            body: nil
        )
        let (status, _) = try await MacSaveHTTP.exchange(
            endpoint: endpoint,
            requestData: request,
            fileDestination: destination,
            onProgress: onProgress
        )
        guard status == 200 else {
            throw status == 401 ? MacSaveTransferError.unauthorized : MacSaveTransferError.failed
        }
    }
}
#endif
