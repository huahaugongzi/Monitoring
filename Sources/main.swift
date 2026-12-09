import AppKit
import IOKit
import ServiceManagement

// MARK: - 配置

enum Config {
    /// 刷新间隔（秒）。调大更省电，调小更灵敏。
    static let interval: TimeInterval = 2.0
    /// 磁盘用量每隔多少个刷新周期采样一次（磁盘变化慢，没必要每次都查）。
    static let diskEvery = 15
}

// MARK: - 四字符码工具

@inline(__always) func fourcc(_ s: String) -> UInt32 {
    s.utf8.reduce(0) { $0 << 8 | UInt32($1) }
}

func fourccString(_ v: UInt32) -> String {
    let b: [UInt8] = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff),
                      UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    return String(bytes: b, encoding: .ascii) ?? ""
}

// MARK: - CPU 使用率（host_statistics，无内存分配）

let hostPort: host_t = mach_host_self()

final class CPUSampler {
    private var prev: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    func sample() -> Double? {
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride
                                          / MemoryLayout<integer_t>.stride)
        var info = host_cpu_load_info_data_t()
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &size)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        // cpu_ticks 顺序：USER, SYSTEM, IDLE, NICE；计数器是 32 位累计值，
        // 必须先在 UInt32 域做模 2^32 差分再扩位，否则回绕时得到垃圾值
        let u = info.cpu_ticks.0, s = info.cpu_ticks.1
        let i = info.cpu_ticks.2, n = info.cpu_ticks.3
        defer { prev = (u, s, i, n) }
        guard let p = prev else { return nil }
        let du = UInt64(u &- p.user), ds = UInt64(s &- p.system)
        let di = UInt64(i &- p.idle), dn = UInt64(n &- p.nice)
        let total = du + ds + di + dn
        guard total > 0 else { return nil }
        return Double(du + ds + dn) / Double(total) * 100.0
    }
}

// MARK: - 内存使用率（口径与活动监视器「已使用内存」一致）

let totalMemoryBytes: UInt64 = {
    var v: UInt64 = 0
    var len = MemoryLayout<UInt64>.size
    sysctlbyname("hw.memsize", &v, &len, nil, 0)
    return v
}()

func sampleMemory() -> Double? {
    guard totalMemoryBytes > 0 else { return nil }
    var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride
                                      / MemoryLayout<integer_t>.stride)
    var vm = vm_statistics64_data_t()
    let kr = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            host_statistics64(hostPort, HOST_VM_INFO64, $0, &size)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }
    // 口径与活动监视器「已使用内存」一致：App 内存（匿名页 − 可清除）+ 联动 + 被压缩
    let internalPages = UInt64(vm.internal_page_count)
    let purgeable = UInt64(vm.purgeable_count)
    let appPages = internalPages > purgeable ? internalPages - purgeable : 0
    let usedPages = appPages + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)
    let used = usedPages * UInt64(vm_page_size)
    return min(100.0, Double(used) / Double(totalMemoryBytes) * 100.0)
}

// MARK: - 磁盘使用率

func sampleDisk() -> Double? {
    let url = URL(fileURLWithPath: "/")
    guard let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                    .volumeAvailableCapacityForImportantUsageKey]),
          let total = v.volumeTotalCapacity, total > 0,
          let avail = v.volumeAvailableCapacityForImportantUsage
    else { return nil }
    return min(100.0, max(0.0, (1.0 - Double(avail) / Double(total)) * 100.0))
}

// MARK: - 网络速率（getifaddrs 累计字节差分）

final class NetSampler {
    /// 各接口上次的累计字节数（ifi_ibytes/ifi_obytes 是 32 位累计值，按接口做模 2^32 差分）
    private var prevCounters: [String: (rx: UInt32, tx: UInt32)] = [:]
    private var prevTime: CFAbsoluteTime?
    /// nettop 进程级行计数（进程名.pid → 累计字节）。
    /// nettop 只列出有活动连接的进程：进程行消失/重现时其全部历史累计会
    /// 进入总和，若按总和差分会把历史流量算进一个采样窗口（瞬时报出天文数字）。
    /// 因此按进程为键、只差分两次快照都在的进程；新出现进程跳过一轮。
    private var prevNettopRows: [String: (rx: UInt64, tx: UInt64)] = [:]

    // MARK: 流量统计（按分钟分桶，覆盖 12 小时，重启不丢）

    private static let bucketCount = 720          // 12h × 60min
    private static let statsKey = "Monitoring.trafficStats"
    /// 每分钟一桶：绝对分钟数 mod 720 定位；分钟推进时清零途经桶
    private var buckets: [(rx: UInt64, tx: UInt64)]
    /// 当前所处的绝对分钟数（CFAbsoluteTime/60 取整；-1 表示未开始）
    private var minuteCounter: Int64 = -1

    private struct StatsSnapshot: Codable {
        var minuteCounter: Int64
        var rx: [UInt64]
        var tx: [UInt64]
    }

    private func loadStats() {
        guard let data = UserDefaults.standard.data(forKey: Self.statsKey),
              let snap = try? PropertyListDecoder().decode(StatsSnapshot.self, from: data),
              snap.rx.count == Self.bucketCount, snap.tx.count == Self.bucketCount
        else { return }
        for i in 0..<Self.bucketCount {
            buckets[i] = (snap.rx[i], snap.tx[i])
        }
        minuteCounter = snap.minuteCounter
    }

    /// 分钟推进时清零途经桶并落盘（最多每分钟一次）
    private func saveStats() {
        var rx = [UInt64](repeating: 0, count: Self.bucketCount)
        var tx = [UInt64](repeating: 0, count: Self.bucketCount)
        for i in 0..<Self.bucketCount { rx[i] = buckets[i].rx; tx[i] = buckets[i].tx }
        let snap = StatsSnapshot(minuteCounter: minuteCounter, rx: rx, tx: tx)
        if let data = try? PropertyListEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: Self.statsKey)
        }
    }

    /// 把一个采样周期的收发字节计入当前分钟桶
    private func accumulate(rx: UInt64, tx: UInt64) {
        let nowMin = Int64(CFAbsoluteTimeGetCurrent() / 60.0)
        if nowMin != minuteCounter {
            if minuteCounter >= 0 {
                // 清零推进途经的桶（含息屏/退出期间错过的分钟；超过 12h 则全清）
                let start = max(minuteCounter + 1, nowMin - Int64(Self.bucketCount) + 1)
                if start <= nowMin {
                    for m in start...nowMin {
                        buckets[Int(m % Int64(Self.bucketCount))] = (0, 0)
                    }
                }
            }
            minuteCounter = nowMin
            saveStats()
        }
        buckets[Int(nowMin % Int64(Self.bucketCount))].rx &+= rx
        buckets[Int(nowMin % Int64(Self.bucketCount))].tx &+= tx
    }

    /// 近 n 分钟的累计 (下行, 上行) 字节
    func trafficTotals(minutes n: Int) -> (rx: UInt64, tx: UInt64) {
        guard minuteCounter >= 0 else { return (0, 0) }
        let span = min(n, Self.bucketCount)
        var rx: UInt64 = 0, tx: UInt64 = 0
        for i in 0..<span {
            let b = buckets[Int((minuteCounter - Int64(i)) % Int64(Self.bucketCount))]
            rx &+= b.rx; tx &+= b.tx
        }
        return (rx, tx)
    }

    /// 返回 (下行, 上行) 字节/秒
    func sample() -> (rx: Double, tx: Double)? {
        let now = CFAbsoluteTimeGetCurrent()
        let (enRx, enTx, tunRx, tunTx, ifaceOk) = interfaceDeltas(now: now)
        // macOS 26 的 Wi-Fi 通路不更新接口入站计数（en0 Ibytes 恒 0），
        // 直连时下行只能靠进程级统计（nettop，与 Stats 应用同方案）
        let top = nettopDeltas(txActivity: enTx &+ tunTx)
        let topRx = top?.rx ?? 0
        let topTx = top?.tx ?? 0
        let pt = prevTime
        prevTime = now
        guard let pt, now > pt else { return nil }
        let dt = now - pt
        let rx: UInt64
        let tx: UInt64
        if ifaceOk {
            // 每个方向取物理网卡组、隧道组、进程级三者的较大值：
            // 走代理时同一流量在 utun（明文）+ en（密文）各记一次，取 max 避免翻倍；
            // 直连时 en 入站缺失、进程级补位；上行 en 正常时三者接近。
            rx = max(enRx, tunRx, topRx)
            tx = max(enTx, tunTx, topTx)
        } else {
            rx = topRx
            tx = topTx
        }
        accumulate(rx: rx, tx: tx)
        // 按进程的实时速率（字节/秒，按总量降序，只留有流量的前 10 名）。
        // nettop 降频跳过的轮次沿用上次结果。
        if let procs = top?.procs {
            procLock.lock()
            _procRates = procs
                .map { ProcRate(name: $0.name, rx: Double($0.rx) / dt, tx: Double($0.tx) / dt) }
                .filter { $0.rx + $0.tx > 1024 } // 忽略 <1 KB/s 的
                .sorted { $0.rx + $0.tx > $1.rx + $1.tx }
            if _procRates.count > 10 { _procRates.removeSubrange(10...) }
            procLock.unlock()
        }
        return (Double(rx) / dt, Double(tx) / dt)
    }

    init() {
        buckets = Array(repeating: (0, 0), count: Self.bucketCount)
        loadStats()
    }

    // MARK: 按进程的实时速率

    /// 单个进程的实时收发速率（字节/秒）
    struct ProcRate {
        let name: String
        let rx: Double
        let tx: Double
    }

    private var _procRates: [ProcRate] = []
    private let procLock = NSLock()

    /// 采样线程写、菜单读，加锁取快照
    var procRates: [ProcRate] {
        procLock.lock(); defer { procLock.unlock() }
        return _procRates
    }

    /// getifaddrs 接口差分
    private func interfaceDeltas(now: Double) -> (enRx: UInt64, enTx: UInt64,
                                                  tunRx: UInt64, tunTx: UInt64,
                                                  ok: Bool) {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return (0, 0, 0, 0, false) }
        defer { freeifaddrs(list) }
        var current: [String: (rx: UInt32, tx: UInt32)] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = cursor {
            let ifa = cur.pointee
            cursor = ifa.ifa_next
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let dataPtr = ifa.ifa_data else { continue }
            let name = String(cString: ifa.ifa_name)
            // en* 为物理网卡；utun*/ipsec* 为 VPN/代理隧道，走代理时真实下行只在 utun 可见
            guard name.hasPrefix("en") || name.hasPrefix("utun") || name.hasPrefix("ipsec")
            else { continue }
            let data = dataPtr.assumingMemoryBound(to: if_data.self).pointee
            current[name] = (data.ifi_ibytes, data.ifi_obytes)
        }
        var enRx: UInt64 = 0, enTx: UInt64 = 0
        var tunRx: UInt64 = 0, tunTx: UInt64 = 0
        var hasBaseline = false
        for (name, c) in current {
            guard let p = prevCounters[name] else { continue } // 新出现的接口本轮跳过
            hasBaseline = true
            let dr = UInt64(c.rx &- p.rx) // UInt32 环绕减法，回绕也能得到正确差值
            let dt = UInt64(c.tx &- p.tx)
            if name.hasPrefix("en") {
                enRx &+= dr; enTx &+= dt
            } else {
                tunRx &+= dr; tunTx &+= dt
            }
        }
        prevCounters = current
        return (enRx, enTx, tunRx, tunTx, hasBaseline)
    }

    /// nettop 进程级字节差分（约 25ms，含 TCP+UDP，不含回环）。
    /// 接口计数器直连下行缺失时的补充数据源（Stats 应用同方案）。
    /// 返回 nil 表示本轮跳过（按需降频，调用方沿用旧值）。
    private func nettopDeltas(txActivity: UInt64) -> (rx: UInt64, tx: UInt64,
                                                     procs: [(name: String, rx: UInt64, tx: UInt64)])? {
        let now = CFAbsoluteTimeGetCurrent()
        // 按需采样：下载/上传必有 TCP/QUIC ACK 上行，接口出站字节是零成本的活动
        // 信号。安静（无上行流量）且进程窗口未打开时，30s 才轮询一次 nettop；
        // 一旦有流量立即恢复每轮，菜单栏速度与流量统计不受影响。
        if !highFrequency, txActivity < 16_384, now - lastNettopRun < 30.0 {
            return nil
        }
        guard let rows = readNettopRows() else {
            // 读取失败：清空基线，下轮重建（避免差分跨多轮却除以单轮时长导致高估）
            prevNettopRows = [:]
            return (0, 0, [])
        }
        var rx: UInt64 = 0, tx: UInt64 = 0
        var procs: [(name: String, rx: UInt64, tx: UInt64)] = []
        for (key, cur) in rows {
            guard let p = prevNettopRows[key] else { continue } // 新出现的进程跳过一轮
            // 进程累计值变小 = 有连接关闭带走了字节，按 0 处理
            let dr = cur.rx >= p.rx ? cur.rx - p.rx : 0
            let dt = cur.tx >= p.tx ? cur.tx - p.tx : 0
            if dr > 0 || dt > 0 { procs.append((key, dr, dt)) }
            rx &+= dr; tx &+= dt
        }
        prevNettopRows = rows
        lastNettopRun = now
        return (rx, tx, procs)
    }

    /// 联网进程窗口打开时强制每轮采样（列表需要高频数据）
    var highFrequency = false
    private var lastNettopRun: CFAbsoluteTime = 0

    private func readNettopRows() -> [String: (rx: UInt64, tx: UInt64)]? {
        let p = Process()
        p.launchPath = "/usr/bin/nettop"
        p.arguments = ["-P", "-L", "1", "-n",
                       "-k", "time,interface,state,rx_dupe,rx_ooo,re-tx,rtt_avg,rcvsize,tx_win,tc_class,tc_mgt,cc_algo,P,C,R,W,arch"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        p.launch()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }
        var rows: [String: (rx: UInt64, tx: UInt64)] = [:]
        var first = true
        for line in text.split(separator: "\n") {
            if first { first = false; continue } // 表头
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 3, let r = UInt64(f[1]), let t = UInt64(f[2]) else { continue }
            rows[String(f[0])] = (r, t)
        }
        return rows
    }
}

// MARK: - SMC 温度传感器

/// 与内核 AppleSMC 用户客户端约定的 80 字节参数结构（字段展平并显式补齐，与 C 布局一致）。
struct SMCParamStruct {
    var key: UInt32 = 0            // 0
    var versMajor: UInt8 = 0       // 4
    var versMinor: UInt8 = 0       // 5
    var versBuild: UInt8 = 0       // 6
    var versReserved: UInt8 = 0    // 7
    var versRelease: UInt16 = 0    // 8
    var pad0: UInt16 = 0           // 10
    var pLimitVersion: UInt16 = 0  // 12
    var pLimitLength: UInt16 = 0   // 14
    var cpuPLimit: UInt32 = 0      // 16
    var gpuPLimit: UInt32 = 0      // 20
    var memPLimit: UInt32 = 0      // 24
    var keyInfoDataSize: UInt32 = 0      // 28
    var keyInfoDataType: UInt32 = 0      // 32
    var keyInfoDataAttributes: UInt8 = 0 // 36
    var pad1: UInt8 = 0            // 37
    var pad2: UInt8 = 0            // 38
    var pad3: UInt8 = 0            // 39
    var result: UInt8 = 0          // 40
    var status: UInt8 = 0          // 41
    var data8: UInt8 = 0           // 42
    var pad4: UInt8 = 0            // 43
    var data32: UInt32 = 0         // 44
    var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
         0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)  // 48...80
}

final class SMC {
    private static let selectorHandleYPCEvent: UInt32 = 2
    private static let cmdReadKey: UInt8 = 5
    private static let cmdGetKeyFromIndex: UInt8 = 8
    private static let cmdGetKeyInfo: UInt8 = 9
    private static let typeFLT = fourcc("flt ")
    private static let typeSP78 = fourcc("sp78")

    private var conn: io_connect_t = 0
    /// 启动时发现的 CPU 温度键（key, 类型, 数据长度）
    private var tempKeys: [(key: UInt32, type: UInt32, size: UInt32)] = []

    init?() {
        // 布局不符时直接终止（precondition 在 -O 下仍然生效，assert 会被编译掉）
        precondition(MemoryLayout<SMCParamStruct>.stride == 80, "SMCParamStruct 布局不是 80 字节")
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        IOObjectRelease(service)
        guard kr == kIOReturnSuccess else { return nil }
        discoverTempKeys()
        if tempKeys.isEmpty {
            IOServiceClose(conn)
            conn = 0 // 防止 deinit 对已释放的端口名二次 IOServiceClose
            return nil
        }
    }

    deinit {
        if conn != 0 { IOServiceClose(conn) }
    }

    private func call(_ input: inout SMCParamStruct) -> SMCParamStruct? {
        var output = SMCParamStruct()
        var outSize = MemoryLayout<SMCParamStruct>.stride
        let kr = IOConnectCallStructMethod(conn, Self.selectorHandleYPCEvent,
                                           &input, MemoryLayout<SMCParamStruct>.stride,
                                           &output, &outSize)
        guard kr == kIOReturnSuccess, output.result == 0 else { return nil }
        return output
    }

    private func keyInfo(_ key: UInt32) -> (type: UInt32, size: UInt32)? {
        var inp = SMCParamStruct()
        inp.key = key
        inp.data8 = Self.cmdGetKeyInfo
        guard let out = call(&inp) else { return nil }
        return (out.keyInfoDataType, out.keyInfoDataSize)
    }

    /// 枚举全部 SMC 键，收集 Apple Silicon 的 CPU 温度传感器（Tp/Te/Tf 前缀，flt 类型）；
    /// 若一个都没有（Intel 机型），回退到 TC0P。
    private func discoverTempKeys() {
        var count: UInt32 = 0
        do { // 读 #KEY 得到键总数
            let keyKEY = fourcc("#KEY")
            guard let info = keyInfo(keyKEY), info.size == 4 else { return }
            var inp = SMCParamStruct()
            inp.key = keyKEY
            inp.keyInfoDataSize = info.size
            inp.data8 = Self.cmdReadKey
            guard let out = call(&inp) else { return }
            let b = out.bytes
            count = UInt32(b.0) << 24 | UInt32(b.1) << 16 | UInt32(b.2) << 8 | UInt32(b.3)
        }
        for i in 0..<count {
            var inp = SMCParamStruct()
            inp.data8 = Self.cmdGetKeyFromIndex
            inp.data32 = i
            guard let out = call(&inp) else { continue }
            let key = out.key
            let name = fourccString(key)
            guard name.hasPrefix("Tp") || name.hasPrefix("Te") || name.hasPrefix("Tf")
            else { continue }
            guard let info = keyInfo(key), info.type == Self.typeFLT, info.size == 4
            else { continue }
            tempKeys.append((key, info.type, info.size))
        }
        if tempKeys.isEmpty { // Intel 回退
            let tc0p = fourcc("TC0P")
            if let info = keyInfo(tc0p), info.type == Self.typeSP78, info.size == 2 {
                tempKeys.append((tc0p, info.type, info.size))
            }
        }
    }

    /// CPU 各温度传感器的平均值（摄氏度）
    func readCPUTemperature() -> Double? {
        var sum = 0.0
        var n = 0
        for (key, type, size) in tempKeys {
            var inp = SMCParamStruct()
            inp.key = key
            inp.keyInfoDataSize = size
            inp.data8 = Self.cmdReadKey
            guard let out = call(&inp) else { continue }
            let b = out.bytes
            let v: Double
            if type == Self.typeFLT {
                let bits = UInt32(b.0) | UInt32(b.1) << 8 | UInt32(b.2) << 16 | UInt32(b.3) << 24
                v = Double(Float(bitPattern: bits))
            } else { // sp78：大端定点，高 8 位整数 + 低 8 位小数
                let raw = Int16(bitPattern: UInt16(b.0) << 8 | UInt16(b.1))
                v = Double(raw) / 256.0
            }
            if v > 1, v < 125 { sum += v; n += 1 }
        }
        guard n > 0 else { return nil }
        return sum / Double(n)
    }
}

// MARK: - 格式化

func pctString(_ v: Double?) -> String {
    guard let v else { return "--" }
    return "\(Int(min(100, max(0, v)).rounded()))%"
}

func tempString(_ v: Double?) -> String {
    guard let v else { return "--" }
    return "\(Int(v.rounded()))°C"
}

/// MB/s 数值格式：<10 两位小数，<100 一位小数，≥100 取整（小流量不至于显示成 0）
func mbPerSecText(_ mbps: Double) -> String {
    if mbps < 10 { return String(format: "%.2f", mbps) }
    if mbps < 100 { return String(format: "%.1f", mbps) }
    return String(format: "%.0f", mbps)
}

/// 网速显示（单位一律 MB/s，字节/秒）。入参是字节/秒，÷1e6 转 MB/s。
func speedString(_ bps: Double?) -> String {
    guard let bps else { return "-- MB/s" }
    return mbPerSecText(max(0, bps) / 1_000_000.0) + " MB/s"
}

// MARK: - 菜单栏块视图

enum UI {
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    static let labelFont = NSFont.systemFont(ofSize: 8, weight: .semibold)
    static let netFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    /// 块内左右留白；块与块的间距由系统菜单栏控制（各块是独立状态项）
    static let hPad: CGFloat = 0
    static let valueAttrs: [NSAttributedString.Key: Any] = [
        .font: valueFont, .foregroundColor: NSColor.labelColor,
    ]
    static let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: labelFont, .foregroundColor: NSColor.labelColor,
    ]
    static let netAttrs: [NSAttributedString.Key: Any] = [
        .font: netFont, .foregroundColor: NSColor.labelColor,
    ]

    static func measure(_ s: String, _ f: NSFont) -> CGFloat {
        NSAttributedString(string: s, attributes: [.font: f]).size().width
    }
}

/// 基类：翻转坐标 + 点击透传给 NSStatusBarButton（让系统菜单/拖动正常工作）
class PassthroughView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// 当前内容所需宽度；状态项长度随之自适应，消除定宽模板的空隙
    var desiredWidth: CGFloat { bounds.width }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }
    override init(frame: NSRect) { super.init(frame: frame) }
}

/// 上排数值 + 下排标签的块（CPU / MEM / SSD / SEN）
final class StatBlockView: PassthroughView {
    private let label: String
    private var value = "--"
    let blockWidth: CGFloat

    init(label: String, valueTemplate: String) {
        self.label = label
        // 初始宽度用样板串估计，之后随实际内容自适应
        blockWidth = ceil(max(UI.measure(valueTemplate, UI.valueFont),
                              UI.measure(label, UI.labelFont))) + UI.hPad * 2
        super.init(frame: NSRect(x: 0, y: 0, width: blockWidth,
                                 height: NSStatusBar.system.thickness))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override var desiredWidth: CGFloat {
        ceil(max(UI.measure(value, UI.valueFont),
                 UI.measure(label, UI.labelFont))) + UI.hPad * 2
    }

    func set(value v: String) {
        if v != value {
            value = v
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width, h = bounds.height
        let va = NSAttributedString(string: value, attributes: UI.valueAttrs)
        let vs = va.size()
        va.draw(at: NSPoint(x: (w - vs.width) / 2, y: 1))
        // 标签底部对齐（按实测行高定位，字号调整也不会溢出）
        let la = NSAttributedString(string: label, attributes: UI.labelAttrs)
        let ls = la.size()
        la.draw(at: NSPoint(x: (w - ls.width) / 2, y: h - ls.height - 1))
    }
}

/// 正在联网的进程列表视图：表头 + 进程行 + 总计行，纯手绘
final class ProcListView: NSView {
    var rates: [NetSampler.ProcRate] = []

    private let nameFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private let rowH: CGFloat = 22
    private let padX: CGFloat = 14

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width
        let nameW = w - padX * 2 - 170
        let dlX = padX + nameW + 10
        let ulX = dlX + 85

        let headerAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let rowAttrs: [NSAttributedString.Key: Any] = [
            .font: nameFont, .foregroundColor: NSColor.labelColor,
        ]
        let dimAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]

        func draw(_ s: String, at x: CGFloat, y: CGFloat, width: CGFloat,
                  align: NSTextAlignment, attrs: [NSAttributedString.Key: Any]) {
            let a = NSAttributedString(string: s, attributes: attrs)
            let size = a.size()
            let dx: CGFloat
            switch align {
            case .right: dx = width - size.width
            case .center: dx = (width - size.width) / 2
            default: dx = 0
            }
            a.draw(at: NSPoint(x: x + dx, y: y))
        }

        // 表头（视图坐标自下而上，先画底部再向上排行）
        let rows = rates.count
        var y = bounds.height - rowH - 4
        draw("进程", at: padX, y: y + 4, width: nameW, align: .left, attrs: headerAttrs)
        draw("下行 MB/s", at: dlX, y: y + 4, width: 80, align: .right, attrs: headerAttrs)
        draw("上行 MB/s", at: ulX, y: y + 4, width: 75, align: .right, attrs: headerAttrs)
        y -= 6

        func mb(_ bytesPerSec: Double) -> String {
            mbPerSecText(bytesPerSec / 1_000_000)
        }

        if rows == 0 {
            draw("暂无超过 1 KB/s 的进程", at: padX, y: y - rowH,
                 width: w - padX * 2, align: .left, attrs: dimAttrs)
            return
        }
        for r in rates {
            y -= rowH
            if y < 0 { break }
            draw(r.name, at: padX, y: y, width: nameW, align: .left, attrs: rowAttrs)
            draw(mb(r.rx), at: dlX, y: y, width: 80, align: .right, attrs: rowAttrs)
            draw(mb(r.tx), at: ulX, y: y, width: 75, align: .right, attrs: rowAttrs)
        }
        // 底部总计
        let totalRx = rates.reduce(0) { $0 + $1.rx }
        let totalTx = rates.reduce(0) { $0 + $1.tx }
        y -= 10
        let sep = NSBezierPath()
        sep.move(to: NSPoint(x: padX, y: y + 12))
        sep.line(to: NSPoint(x: w - padX, y: y + 12))
        NSColor.separatorColor.setStroke()
        sep.lineWidth = 0.5
        sep.stroke()
        draw("合计 \(rates.count) 个进程", at: padX, y: y - 12, width: nameW, align: .left, attrs: headerAttrs)
        draw(mb(totalRx), at: dlX, y: y - 12, width: 80, align: .right, attrs: headerAttrs)
        draw(mb(totalTx), at: ulX, y: y - 12, width: 75, align: .right, attrs: headerAttrs)
    }
}

/// 上行/下行两行网速块
final class NetBlockView: PassthroughView {    private var up = "↑-- MB/s"
    private var down = "↓-- MB/s"
    let blockWidth: CGFloat

    init() {
        // speedString 最宽输出是 "9.99 MB/s" / "999 MB/s"（等宽数字，位数相同），按此定宽
        blockWidth = ceil(max(UI.measure("↓9.99 MB/s", UI.netFont),
                              UI.measure("↓999 MB/s", UI.netFont))) + UI.hPad * 2
        super.init(frame: NSRect(x: 0, y: 0, width: blockWidth,
                                 height: NSStatusBar.system.thickness))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未实现") }

    override var desiredWidth: CGFloat {
        ceil(max(UI.measure(up, UI.netFont),
                 UI.measure(down, UI.netFont))) + UI.hPad * 2
    }

    func set(up u: String, down d: String) {
        if u != up || d != down {
            up = u
            down = d
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width, h = bounds.height
        let lineH = h / 2
        func drawLine(_ s: String, yTop: CGFloat) {
            let a = NSAttributedString(string: s, attributes: UI.netAttrs)
            let size = a.size()
            a.draw(at: NSPoint(x: (w - size.width) / 2, y: yTop + (lineH - size.height) / 2))
        }
        drawLine(up, yTop: 0)
        drawLine(down, yTop: lineH)
    }
}

// MARK: - 网络测速（Cloudflare，多并发流，参考专业测速站做法）

final class SpeedTest {
    enum Phase { case ping, download, upload, done }

    /// 单项最终结果：MB/s
    struct Throughput { let avg: Double; let peak: Double }
    struct Final {
        var cancelled = false          // 是否被用户中途停止
        var ping: Double?               // ms（取最小值，与测速网站一致）
        var server: String?
        var download: Throughput?
        var upload: Throughput?
    }
    /// 实时状态，UI 每次刷新收到一份快照
    struct Live {
        var phase = Phase.ping
        var ping: Double?
        var server: String?             // 选中的测速服务器名
        var dlLive: Double?             // MB/s，0.25s 窗口瞬时值
        var download: Throughput?
        var ulLive: Double?
        var upload: Throughput?
        var overall = 0.0               // 总进度 0~1
    }

    private var progress: ((Live) -> Void)?
    private var completion: ((Final) -> Void)?
    private var live = Live()

    /// 每个方向持续测速时长 / 并发流数
    private static let phaseDuration = 10.0
    private static let dlStreams = 4
    private static let ulStreams = 3
    /// 统计稳定期速率时丢弃的 TCP 爬坡时长（对齐专业测速站口径）
    private static let rampUpSeconds = 1.5

    /// 国内下行候选（延迟低者胜出；开代理时国内域名也走直连）
    private struct DownEndpoint {
        let name: String
        let probe: URL      // HEAD 探测（测延迟 + 选服务器）
        let file: URL       // 测速大文件（跑完自动补流）
    }
    private static let downEndpoints: [DownEndpoint] = [
        DownEndpoint(name: "腾讯CDN",
                     probe: URL(string: "https://dldir1.qq.com/weixin/Windows/WeChatSetup.exe")!,
                     file: URL(string: "https://dldir1.qq.com/weixin/Windows/WeChatSetup.exe")!),
        DownEndpoint(name: "昆山杜克",
                     probe: URL(string: "https://speedtest.dukekunshan.edu.cn:8080/speedtest/random1000x1000.jpg")!,
                     file: URL(string: "https://speedtest.dukekunshan.edu.cn:8080/speedtest/random4000x4000.jpg")!),
    ]
    /// 上行端点：昆山杜克大学 Ookla 测速服务器（大陆，HTTPS）
    private static let uploadURL = URL(string: "https://speedtest.dukekunshan.edu.cn:8080/speedtest/upload.php")!

    /// 取消标志：UI 的「停止」按钮置位；各阶段间隙与吞吐循环内检查
    private var cancelled = false

    func cancel() {
        cancelled = true
    }

    func run(progress: @escaping (Live) -> Void,
             completion: @escaping (Final) -> Void) {
        self.progress = progress
        self.completion = completion
        // 强引用捕获：让实例存活到 execute() 结束（调用方只持有局部变量）
        DispatchQueue.global(qos: .userInitiated).async {
            self.execute()
        }
    }

    private func execute() {
        // 1. 选服务器 + 测延迟（对候选各发 HEAD，取响应最快者，再补测 4 次取最小）
        live.phase = .ping
        notify()
        var best: (ep: DownEndpoint, rtt: Double)?
        for ep in Self.downEndpoints {
            if cancelled { break }
            if let ms = probeRTT(ep.probe), best == nil || ms < best!.rtt {
                best = (ep, ms)
            }
        }
        guard let chosen = best else {
            // 全部端点不可达或已被取消：直接结束
            finish(cancelled: cancelled)
            return
        }
        live.server = chosen.ep.name
        var rtt = chosen.rtt
        for _ in 0..<4 {
            if cancelled { break }
            if let ms = probeRTT(chosen.ep.probe), ms < rtt { rtt = ms }
        }
        live.ping = rtt
        live.overall = 0.1
        notify()

        // 2. 下行
        if !cancelled {
            live.phase = .download
            notify()
            live.download = measureThroughput(download: true, url: chosen.ep.file,
                                              overallBase: 0.1, overallSpan: 0.45)
            live.dlLive = nil
            live.overall = 0.55
            notify()
        }

        // 3. 上行
        if !cancelled {
            live.phase = .upload
            notify()
            live.upload = measureThroughput(download: false, url: Self.uploadURL,
                                            overallBase: 0.55, overallSpan: 0.44)
            live.ulLive = nil
        }
        finish(cancelled: false)
    }

    /// 收尾：置完成态并在主线程回调（取消时 overall 停在当前进度）
    private func finish(cancelled wasCancelled: Bool) {
        live.phase = .done
        if !wasCancelled { live.overall = 1.0 }
        notify()
        DispatchQueue.main.async {
            let c = self.completion
            self.progress = nil
            self.completion = nil
            c?(Final(cancelled: wasCancelled,
                     ping: self.live.ping,
                     server: self.live.server,
                     download: self.live.download,
                     upload: self.live.upload))
        }
    }

    private func notify() {
        let snapshot = live
        DispatchQueue.main.async { [weak self] in
            self?.progress?(snapshot)
        }
    }

    // MARK: 延迟

    /// HEAD 请求往返耗时（ms）；无响应体，测的是纯网络往返
    private func probeRTT(_ url: URL) -> Double? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let sem = DispatchSemaphore(value: 0)
        let t0 = CFAbsoluteTimeGetCurrent()
        URLSession.shared.dataTask(with: req) { _, response, _ in
            // 重定向也算可达（腾讯 CDN 302 到就近节点）
            if let http = response as? HTTPURLResponse, http.statusCode < 500 {
                sem.signal()
            } else {
                sem.signal()
            }
        }.resume()
        guard sem.wait(timeout: .now() + 4.5) == .success else { return nil }
        return (CFAbsoluteTimeGetCurrent() - t0) * 1000
    }

    // MARK: 吞吐量（下载/上传共用）

    private func measureThroughput(download: Bool, url: URL,
                                   overallBase: Double, overallSpan: Double) -> Throughput? {
        let meter = StreamMeter(download: download, url: url,
                                streams: download ? Self.dlStreams : Self.ulStreams)
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: config, delegate: meter, delegateQueue: nil)
        meter.session = session

        let t0 = CFAbsoluteTimeGetCurrent()
        meter.launchStreams()
        var lastBytes: Int64 = 0
        var lastT = t0
        var elapsed = 0.0
        /// 0.25s 窗口样本，用于算 1s 滑窗峰值
        var samples: [Double] = []
        /// TCP 爬坡结束时刻与当时的字节数（丢弃期之后才计入平均）
        var rampT = 0.0
        var rampBytes: Int64 = 0
        while elapsed < Self.phaseDuration {
            Thread.sleep(forTimeInterval: 0.25)
            if cancelled { break }
            let now = CFAbsoluteTimeGetCurrent()
            elapsed = now - t0
            let b = meter.totalBytes
            let inst = Double(b - lastBytes) / max(0.05, now - lastT) / 1_000_000
            samples.append(inst)
            if rampT == 0, elapsed >= Self.rampUpSeconds {
                rampT = elapsed
                rampBytes = b
            }
            lastBytes = b
            lastT = now
            if download {
                live.dlLive = inst
            } else {
                live.ulLive = inst
            }
            live.overall = min(1.0, overallBase + overallSpan * elapsed / Self.phaseDuration)
            notify()
        }
        meter.stop()
        session.invalidateAndCancel()
        // 峰值：任意连续 4 个样本（≈1s）之和的最大值
        var peak = 0.0
        if samples.count >= 4 {
            for i in 0...(samples.count - 4) {
                let s = samples[i] + samples[i + 1] + samples[i + 2] + samples[i + 3]
                if s > peak { peak = s }
            }
        }
        // 平均：丢弃 TCP 爬坡段，只统计稳定期
        let avg: Double
        if rampT > Self.rampUpSeconds, elapsed - rampT > 2 {
            avg = Double(meter.totalBytes - rampBytes) / (elapsed - rampT) / 1_000_000
        } else {
            avg = Double(meter.totalBytes) / max(0.1, elapsed) / 1_000_000
        }
        return meter.totalBytes > 100_000 ? Throughput(avg: avg, peak: peak) : nil
    }
}

/// 并发流字节计量器：作为 session delegate 统计已传输字节，流提前结束自动补
private final class StreamMeter: NSObject, URLSessionDataDelegate {
    let download: Bool
    let url: URL
    let streams: Int
    var session: URLSession?

    /// 单个上传任务的体积（与零字节样本文件一致）
    private static let uploadChunkBytes = 10_000_000

    private let lock = NSLock()
    private var _bytes: Int64 = 0
    private var running = true
    /// 每个上传任务已累计发送的字节（taskIdentifier → totalBytesSent）
    private var sentByTask: [Int: Int64] = [:]

    init(download: Bool, url: URL, streams: Int) {
        self.download = download
        self.url = url
        self.streams = streams
    }

    var totalBytes: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _bytes
    }

    func launchStreams() {
        for _ in 0..<streams { launchOne() }
    }

    private func launchOne() {
        guard running, let session else { return }
        if download {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            session.dataTask(with: req).resume()
        } else {
            // 流式上传：needNewBodyStream 提供零字节临时文件，
            // didSendBodyData 才能拿到逐次增量（uploadTask(from: Data) 只在结束时回调一次）
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue(String(Self.uploadChunkBytes), forHTTPHeaderField: "Content-Length")
            session.uploadTask(withStreamedRequest: req).resume()
        }
    }

    /// 零字节上传样本文件（惰性生成在临时目录，进程内共享）
    private static let zerosFile: String = {
        let path = NSTemporaryDirectory() + "monitoring-speed-zeros.bin"
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: Data(count: uploadChunkBytes))
        }
        return path
    }()

    func stop() {
        lock.lock(); running = false; lock.unlock()
    }

    // 上传任务要 body 流时给零字节文件
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(InputStream(fileAtPath: Self.zerosFile))
    }

    // 下行：收到多少数据记多少
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); _bytes += Int64(data.count); lock.unlock()
    }

    // 上行：按每个任务的增量累计实际送出的字节
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64, totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        lock.lock()
        let last = sentByTask[task.taskIdentifier] ?? 0
        sentByTask[task.taskIdentifier] = totalBytesSent
        _bytes += totalBytesSent - last
        lock.unlock()
    }

    // 任一流跑完没报错 → 补一条新流，保证满时长都有流量在跑
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard error == nil, running else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.launchOne()
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    /// (状态项, 对应视图)；顺序即创建顺序
    private var pairs: [(item: NSStatusItem, view: PassthroughView)] = []
    private var timer: DispatchSourceTimer?
    private var timerSuspended = false

    private let cpuSampler = CPUSampler()
    private let netSampler = NetSampler()
    private let smc = SMC()
    private var tickCount = 0
    private var cachedDisk: Double?
    /// 上一轮后台采样是否完成（未完成则跳过本轮）
    private var updating = false

    private var cpuView: StatBlockView!
    private var memView: StatBlockView!
    private var ssdView: StatBlockView!
    private var senView: StatBlockView!
    private var netView: NetBlockView!

    func applicationDidFinishLaunching(_ notification: Notification) {
        cpuView = StatBlockView(label: "CPU", valueTemplate: "100%")
        memView = StatBlockView(label: "MEM", valueTemplate: "100%")
        ssdView = StatBlockView(label: "SSD", valueTemplate: "100%")
        senView = StatBlockView(label: "SEN", valueTemplate: "100°C")
        netView = NetBlockView()

        // 每个块是独立 NSStatusItem：可单独 Cmd+拖动排序、拖出菜单栏移除，
        // 位置/可见性经 autosaveName 持久化。新建项出现在已有项左侧，
        // 故倒序创建得到 CPU MEM SSD SEN NET 的从左到右初始顺序。
        pairs = [
            (makeItem(netView, autosave: "Monitoring.NET", accessibility: "网络速率"), netView),
            (makeItem(senView, autosave: "Monitoring.SEN", accessibility: "CPU 温度"), senView),
            (makeItem(ssdView, autosave: "Monitoring.SSD", accessibility: "磁盘使用率"), ssdView),
            (makeItem(memView, autosave: "Monitoring.MEM", accessibility: "内存使用率"), memView),
            (makeItem(cpuView, autosave: "Monitoring.CPU", accessibility: "CPU 使用率"), cpuView),
        ]
        // 防呆：若上次全部被拖出菜单栏，重启时全部恢复，避免应用无处可退出
        if pairs.allSatisfy({ !$0.item.isVisible }) {
            pairs.forEach { $0.item.isVisible = true }
        }

        // NET 菜单加「流量统计」与「正在联网的进程」
        if let netMenu = pairs.first(where: { $0.view === netView })?.item.menu {
            // 流量统计：近 1/2/5/12 小时的收发总量（打开时刷新）
            let stats = NSMenuItem(title: "流量统计", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for minutes in [60, 120, 300, 720] {
                let it = NSMenuItem(title: "…", action: nil, keyEquivalent: "")
                it.isEnabled = false
                it.tag = minutes
                sub.addItem(it)
            }
            let note = NSMenuItem(title: "息屏与退出期间不统计", action: nil, keyEquivalent: "")
            note.isEnabled = false
            sub.addItem(note)
            stats.submenu = sub
            netMenu.insertItem(stats, at: 1)
            trafficMenu = sub

            // 正在联网的进程：打开实时刷新窗口
            let procs = NSMenuItem(title: "正在联网的进程",
                                   action: #selector(showProcList(_:)), keyEquivalent: "")
            procs.target = self
            netMenu.insertItem(procs, at: 2)
        }

        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: Config.interval,
                   leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.update() }
        t.resume()
        timer = t

        // 息屏/锁屏时暂停采样，省电；亮屏后恢复
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                       object: nil, queue: .main) { [weak self] _ in
            self?.setTimerPaused(true)
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                       object: nil, queue: .main) { [weak self] _ in
            self?.setTimerPaused(false)
        }
    }

    private var speedTestUI: (window: NSWindow, ping: NSTextField, dl: NSTextField,
                              ul: NSTextField, bar: NSProgressIndicator, button: NSButton)?

    private func makeItem(_ view: PassthroughView, autosave: String,
                          accessibility: String) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: view.frame.width)
        item.autosaveName = autosave
        item.behavior = .removalAllowed
        if let button = item.button {
            view.frame = button.bounds
            view.autoresizingMask = [.width, .height]
            button.addSubview(view)
            button.setAccessibilityLabel(accessibility)
        }
        let menu = NSMenu()
        menu.delegate = self

        let speedItem = NSMenuItem(title: "网络测速", action: #selector(runSpeedTest(_:)),
                                   keyEquivalent: "")
        speedItem.target = self
        menu.addItem(speedItem)
        menu.addItem(.separator())

        let launch = NSMenuItem(title: "开机自启动",
                                action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        launch.target = self
        menu.addItem(launch)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        item.menu = menu
        return item
    }

    @objc private func runSpeedTest(_ sender: NSMenuItem) {
        if let ui = speedTestUI {
            // 已有窗口：仅重新前置，不再开新测试
            ui.window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 200),
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = "网络测速"
        win.center()
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.delegate = self

        let content = NSView(frame: win.contentView!.bounds)
        content.autoresizingMask = [.width, .height]
        win.contentView?.addSubview(content)

        let font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        func makeRow(y: CGFloat) -> NSTextField {
            let f = NSTextField(labelWithString: "—")
            f.font = font
            f.frame = NSRect(x: 24, y: y, width: 292, height: 24)
            f.autoresizingMask = [.width, .minYMargin]
            content.addSubview(f)
            return f
        }
        let ping = makeRow(y: 150)
        let dl = makeRow(y: 116)
        let ul = makeRow(y: 82)

        let bar = NSProgressIndicator(frame: NSRect(x: 24, y: 50, width: 292, height: 20))
        bar.autoresizingMask = [.width, .minYMargin]
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = 0
        content.addSubview(bar)

        let button = NSButton(title: "停止", target: self,
                              action: #selector(speedTestButtonClicked(_:)))
        button.bezelStyle = .rounded
        button.frame = NSRect(x: 120, y: 8, width: 100, height: 32)
        content.addSubview(button)

        speedTestUI = (win, ping, dl, ul, bar, button)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)

        startSpeedTest()
    }

    /// 当前进行中的测速（测试中按钮显示「停止」，结束后变「再测一次」）
    private var currentSpeedTest: SpeedTest?

    /// 正在联网的进程：实时刷新窗口（1 秒一帧，数据来自 NetSampler.procRates）
    private var procListWindow: NSWindow?
    private var procListTimer: Timer?

    @objc private func showProcList(_ sender: NSMenuItem) {
        if let win = procListWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = ProcListView(frame: NSRect(x: 0, y: 0, width: 380, height: 300))
        let win = NSWindow(contentRect: view.bounds,
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = "正在联网的进程"
        win.center()
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.delegate = self
        win.contentView = view
        procListWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        netSampler.highFrequency = true

        procListTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, let view = self.procListWindow?.contentView as? ProcListView else { return }
            view.rates = self.netSampler.procRates
            view.needsDisplay = true
        }
    }

    // 窗口关闭时清理（含手动点 ×）
    private func closeProcList(_ win: NSWindow) {
        procListTimer?.invalidate()
        procListTimer = nil
        procListWindow = nil
        netSampler.highFrequency = false
    }
    /// 流量统计子菜单（挂在 NET 项菜单下）
    private var trafficMenu: NSMenu?

    private func startSpeedTest() {
        guard let ui = speedTestUI else { return }
        ui.button.title = "停止"
        ui.ping.stringValue = "延迟  测试中..."
        ui.dl.stringValue = "下行  —"
        ui.ul.stringValue = "上行  —"
        ui.bar.doubleValue = 0

        let test = SpeedTest()
        currentSpeedTest = test
        test.run(progress: { [weak self] l in
            self?.updateSpeedUI(l)
        }, completion: { [weak self] f in
            guard let self else { return }
            self.currentSpeedTest = nil
            self.showSpeedFinal(f)
        })
    }

    /// 测速中 → 停止；已结束 → 再测一次
    @objc private func speedTestButtonClicked(_ sender: NSButton) {
        if let test = currentSpeedTest {
            test.cancel()
            sender.isEnabled = false // 等 finish 回调；避免连点
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak sender] in
                sender?.isEnabled = true
            }
        } else {
            startSpeedTest()
        }
    }

    /// 速率显示（单位一律 MB/s）。入参是字节/秒，÷1e6 转 MB/s。
    private static func speedText(_ bytesPerSec: Double?) -> String {
        guard let bytesPerSec, bytesPerSec > 0 else { return "—" }
        return mbPerSecText(bytesPerSec / 1_000_000) + " MB/s"
    }

    private static func finalText(_ t: SpeedTest.Throughput?) -> String {
        guard let t else { return "测试失败" }
        return "平均 \(speedText(t.avg)) · 峰值 \(speedText(t.peak))"
    }

    private func updateSpeedUI(_ l: SpeedTest.Live) {
        guard let ui = speedTestUI else { return }
        if let p = l.ping {
            ui.ping.stringValue = "延迟  \(Int(p)) ms · \(l.server ?? "")"
        } else {
            ui.ping.stringValue = "延迟  测试中..."
        }
        switch l.phase {
        case .ping:
            ui.dl.stringValue = "下行  —"
            ui.ul.stringValue = "上行  —"
        case .download:
            ui.dl.stringValue = "下行  \(Self.speedText(l.dlLive))   测速中"
            ui.ul.stringValue = "上行  —"
        case .upload:
            ui.dl.stringValue = "下行  \(Self.finalText(l.download))"
            ui.ul.stringValue = "上行  \(Self.speedText(l.ulLive))   测速中"
        case .done:
            break
        }
        ui.bar.doubleValue = l.overall
    }

    private func showSpeedFinal(_ f: SpeedTest.Final) {
        guard let ui = speedTestUI else { return }
        let skip = f.cancelled ? "已停止" : "测试失败"
        if let p = f.ping {
            ui.ping.stringValue = "延迟  \(Int(p)) ms · \(f.server ?? "")"
        } else {
            ui.ping.stringValue = "延迟  \(skip)"
        }
        ui.dl.stringValue = "下行  \(f.download != nil ? Self.finalText(f.download) : skip)"
        ui.ul.stringValue = "上行  \(f.upload != nil ? Self.finalText(f.upload) : skip)"
        ui.bar.doubleValue = f.cancelled ? ui.bar.doubleValue : 1.0
        ui.button.title = "再测一次"
    }

    // 窗口关闭（含手动点 ×）后清空引用，否则后续点击会被旧引用挡住
    func windowWillClose(_ notification: Notification) {
        if let win = notification.object as? NSWindow {
            if win === speedTestUI?.window {
                speedTestUI = nil
            } else if win === procListWindow {
                closeProcList(win)
            }
        }
    }

    // 打开菜单时刷新「开机自启动」勾选状态与流量统计
    func menuWillOpen(_ menu: NSMenu) {
        menu.items.first { $0.action == #selector(toggleLaunchAtLogin(_:)) }?
            .state = SMAppService.mainApp.status == .enabled ? .on : .off
        if menu === pairs.first(where: { $0.view === netView })?.item.menu, let sub = trafficMenu {
            for item in sub.items where item.tag > 0 {
                let t = netSampler.trafficTotals(minutes: item.tag)
                item.title = Self.trafficLine(minutes: item.tag, rx: t.rx, tx: t.tx)
            }
        }
    }

    /// 流量统计行：近 n 小时 ↓下行 ↑上行（GB）
    private static func trafficLine(minutes: Int, rx: UInt64, tx: UInt64) -> String {
        func gb(_ b: UInt64) -> String {
            let v = Double(b) / 1_000_000_000
            return v >= 0.1 ? String(format: "%.2f", v) : String(format: "%.3f", v)
        }
        let hours = minutes / 60
        return "近 \(hours) 小时   ↓ \(gb(rx)) GB   ↑ \(gb(tx)) GB   共 \(gb(rx &+ tx)) GB"
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("切换开机自启动失败: \(error)")
        }
    }

    private func setTimerPaused(_ paused: Bool) {
        guard paused != timerSuspended, let timer else { return }
        timerSuspended = paused
        if paused { timer.suspend() } else { timer.resume() }
    }

    private func update() {
        // 全部块都被拖出菜单栏时不采样
        guard pairs.contains(where: { $0.item.isVisible }) else { return }
        // nettop 快照约 25ms，放后台队列；上轮未完成则跳过本轮
        guard !updating else { return }
        updating = true
        let needDisk = tickCount % Config.diskEvery == 0
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let cpu = self.cpuSampler.sample()
            let mem = sampleMemory()
            if needDisk { self.cachedDisk = sampleDisk() }
            let disk = self.cachedDisk
            let temp = self.smc?.readCPUTemperature()
            let net = self.netSampler.sample()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updating = false
                self.cpuView.set(value: pctString(cpu))
                self.memView.set(value: pctString(mem))
                self.ssdView.set(value: pctString(disk))
                self.senView.set(value: tempString(temp))
                self.netView.set(up: "↑" + speedString(net?.tx), down: "↓" + speedString(net?.rx))
                self.tickCount += 1
                // 宽度随内容自适应
                for (item, view) in self.pairs {
                    let w = view.desiredWidth
                    if abs(item.length - w) > 0.5 { item.length = w }
                }
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
