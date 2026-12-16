import Foundation
import CoreBluetooth

struct LiveScaleMeasurement {
    var weight: Double
    var impedance: Double
    var isLocked: Bool
    var bmi: Double
    var bodyFat: Double
    var fatMass: Double
    var muscleMass: Double
    var muscleRate: Double
    var waterRate: Double
    var waterMass: Double
    var visceralFat: Double
    var bmr: Int
    var timestamp: String
}

struct BleDeviceInfo {
    let id: String
    var name: String
    var rssi: Int
    var services: [String]
    var manufacturerHex: String
    var category: String
    var isRealScale: Bool
    var payloadHex: String
    var scaleEvent: String
    var history: [String]
    var connectionStatus: String
    var realWeight: Double?
    var realBodyFat: Double?
    var realSkeletalRate: Double?
    var realVisceralFat: Int?
    var realBmr: Int?
    var realWaterRate: Double?
    var realIsLocked: Bool?
    var lastSeen: Date

    var isLive: Bool {
        Date().timeIntervalSince(lastSeen) < 4.0
    }
}

/// Lukaski & Janssen 임상 공식 기반 BIA 체성분 산출 결과
struct BiaResult {
    var bmi: Double
    var bodyFat: Double
    var fatMass: Double
    var muscleMass: Double
    var muscleRate: Double
    var waterRate: Double
    var waterMass: Double
    var visceralFat: Double
    var bmr: Int
}

final class BleRadarManager: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var centralManager: CBCentralManager!
    private(set) var isScanning = false
    private(set) var pendingScan = false
    private(set) var bluetoothState: CBManagerState = .unknown

    private var devices: [String: BleDeviceInfo] = [:]
    private var deviceOrder: [String] = []
    var liveScaleMeasurement: LiveScaleMeasurement?

    private var targetScalePeripheral: CBPeripheral?
    private var isConnectingScale = false
    private var isConnectedScale = false
    private var scaleConnectionState = "idle"
    private var lastDisconnectTime = Date.distantPast

    private(set) var recentLogs: [(time: String, msg: String, color: String)] = []
    private let maxLogCount = 100

    private let profileHeightCm = 176.0
    private let profileAge = 47.0

    var bluetoothStatusCode: String {
        switch bluetoothState {
        case .poweredOn: return "poweredOn"
        case .poweredOff: return "poweredOff"
        case .unauthorized: return "unauthorized"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        case .unknown: return "unknown"
        @unknown default: return "unknown"
        }
    }

    override init() {
        super.init()
        setbuf(stdout, nil)
        self.centralManager = CBCentralManager(delegate: self, queue: DispatchQueue.main)
    }

    func log(_ msg: String, color: String = "slate") {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timeStr = formatter.string(from: Date())
        recentLogs.append((time: timeStr, msg: msg, color: color))
        if recentLogs.count > maxLogCount {
            recentLogs.removeFirst(recentLogs.count - maxLogCount)
        }
        print("[\(timeStr)] [Radar] \(msg)")
    }

    // MARK: - Scan Control

    func startScan() {
        guard centralManager.state == .poweredOn else {
            pendingScan = true
            log("⏳ [Bluetooth] 준비 대기 중 (\(bluetoothStatusCode)) — 활성화 즉시 자동 탐색 시작", color: "amber")
            return
        }
        pendingScan = false
        isScanning = true
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        log("📡 [탐색 시작] 실제 체중계(AC:12:BB:39:44:E3) 신호 수신 대기 중", color: "blue")
    }

    func stopScan() {
        pendingScan = false
        if centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        isScanning = false
        log("⏹️ [탐색 중단] BLE 스캔을 일시 중단했습니다.", color: "slate")
    }

    func clear() {
        devices.removeAll()
        deviceOrder.removeAll()
    }

    func deleteDevice(id: String) {
        devices.removeValue(forKey: id)
        deviceOrder.removeAll { $0 == id }
    }

    // MARK: - BIA Calculation (Single Shared Helper)

    private func calculateBiaMetrics(weight: Double, impedance: Double) -> BiaResult {
        let h = profileHeightCm
        let age = profileAge
        let hM = h / 100.0
        let bmi = round((weight / (hM * hM)) * 10) / 10.0

        var ffm = weight * 0.70
        var fatMass = weight * 0.30
        var bodyFat = 30.0
        var smm = ffm * 0.54
        var tbw = ffm * 0.732

        if impedance > 150 && impedance < 1500 {
            let h2r = (h * h) / impedance
            ffm = 0.485 * h2r + 0.338 * weight + 5.32
            ffm = max(weight * 0.45, min(weight * 0.92, ffm))
            fatMass = max(1.0, weight - ffm)
            bodyFat = (fatMass / weight) * 100.0
            smm = ffm * 0.54
            tbw = ffm * 0.732
        }

        let smmRate = (smm / weight) * 100.0
        let tbwRate = (tbw / weight) * 100.0
        let baseVf = (bmi - 18.5) * 0.75 + ((age - 20.0) / 10.0) * 1.1
        let vf = max(1.0, min(30.0, baseVf))
        let bmr = Int(round(10.0 * weight + 6.25 * h - 5.0 * age + 5.0))

        return BiaResult(
            bmi: round(bmi * 10) / 10.0,
            bodyFat: round(bodyFat * 10) / 10.0,
            fatMass: round(fatMass * 10) / 10.0,
            muscleMass: round(smm * 10) / 10.0,
            muscleRate: round(smmRate * 10) / 10.0,
            waterRate: round(tbwRate * 10) / 10.0,
            waterMass: round(tbw * 10) / 10.0,
            visceralFat: round(vf * 10) / 10.0,
            bmr: bmr
        )
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        self.bluetoothState = central.state
        switch central.state {
        case .poweredOn:
            log("✅ [Bluetooth] 활성화 완료 (poweredOn)", color: "emerald")
            if pendingScan {
                startScan()
            }
        case .poweredOff:
            log("⚠️ [Bluetooth] 맥북 블루투스가 꺼져 있습니다.", color: "amber")
            if isScanning { isScanning = false }
        case .unauthorized:
            log("❌ [Bluetooth] 권한 거부됨 — 시스템 설정 > 개인정보 보호 및 보안 > Bluetooth에서 허용해주세요.", color: "rose")
            isScanning = false
            pendingScan = false
        case .unsupported:
            log("❌ [Bluetooth] 이 Mac은 BLE를 지원하지 않습니다.", color: "rose")
            isScanning = false
            pendingScan = false
        case .resetting:
            log("🔄 [Bluetooth] 스택 재설정 중...", color: "slate")
        case .unknown:
            log("❓ [Bluetooth] 상태 확인 중...", color: "slate")
        @unknown default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rawId = peripheral.identifier.uuidString
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let rawName = advName ?? peripheral.name ?? ""

        var services: [String] = []
        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            services = uuids.map { $0.uuidString }
        }

        var serviceDataDict: [CBUUID: Data] = [:]
        if let sData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
            serviceDataDict = sData
            for (uuid, data) in sData {
                services.append("SVC:\(uuid.uuidString)=\(data.map { String(format: "%02X", $0) }.joined())")
            }
        }

        var mfgHex = ""
        var rawMfgData: Data?
        if let mfgData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data {
            rawMfgData = mfgData
            mfgHex = mfgData.map { String(format: "%02X", $0) }.joined()
        }

        let upperName = rawName.uppercased()
        let upperMfg = mfgHex.uppercased()

        let hasScaleSignature = upperMfg.contains("E34439BB12AC") ||
            upperMfg.starts(with: "FFFF00154311FFF011") ||
            upperMfg.contains("4311FFF0") ||
            (upperMfg.starts(with: "FFFF") && upperMfg.contains("FFF0")) ||
            services.contains(where: { $0.contains("FFF0") }) ||
            serviceDataDict.keys.contains(where: { $0.uuidString.contains("FFF0") }) ||
            (rawId.uppercased().contains("44E3") && upperMfg.starts(with: "FFFF")) ||
            (upperMfg.starts(with: "C0") && (upperMfg.contains("2C59FA161E") || upperMfg.count == 30)) ||
            (rawId.uppercased() == "6AF5DB2D-FF69-E10B-28D5-8B674FA79ABD")

        let isRealScale = hasScaleSignature
        let canonicalId = isRealScale ? "REAL_SCALE_AC12BB3944E3" : rawId

        var category = "other"
        var displayName = rawName.isEmpty ? "이름 없음 (\(rawId.prefix(8)))" : rawName
        var payloadHex = ""
        var scaleEvent = "standby"

        let existingDev = devices[canonicalId]
        var parsedRealWeight = existingDev?.realWeight
        var parsedRealBodyFat = existingDev?.realBodyFat
        var parsedRealSkeletalRate = existingDev?.realSkeletalRate
        var parsedRealVisceralFat = existingDev?.realVisceralFat
        var parsedRealBmr = existingDev?.realBmr
        var parsedRealWaterRate = existingDev?.realWaterRate
        var parsedRealIsLocked = existingDev?.realIsLocked
        var scaleConnStatus = existingDev?.connectionStatus ?? "💤 대기 중"

        if isRealScale {
            category = "scale"
            displayName = "⭐ 내 실제 체중계 (AC:12:BB:39:44:E3)"

            if let mfgData = rawMfgData {
                payloadHex = mfgData.map { String(format: "%02X", $0) }.joined(separator: " ")

                // Chipsea C0 15바이트 실시간 동적 측정 패킷 디코딩
                if mfgData.count == 15 && mfgData[0] == 0xC0 {
                    scaleEvent = "load"
                    let rawWeight = (UInt16(mfgData[2]) << 8) | UInt16(mfgData[3])
                    let rawImp = (UInt16(mfgData[4]) << 8) | UInt16(mfgData[5])
                    let isLocked = (mfgData[8] == 0x25)

                    let w = Double(rawWeight) / 100.0
                    let imp = Double(rawImp) / 10.0

                    if w > 10.0 {
                        let bia = calculateBiaMetrics(weight: w, impedance: imp)

                        let curTime: String
                        if isLocked, let prev = liveScaleMeasurement, prev.isLocked, !prev.timestamp.isEmpty {
                            curTime = prev.timestamp
                        } else {
                            let timeFormatter = DateFormatter()
                            timeFormatter.dateFormat = "HH:mm:ss"
                            curTime = timeFormatter.string(from: Date())
                        }

                        let m = LiveScaleMeasurement(
                            weight: round(w * 100) / 100.0,
                            impedance: round(imp * 10) / 10.0,
                            isLocked: isLocked,
                            bmi: bia.bmi,
                            bodyFat: bia.bodyFat,
                            fatMass: bia.fatMass,
                            muscleMass: bia.muscleMass,
                            muscleRate: bia.muscleRate,
                            waterRate: bia.waterRate,
                            waterMass: bia.waterMass,
                            visceralFat: bia.visceralFat,
                            bmr: bia.bmr,
                            timestamp: curTime
                        )
                        self.liveScaleMeasurement = m

                        parsedRealWeight = m.weight
                        parsedRealBodyFat = m.bodyFat
                        parsedRealSkeletalRate = m.muscleRate
                        parsedRealVisceralFat = Int(m.visceralFat)
                        parsedRealBmr = m.bmr
                        parsedRealWaterRate = m.waterRate
                        parsedRealIsLocked = isLocked

                        let lockStr = isLocked ? "🔒확정완료" : "⏳측정중"
                        scaleConnStatus = isLocked
                            ? "✨ 실측 완료 (\(String(format: "%.2f", w))kg, 🔒확정)"
                            : "📥 실측 중 (\(String(format: "%.2f", w))kg)"
                        log("🎯 [실측 C0 수신] 체중: \(String(format: "%.2f", w))kg, 저항: \(String(format: "%.1f", imp))Ω (\(lockStr))", color: isLocked ? "emerald" : "cyan")
                    } else {
                        scaleConnStatus = "💤 대기 신호 수신 중 (0.00kg)"
                    }
                } else if mfgData.count >= 15 {
                    let tail = mfgData.subdata(in: 15..<mfgData.count)
                    let tailHex = tail.map { String(format: "%02X", $0) }.joined(separator: " ")
                    if tailHex.contains("FC 00 E3 C5") {
                        scaleEvent = "standby"
                        scaleConnStatus = "💤 대기 신호 수신 중 (0.00kg)"
                    } else if !tailHex.isEmpty {
                        scaleEvent = "load"
                        scaleConnStatus = "👣 발 올림 감지 (실측 분석 중...)"
                    }

                    let (weight, isLocked, candidates) = decodeOkOkBroadcast(data: mfgData, serviceData: serviceDataDict)
                    if let w = weight, w > 10.0 {
                        parsedRealWeight = w
                        parsedRealIsLocked = isLocked
                        scaleConnStatus = isLocked
                            ? "✨ 실측 성공 (\(String(format: "%.2f", w))kg, 🔒확정)"
                            : "📥 실측 중 (\(String(format: "%.2f", w))kg)"
                        let lockStr = isLocked ? "🔒확정" : "⏳측정중"
                        log("🎯 [실제 체중 수신!] \(String(format: "%.2f", w))kg (\(lockStr)) | 디코딩: [\(candidates.joined(separator: ", "))]", color: isLocked ? "emerald" : "cyan")
                    }
                }
            }
        } else if upperMfg.starts(with: "0600") || upperName.contains("MICROSOFT") {
            category = "microsoft"
        } else if upperMfg.starts(with: "4C00") || upperName.contains("APPLE") || upperName.contains("MACBOOK") || upperName.contains("IPHONE") || upperName.contains("IPAD") || upperName.contains("WATCH") {
            category = "apple"
        } else if upperMfg.starts(with: "7500") || upperName.contains("SAMSUNG") || upperName.contains("TV") || upperName.contains("AIRPURIFIER") {
            category = "samsung"
        }

        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm:ss"
        let curTime = timeFormatter.string(from: Date())

        var history = existingDev?.history ?? []
        if isRealScale && !payloadHex.isEmpty {
            let label = (scaleEvent == "load") ? "👣 발 올림" : "💤 대기"
            let weightStr = parsedRealWeight.map { " [\(String(format: "%.2f", $0))kg]" } ?? ""
            let entry = "\(curTime) [\(label)\(weightStr)] \(payloadHex) (\(RSSI) dBm)"
            if history.first != entry {
                history.insert(entry, at: 0)
                if history.count > 10 { history.removeLast() }
            }
        }

        let info = BleDeviceInfo(
            id: canonicalId,
            name: displayName,
            rssi: RSSI.intValue,
            services: services,
            manufacturerHex: mfgHex,
            category: category,
            isRealScale: isRealScale,
            payloadHex: payloadHex,
            scaleEvent: scaleEvent,
            history: history,
            connectionStatus: isRealScale ? scaleConnStatus : "대기중",
            realWeight: parsedRealWeight,
            realBodyFat: parsedRealBodyFat,
            realSkeletalRate: parsedRealSkeletalRate,
            realVisceralFat: parsedRealVisceralFat,
            realBmr: parsedRealBmr,
            realWaterRate: parsedRealWaterRate,
            realIsLocked: parsedRealIsLocked,
            lastSeen: Date()
        )

        if devices[canonicalId] == nil {
            if category == "scale" {
                deviceOrder.insert(canonicalId, at: 0)
            } else {
                deviceOrder.append(canonicalId)
            }
        }
        devices[canonicalId] = info
    }

    // MARK: - GATT Connection Delegates

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == targetScalePeripheral?.identifier else { return }
        isConnectingScale = false
        isConnectedScale = true
        scaleConnectionState = "reading"
        log("🤝 [1:1 연결 성공] 서비스 탐색 개시", color: "emerald")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == targetScalePeripheral?.identifier else { return }
        log("❌ [1:1 연결 실패] \(error?.localizedDescription ?? "알 수 없음")", color: "rose")
        isConnectingScale = false
        isConnectedScale = false
        scaleConnectionState = "idle"
        targetScalePeripheral = nil
        lastDisconnectTime = Date()
        if isScanning { startScan() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("👋 [연결 종료] 체중계 1:1 세션 종료", color: "slate")
        isConnectingScale = false
        isConnectedScale = false
        scaleConnectionState = "idle"
        targetScalePeripheral = nil
        lastDisconnectTime = Date()
        if isScanning { startScan() }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services, !services.isEmpty else { return }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let characteristics = service.characteristics else { return }
        for char in characteristics {
            if char.properties.contains(.notify) || char.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: char)
            }
            if char.properties.contains(.read) {
                peripheral.readValue(for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        parseRealScaleMeasurement(data: data)
    }

    // MARK: - Packet Decoders

    func decodeOkOkBroadcast(data: Data, serviceData: [CBUUID: Data] = [:]) -> (weight: Double?, isLocked: Bool, candidates: [String]) {
        let bytes = [UInt8](data)
        var candidates: [String] = []
        var detectedWeight: Double?
        var isLocked = false

        for (uuid, sData) in serviceData {
            let sBytes = [UInt8](sData)
            if uuid.uuidString.contains("181D") && sBytes.count >= 3 {
                let rawW = (UInt16(sBytes[2]) << 8) | UInt16(sBytes[1])
                let w = Double(rawW) * 0.005
                if w >= 25.0 && w <= 220.0 {
                    candidates.append("WSS:\(String(format: "%.2f", w))kg")
                    detectedWeight = w
                    isLocked = true
                }
            } else if uuid.uuidString.contains("FFF0") && sBytes.count >= 7 {
                let rawW = (UInt16(sBytes[5]) << 8) | UInt16(sBytes[6])
                let w = (rawW > 2500) ? Double(rawW) / 100.0 : Double(rawW) / 10.0
                if w >= 25.0 && w <= 220.0 {
                    candidates.append("FFF0_SVC:\(String(format: "%.2f", w))kg")
                    detectedWeight = w
                    isLocked = (sBytes[3] == 0x01)
                }
            }
        }

        if let caIdx = bytes.firstIndex(of: 0xCA), caIdx + 6 < bytes.count, bytes[caIdx + 1] == 0x11 {
            let locked = (bytes[caIdx + 3] == 0x01)
            let rawW = (UInt16(bytes[caIdx + 5]) << 8) | UInt16(bytes[caIdx + 6])
            let w = (rawW > 2500) ? Double(rawW) / 100.0 : Double(rawW) / 10.0
            if w >= 25.0 && w <= 220.0 {
                candidates.append("CA11:\(String(format: "%.2f", w))kg")
                detectedWeight = w
                isLocked = locked
            }
        }

        if bytes.count >= 25 {
            let b21 = bytes[21]
            let b22 = bytes[22]
            let b24 = bytes[24]
            if b21 == 0xFC && b22 == 0x00 {
                candidates.append("대기(0.00kg)")
                detectedWeight = 0.0
                isLocked = false
            } else if b21 == 0xFF && b24 == 0xC5 {
                let highNibble = Int(b22 >> 4)
                let lowNibble = Int(b22 & 0x0F)
                let bcdInt = lowNibble * 10 + highNibble
                let finalW = Double(bcdInt)
                candidates.append("Chipsea-BCD:\(String(format: "%.1f", finalW))kg")
                detectedWeight = finalW
                isLocked = true
            }
        }

        return (detectedWeight, isLocked, candidates)
    }

    func parseRealScaleMeasurement(data: Data) {
        let bytes = [UInt8](data)
        var weight = 0.0
        var bodyFat = 0.0
        var skeletal = 0.0
        var visceral = 0
        var bmr = 0
        var water = 0.0
        var isLocked = false

        if bytes.count >= 19 && bytes[0] == 0xCA {
            isLocked = (bytes[3] == 0x01)
            let rawWeight = (UInt16(bytes[5]) << 8) | UInt16(bytes[6])
            weight = (rawWeight > 2500) ? Double(rawWeight) / 100.0 : Double(rawWeight) / 10.0

            let rawImpedance = (UInt16(bytes[7]) << 8) | UInt16(bytes[8])
            if rawImpedance > 150 && rawImpedance < 1500 {
                let bia = calculateBiaMetrics(weight: weight, impedance: Double(rawImpedance))
                bodyFat = bia.bodyFat
                skeletal = bia.muscleRate
                water = bia.waterRate
                visceral = Int(bia.visceralFat)
                bmr = bia.bmr
            } else {
                let rawFat = (UInt16(bytes[7]) << 8) | UInt16(bytes[8])
                if rawFat > 0 && rawFat < 600 { bodyFat = Double(rawFat) / 10.0 }
                let rawSkeletal = (UInt16(bytes[9]) << 8) | UInt16(bytes[10])
                if rawSkeletal > 0 && rawSkeletal < 600 { skeletal = Double(rawSkeletal) / 10.0 }
                visceral = Int(bytes[11])
                bmr = Int((UInt16(bytes[12]) << 8) | UInt16(bytes[13]))
                water = Double((UInt16(bytes[14]) << 8) | UInt16(bytes[15])) / 10.0
            }
        } else if bytes.count >= 4 {
            isLocked = (bytes[1] == 0x01)
            let rawWeight = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
            weight = (rawWeight > 2500) ? Double(rawWeight) / 100.0 : Double(rawWeight) / 10.0
        }

        guard weight > 5.0 && weight < 250.0 else { return }

        let timeFormatter = DateFormatter()
        timeFormatter.dateFormat = "HH:mm:ss"
        let curTime = timeFormatter.string(from: Date())
        let lockStr = isLocked ? "🔒최종확정" : "⏳측정중"
        log("✨ [GATT 실측 수신] 체중 \(String(format: "%.2f", weight))kg (\(lockStr))", color: isLocked ? "emerald" : "cyan")

        let canonicalId = "REAL_SCALE_AC12BB3944E3"
        if var dev = devices[canonicalId] {
            dev.realWeight = weight
            dev.realBodyFat = bodyFat > 0 ? bodyFat : dev.realBodyFat
            dev.realSkeletalRate = skeletal > 0 ? skeletal : dev.realSkeletalRate
            dev.realVisceralFat = visceral > 0 ? visceral : dev.realVisceralFat
            dev.realBmr = bmr > 0 ? bmr : dev.realBmr
            dev.realWaterRate = water > 0 ? water : dev.realWaterRate
            dev.realIsLocked = isLocked
            dev.lastSeen = Date()
            dev.connectionStatus = isLocked ? "✨ 실측 수신 완료" : "📥 실시간 측정 중"

            let logEntry = "\(curTime) [✨실측수신] 체중 \(String(format: "%.2f", weight))kg (\(lockStr))"
            dev.history.insert(logEntry, at: 0)
            if dev.history.count > 5 { dev.history.removeLast() }
            devices[canonicalId] = dev
        }

        if isLocked {
            scaleConnectionState = "completed"
            if let p = targetScalePeripheral {
                centralManager.cancelPeripheralConnection(p)
            }
            targetScalePeripheral = nil
            isConnectingScale = false
            isConnectedScale = false
            lastDisconnectTime = Date()
            startScan()
        }
    }

    func getRadarSnapshot() -> [[String: Any]] {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"

        return deviceOrder.compactMap { id -> [String: Any]? in
            guard let dev = devices[id] else { return nil }
            var dict: [String: Any] = [
                "id": dev.id,
                "name": dev.name,
                "rssi": dev.rssi,
                "services": dev.services,
                "manufacturerHex": dev.manufacturerHex,
                "category": dev.category,
                "isRealScale": dev.isRealScale,
                "payloadHex": dev.payloadHex,
                "scaleEvent": dev.scaleEvent,
                "history": dev.history,
                "isLive": dev.isLive,
                "connectionStatus": dev.connectionStatus,
                "lastSeen": formatter.string(from: dev.lastSeen)
            ]
            if let w = dev.realWeight { dict["weight"] = w }
            if let fat = dev.realBodyFat { dict["bodyFat"] = fat }
            if let skel = dev.realSkeletalRate { dict["skeletalRate"] = skel }
            if let visc = dev.realVisceralFat { dict["visceralFat"] = visc }
            if let bmr = dev.realBmr { dict["bmr"] = bmr }
            if let water = dev.realWaterRate { dict["waterRate"] = water }
            if let lk = dev.realIsLocked { dict["isLocked"] = lk }
            return dict
        }
    }
}
