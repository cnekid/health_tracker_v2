import Foundation
import Network

/// 로컬 WKWebView UI 및 API 통신을 담당하는 동적 포트 HTTP 서버
final class LocalHttpServer {
    private var listener: NWListener?
    private let radar: BleRadarManager
    private var didNotifyReady = false

    var onReady: ((UInt16) -> Void)?
    var onExitRequested: (() -> Void)?

    init(radar: BleRadarManager) {
        self.radar = radar
    }

    func start() {
        do {
            let params = NWParameters.tcp
            params.acceptLocalOnly = true
            let listener = try NWListener(using: params, on: .any)
            self.listener = listener

            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            listener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    if let port = self.listener?.port?.rawValue, !self.didNotifyReady {
                        self.didNotifyReady = true
                        print("🌐 [로컬 서버] http://localhost:\(port) 시작 완료")
                        self.onReady?(port)
                    }
                case .failed(let err):
                    print("❌ [로컬 서버 오류]: \(err)")
                default:
                    break
                }
            }

            listener.start(queue: .main)
        } catch {
            print("❌ [로컬 서버 시작 실패]: \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func resolveResourcePath(filename: String) -> String? {
        let fm = FileManager.default
        if let resDir = Bundle.main.resourceURL?.path {
            let bundled = (resDir as NSString).appendingPathComponent(filename)
            if fm.fileExists(atPath: bundled) {
                return bundled
            }
        }
        let cwd = fm.currentDirectoryPath
        let candidates = [
            (cwd as NSString).appendingPathComponent(filename),
            (cwd as NSString).appendingPathComponent("mac/Resources/\(filename)")
        ]
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self = self, let data = data, error == nil,
                  let requestStr = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let response = self.processHttpRequest(requestStr)
            connection.send(content: response, completion: .contentProcessed({ _ in
                connection.cancel()
            }))
        }
    }

    private func processHttpRequest(_ req: String) -> Data {
        let lines = req.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            return buildResponse(status: 400, body: "Bad Request")
        }
        let tokens = firstLine.split(separator: " ")
        guard tokens.count >= 2 else {
            return buildResponse(status: 400, body: "Bad Request")
        }

        let method = String(tokens[0])
        let rawPath = String(tokens[1])
        let path = rawPath.components(separatedBy: "?").first ?? rawPath

        if method == "OPTIONS" {
            return buildResponse(status: 204, body: "", contentType: "text/plain")
        }

        // 1. GET /api/status
        if method == "GET" && path.starts(with: "/api/status") {
            return jsonResponse([
                "bluetoothState": "\(radar.bluetoothState.rawValue)",
                "bluetoothStatus": radar.bluetoothStatusCode,
                "isScanning": radar.isScanning,
                "pendingScan": radar.pendingScan,
                "logs": radar.recentLogs.map { ["time": $0.time, "msg": $0.msg, "color": $0.color] }
            ])
        }

        // 2. GET /api/scale/live
        if method == "GET" && path.starts(with: "/api/scale/live") {
            var res: [String: Any] = [
                "success": true,
                "isScanning": radar.isScanning,
                "pendingScan": radar.pendingScan,
                "bluetoothState": "\(radar.bluetoothState.rawValue)",
                "bluetoothStatus": radar.bluetoothStatusCode
            ]
            if let m = radar.liveScaleMeasurement {
                res["hasData"] = true
                res["weight"] = m.weight
                res["impedance"] = m.impedance
                res["isLocked"] = m.isLocked
                res["bmi"] = m.bmi
                res["bodyFat"] = m.bodyFat
                res["fatMass"] = m.fatMass
                res["muscleMass"] = m.muscleMass
                res["muscleRate"] = m.muscleRate
                res["waterRate"] = m.waterRate
                res["waterMass"] = m.waterMass
                res["visceralFat"] = m.visceralFat
                res["bmr"] = m.bmr
                res["timestamp"] = m.timestamp
            } else {
                res["hasData"] = false
            }
            return jsonResponse(res)
        }

        // 3. POST /api/scale/reset
        if method == "POST" && path.starts(with: "/api/scale/reset") {
            radar.liveScaleMeasurement = nil
            radar.log("🔄 [측정 초기화] 실측 데이터 리셋 완료", color: "cyan")
            return jsonResponse(["success": true, "message": "초기화되었습니다."])
        }

        // 4. POST /api/radar/start
        if method == "POST" && path.starts(with: "/api/radar/start") {
            radar.startScan()
            return jsonResponse([
                "success": true,
                "isScanning": radar.isScanning,
                "pendingScan": radar.pendingScan,
                "bluetoothStatus": radar.bluetoothStatusCode
            ])
        }

        // 5. POST /api/radar/stop
        if method == "POST" && path.starts(with: "/api/radar/stop") {
            radar.stopScan()
            return jsonResponse([
                "success": true,
                "isScanning": radar.isScanning,
                "pendingScan": radar.pendingScan
            ])
        }

        // 6. POST /api/exit
        if method == "POST" && path.starts(with: "/api/exit") {
            radar.stopScan()
            radar.log("🛑 [종료 요청] HealthTracker V2를 종료합니다.", color: "rose")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.onExitRequested?()
            }
            return jsonResponse(["success": true, "message": "종료합니다."])
        }

        // 7. GET /api/radar
        if method == "GET" && path.starts(with: "/api/radar") {
            let list = radar.getRadarSnapshot()
            return jsonResponse([
                "isScanning": radar.isScanning,
                "bluetoothStatus": radar.bluetoothStatusCode,
                "count": list.count,
                "devices": list
            ])
        }

        // 8. POST /api/radar/clear
        if method == "POST" && path.starts(with: "/api/radar/clear") {
            radar.clear()
            return jsonResponse(["success": true])
        }

        // 9. POST /api/radar/delete
        if method == "POST" && path.starts(with: "/api/radar/delete") {
            if let bodyRange = req.range(of: "\r\n\r\n") {
                let bodyStr = String(req[bodyRange.upperBound...])
                if let bodyData = bodyStr.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                   let id = json["id"] as? String {
                    radar.deleteDevice(id: id)
                }
            }
            return jsonResponse(["success": true])
        }

        // 10. GET /firebase_config.js
        if method == "GET" && path.starts(with: "/firebase_config.js") {
            if let configPath = resolveResourcePath(filename: "firebase_config.js"),
               let js = try? String(contentsOfFile: configPath, encoding: .utf8) {
                return buildResponse(status: 200, body: js, contentType: "application/javascript; charset=utf-8")
            }
            return buildResponse(
                status: 200,
                body: "// Firebase config not bundled\nwindow.FIREBASE_CONFIG = window.FIREBASE_CONFIG || null;",
                contentType: "application/javascript; charset=utf-8"
            )
        }

        // 11. GET /
        if method == "GET" && (path == "/" || path == "/index.html" || path == "/monitor.html") {
            if let htmlPath = resolveResourcePath(filename: "monitor.html"),
               let htmlContent = try? String(contentsOfFile: htmlPath, encoding: .utf8) {
                return buildResponse(status: 200, body: htmlContent, contentType: "text/html; charset=utf-8")
            }
            return buildResponse(
                status: 500,
                body: "<h1>HealthTracker V2</h1><p>번들 내 monitor.html을 찾을 수 없습니다.</p>",
                contentType: "text/html; charset=utf-8"
            )
        }

        return buildResponse(status: 404, body: "Not Found")
    }

    private func jsonResponse(_ obj: [String: Any], status: Int = 200) -> Data {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        let str = String(data: data, encoding: .utf8) ?? "{}"
        return buildResponse(status: status, body: str, contentType: "application/json; charset=utf-8")
    }

    private func buildResponse(status: Int, body: String, contentType: String = "text/plain") -> Data {
        let statusText: String
        switch status {
        case 200: statusText = "OK"
        case 204: statusText = "No Content"
        case 400: statusText = "Bad Request"
        case 404: statusText = "Not Found"
        case 500: statusText = "Internal Server Error"
        default: statusText = "OK"
        }

        let bodyData = body.data(using: .utf8) ?? Data()
        var header = "HTTP/1.1 \(status) \(statusText)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(bodyData.count)\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        header += "Access-Control-Allow-Headers: Content-Type\r\n"
        header += "Connection: close\r\n\r\n"

        var response = header.data(using: .utf8)!
        response.append(bodyData)
        return response
    }
}
