import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreImage
import Network
import WebKit

// MARK: - 启动参数

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

// AVAudioEngine 的输入和输出共用一个硬件单元，所以话筒和音箱必须接在同一块声卡上
let inputName = arg("--device") ?? "SSL 12"
let port = UInt16(arg("--port") ?? "") ?? 8765
let webDir = arg("--web") ?? Bundle.main.resourcePath ?? "."
let noOpen = CommandLine.arguments.contains("--no-open")

// MARK: - CoreAudio 设备

struct Dev { let id: AudioDeviceID; let name: String; let ins: Int; let outs: Int }

func propAddr(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func devName(_ id: AudioDeviceID) -> String {
    var addr = propAddr(kAudioObjectPropertyName)
    var name: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr, let n = name else { return "" }
    return n.takeRetainedValue() as String
}

func devChannels(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
    var addr = propAddr(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let p = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { p.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, p) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(p.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func allDevices() -> [Dev] {
    var addr = propAddr(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    let sys = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.map {
        Dev(id: $0, name: devName($0),
            ins: devChannels($0, kAudioObjectPropertyScopeInput),
            outs: devChannels($0, kAudioObjectPropertyScopeOutput))
    }
}

func defaultOutputDevice() -> AudioDeviceID {
    var addr = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
    var id: AudioDeviceID = 0
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
    return id
}

func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool {
    var addr = propAddr(kAudioHardwarePropertyDefaultOutputDevice)
    var id = id
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                      UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
}

func setBufferFrames(_ id: AudioDeviceID, _ frames: UInt32) {
    var addr = propAddr(kAudioDevicePropertyBufferFrameSize)
    var f = frames
    AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &f)
}

// MARK: - 人声效果引擎

final class Audio {
    var engine: AVAudioEngine?
    var sum: AVAudioMixerNode?
    var revMix: AVAudioMixerNode?
    var echoMix: AVAudioMixerNode?
    var observer: NSObjectProtocol?

    var running = false
    var status = "正在启动"
    var device = ""
    var level: Float = 0

    var mic: Float = 1.0
    var reverb: Float = 0.35
    var echo: Float = 0.25
    var muted = false

    func findDevice() -> Dev? {
        allDevices().first { $0.ins > 0 && $0.outs > 0 && $0.name.localizedCaseInsensitiveContains(inputName) }
    }

    func stop() {
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        sum?.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        running = false
        level = 0
    }

    func start() {
        stop()
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            status = "没有麦克风权限。请在 系统设置 > 隐私与安全性 > 麦克风 里打开“oOps karaoke”，然后重新打开本程序。"
            return
        }
        guard let inDev = findDevice() else {
            status = "没有找到声卡“\(inputName)”。请用 USB-C 线把它直接插到 MacBook 上，插好后会自动连接。"
            return
        }
        setBufferFrames(inDev.id, 64)

        let e = AVAudioEngine()
        do {
            _ = e.outputNode
            try e.inputNode.auAudioUnit.setDeviceID(inDev.id)
        } catch {
            NSLog("set device failed: \(error)")
            status = "无法打开声卡“\(inDev.name)”。"
            return
        }
        guard let inUnit = e.inputNode.audioUnit else { status = "无法打开声卡“\(inDev.name)”。"; return }

        let hwIn = e.inputNode.inputFormat(forBus: 0)
        let hwOut = e.outputNode.outputFormat(forBus: 0)
        guard hwIn.channelCount > 0, hwIn.sampleRate > 0, hwOut.channelCount > 0 else {
            status = "声卡“\(inDev.name)”没有可用的输入通道。"
            return
        }

        // 只取话筒所在的输入通道（默认第 1、2 路），不碰声卡的回放/Loopback 通道
        let wanted = (UserDefaults.standard.array(forKey: "inChannels") as? [Int]) ?? [0, 1]
        var map = wanted.filter { $0 >= 0 && $0 < Int(hwIn.channelCount) }.map { Int32($0) }
        if map.isEmpty { map = [0] }
        let sr = hwIn.sampleRate
        guard let inFmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: AVAudioChannelCount(map.count)),
              let mono = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1),
              let stereo = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2),
              let outFmt = AVAudioFormat(standardFormatWithSampleRate: hwOut.sampleRate, channels: min(2, hwOut.channelCount))
        else { status = "声卡格式不支持。"; return }

        let sum = AVAudioMixerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 3)
        let comp = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        let rev = AVAudioUnitReverb()
        let delay = AVAudioUnitDelay()
        let revMix = AVAudioMixerNode()
        let echoMix = AVAudioMixerNode()

        let bands = eq.bands
        bands[0].filterType = .highPass; bands[0].frequency = 100
        bands[1].filterType = .parametric; bands[1].frequency = 320; bands[1].bandwidth = 1.2; bands[1].gain = -2.5
        bands[2].filterType = .highShelf; bands[2].frequency = 8000; bands[2].gain = 2
        bands.forEach { $0.bypass = false }

        let cu = comp.audioUnit
        AudioUnitSetParameter(cu, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, -20, 0)
        AudioUnitSetParameter(cu, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, 8, 0)
        AudioUnitSetParameter(cu, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, 0.005, 0)
        AudioUnitSetParameter(cu, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, 0.15, 0)
        AudioUnitSetParameter(cu, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 3, 0)

        rev.loadFactoryPreset(.plate)
        rev.wetDryMix = 100
        delay.delayTime = 0.23
        delay.feedback = 32
        delay.lowPassCutoff = 4500
        delay.wetDryMix = 100

        [sum, eq, comp, rev, delay, revMix, echoMix].forEach { e.attach($0) }
        let main = e.mainMixerNode
        e.connect(e.inputNode, to: sum, format: inFmt)
        e.connect(sum, to: eq, format: mono)
        e.connect(eq, to: comp, format: mono)
        e.connect(comp, to: [
            AVAudioConnectionPoint(node: main, bus: 0),
            AVAudioConnectionPoint(node: rev, bus: 0),
            AVAudioConnectionPoint(node: delay, bus: 0),
        ], fromBus: 0, format: mono)
        e.connect(rev, to: revMix, format: stereo)
        e.connect(delay, to: echoMix, format: mono)
        e.connect(revMix, to: main, fromBus: 0, toBus: 1, format: stereo)
        e.connect(echoMix, to: main, fromBus: 0, toBus: 2, format: mono)
        e.connect(main, to: e.outputNode, format: outFmt)

        let mapSize = UInt32(map.count * MemoryLayout<Int32>.size)
        let mapStatus = AudioUnitSetProperty(inUnit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, &map, mapSize)
        if mapStatus != noErr { NSLog("input channel map failed: \(mapStatus)") }

        sum.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buf, _ in
            guard let d = buf.floatChannelData?[0] else { return }
            var peak: Float = 0
            for i in 0..<Int(buf.frameLength) { peak = max(peak, abs(d[i])) }
            self?.level = peak
        }

        e.prepare()
        do { try e.start() } catch {
            status = "声卡启动失败：\(error.localizedDescription)"
            return
        }
        engine = e
        self.sum = sum
        self.revMix = revMix
        self.echoMix = echoMix
        running = true
        device = inDev.name
        status = "已连接 \(inDev.name)，话筒通道 \(map.map { String($0 + 1) }.joined(separator: "、"))"
        apply()
        NSLog("engine started: in=\(inDev.name) \(hwIn) out=\(hwOut) map=\(map)")

        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.engine === e, !e.isRunning else { return }
                self.start()
            }
        }
    }

    func apply() {
        sum?.outputVolume = muted ? 0 : mic
        revMix?.outputVolume = reverb
        echoMix?.outputVolume = echo
    }

    // 每 3 秒检查一次：声卡插上就自动连，拔掉就停
    func watch() {
        if running {
            if findDevice() == nil || engine?.isRunning != true {
                stop()
                status = "声卡已断开，重新插上后会自动连接。"
            }
        } else if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, findDevice() != nil {
            start()
        }
    }
}

// MARK: - 点歌状态

let audio = Audio()
var queue: [[String: Any]] = []
var current: [String: Any]?
var playSeq = 0
var paused = false
var music: Double = 70

func loadSettings() {
    let d = UserDefaults.standard
    if d.object(forKey: "mic") != nil {
        audio.mic = d.float(forKey: "mic")
        audio.reverb = d.float(forKey: "reverb")
        audio.echo = d.float(forKey: "echo")
        music = d.double(forKey: "music")
    }
}

func saveSettings() {
    let d = UserDefaults.standard
    d.set(audio.mic, forKey: "mic")
    d.set(audio.reverb, forKey: "reverb")
    d.set(audio.echo, forKey: "echo")
    d.set(music, forKey: "music")
}

func advance() {
    current = queue.isEmpty ? nil : queue.removeFirst()
    playSeq += 1
    paused = false
}

func lanAddress() -> String? {
    var result: String?
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0 else { return nil }
    defer { freeifaddrs(ifaddr) }
    var p = ifaddr
    while let i = p {
        let flags = Int32(i.pointee.ifa_flags)
        if let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
           flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            let name = String(cString: i.pointee.ifa_name)
            if name.hasPrefix("en"), !ip.hasPrefix("169.254") { result = ip; break }
        }
        p = i.pointee.ifa_next
    }
    return result
}

func remoteURL() -> String? {
    lanAddress().map { "http://\($0):\(port)/remote" }
}

func stateJSON() -> [String: Any] {
    let out = defaultOutputDevice()
    let sysName = devName(out)
    return [
        "queue": queue,
        "current": current ?? NSNull(),
        "playSeq": playSeq,
        "paused": paused,
        "fx": ["mic": audio.mic, "reverb": audio.reverb, "echo": audio.echo, "music": music, "muted": audio.muted],
        "audio": [
            "running": audio.running,
            "status": audio.status,
            "level": audio.level,
            "systemOutput": sysName,
            "routed": audio.running && sysName.localizedCaseInsensitiveContains(inputName),
        ],
        "remote": remoteURL() ?? NSNull(),
    ]
}

// MARK: - YouTube 搜索

func firstValue(_ o: Any, key: String) -> Any? {
    if let d = o as? [String: Any] {
        if let v = d[key] { return v }
        for x in d.values { if let r = firstValue(x, key: key) { return r } }
    } else if let a = o as? [Any] {
        for x in a { if let r = firstValue(x, key: key) { return r } }
    }
    return nil
}

// YouTube 搜索页有新旧两种结构：videoRenderer 和 lockupViewModel
func collectVideos(_ o: Any, _ out: inout [[String: Any]]) {
    if let d = o as? [String: Any] {
        if let v = d["videoRenderer"] as? [String: Any], let id = v["videoId"] as? String {
            let title = (((v["title"] as? [String: Any])?["runs"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            let dur = ((v["lengthText"] as? [String: Any])?["simpleText"] as? String) ?? ""
            let by = (((v["ownerText"] as? [String: Any])?["runs"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            if !dur.isEmpty { out.append(["id": id, "title": title, "dur": dur, "by": by]) }
            return
        }
        if let v = d["lockupViewModel"] as? [String: Any] {
            if v["contentType"] as? String == "LOCKUP_CONTENT_TYPE_VIDEO", let id = v["contentId"] as? String {
                let meta = (v["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
                let title = ((meta?["title"] as? [String: Any])?["content"] as? String) ?? ""
                let badge = firstValue(v["contentImage"] ?? [:], key: "thumbnailBadgeViewModel") as? [String: Any]
                let dur = (badge?["text"] as? String) ?? ""
                let rows = firstValue(meta?["metadata"] ?? [:], key: "metadataRows") as? [[String: Any]]
                let part = (rows?.first?["metadataParts"] as? [[String: Any]])?.first { $0["text"] != nil }
                let by = ((part?["text"] as? [String: Any])?["content"] as? String) ?? ""
                if dur.contains(":"), !title.isEmpty { out.append(["id": id, "title": title, "dur": dur, "by": by]) }
            }
            return
        }
        for x in d.values { collectVideos(x, &out) }
    } else if let a = o as? [Any] {
        for x in a { collectVideos(x, &out) }
    }
}

func search(_ q: String, done: @escaping ([[String: Any]]?) -> Void) {
    var comps = URLComponents(string: "https://www.youtube.com/results")!
    comps.queryItems = [URLQueryItem(name: "search_query", value: q)]
    var req = URLRequest(url: comps.url!, timeoutInterval: 12)
    req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
    req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
    URLSession.shared.dataTask(with: req) { data, _, _ in
        var result: [[String: Any]]?
        if let data, let html = String(data: data, encoding: .utf8),
           let a = html.range(of: "var ytInitialData = "),
           let b = html.range(of: ";</script>", range: a.upperBound..<html.endIndex),
           let json = try? JSONSerialization.jsonObject(with: Data(html[a.upperBound..<b.lowerBound].utf8)) {
            var out: [[String: Any]] = []
            collectVideos(json, &out)
            result = Array(out.prefix(20))
        }
        guard var list = result, !list.isEmpty else { DispatchQueue.main.async { done(result) }; return }
        // 有些频道禁止在别的网页里播放（播放器报错 150）。YouTube 的 oEmbed 接口对这类视频返回 401，借此提前标出来
        let group = DispatchGroup()
        let lock = NSLock()
        for (i, v) in list.enumerated() {
            guard let id = v["id"] as? String,
                  let u = URL(string: "https://www.youtube.com/oembed?format=json&url=https://www.youtube.com/watch?v=\(id)") else { continue }
            group.enter()
            URLSession.shared.dataTask(with: URLRequest(url: u, timeoutInterval: 6)) { _, resp, _ in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
                lock.lock(); list[i]["embed"] = !(code == 401 || code == 403); lock.unlock()
                group.leave()
            }.resume()
        }
        group.notify(queue: .main) {
            done(list.filter { $0["embed"] as? Bool != false } + list.filter { $0["embed"] as? Bool == false })
        }
    }.resume()
}

func qrPNG(_ text: String) -> Data? {
    guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    f.setValue(Data(text.utf8), forKey: "inputMessage")
    f.setValue("M", forKey: "inputCorrectionLevel")
    guard let img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
    return NSBitmapImageRep(ciImage: img).representation(using: .png, properties: [:])
}

// MARK: - HTTP 服务

func send(_ c: NWConnection, _ status: String, _ type: String, _ body: Data) {
    var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
    head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
    c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
}

func sendJSON(_ c: NWConnection, _ obj: Any) {
    send(c, "200 OK", "application/json; charset=utf-8", (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8))
}

func route(_ c: NWConnection, _ method: String, _ target: String, _ body: Data) {
    let comps = URLComponents(string: "http://x" + target)
    let path = comps?.path ?? "/"
    let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]

    switch (method, path) {
    case ("GET", "/"), ("GET", "/remote"):
        let html = (try? Data(contentsOf: URL(fileURLWithPath: webDir).appendingPathComponent("index.html"))) ?? Data()
        send(c, "200 OK", "text/html; charset=utf-8", html)
    case ("GET", "/oops.png"), ("GET", "/oops-head.svg"):
        let file = (try? Data(contentsOf: URL(fileURLWithPath: webDir).appendingPathComponent(String(path.dropFirst())))) ?? Data()
        send(c, "200 OK", path.hasSuffix(".svg") ? "image/svg+xml" : "image/png", file)
    case ("GET", "/api/state"):
        sendJSON(c, stateJSON())
    case ("GET", "/api/qr.png"):
        if let u = remoteURL(), let png = qrPNG(u) { send(c, "200 OK", "image/png", png) }
        else { send(c, "404 Not Found", "text/plain", Data()) }
    case ("GET", "/api/search"):
        let q = comps?.queryItems?.first { $0.name == "q" }?.value ?? ""
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { sendJSON(c, ["results": []]); return }
        search(q) { r in
            if let r { sendJSON(c, ["results": r]) }
            else { sendJSON(c, ["error": "搜索失败，检查一下这台 Mac 能不能打开 YouTube。"]) }
        }
    case ("GET", "/api/resolve"):
        // B站分享用的 b23.tv 短链接：跟随跳转拿到 BV 号
        let u = comps?.queryItems?.first { $0.name == "u" }?.value ?? ""
        guard let url = URL(string: u), url.scheme == "https", url.host == "b23.tv" else { sendJSON(c, ["error": "不是 B站短链接。"]); return }
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 10)) { _, resp, _ in
            let final = resp?.url?.absoluteString ?? ""
            let bv = final.range(of: "BV[0-9A-Za-z]{10}", options: .regularExpression).map { String(final[$0]) }
            DispatchQueue.main.async {
                if let bv { sendJSON(c, ["id": bv]) } else { sendJSON(c, ["error": "这个短链接打不开，换成完整的视频链接试试。"]) }
            }
        }.resume()
    case ("POST", "/api/queue"):
        // yt：页面内播放；ytx：频道禁止嵌入，轮到时在 YouTube 网站窗口里播放；bili：B站嵌入播放器
        let asked = json["src"] as? String ?? "yt"
        let src = ["bili", "ytx"].contains(asked) ? asked : "yt"
        let pattern = src == "bili" ? "^BV[0-9A-Za-z]{10}$" : "^[A-Za-z0-9_-]{6,20}$"
        if let id = json["id"] as? String, id.range(of: pattern, options: .regularExpression) != nil {
            queue.append([
                "id": id,
                "src": src,
                "title": String((json["title"] as? String ?? "").prefix(200)),
                "dur": String((json["dur"] as? String ?? "").prefix(12)),
            ])
            if current == nil { advance() }
        }
        sendJSON(c, stateJSON())
    case ("POST", "/api/queue/remove"):
        if let i = json["index"] as? Int, queue.indices.contains(i) { queue.remove(at: i) }
        sendJSON(c, stateJSON())
    case ("POST", "/api/queue/top"):
        if let i = json["index"] as? Int, queue.indices.contains(i) { queue.insert(queue.remove(at: i), at: 0) }
        sendJSON(c, stateJSON())
    case ("POST", "/api/next"):
        advance()
        sendJSON(c, stateJSON())
    case ("POST", "/api/ended"):
        if json["seq"] as? Int == playSeq { advance() }
        sendJSON(c, stateJSON())
    case ("POST", "/api/replay"):
        if current != nil { playSeq += 1; paused = false }
        sendJSON(c, stateJSON())
    case ("POST", "/api/pause"):
        if current != nil { paused.toggle() }
        sendJSON(c, stateJSON())
    case ("POST", "/api/fx"):
        func num(_ k: String, _ lo: Double, _ hi: Double) -> Double? {
            (json[k] as? NSNumber).map { min(hi, max(lo, $0.doubleValue)) }
        }
        if let v = num("mic", 0, 2) { audio.mic = Float(v) }
        if let v = num("reverb", 0, 1) { audio.reverb = Float(v) }
        if let v = num("echo", 0, 1) { audio.echo = Float(v) }
        if let v = num("music", 0, 100) { music = v }
        if let v = json["muted"] as? Bool { audio.muted = v }
        audio.apply()
        saveSettings()
        sendJSON(c, stateJSON())
    case ("POST", "/api/route"):
        if let d = audio.findDevice() { _ = setDefaultOutputDevice(d.id) }
        sendJSON(c, stateJSON())
    default:
        send(c, "404 Not Found", "text/plain", Data("not found".utf8))
    }
}

func receive(_ c: NWConnection, _ buf: Data) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, err in
        var buf = buf
        if let data { buf.append(data) }
        if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            var len = 0, host = "", origin = ""
            for l in lines.dropFirst() {
                let low = l.lowercased()
                if low.hasPrefix("content-length:") { len = Int(l.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? -1 }
                else if low.hasPrefix("host:") { host = low.dropFirst(5).trimmingCharacters(in: .whitespaces) }
                else if low.hasPrefix("origin:") { origin = low.dropFirst(7).trimmingCharacters(in: .whitespaces) }
            }
            // 只接受发给本机或局域网地址的请求，其他网页不能借浏览器来操作点歌和调音
            let hosts = (["localhost", "127.0.0.1"] + (lanAddress().map { [$0] } ?? [])).map { "\($0):\(port)" }
            if len < 0 || !hosts.contains(host) || (!origin.isEmpty && origin != "http://" + host) {
                send(c, "403 Forbidden", "text/plain", Data())
                return
            }
            let body = buf[r.upperBound...]
            if first.count >= 2, len <= 65536, body.count >= len {
                route(c, String(first[0]), String(first[1]), Data(body.prefix(len)))
                return
            }
            if first.count < 2 || len > 65536 { c.cancel(); return }
        }
        if done || err != nil || buf.count > 131072 { c.cancel() } else { receive(c, buf) }
    }
}

// MARK: - 应用

let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, WKUIDelegate {
    var listener: NWListener?
    var timer: Timer?
    var window: NSWindow?
    var popups: [(web: WKWebView, window: NSWindow)] = []

    func webConfig() -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.mediaTypesRequiringUserActionForPlayback = []
        c.preferences.javaScriptCanOpenWindowsAutomatically = true
        c.preferences.isElementFullscreenEnabled = true
        // 页面据此知道自己在应用窗口里：不需要“点一下才能出声”
        c.userContentController.addUserScript(WKUserScript(source: "window.KTV_APP = true;", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        return c
    }

    func openScreen() {
        if noOpen { return }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 860),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "oOps karaoke"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.minSize = NSSize(width: 960, height: 600)
            w.center()
            w.setFrameAutosaveName("main")
            let v = WKWebView(frame: .zero, configuration: webConfig())
            v.uiDelegate = self
            v.customUserAgent = safariUA
            w.contentView = v
            v.load(URLRequest(url: URL(string: "http://localhost:\(port)/")!))
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // 页面里的 window.open：YouTube 的歌开成应用内的第二个窗口（切歌时能关掉），其他链接交给默认浏览器
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        guard url.host?.hasSuffix("youtube.com") == true else {
            if url.scheme == "https" || url.scheme == "http" { NSWorkspace.shared.open(url) }
            return nil
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 760),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "oOps karaoke：YouTube"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        let v = WKWebView(frame: .zero, configuration: configuration)
        v.uiDelegate = self
        v.customUserAgent = safariUA
        w.contentView = v
        w.makeKeyAndOrderFront(nil)
        popups.append((v, w))
        return v
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.first { $0.web === webView }?.window.close()
    }

    func windowWillClose(_ n: Notification) {
        guard let w = n.object as? NSWindow else { return }
        if w === window { NSApp.terminate(nil); return }
        if let i = popups.firstIndex(where: { $0.window === w }) {
            popups[i].web.loadHTMLString("", baseURL: nil)
            w.contentView = nil
            popups.remove(at: i)
        }
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "显示点歌窗口", action: #selector(showScreen), keyEquivalent: "1")
        appMenu.addItem(withTitle: "重新载入页面", action: #selector(reloadScreen), keyEquivalent: "r")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 oOps karaoke", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        // 没有“编辑”菜单的话，窗口里的 ⌘V 粘贴不起作用
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        loadSettings()
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { c in c.start(queue: .main); receive(c, Data()) }
            l.stateUpdateHandler = { s in
                switch s {
                case .ready: self.openScreen()
                case .failed:
                    // 端口被占用，说明已经有一个oOps karaoke在运行
                    NSApp.terminate(nil)
                default: break
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            NSLog("listener failed: \(error)")
            NSApp.terminate(nil)
        }

        AVCaptureDevice.requestAccess(for: .audio) { _ in
            DispatchQueue.main.async {
                audio.start()
                self.timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in audio.watch() }
            }
        }
    }

    @objc func showScreen() { openScreen() }

    @objc func reloadScreen() { (window?.contentView as? WKWebView)?.reload() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openScreen()
        return false
    }

    func applicationWillTerminate(_ n: Notification) { audio.stop() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
