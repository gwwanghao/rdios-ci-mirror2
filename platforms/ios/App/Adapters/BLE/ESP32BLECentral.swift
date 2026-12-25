@preconcurrency import CoreBluetooth
import Darwin
import Foundation
import MachO
import MotoNavigationCore
import Network
import UIKit

/// 主线程卡死检测：连续 2.5 秒没有执行任何主线程投递，就把最后一次打点
/// 位置和主线程调用栈地址写进 motogps_diag.log。
/// 历史教训：栈采样本身曾把「卡死」变成 SIGSEGV 闪退——采样路径里任何
/// Swift 运行时调用（数组/字符串分配）在主线程冻结时都可能出事。所以这里
/// 全部用预分配缓冲 + 手工写十六进制，且采样失败只会终止看门狗线程，绝不
/// 拉倒整个进程。
enum MainWatchdog {
    private final class Flag: @unchecked Sendable {
        var value = false
    }

    private static let lock = NSLock()
    private static var lastMarkValue = "launch"
    /// 主线程的 mach port，start() 在主线程上记下来，卡死时用它取寄存器。
    private static var mainThreadPort: mach_port_t = 0
    /// 看门狗线程的 pthread 句柄：采样若再次出事，守卫信号处理函数据此只
    /// 结束看门狗线程，保住整个 App。
    private static var watchdogPthread: pthread_t?
    private static var watchdogRegistered = false

    /// 当前线程是否是看门狗线程（守卫信号处理函数用）。
    static var isWatchdogThread: Bool {
        watchdogRegistered && pthread_equal(pthread_self(), watchdogPthread) != 0
    }
    /// 采样专用预分配缓冲，start() 时一次性分配，采样路径零分配。
    /// 栈深 72：166 只抓 16 帧，整条链全是 SwiftUI 内部，看不到 App 自己的
    /// 函数；加深后才能把「哪个界面在刷」暴露出来。
    private static var captureFrames = [UInt64](repeating: 0, count: 72)
    private static var captureText = [CChar](repeating: 0, count: 16384)
    /// 已加载镜像的加载基址表（升序）：把卡死 PC 就近匹配到镜像编号，
    /// 直接对照日志里 "dyld [编号] 基址 路径" 行，定位是哪个系统框架。
    private static var imageBases = [UInt64]()
    private static var imageIndices = [UInt32]()
    /// 各路高频事件计数器：卡死时把它们写进日志，谁在疯涨谁就是卡死源头。
    /// 槽位：0 tick / 1 蓝牙快照 / 2 罗盘 / 3 导航快照 / 4 圆屏预览刷新
    /// 5 生命周期 / 6 位置 / 7 其它
    private static var counters = [UInt32](repeating: 0, count: 8)
    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static var lastMark: String {
        lock.lock()
        defer { lock.unlock() }
        return lastMarkValue
    }

    static func mark(_ text: String) {
        lock.lock()
        lastMarkValue = text
        lock.unlock()
        Diag.log(text)
    }

    /// 只计数不落盘：高频事件（每次蓝牙快照、每次定位回调）走这里，避免日志
    /// 被刷爆；卡死时再一次性把计数写出来。
    static func count(_ slot: Int) {
        guard slot >= 0, slot < counters.count else { return }
        lock.lock()
        counters[slot] &+= 1
        lock.unlock()
    }

    static func start() {
        mainThreadPort = pthread_mach_thread_np(pthread_self())
        buildImageTable()
        Thread.detachNewThread {
            watchdogPthread = pthread_self()
            watchdogRegistered = true
            var reported = ""
            var stallRounds = 0
            while true {
                let flag = Flag()
                DispatchQueue.main.async { flag.value = true }
                Thread.sleep(forTimeInterval: 2.5)
                if flag.value {
                    stallRounds = 0
                    continue
                }
                // 一轮 2.5 秒没跑主线程投递就是卡死。持续卡死每隔 10 秒再记
                // 一次，用来区分「一次性长任务」和「彻底死锁」。
                stallRounds += 1
                let current = lastMark
                guard stallRounds == 1 || stallRounds % 4 == 0 || current != reported else {
                    continue
                }
                reported = current
                Diag.log("MAIN STALLED round=\(stallRounds) (last=\(current)) \(captureMainStack())")
                // 卡死期间连采 5 次 PC：PC 一直在动 = 主线程在循环里跑（某处
                // 反复失效重绘）；PC 固定 = 卡死在单个系统函数里。
                for sample in 0 ..< 5 {
                    Thread.sleep(forTimeInterval: 0.15)
                    guard let pc = sampleMainPC() else { break }
                    var cursor = writeLiteral("MAIN SPIN n=", into: 0)
                    cursor = writeHex(UInt64(sample), at: cursor)
                    cursor = writeLiteral(" pc=", into: cursor)
                    cursor = writeHex(pc, at: cursor)
                    cursor = writeLiteral(" img=", into: cursor)
                    cursor = writeImageName(nearestImageIndex(pc), into: cursor)
                    captureText[cursor] = 0
                    Diag.log(String(cString: captureText))
                }
                let counts = counterSummary()
                if !counts.isEmpty {
                    Diag.log("MAIN COUNTS \(counts)")
                }
            }
        }
    }

    /// 卡死时抓一次主线程调用栈：读主线程寄存器，再沿帧指针回溯。只记地址，
    /// 符号化在 Mac 上用 dSYM + 加载基址完成。
    /// 采样期间临时换成守卫 SIGSEGV 处理函数：万一采样路径再出段错误，守卫
    /// 只结束看门狗线程并留下标记，App 和主线程都保住。
    private static func captureMainStack() -> String {
        #if arch(arm64)
        guard mainThreadPort != 0 else { return "stack=no-port" }
        let previousHandler = signal(SIGSEGV, mainWatchdogSEGVGuard)
        defer { signal(SIGSEGV, previousHandler) }

        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size
        )
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { rebound in
                thread_get_state(mainThreadPort, thread_state_flavor_t(6),
                                 rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "stack=get_state=\(result)" }

        captureFrames[0] = stripPointerAuthentication(state.__pc)
        captureFrames[1] = stripPointerAuthentication(state.__lr)
        var frameCount = 2
        var frame = UInt64(state.__fp)
        for _ in 0 ..< 70 {
            var next: UInt64 = 0
            var returnAddress: UInt64 = 0
            var size: vm_size_t = 16
            let read = withUnsafeMutableBytes(of: &next) { nextBuffer in
                withUnsafeMutableBytes(of: &returnAddress) { retBuffer in
                    // 两段 8 字节分别读，避免依赖连续布局。
                    let first = vm_read_overwrite(
                        mach_task_self_, vm_address_t(frame), 8,
                        UInt(bitPattern: nextBuffer.baseAddress), &size
                    )
                    guard first == KERN_SUCCESS, size == 8 else { return first }
                    size = 8
                    return vm_read_overwrite(
                        mach_task_self_, vm_address_t(frame &+ 8), 8,
                        UInt(bitPattern: retBuffer.baseAddress), &size
                    )
                }
            }
            guard read == KERN_SUCCESS, size == 8 else { break }
            let value = stripPointerAuthentication(returnAddress)
            if value != 0, frameCount < captureFrames.count {
                captureFrames[frameCount] = value
                frameCount += 1
            }
            if next == 0 || next <= frame { break }
            frame = next
        }

        // 手工写十六进制，不触碰 Swift 运行时。缓冲布局：
        // stack base=<16hex> frames=<hex>,<hex>,...
        var cursor = writeLiteral("stack base=", into: 0)
        cursor = writeHex(UInt64(UInt(bitPattern: mainImageBase())), at: cursor)
        cursor = writeLiteral(" frames=", into: cursor)
        for index in 0 ..< frameCount {
            if index > 0 {
                captureText[cursor] = 0x2C // ','
                cursor += 1
            }
            cursor = writeHex(captureFrames[index], at: cursor)
        }
        // 顶层 PC 就近落在哪个已加载镜像里：对照日志 "dyld [编号] base=..." 行
        // 就能知道卡在哪个系统框架，共享缓存地址无法离线符号化，只能靠这个。
        cursor = writeLiteral(" nearimg=", into: cursor)
        cursor = writeHex(UInt64(nearestImageIndex(captureFrames[0])), at: cursor)
        // 直接写镜像文件名：日志自己就能读懂，不必再靠编号反查基址表。
        cursor = writeLiteral(" img=", into: cursor)
        cursor = writeImageName(nearestImageIndex(captureFrames[0]), into: cursor)
        // 主线程 CPU 占用（千分比）与运行状态：区分「空转烧 CPU」和「睡着等 IPC」。
        var basicInfo = thread_basic_info()
        var infoCount = mach_msg_type_number_t(
            MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let infoResult = withUnsafeMutablePointer(to: &basicInfo) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { rebound in
                thread_info(mainThreadPort, thread_flavor_t(3), rebound, &infoCount)
            }
        }
        if infoResult == KERN_SUCCESS {
            cursor = writeLiteral(" cpu=", into: cursor)
            cursor = writeHex(UInt64(UInt32(bitPattern: basicInfo.cpu_usage)), at: cursor)
            cursor = writeLiteral(" state=", into: cursor)
            cursor = writeHex(UInt64(UInt32(bitPattern: basicInfo.run_state)), at: cursor)
        }
        // dladdr 解析每个栈帧的函数符号名：共享缓存帧也能拿到，
        // 不用 dSYM 就能直接看到主线程在跑什么函数链。
        cursor = writeLiteral(" sigs=", into: cursor)
        for index in 0 ..< frameCount {
            if index > 0 {
                captureText[cursor] = 0x7C // '|'
                cursor += 1
            }
            #if arch(arm64)
            let pc = UnsafeRawPointer(bitPattern: UInt(captureFrames[index]))!
            var info = Dl_info()
            if dladdr(pc, &info) != 0, let sym = info.dli_sname {
                let name = String(cString: sym)
                // Swift 符号可能很长，截 64 字符。
                let short = String(name.prefix(64))
                for byte in short.utf8 {
                    if cursor >= captureText.count - 1 { break }
                    captureText[cursor] = CChar(byte)
                    cursor += 1
                }
            } else {
                // dladdr 失败就用镜像文件名兜底。
                cursor = writeImageName(nearestImageIndex(captureFrames[index]), into: cursor)
            }
            #endif
        }
        captureText[cursor] = 0
        return String(cString: captureText)
        #else
        return "stack=unsupported"
        #endif
    }

    /// 只读一次主线程 PC，用于卡死期间的连续采样（不回溯栈，最省事、最不容易
    /// 在采样路径上再出事）。
    private static func sampleMainPC() -> UInt64? {
        #if arch(arm64)
        guard mainThreadPort != 0 else { return nil }
        let previousHandler = signal(SIGSEGV, mainWatchdogSEGVGuard)
        defer { signal(SIGSEGV, previousHandler) }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size
        )
        let result = withUnsafeMutablePointer(to: &state) { pointer in
            pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) { rebound in
                thread_get_state(mainThreadPort, thread_state_flavor_t(6), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return stripPointerAuthentication(state.__pc)
        #else
        return nil
        #endif
    }

    /// 把各路计数器写成 "0:12 1:5 ..."，写完清零，这样 round=4 那行看到的是
    /// 两次上报之间的增量。
    private static func counterSummary() -> String {
        lock.lock()
        let snapshot = counters
        for index in counters.indices { counters[index] = 0 }
        lock.unlock()
        var text = ""
        for (index, value) in snapshot.enumerated() where value > 0 {
            if !text.isEmpty { text += " " }
            text += "\(index):\(value)"
        }
        return text
    }

    /// 本二进制的加载基址：Mac 上 atos -l <base> 用它还原符号。
    private static func mainImageBase() -> UnsafeRawPointer {        var info = Dl_info()
        if dladdr(#dsohandle, &info) != 0, let fbase = info.dli_fbase {
            return UnsafeRawPointer(fbase)
        }
        return UnsafeRawPointer(bitPattern: 0)!
    }

    /// 一次性记录镜像基址表：卡死 PC 靠它就近定位到某个系统框架。
    /// 不设上限：167 截断在 256 个镜像，而实际有 565 个，导致 nearimg 指错
    /// 框架（SwiftUI 排在 256 之后）。
    private static func buildImageTable() {
        let count = _dyld_image_count()
        var table: [(UInt64, UInt32)] = []
        table.reserveCapacity(Int(count))
        for index in 0 ..< count {
            if let header = _dyld_get_image_header(index) {
                table.append((UInt64(UInt(bitPattern: header)), index))
            }
        }
        table.sort { $0.0 < $1.0 }
        imageBases = table.map(\.0)
        imageIndices = table.map(\.1)
    }

    /// 把镜像的可执行文件名（路径最后一段）直接写进缓冲，纯指针操作。
    private static func writeImageName(_ imageIndex: UInt32, into index: Int) -> Int {
        guard imageIndex != UInt32.max,
              let name = _dyld_get_image_name(imageIndex) else { return index }
        var start = name
        var scan = name
        while scan.pointee != 0 {
            if scan.pointee == 0x2F { start = scan + 1 } // '/'
            scan += 1
        }
        var cursor = index
        var source = start
        while source.pointee != 0,
              cursor < captureText.count - 1,
              cursor - index < 48 {
            captureText[cursor] = source.pointee
            cursor += 1
            source += 1
        }
        return cursor
    }

    /// 手工二分：返回 PC 所在（或紧邻其下方）的镜像编号，找不到返回全 1。
    private static func nearestImageIndex(_ pc: UInt64) -> UInt32 {
        var low = 0
        var high = imageBases.count - 1
        var best = -1
        while low <= high {
            let mid = (low + high) / 2
            if imageBases[mid] <= pc {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best >= 0 ? imageIndices[best] : UInt32.max
    }

    private static func writeLiteral(_ text: String, into index: Int) -> Int {
        var cursor = index
        for byte in text.utf8 {
            guard cursor < captureText.count - 1 else { break }
            captureText[cursor] = CChar(bitPattern: byte)
            cursor += 1
        }
        return cursor
    }

    private static func writeHex(_ value: UInt64, at index: Int) -> Int {
        let digits = hexDigits
        var cursor = index
        var started = false
        for shift in stride(from: 60, through: 0, by: -4) {
            let nibble = Int((value >> UInt64(shift)) & 0xF)
            if nibble == 0, !started, shift != 0 { continue }
            started = true
            guard cursor < captureText.count - 1 else { break }
            captureText[cursor] = CChar(bitPattern: digits[nibble])
            cursor += 1
        }
        return cursor
    }

    /// arm64 的代码指针带 PAC 位，符号化前要抹掉高位。只保留 36 位用户态地址：
    /// 44 位掩码会把 PAC 残留在第 36–43 位，166 的帧里就出现 c81ccbbe858 这种
    /// 脏值，映射镜像时会指错框架。
    private static func stripPointerAuthentication(_ value: UInt64) -> UInt64 {
        value & 0x0000_000F_FFFF_FFFF
    }
}

/// 栈采样的守卫信号处理函数（全局函数才能转 C 指针）。只在看门狗线程上
/// 出事时 pthread_exit 结束该线程；其他线程出事按默认方式处理。
private func mainWatchdogSEGVGuard(_ sig: Int32) {
    let fd = diagOpen(diagLogCString, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    if fd >= 0 {
        let marker = "WATCHDOG STACK CAPTURE FAULTED; killing watchdog thread only\n"
        _ = marker.withCString { write(fd, $0, Int(strlen($0))) }
        Darwin.close(fd)
    }
    if MainWatchdog.isWatchdogThread {
        signal(sig, SIG_DFL)
        pthread_exit(nil)
    }
    signal(sig, SIG_DFL)
    raise(sig)
}

enum BLEBootImageError: LocalizedError {
    static let expectedBytes = 466 * 466 * 2

    case unsupported
    case invalidSize
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unsupported: return "圆屏固件不支持自定义开机画面，请先更新固件。"
        case .invalidSize: return "开机图片尺寸不正确，请重新选择。"
        case .cancelled: return "已取消上传。"
        }
    }
}

struct BLEDeviceSnapshot: Equatable {
    enum Connection: Equatable {
        case idle
        case bluetoothUnavailable
        case scanning
        case connecting(name: String)
        case connected(name: String)
        case failed(message: String)
    }

    var connection: Connection = .idle
    var negotiatedProtocol = "--"
    var lastCommandID: UInt16?
    var supportsDisplaySettings = false
    var supportsNavigationStyle = false
    var supportsBootLogo = false
    var supportsBootImage = false
    var supportsDisplayCalibration = false
    var supportsDeviceReboot = false
    var supportsDisplayClock = false
    var supportsSpeedStyle = false
    /// Firmware honours the optional banner hold time appended to
    /// DisplaySettings.
    var supportsNoticeHold = false
    var supportsDisplayPageOrder = false
    var supportsActionCamera = false
    var supportsNotificationPage = false
    var supportsGtaTheme = false
    var supportsCarousel = false
    var supportsThemeBackground = false
    var supportsNavFrameMirror = false
    var supportsDeviceSettings = false
    var supportsSettingsPage = false
}

enum BLECarouselError: LocalizedError {
    case unsupported
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "圆屏固件不支持照片轮播，请先更新固件。"
        case .cancelled: return "已取消上传。"
        case .failed(let message): return message
        }
    }
}

enum BLEThemeBackgroundError: LocalizedError {
    case unsupported
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "圆屏固件不支持自定义主题背景，请先更新固件。"
        case .cancelled: return "已取消上传。"
        case .failed(let message): return message
        }
    }
}

/// 自定义入口图标组 / 表情页视频上传错误。
enum BLECustomAssetError: LocalizedError {
    case unsupported
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "尚未连接圆屏，或固件不支持自定义资产。"
        case .cancelled: return "已取消上传。"
        case .failed(let message): return message
        }
    }
}

/// Junction overlay as reported by the phone's navigation data source.
/// Empty `laneTurns` hides the lane strip; an unknown signal hides the lamp.
struct PhoneAheadGuidance: Equatable {
    var routeToken: UInt32
    var routeGeneration: UInt32
    var laneTurns: [UInt8] = []
    var recommendedLaneMask: UInt8 = 0
    var signalState: UInt8 = 0
    var signalCountdownSeconds: UInt8 = 0
    var signalDistanceMeters: UInt16 = 0

    func makeBLEInput() -> MotoBLEAheadGuidanceInput {
        let input = MotoBLEAheadGuidanceInput()
        input.routeToken = routeToken
        input.routeGeneration = routeGeneration
        input.laneTurns = laneTurns.map { NSNumber(value: $0) }
        input.recommendedLaneMask = recommendedLaneMask
        input.signalState = MotoBLESignalState(rawValue: signalState) ?? .unknown
        input.signalCountdownSeconds = signalCountdownSeconds
        input.signalDistanceMeters = signalDistanceMeters
        return input
    }
}

/// 越狱插件镜像过来的高德导航状态。只用于「投屏」，不进入 NavCore，也没有
/// 路线几何，所以它走的是同一条 NavigationSnapshot 消息但没有 geometry 帧。/// 路线几何，所以它走的是同一条 NavigationSnapshot 消息但没有 geometry 帧。
struct MirrorNavigationState {
    let active: Bool
    let maneuver: String
    let instruction: String
    let road: String
    let distanceM: UInt32
    let remainM: UInt32
    let remainS: UInt32
    let speedKPH: UInt32
    let headingDeg: Double
    let limitKPH: UInt32
    let exit: UInt32
}

/// App 侧的差分解码参考。只在完整帧成功交给 GATT 队列后替换，
/// 因而 skipped/replaced 的采集帧永远不会成为后续图块的基准。
private struct NavDiffDecodedFrame {
    let image: UIImage
    let pixels: [UInt8]
    let width: Int
    let height: Int
}

private struct NavDiffPreparedFrame {
    let payload: Data
    let format: UInt8
    let decoded: NavDiffDecodedFrame?
    let tileCount: Int
}

extension NavDiffDecodedFrame: @unchecked Sendable {}
extension NavDiffPreparedFrame: @unchecked Sendable {}

/// 差分编码（整帧解码 + 最多 16 个图块 JPEG 重编码）必须离开主线程：
/// tweak 以 30fps 送帧时，主线程被逐帧编码占满，界面会完全点不动。
/// 这里把纯函数搬到后台任务执行，主线程只负责把结果写进 Wi-Fi 链路。
private func encodeNavDiffOffMain(
    jpeg: Data,
    width: UInt16,
    height: UInt16,
    reference: NavDiffDecodedFrame?,
    referenceFrameID: UInt32,
    forceKeyframe: Bool
) async -> NavDiffPreparedFrame {
    await Task.detached(priority: .userInitiated) {
        prepareNavDiffFrame(
            jpeg: jpeg,
            width: width,
            height: height,
            reference: reference,
            referenceFrameID: referenceFrameID,
            forceKeyframe: forceKeyframe
        )
    }.value
}

private func appendNavDiffBE16(_ value: UInt16, to data: inout Data) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
}

private func appendNavDiffBE32(_ value: UInt32, to data: inout Data) {
    var bigEndian = value.bigEndian
    withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
}

private func decodeNavDiffFrame(
    _ jpeg: Data,
    width: Int,
    height: Int
) -> NavDiffDecodedFrame? {
    guard let image = UIImage(data: jpeg), let source = image.cgImage,
          source.width == width, source.height == height
    else { return nil }
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue |
        CGBitmapInfo.byteOrder32Big.rawValue
    let decoded = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return false }
        // CGBitmapContext 的第 0 行就是图像顶行，与 UIKit 图块坐标一致。
        context.setBlendMode(.copy)
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return decoded ? NavDiffDecodedFrame(
        image: image, pixels: pixels, width: width, height: height
    ) : nil
}

private func navDiffTileChanged(
    _ current: NavDiffDecodedFrame,
    _ reference: NavDiffDecodedFrame,
    x: Int,
    y: Int,
    width: Int,
    height: Int
) -> Bool {
    var strongDifferenceCount = 0
    var differenceSum = 0
    for row in y ..< y + height {
        var index = (row * current.width + x) * 4
        for _ in 0 ..< width {
            let red = abs(Int(current.pixels[index]) - Int(reference.pixels[index]))
            let green = abs(Int(current.pixels[index + 1]) - Int(reference.pixels[index + 1]))
            let blue = abs(Int(current.pixels[index + 2]) - Int(reference.pixels[index + 2]))
            differenceSum += red + green + blue
            if max(red, max(green, blue)) >= 12 { strongDifferenceCount += 1 }
            index += 4
        }
    }
    let pixelCount = width * height
    let meanDifference = Double(differenceSum) / Double(pixelCount * 3)
    // 忽略重新压缩带来的零星低位噪声，但小字/细线变化也必须触发图块。
    return strongDifferenceCount >= 8 || meanDifference >= 2.0
}

private func prepareNavDiffFrame(
    jpeg: Data,
    width: UInt16,
    height: UInt16,
    reference: NavDiffDecodedFrame?,
    referenceFrameID: UInt32,
    forceKeyframe: Bool
) -> NavDiffPreparedFrame {
    let w = Int(width)
    let h = Int(height)
    let decoded = decodeNavDiffFrame(jpeg, width: w, height: h)
    let keyframe = NavDiffPreparedFrame(
        payload: jpeg, format: 1, decoded: decoded, tileCount: 0
    )
    guard !forceKeyframe, let current = decoded, let reference,
          reference.width == w, reference.height == h, referenceFrameID != 0
    else { return keyframe }

    // 4×4 网格的 JPEG 头开销较低，116px 左右的图块也足以隔离局部路况变化。
    let grid = 4
    var changedRects: [(x: Int, y: Int, width: Int, height: Int)] = []
    for gridY in 0 ..< grid {
        let y0 = gridY * h / grid
        let y1 = (gridY + 1) * h / grid
        for gridX in 0 ..< grid {
            let x0 = gridX * w / grid
            let x1 = (gridX + 1) * w / grid
            if navDiffTileChanged(
                current, reference, x: x0, y: y0, width: x1 - x0, height: y1 - y0
            ) {
                changedRects.append((x0, y0, x1 - x0, y1 - y0))
            }
        }
    }

    var body = Data()
    // 行车时地图整幅都在动，16 格几乎全中。这时逐块重编码既省不了字节，
    // 又要多做 10 次以上 JPEG 编码（每帧 30ms 级），直接把泵的帧率拖下去、
    // 让在途帧排队变长。超过 3/4 的格子变了就立刻回退成关键帧。
    if changedRects.count >= 12 { return keyframe }
    for rect in changedRects {
        let rendererFormat = UIGraphicsImageRendererFormat.default()
        rendererFormat.scale = 1
        rendererFormat.opaque = true
        let tile = UIGraphicsImageRenderer(
            size: CGSize(width: rect.width, height: rect.height),
            format: rendererFormat
        ).image { _ in
            current.image.draw(at: CGPoint(x: -rect.x, y: -rect.y))
        }
        // 不低于 tweak 自适应质量上限；关键帧始终保留 tweak 原始 JPEG。
        guard let tileJPEG = tile.jpegData(compressionQuality: 0.92) else {
            return keyframe
        }
        appendNavDiffBE16(UInt16(rect.x), to: &body)
        appendNavDiffBE16(UInt16(rect.y), to: &body)
        appendNavDiffBE16(UInt16(rect.width), to: &body)
        appendNavDiffBE16(UInt16(rect.height), to: &body)
        appendNavDiffBE32(UInt32(tileJPEG.count), to: &body)
        body.append(tileJPEG)
    }

    var payload = Data()
    payload.append(contentsOf: [0x4D, 0x54, 0x52, 0x31]) // MTR1
    appendNavDiffBE32(referenceFrameID, to: &payload)
    appendNavDiffBE16(UInt16(changedRects.count), to: &payload)
    payload.append(body)
    // 大面积变化或独立 JPEG 头过多时没有差分收益，直接发原始关键帧。
    if payload.count >= jpeg.count || payload.count > 96 * 1_024 {
        return keyframe
    }
    return NavDiffPreparedFrame(
        payload: payload, format: 2, decoded: decoded,
        tileCount: changedRects.count
    )
}

enum BLECommandDisposition: UInt8 {
    case accepted = 0
    case unsupported = 1
    case invalidState = 2
    case failed = 3
    case duplicate = 4
}

enum BLEWritePumpPolicy {
    static func canWrite(pendingFrameCount: Int, canSend: Bool) -> Bool {
        pendingFrameCount > 0 && canSend
    }
}

/// Only elapsed time between app events may leave the phone. Keep the system
/// uptime used for local watchdogs out of the BLE heartbeat payload.
struct BLESessionHeartbeatClock {
    private var session: (id: UInt32, startedAtMs: UInt64)?

    mutating func begin(sessionID: UInt32, nowMs: UInt64) {
        session = (sessionID, nowMs)
    }

    mutating func reset() { session = nil }

    func elapsedMs(sessionID: UInt32, nowMs: UInt64) -> UInt32? {
        guard let session, session.id == sessionID else { return nil }
        let elapsed = nowMs >= session.startedAtMs ? nowMs - session.startedAtMs : 0
        return UInt32(truncatingIfNeeded: elapsed)
    }
}

/// Cancellation acknowledgements are not guaranteed for a restored link whose
/// physical device has gone away. Each teardown gets one bounded deadline;
/// cancelling it also invalidates a timeout already queued on the main actor.
struct BLETransportTeardown {
    static let timeoutMs: UInt64 = 2_000
    private var generation: UInt64 = 0
    private(set) var pendingGeneration: UInt64?

    var isWaiting: Bool { pendingGeneration != nil }

    mutating func begin() -> UInt64? {
        guard !isWaiting else { return nil }
        generation &+= 1
        pendingGeneration = generation
        return generation
    }

    mutating func cancel() {
        pendingGeneration = nil
    }

    mutating func consumeTimeout(generation: UInt64) -> Bool {
        guard pendingGeneration == generation else { return false }
        pendingGeneration = nil
        return true
    }
}

enum BLEOutboundBatch {
    /// Invokes the stateful protocol codec in the same order the frames will
    /// be written. Encoding order matters because each call allocates the next
    /// logical-message sequence number.
    static func encodeNavigation(
        geometryRequired: Bool,
        encodeGeometry: () throws -> [Data],
        encodeSnapshot: () throws -> [Data]
    ) rethrows -> [Data] {
        var frames: [Data] = []
        if geometryRequired {
            frames.append(contentsOf: try encodeGeometry())
        }
        frames.append(contentsOf: try encodeSnapshot())
        return frames
    }

    static func requiresGeometry(
        hasGeometry: Bool,
        geometryChanged: Bool,
        pendingFrameCount: Int,
        snapshotFrameCount: Int,
        queueCapacity: Int = 128
    ) -> Bool {
        hasGeometry && (
            geometryChanged || pendingFrameCount + snapshotFrameCount > queueCapacity
        )
    }
}

/// 0x2B RouteLights 的一条灯：沿整条路线的绝对米 + 绝对 GCJ-02。
/// 数据源是 OpenStreetMap 的 `highway=traffic_signals`（WGS-84），投影到路线并按
/// GCJ-02 出参都在 AppModel 里做完才交给这里——本文件只负责上线与分块，不再算几何
/// （ble_protocol.hpp:744-752、ble-navigation-v1.md:578-586）。
struct BLERouteLight {
    let routeOffsetM: Double
    let latitudeDeg: Double
    let longitudeDeg: Double
}

/// A queued map is not delivered until the terminal acknowledges its complete
/// logical message. Retries are freshly encoded to preserve wire sequence order.
struct BLEMapSceneDelivery {
    private(set) var acknowledgedRevision: UInt32?
    private(set) var pending: (revision: UInt32, sequence: UInt16, sentAtMs: UInt64?)?
    private(set) var timeoutCount = 0

    func shouldSend(revision: UInt32, queuedFrames: Int) -> Bool {
        pending == nil && acknowledgedRevision != revision && queuedFrames <= 32 && timeoutCount < 3
    }

    mutating func sent(revision: UInt32, sequence: UInt16, nowMs: UInt64) {
        pending = (revision, sequence, nowMs)
    }

    mutating func queued(revision: UInt32, sequence: UInt16) {
        pending = (revision, sequence, nil)
    }

    mutating func lastFragmentWritten(nowMs: UInt64) {
        guard let pending else { return }
        self.pending = (pending.revision, pending.sequence, nowMs)
    }

    @discardableResult
    mutating func acknowledge(sequence: UInt16, status: UInt8) -> Bool {
        guard let pending, pending.sequence == sequence else { return false }
        self.pending = nil
        if status == 0 || status == 4 {
            acknowledgedRevision = pending.revision
            timeoutCount = 0
        } else {
            timeoutCount += 1
        }
        return true
    }

    mutating func expire(nowMs: UInt64) {
        guard let pending, let sentAtMs = pending.sentAtMs, nowMs >= sentAtMs,
              nowMs - sentAtMs >= 3_000 else { return }
        self.pending = nil
        timeoutCount += 1
    }

    mutating func queueWasDiscarded() {
        pending = nil
        acknowledgedRevision = nil
    }
}

@MainActor
final class ESP32BLECentral: NSObject {
    // UUIDs belong to the CoreBluetooth transport adapter; the byte format is
    // implemented only by shared/ble_protocol through MotoBLEProtocolBridge.
    private static let serviceUUID = CBUUID(string: MotoBLEProtocolCodec.serviceUUIDString())
    private static let phoneToDeviceUUID = CBUUID(string: MotoBLEProtocolCodec.phoneToDeviceUUIDString())
    private static let deviceToPhoneUUID = CBUUID(string: MotoBLEProtocolCodec.deviceToPhoneUUIDString())

    var onSnapshotChange: ((BLEDeviceSnapshot) -> Void)?
    var onDeviceCommand: ((MotoBLEDeviceCommand) -> BLECommandDisposition)?
    var onTouchGesture: ((MotoBLETouchGesture) -> Void)?
    var onNavSample: ((String) -> Void)?
    private(set) var snapshot = BLEDeviceSnapshot() {
        didSet { onSnapshotChange?(snapshot) }
    }

    private func trace(_ message: @autoclosure () -> String) {
        let text = message()
        #if DEBUG
        print("[MotoBLE] \(text)")
        #endif
        // Release 里也要落盘：BLE 状态机的先后顺序是定位「扫描不动/卡死」
        // 的唯一线索，主线程卡住时最后一条就是卡点。
        MainWatchdog.mark("ble \(text)")
    }

    private static let restorationID = "org.example.motogps.central"
    private static let knownPeripheralKey = "MotoGPS.KnownPeripheralIdentifier"
    /// Whether the rider wants the display attached. `shouldMaintainConnection`
    /// is memory-only, so without this the flag dies with every relaunch and
    /// only an explicit connect() from the UI can revive it.
    private static let connectionDesiredKey = "MotoGPS.ConnectionDesired"
    /// The terminal only learns that the rider rotated the phone from these
    /// snapshots, so the merge window is the follow latency: 5 Hz needed four
    /// or five samples to absorb a turn even though the terminal interpolates
    /// heading/position locally at 40 Hz.
    private static let navigationTransmitIntervalMs: UInt64 = 100
    /// A turn of the mounted phone is only reported by a snapshot, and the
    /// terminal cannot predict it from the handlebar gyroscope, so once the
    /// heading moves this far the merge window is abandoned.
    private static let headingBypassDeltaDeg: Double = 10
    private static let headingBypassFloorMs: UInt64 = 50
    /// Without Response 完全服从 CoreBluetooth 背压：系统可写时持续清空当前
    /// 队列，不可写后等待 peripheralIsReady，不再用定时器猜测无线发送节奏。
    /// 真机采样证明旧 1ms 定时器会挡掉 58.6% 的系统可写回调，而批量上限
    /// 从未生效（每次写一包后 canSend 就变为 false）。
    private static let mapSceneCapability: UInt32 = 1 << 7
    private static let displayPageOrderCapability: UInt32 = 1 << 8
    var displayPageOrder: Int16 = 57
    private var displayBrightness: UInt8 = 80
    private var displayNavStyle: UInt8 = 0
    private var displayBootLogo: UInt8 = 0
    private var displayRotationTenths: Int16 = 0
    private var displayOffsetX: Int8 = 0
    private var displayOffsetY: Int8 = 0
    private var displaySpeedShowKph: UInt8 = 15
    private var displaySpeedColorKph: UInt8 = 60
    private var displaySpeedColor565: UInt16 = 0xC227
    /// Zero keeps the firmware's own default; only sent when the firmware
    /// advertises the hold-time capability.
    private var displayNoticeHoldMs: UInt16 = 0
    private var displayAmapMirrorEnabled = false
    private var displayPageSwipeMode: UInt8 = 0
    /// 圆屏设置页是否可见，以及手机端算路方式（0 驾车 / 1 步行 / 2 骑行）。
    private var displaySettingsPageEnabled = true
    private var displayTravelMode: UInt8 = 0
    private var extendedPageOrder: UInt16 = 0
    private var displaySettingsPending = true
    private var displayRebootPending = false
    /// 表情页轮播勾选（bit0..8）与待补发标记。
    private var displayFaceMask: UInt16 = 0x1FF
    private var faceSettingsPending = true
    private var bootUploadTask: Task<Void, Never>?
    private var carouselUploadTask: Task<Void, Never>?
    private var themeBackgroundUploadTask: Task<Void, Never>?
    private var customAssetUploadTask: Task<Void, Never>?

    func updateDisplaySettings(
        brightness: UInt8,
        order: UInt16,
        navStyle: UInt8,
        bootLogo: UInt8,
        rotationTenths: Int16,
        offsetX: Int8,
        offsetY: Int8,
        speedShowKph: UInt8,
        speedColorKph: UInt8,
        speedColor565: UInt16,
        noticeHoldSeconds: Int = 5,
        amapMirrorEnabled: Bool = false,
        pageSwipeMode: UInt8 = 0,
        settingsPageEnabled: Bool = true,
        travelMode: UInt8 = 0
    ) {
        displayBrightness = brightness
        extendedPageOrder = order
        displayNavStyle = navStyle
        displayBootLogo = bootLogo
        displayRotationTenths = rotationTenths
        displayOffsetX = offsetX
        displayOffsetY = offsetY
        displaySpeedShowKph = speedShowKph
        displaySpeedColorKph = speedColorKph
        displaySpeedColor565 = speedColor565
        // 不能在这里按当前连接能力清零：App 通常在连接前就同步偏好，
        // 否则连上支持 notice-hold 的固件后仍会携带 0，导致编码校验失败。
        displayNoticeHoldMs = UInt16(min(30, max(1, noticeHoldSeconds)) * 1000)
        displayAmapMirrorEnabled = amapMirrorEnabled
        displayPageSwipeMode = min(1, pageSwipeMode)
        displaySettingsPageEnabled = settingsPageEnabled
        displayTravelMode = min(2, travelMode)
        displaySettingsPending = true
        flushDisplaySettings()
    }

    /// 表情页轮播勾选（bit0..8 对应 9 种表情）。连接前调用会暂存，
    /// 握手完成后补发；未勾选任何表情时按全部 9 种下发。
    func updateFaceSettings(mask: UInt16) {
        let masked = mask & 0x1FF
        displayFaceMask = masked == 0 ? 0x1FF : masked
        faceSettingsPending = true
        flushFaceSettings()
    }

    /// Uploads a raw 466x466 RGB565 image. Chunks are queued only while the
    /// outbound buffer has room, so navigation traffic keeps flowing and the
    /// 128-frame queue reset can never discard half of the image.
    func uploadBootImage(
        _ data: Data,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        bootUploadTask?.cancel()
        guard protocolReady, snapshot.supportsBootImage, let codec else {
            completion(.failure(BLEBootImageError.unsupported))
            return
        }
        guard data.count == BLEBootImageError.expectedBytes else {
            completion(.failure(BLEBootImageError.invalidSize))
            return
        }
        let total = UInt32(data.count)
        bootUploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var offset = 0
            let chunkSize = 2_048
            while offset < data.count {
                if Task.isCancelled {
                    completion(.failure(BLEBootImageError.cancelled))
                    return
                }
                if self.outboundFrames.count > 48 {
                    try? await Task.sleep(for: .milliseconds(40))
                    continue
                }
                let end = min(offset + chunkSize, data.count)
                do {
                    let frames = try codec.encodeBootImage(
                        withOffset: UInt32(offset),
                        totalBytes: total,
                        data: data.subdata(in: offset ..< end)
                    )
                    _ = try self.send(frames)
                    offset = end
                    progress(Double(offset) / Double(data.count))
                } catch {
                    completion(.failure(error))
                    return
                }
            }
            self.bootUploadTask = nil
            completion(.success(()))
        }
    }

    /// Uploads one carousel slot (photo frames or pre-rendered video frames).
    /// `data` is frame_count * 200 * 200 * 2 bytes of little-endian RGB565.
    /// Same backpressure scheme as uploadBootImage so navigation keeps flowing.
    func uploadCarouselAsset(
        slot: Int,
        kind: MotoBLECarouselKind,
        transition: MotoBLECarouselTransition,
        frameCount: Int,
        frameMs: UInt16,
        data: Data,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        carouselUploadTask?.cancel()
        guard protocolReady, snapshot.supportsCarousel, let codec else {
            completion(.failure(BLECarouselError.unsupported))
            return
        }
        guard slot >= 0, slot < 5,
              frameCount >= 1, frameCount <= 26,
              data.count == frameCount * 200 * 200 * 2 else {
            completion(.failure(BLECarouselError.failed("轮播素材数据不完整，请重新生成。")))
            return
        }
        let total = UInt32(data.count)
        carouselUploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var offset = 0
            let chunkSize = 2_048
            while offset < data.count {
                if Task.isCancelled {
                    completion(.failure(BLECarouselError.cancelled))
                    return
                }
                if self.outboundFrames.count > 48 {
                    try? await Task.sleep(for: .milliseconds(40))
                    continue
                }
                let end = min(offset + chunkSize, data.count)
                let input = MotoBLECarouselAssetInput()
                input.token = Self.carouselToken
                input.slot = UInt8(slot)
                input.kind = kind
                input.transition = transition
                input.frameCount = UInt16(frameCount)
                input.frameMs = frameMs
                input.offset = UInt32(offset)
                input.totalBytes = total
                input.data = data.subdata(in: offset ..< end)
                do {
                    let frames = try codec.encodeCarouselAsset(input)
                    _ = try self.send(frames)
                    offset = end
                    progress(Double(offset) / Double(data.count))
                } catch {
                    completion(.failure(error))
                    return
                }
            }
            self.carouselUploadTask = nil
            completion(.success(()))
        }
    }

    /// Carousel config revision; bumping it invalidates firmware-side partial
    /// uploads from a previous session.
    nonisolated static var carouselToken: UInt32 {
        let counter = UserDefaults.standard.integer(forKey: "rounddisplay.CarouselToken")
        return UInt32(max(counter, 1))
    }

    nonisolated static func bumpCarouselToken() {
        let counter = UserDefaults.standard.integer(forKey: "rounddisplay.CarouselToken")
        UserDefaults.standard.set(max(counter, 1) + 1, forKey: "rounddisplay.CarouselToken")
    }

    /// 圆屏主题背景：默认/纯色只有一包，照片按 466x466 小端 RGB565 分块上传。
    /// `mode` 与固件一致：0 默认、1 纯色、2 照片。
    func uploadThemeBackground(
        theme: Int,
        mode: UInt8,
        color: UInt16,
        image: Data?,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        themeBackgroundUploadTask?.cancel()
        guard protocolReady, snapshot.supportsThemeBackground, let codec else {
            completion(.failure(BLEThemeBackgroundError.unsupported))
            return
        }
        let photoBytes = 466 * 466 * 2
        let data: Data
        if mode == 2 {
            guard let image, image.count == photoBytes else {
                completion(.failure(BLEThemeBackgroundError.failed("背景照片数据不完整，请重新选择。")))
                return
            }
            data = image
        } else {
            guard mode == 0 || mode == 1 else {
                completion(.failure(BLEThemeBackgroundError.failed("未知的背景模式。")))
                return
            }
            guard image == nil else {
                completion(.failure(BLEThemeBackgroundError.failed("背景模式与数据不匹配。")))
                return
            }
            data = Data()
        }
        let token = Self.bumpThemeBackgroundToken()
        let total = UInt32(data.count)
        themeBackgroundUploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if data.isEmpty {
                do {
                    let frames = try codec.encodeThemeBackgroundChunk(
                        withToken: token,
                        theme: UInt8(theme),
                        mode: mode,
                        color: color,
                        offset: 0,
                        totalBytes: 0,
                        data: Data()
                    )
                    _ = try self.send(frames)
                    self.themeBackgroundUploadTask = nil
                    completion(.success(()))
                } catch {
                    completion(.failure(error))
                }
                return
            }
            var offset = 0
            let chunkSize = 2_048
            while offset < data.count {
                if Task.isCancelled {
                    completion(.failure(BLEThemeBackgroundError.cancelled))
                    return
                }
                if self.outboundFrames.count > 48 {
                    try? await Task.sleep(for: .milliseconds(40))
                    continue
                }
                let end = min(offset + chunkSize, data.count)
                do {
                    let frames = try codec.encodeThemeBackgroundChunk(
                        withToken: token,
                        theme: UInt8(theme),
                        mode: mode,
                        color: color,
                        offset: UInt32(offset),
                        totalBytes: total,
                        data: data.subdata(in: offset ..< end)
                    )
                    _ = try self.send(frames)
                    offset = end
                    progress(Double(offset) / Double(data.count))
                } catch {
                    completion(.failure(error))
                    return
                }
            }
            self.themeBackgroundUploadTask = nil
            completion(.success(()))
        }
    }

    /// 背景上传批次标识；每次上传自增，让固件丢弃上一次未收齐的分块。
    nonisolated static func bumpThemeBackgroundToken() -> UInt32 {
        let counter = UserDefaults.standard.integer(forKey: "rounddisplay.ThemeBackgroundToken")
        let next = max(counter, 0) + 1
        UserDefaults.standard.set(next, forKey: "rounddisplay.ThemeBackgroundToken")
        return UInt32(next)
    }

    /// 自定义资产（图标组 / 表情视频）批次标识，与轮播/背景各自独立。
    nonisolated static func bumpCustomAssetToken() -> UInt32 {
        let counter = UserDefaults.standard.integer(forKey: "rounddisplay.CustomAssetToken")
        let next = max(counter, 0) + 1
        UserDefaults.standard.set(next, forKey: "rounddisplay.CustomAssetToken")
        return UInt32(next)
    }

    /// 上传一组自定义资产。category 0=入口图标组(slot 0..5)，1=表情视频(slot 0..2)。
    /// 图标是 1 帧 200×200 小端 RGB565；表情视频是至多 50 帧 128×128 顺序拼接
    /// （圆屏播放时整层放大铺满 466 的圆）。
    /// selected: 图标组里 1 表示这一组是当前选中的应用组。
    func uploadCustomAsset(
        category: MotoBLECustomAssetCategory,
        group: UInt8,
        slot: Int,
        selected: Bool,
        frameCount: Int,
        frameMs: UInt16,
        data: Data,
        progress: @escaping (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        customAssetUploadTask?.cancel()
        guard protocolReady, let codec else {
            completion(.failure(BLECustomAssetError.unsupported))
            return
        }
        let maxSlot = category == .faceVideo ? 3 : 6
        // 图标固定 200×200 单帧；表情有三代几何（新 128×128、上一轮 160×160、再上
        // 一代 200×200），帧长按「总字节 / 帧数」反推——固件也按同一比例解边长。这里
        // 若写死一档，手机上已经存好的旧素材会卡在本地校验里传不出去，圆屏收不到视频。
        let frameBytes = category == .faceVideo
            ? data.count / max(frameCount, 1)
            : CarouselStore.frameBytes
        let maxFrames = category == .faceVideo ? CustomAssetStore.maxFaceFrames : 1
        let faceSideOK = [CustomAssetStore.faceSide, CustomAssetStore.midFaceSide,
                          CustomAssetStore.legacyFaceSide]
            .contains { frameBytes == $0 * $0 * 2 }
        guard slot >= 0, slot < maxSlot,
              frameCount >= 1, frameCount <= maxFrames,
              data.count == frameCount * frameBytes,
              data.count <= CustomAssetStore.maxFacePushBytes,
              category == .iconGroup || faceSideOK else {
            completion(.failure(BLECustomAssetError.failed("自定义资产数据不完整，请重新生成。")))
            return
        }
        if category == .faceVideo && (frameMs < 100 || frameMs > 1000) {
            completion(.failure(BLECustomAssetError.failed("视频帧间隔不合法。")))
            return
        }
        if category == .iconGroup && (frameCount != 1 || frameMs != 0) {
            completion(.failure(BLECustomAssetError.failed("入口图标必须是单帧静态图。")))
            return
        }
        let token = Self.bumpCustomAssetToken()
        let total = UInt32(data.count)
        customAssetUploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var offset = 0
            let chunkSize = 2_048
            while offset < data.count {
                if Task.isCancelled {
                    completion(.failure(BLECustomAssetError.cancelled))
                    return
                }
                if self.outboundFrames.count > 48 {
                    try? await Task.sleep(for: .milliseconds(40))
                    continue
                }
                let end = min(offset + chunkSize, data.count)
                let input = MotoBLECustomAssetInput()
                input.token = token
                input.category = category
                input.group = group
                input.slot = UInt8(slot)
                input.selected = selected ? 1 : 0
                input.frameCount = UInt16(frameCount)
                input.frameMs = frameMs
                input.offset = UInt32(offset)
                input.totalBytes = total
                input.data = data.subdata(in: offset ..< end)
                do {
                    let frames = try codec.encodeCustomAssetChunk(input)
                    _ = try self.send(frames)
                    offset = end
                    progress(Double(offset) / Double(data.count))
                } catch {
                    completion(.failure(error))
                    return
                }
            }
            self.customAssetUploadTask = nil
            completion(.success(()))
        }
    }

    /// Reboots the round display. The panel goes dark for a moment, then the
    /// peripheral reconnects and the normal handshake resumes.
    func rebootDisplay() {
        guard protocolReady, snapshot.supportsDeviceReboot,
              snapshot.supportsDisplayCalibration else { return }
        displayRebootPending = true
        flushDisplaySettings()
    }

    /// Epoch seconds for the round display's idle clock; zero when the
    /// firmware cannot carry it (the payload then stays legacy-sized).
    private var clockUnixEpoch: UInt32 {
        snapshot.supportsDisplayClock ? UInt32(Date().timeIntervalSince1970) : 0
    }

    /// 旧固件不认识 notice-hold 时继续省略；新固件需要该前置块才能定位
    /// 尾部设备设置，历史值为 0 时补一个合法默认值。
    private var effectiveNoticeHoldMs: UInt16 {
        guard snapshot.supportsNoticeHold else { return 0 }
        if displayNoticeHoldMs == 0 { return 5_000 }
        return min(30_000, max(1_000, displayNoticeHoldMs))
    }

    private func flushDisplaySettings() {
        if displayRebootPending {
            guard protocolReady, snapshot.supportsDeviceReboot,
                  snapshot.supportsDisplayCalibration,
                  outboundFrames.count < 12, let codec else { return }
            do {
                try send(codec.encodeDisplaySettings(
                    withBrightness: displayBrightness,
                    pageOrder: extendedPageOrder,
                    navStyle: displayNavStyle,
                    bootLogo: displayBootLogo,
                    rotationTenthsDeg: displayRotationTenths,
                    offsetX: displayOffsetX,
                    offsetY: displayOffsetY,
                    reboot: true,
                    clockUnix: clockUnixEpoch,
                    speedShowKph: displaySpeedShowKph,
                    speedColorKph: displaySpeedColorKph,
                    speedColor565: displaySpeedColor565,
                    noticeHoldMs: effectiveNoticeHoldMs,
                    amapMirrorEnabled: displayAmapMirrorEnabled,
                    pageSwipeMode: displayPageSwipeMode,
                    includeDeviceSettings: snapshot.supportsDeviceSettings,
                    settingsPageEnabled: displaySettingsPageEnabled,
                    travelMode: displayTravelMode,
                    includeSettingsPage: snapshot.supportsSettingsPage
                ))
                displayRebootPending = false
                displaySettingsPending = false
            } catch {
                // 这是本地偏好编码失败，不是 GATT 链路故障。不能因此拆掉
                // 正常连接；跳过本次同步，导航/媒体等功能继续工作。
                trace("display settings encode skipped: \(error.localizedDescription)")
                displayRebootPending = false
                displaySettingsPending = false
            }
            return
        }
        guard protocolReady, snapshot.supportsDisplaySettings, displaySettingsPending,
              outboundFrames.count < 12, let codec else { return }
        do {
            if snapshot.supportsDisplayClock {
                // Clock-capable firmware also carries calibration and reboot,
                // so the payload uses the full shape with reboot=false.
                try send(codec.encodeDisplaySettings(
                    withBrightness: displayBrightness,
                    pageOrder: extendedPageOrder,
                    navStyle: displayNavStyle,
                    bootLogo: displayBootLogo,
                    rotationTenthsDeg: displayRotationTenths,
                    offsetX: displayOffsetX,
                    offsetY: displayOffsetY,
                    reboot: false,
                    clockUnix: clockUnixEpoch,
                    speedShowKph: displaySpeedShowKph,
                    speedColorKph: displaySpeedColorKph,
                    speedColor565: displaySpeedColor565,
                    noticeHoldMs: effectiveNoticeHoldMs,
                    amapMirrorEnabled: displayAmapMirrorEnabled,
                    pageSwipeMode: displayPageSwipeMode,
                    includeDeviceSettings: snapshot.supportsDeviceSettings,
                    settingsPageEnabled: displaySettingsPageEnabled,
                    travelMode: displayTravelMode,
                    includeSettingsPage: snapshot.supportsSettingsPage
                ))
            } else if snapshot.supportsDisplayCalibration {
                try send(codec.encodeDisplaySettings(
                    withBrightness: displayBrightness,
                    pageOrder: extendedPageOrder,
                    navStyle: displayNavStyle,
                    bootLogo: displayBootLogo,
                    rotationTenthsDeg: displayRotationTenths,
                    offsetX: displayOffsetX,
                    offsetY: displayOffsetY
                ))
            } else if snapshot.supportsBootLogo {
                try send(codec.encodeDisplaySettings(
                    withBrightness: displayBrightness,
                    pageOrder: extendedPageOrder,
                    navStyle: displayNavStyle,
                    bootLogo: displayBootLogo
                ))
            } else if snapshot.supportsNavigationStyle {
                try send(codec.encodeDisplaySettings(
                    withBrightness: displayBrightness,
                    pageOrder: extendedPageOrder,
                    navStyle: displayNavStyle
                ))
            } else {
                try send(codec.encodeDisplaySettings(
                    withBrightness: displayBrightness,
                    pageOrder: extendedPageOrder
                ))
            }
            displaySettingsPending = false
        } catch {
            trace("display settings encode skipped: \(error.localizedDescription)")
            displaySettingsPending = false
        }
    }

    /// 表情页勾选只在握手完成后发送；旧固件不认识 0x23 会直接丢弃，
    /// 不影响其它功能。
    private func flushFaceSettings() {
        guard protocolReady, faceSettingsPending,
              outboundFrames.count < 12, let codec else { return }
        do {
            try send(codec.encodeFaceSettingsMask(displayFaceMask))
            faceSettingsPending = false
        } catch {
            trace("face settings encode skipped: \(error.localizedDescription)")
            faceSettingsPending = false
        }
    }

    private struct RouteGeometrySignature: Equatable {
        let routeID: String
        let generation: UInt32
        let originLongitudeE6: Int64
        let originLatitudeE6: Int64
        let pointCoordinatesE6: [Int64]
    }

    // 暂时关闭 CoreBluetooth 状态恢复：三次崩溃日志里，凡是被系统带 BLE
    // 恢复状态重启的会话全部 SIGSEGV（首次全新启动的会话从没崩过）。先
    // 关掉恢复验证因果；确认后再评估后台保活方案。
    private lazy var central = CBCentralManager(delegate: self, queue: .main)
    private var peripheral: CBPeripheral?
    private var phoneToDeviceCharacteristic: CBCharacteristic?
    private var deviceToPhoneCharacteristic: CBCharacteristic?
    private var codec: MotoBLEProtocolCodec?
    private var handshake: BLEHandshakeGate?
    private var pendingNavigationState: MotoNavCoreSnapshot?
    /// 高德投屏的待发帧；优先级高于 pendingNavigationState。
    private var pendingMirrorState: MirrorNavigationState?
    /// 投屏进行中：此时 App 自己的导航快照只暂存，避免把圆屏画面抢回去。
    private var mirrorGuidanceActive = false
    /// 车道级实时画面（JPEG）。只保留最新一帧，旧帧在泵任务里被跳过。
    /// arrivedAtMs 记录帧从插件到达的时刻，用来量「等待发送」的真实延迟。
    private var pendingNavFrame: (jpeg: Data, width: UInt16, height: UInt16,
                                  arrivedAtMs: UInt64)?
    private var navFrameTask: Task<Void, Never>?
    private var navFrameID: UInt32 = 0
    private var navReferenceFrame: NavDiffDecodedFrame?
    private var navReferenceFrameID: UInt32 = 0
    private var navLastKeyframeAtMs: UInt64 = 0
    /// 关键帧兜底间隔。差分链一旦因为丢帧、断链或固件丢块失配，面板就会
    /// 一直跳过区域帧直到下一个关键帧；2 秒意味着最坏情况画面冻两秒。
    private static let navKeyframeIntervalMs: UInt64 = 800
    /// 画面是否改走 Wi-Fi（圆屏 SoftAP）。BLE 仍负责控制面。
    /// 每次启动都默认蓝牙：不读上次持久化的通道，Wi-Fi 只在本次会话手动切。
    private(set) var wifiMirrorEnabled = false
    private let wifiNavSender = WiFiNavSender()
    var onWiFiMirrorStatus: ((String) -> Void)?
    /// 蓝牙握手成功说明圆屏跑在蓝牙固件上：App 侧记录的画面通道被纠正回来
    /// 时通知上层，避免界面一直停在 Wi-Fi。
    var onTransportModeCorrection: (() -> Void)?
    /// 在局域网里发现圆屏的 Wi-Fi 画面链路时通知上层（圆屏跑 Wi-Fi 固件时
    /// 没有蓝牙，只能这样识别它）。
    var onWiFiTransportDetected: (() -> Void)?
    /// 投屏用的固定 route token（"MOTO"），固件据此把它当成一条独立路线。
    private static let mirrorRouteToken: UInt32 = 0x4D4F_544F
    /// Nearest named street from the offline map, used only when the live
    /// route provider does not supply a road name for the current step.
    var navigationRoadNameFallback: String?
    private var pendingMediaState: PhoneMediaState?
    private var lastMediaLyricsSignature: String?
    private var lastMediaLyricsSentAtMs: UInt64 = 0
    private var artworkRow = 0
    private var artworkTask: Task<Void, Never>?
    private var artworkRowsPerChunk = 1
    private var latestCameraState: ActionCameraDisplayState?
    private var cameraStateSentAtMs: UInt64 = 0
    private var sentCameraState: ActionCameraDisplayState?
    private var pendingMapScene: OfflineMapSceneWindow?
    // T4：OSM 离线包瓦片底图（0x2E）发送状态。仅设备宣告 bit6 后才启用。
    private var rasterUploadTask: Task<Void, Never>?
    private var rasterUploadInFlight = false
    private var pendingRasterOrigin: OfflineMapPointE6?
    private var rasterRevision: UInt32 = 0
    private var lastRasterOrigin: OfflineMapPointE6?
    private var lastRasterSentAtMs: UInt64 = 0
    /// 最近一次地图窗口中心。0x29 应答晚于首帧 MapScene 到达时用它补触发瓦片。
    private var lastMapSceneOrigin: OfflineMapPointE6?
    private var pendingAheadGuidance: PhoneAheadGuidance?
    /// 天气快照整体覆盖，断连时只留最新一份；开关单独存，勾选变化也要能重推。
    private var pendingWeather: RoundWeatherSnapshot?
    private var weatherPageEnabled = true
    /// 歌词样式同理：整体覆盖，只留最新一份，断连/未 ready 时靠它补发。
    private var pendingLyricStyle: MotoLyricStyle?
    /// 车辆信息（OBD）快照：整体覆盖，只留最新一份；开关单独存。
    private var pendingObd: RoundObdSnapshot?
    private var obdPageEnabled = true
    private var lastDemoAheadGuidance: PhoneAheadGuidance?
    private var mapSceneDelivery = BLEMapSceneDelivery()
    private var mapSceneFinalFrame: Data?
    private var shouldMaintainConnection = false
    private var protocolReady = false
    /// Wi-Fi 握手连续失败次数：用于退避和熔断，避免失败后立刻重连的死循环。
    private var wifiSetupFailures = 0
    private var peerCapabilities: UInt32 = 0
    /// 设备回送的 0x29 扩展能力位。`ConnectionStatus.capabilities` 的 bit0..31 在
    /// T2 之前就占满了，T3 的新能力另起一个 u32 从 bit0 重新编号
    /// （ble_protocol.hpp:391-406）。协商是「手机先宣告、设备才回送」，设备绝不主动
    /// 广播（ble-navigation-v1.md:525-529），所以这里未收到应答前恒为 0，0x2A–0x2D
    /// 四条消息全部按位门控，未知位一律当 0（ble-navigation-v1.md:531）。
    private var peerExtensions: UInt32 = 0
    /// 整条替换语义：同一路线只在内容变化时重发。快照是 10 Hz 连续重发的，扩展消息
    /// 若跟着每帧发会把 128 帧队列挤爆，所以这里按签名去重，签名在 `send(frames:)`
    /// 的队列溢出分支里一起清空（和 lastRouteGeometrySignature 同一套策略）。
    private var sentCameraSignature: String?
    private var sentLightSignature: String?
    private var sentGhostSignature: String?
    private var sentExtrasSignature: String?
    private var transportTeardown = BLETransportTeardown()
    private var transportTeardownInProgress: Bool { transportTeardown.isWaiting }
    private var transportTeardownTask: Task<Void, Never>?
    private enum WritePumpTrigger {
        case enqueue
        case ready
    }

    private struct NavSamplingCounters {
        var incomingFrames = 0
        var replacedFrames = 0
        var enqueuedFrames = 0
        var payloadBytes = 0
        var keyframes = 0
        var regionFrames = 0
        var regionTiles = 0
        var wifiDropped = 0
        var writes = 0
        var bursts = 0
        var maxBurst = 0
        var backpressureEvents = 0
        var readyCallbacks = 0
        var readyWrites = 0
        var readyGapCount = 0
        var readyGapMs: UInt64 = 0
        var maxReadyGapMs: UInt64 = 0
        var navWaitCount = 0
        var navWaitMs: UInt64 = 0
        /// 帧从插件到达，到真正交给 Wi-Fi 链路之间在 App 里滞留的时间。
        /// 这是投屏延迟里唯一由我们自己造成的部分，必须接近 0。
        var navHoldCount = 0
        var navHoldMs: UInt64 = 0
        var maxNavHoldMs: UInt64 = 0
        var maxInflightFrames = 0
    }

    private var navSampleTask: Task<Void, Never>?
    private var navSample = NavSamplingCounters()
    private var navSampleWindowStartedAtMs: UInt64 = 0
    private var navSampleLastReadyAtMs: UInt64 = 0
    private var requiresFreshDiscovery = false
    private var allowsStateRestoration = true
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    /// 退避到期时刻（单调毫秒），用于挂起回来后判断是否该立刻续跑。
    private var reconnectDueAtMs: UInt64 = 0
    private var connectionTimeoutTask: Task<Void, Never>?
    private var gattSetupTimeoutTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var heartbeatClock = BLESessionHeartbeatClock()
    private var navigationTransmitTask: Task<Void, Never>?
    private var lastNavigationTransmitAtMs: UInt64 = 0
    private var lastTransmittedHeadingDeg: Double?
    private var lastRouteGeometrySignature: RouteGeometrySignature?
    private var lastValidDeviceFrameAtMs: UInt64 = 0
    private var deviceHeartbeatTimeoutMs: UInt64 = 5_000
    private var outboundFrames: [Data] = []
    private var writeWithResponseInFlight = false
    private var commandIDBySequence: [UInt16: UInt16] = [:]
    private var commandStatusByID: [UInt16: BLECommandDisposition] = [:]
    private var receivedCommandOrder: [UInt16] = []
    private var gattSetupInProgress = false
    private var sessionID: UInt32 = {
        var value = UInt32.random(in: 1 ... .max)
        if value == 0 { value = 1 }
        return value
    }()

    override init() {
        MainWatchdog.mark("central.init begin")
        // 不在 init 里启动 watchdog：buildImageTable 要遍历几百个 dyld
        // 镜像，放在 App 启动的第一帧前会挤占 SwiftUI 首次 layout 的预算，
        // 越狱机上再叠加 GeometryReader / LiveDeviceStage，容易把主线程
        // 拖进 UIKit 内部的递归 layout 风暴。改由 AppModel 的 boot 延迟
        // 任务在首页 commit 完之后再 start。
        super.init()
        wifiNavSender.onState = { [weak self] text in
            self?.onWiFiMirrorStatus?(text)
        }
        // 圆屏一旦跑在 Wi-Fi 固件上蓝牙就是关的，「先连蓝牙再切 Wi-Fi」在那
        // 种状态下永远走不通。所以发现链路始终开着：只要在局域网里摸到圆屏
        // 的 Wi-Fi 画面端口，就直接启用 Wi-Fi 通道。
        wifiNavSender.onProtocolFrame = { [weak self] frame in
            self?.handleDeviceFrame(frame, fromWiFi: true)
        }
        wifiNavSender.onLinkChange = { [weak self] up in
            guard let self else { return }
            if up {
                self.wifiMirrorEnabled = true
                UserDefaults.standard.set(true, forKey: "rounddisplay.WiFiMirror")
                self.wifiSetupFailures = 0
                // 圆屏已经在 Wi-Fi 固件上，之前排队的 BLE 连接超时必须取消，
                // 否则 12 秒后会把刚建立的 Wi-Fi 协议会话当成故障清掉。
                self.connectionTimeoutTask?.cancel()
                self.connectionTimeoutTask = nil
                self.navReferenceFrame = nil
                self.navReferenceFrameID = 0
                self.navLastKeyframeAtMs = 0
                self.onWiFiTransportDetected?()
                self.beginWiFiProtocolSetup()
            } else if self.wifiMirrorEnabled {
                self.clearProtocolState()
            }
        }
        MainWatchdog.mark("central.init sender ready wifi=\(wifiMirrorEnabled)")
        // 每次启动强制蓝牙：清掉上次的通道标记，也不自动启动 Wi-Fi 直传。
        // 用户手动点「切到 Wi-Fi 通道」时再由 setWiFiMirrorEnabled 启动。
        UserDefaults.standard.removeObject(forKey: "rounddisplay.WiFiMirror")
        // CoreBluetooth hands the restoration dictionary to the delegate when
        // the manager is created. A background relaunch never reaches a
        // user-initiated connect(), so the manager has to exist at launch;
        // centralManagerDidUpdateState then starts the reconnect loop.
        _ = central
        if UserDefaults.standard.bool(forKey: Self.connectionDesiredKey) {
            shouldMaintainConnection = true
            allowsStateRestoration = true
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
    }

    /// 挂起进程不会推进 Task.sleep 的退避计时，所以退到后台时把重连交给系统：
    /// 直接挂一个 connect 请求（外设一上线 iOS 就自己连上并唤醒 App），拿不到
    /// 已知外设时退化成带服务过滤的后台扫描。回到前台时若退避已到期，立刻续跑。
    @objc private func applicationDidEnterBackground() {
        guard shouldMaintainConnection, central.state == .poweredOn,
              !transportTeardownInProgress
        else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        reconnectDueAtMs = 0
        trace("entered background; maintaining=\(shouldMaintainConnection) peripheral=\(peripheral?.state.rawValue ?? -1)")
        connectKnownPeripheralOrScan()
    }

    /// Reconnect backoff sleeps do not advance while the process is suspended,
    /// so a long tier would otherwise stall attachment until the next BLE event.
    @objc private func applicationDidBecomeActive() {
        guard shouldMaintainConnection, peripheral == nil,
              central.state == .poweredOn
        else { return }
        if reconnectTask != nil, reconnectDueAtMs != 0,
           Self.monotonicMs() >= reconnectDueAtMs {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        guard reconnectTask == nil else { return }
        connectKnownPeripheralOrScan()
    }

    func toggleConnection() {
        switch snapshot.connection {
        case .connected, .connecting, .scanning:
            disconnect()
        case .idle, .bluetoothUnavailable, .failed:
            connect()
        }
    }

    func connect() {
        trace("connect requested; central=\(central.state.rawValue)")
        shouldMaintainConnection = true
        allowsStateRestoration = true
        UserDefaults.standard.set(true, forKey: Self.connectionDesiredKey)
        reconnectTask?.cancel()
        reconnectTask = nil
        switch central.state {
        case .poweredOn:
            connectKnownPeripheralOrScan()
        case .unknown, .resetting:
            snapshot.connection = .scanning
        default:
            snapshot.connection = .bluetoothUnavailable
        }
    }

    func disconnect() {
        shouldMaintainConnection = false
        allowsStateRestoration = false
        UserDefaults.standard.set(false, forKey: Self.connectionDesiredKey)
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelTransportTeardown()
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        central.stopScan()
        if let peripheral {
            peripheral.delegate = nil
            central.cancelPeripheralConnection(peripheral)
        }
        self.peripheral = nil
        clearProtocolState()
        snapshot = BLEDeviceSnapshot(connection: .idle)
    }

    func sendNavigationSnapshot(_ state: MotoNavCoreSnapshot) {
        // 投屏期间核心快照只记住不发：圆屏当前该显示的是越狱插件的高德画面，
        // 等投屏结束（active=false 的那帧）再补发。
        pendingNavigationState = state
        guard !mirrorGuidanceActive else { return }
        scheduleNavigationTransmit()
    }

    /// 越狱插件的高德导航状态。inactive 帧同样要发，圆屏才知道该回 idle。
    func sendMirrorNavigationState(_ state: MirrorNavigationState) {
        pendingMirrorState = state
        mirrorGuidanceActive = state.active
        scheduleNavigationTransmit()
    }

    /// 车道级实时画面：插件经回环 TCP 送来 JPEG，这里按 2 KiB 分块发往固件。
    /// 带宽有限时只保留最新一帧，旧帧直接丢，保证镜像延迟不累积。
    func sendLiveNavFrame(jpeg: Data, width: UInt16, height: UInt16) {
        // 只有 Wi-Fi 真的连上才走 Wi-Fi。Wi-Fi 固件不开 BLE，protocolReady
        // 永远为假；而切换通道的窗口期里两条链路可能短暂并存，这里回落到
        // 仍然可用的那条，黑屏时间最短。
        let useWiFi = wifiMirrorEnabled && wifiNavSender.isConnected
        if !useWiFi {
            guard protocolReady, snapshot.supportsNavFrameMirror else { return }
        }
        guard !jpeg.isEmpty, jpeg.count <= 96 * 1_024 else { return }
        startNavSamplingIfNeeded()
        navSample.incomingFrames += 1
        if navSample.incomingFrames % 20 == 0 {
            MainWatchdog.mark("frame in n=\(navSample.incomingFrames) conn=\(wifiNavSender.isConnected)")
        }
        if pendingNavFrame != nil { navSample.replacedFrames += 1 }
        pendingNavFrame = (jpeg, width, height, Self.monotonicMs())
        startNavFramePumpIfNeeded()
    }

    /// 切换画面通道：true 走 Wi-Fi 直传，false 回 BLE。圆屏固件也分两种：
    /// Wi-Fi 直传固件不开 BLE，BLE 固件不链接 Wi-Fi（内部 RAM 放不下两套
    /// 无线），所以这里只切 App 侧的发送通道，圆屏要刷对应固件。
    func setWiFiMirrorEnabled(_ enabled: Bool) {
        guard wifiMirrorEnabled != enabled else { return }
        wifiMirrorEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "rounddisplay.WiFiMirror")
        if enabled {
            wifiNavSender.start()
        } else {
            clearProtocolState()
            wifiNavSender.stop()
        }
        // 换通道后固件侧的画面基准不再可信，下一帧强制发关键帧。
        navReferenceFrame = nil
        navReferenceFrameID = 0
        navLastKeyframeAtMs = 0
    }

    /// 请求圆屏切换画面通道：true = Wi-Fi（同时下发手机热点凭据），
    /// false = 蓝牙。圆屏收到后改写启动分区并重启，所以这里不等回复：
    /// 蓝牙掉线、随后 Wi-Fi 链路连上就是切换成功的信号。
    func requestTransportMode(wifi: Bool, ssid: String, password: String) -> Bool {
        guard protocolReady, let codec else { return false }
        do {
            let frames = try codec.encodeTransportModeChannel(
                wifi ? 1 : 0, ssid: ssid, password: password
            )
            _ = try send(frames)
            return true
        } catch {
            trace("transport mode request failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 圆屏已经跑在 Wi-Fi 固件上时，让它重启回蓝牙固件。
    /// 返回 false 表示当前没有 Wi-Fi 链路可下发指令。
    func requestBluetoothTransport() -> Bool {
        wifiNavSender.switchBackToBLE()
    }

    /// 画面 Wi-Fi 链路（圆屏作为客户端连上了手机热点）是否就绪。
    var isWiFiLinkConnected: Bool { wifiNavSender.isConnected }

    /// 蓝牙会话是否已完成握手。为真说明圆屏此刻跑的是蓝牙固件。
    var isBLEProtocolReady: Bool { protocolReady && !wifiMirrorEnabled }

    /// 退出实时画面模式：取消在途帧并通知固件立即交还合成器。
    func stopLiveNavFrameMirror() {
        pendingNavFrame = nil
        navReferenceFrame = nil
        navReferenceFrameID = 0
        navLastKeyframeAtMs = 0
        navFrameTask?.cancel()
        navFrameTask = nil
        navSampleTask?.cancel()
        navSampleTask = nil
        guard protocolReady, snapshot.supportsNavFrameMirror, let codec else { return }
        do {
            let frames = try codec.encodeNavFrameChunk(
                withFrameID: navFrameID,
                offset: 0,
                totalBytes: 0,
                width: 0,
                height: 0,
                format: 1,
                flags: 2,
                data: Data()
            )
            _ = try send(frames)
        } catch {
            trace("nav frame stop failed: \(error.localizedDescription)")
        }
    }

    private func startNavSamplingIfNeeded() {
        guard navSampleTask == nil else { return }
        navSample = NavSamplingCounters()
        navSampleWindowStartedAtMs = Self.monotonicMs()
        navSampleLastReadyAtMs = 0
        navSampleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                let now = Self.monotonicMs()
                let elapsed = now - self.navSampleWindowStartedAtMs
                guard elapsed > 0 else { continue }
                let sample = self.navSample
                func rate(_ value: Int) -> String {
                    String(format: "%.2f", Double(value) * 1_000 / Double(elapsed))
                }
                let readyAverage = sample.readyCallbacks > 0
                    ? Double(sample.readyWrites) / Double(sample.readyCallbacks) : 0
                let burstAverage = sample.bursts > 0
                    ? Double(sample.writes) / Double(sample.bursts) : 0
                let readyGapAverage = sample.readyGapCount > 0
                    ? Double(sample.readyGapMs) / Double(sample.readyGapCount) : 0
                let holdAverage = sample.navHoldCount > 0
                    ? Double(sample.navHoldMs) / Double(sample.navHoldCount) : 0
                let canSend = self.peripheral?.canSendWriteWithoutResponse ?? false
                let maximumWrite = self.peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 0
                let summary = "[MotoBLESample] dt=\(elapsed)ms in=\(rate(sample.incomingFrames))fps enq=\(rate(sample.enqueuedFrames))fps payload=\(rate(sample.payloadBytes))B/s key=\(sample.keyframes) region=\(sample.regionFrames) tiles=\(sample.regionTiles) wifi=\(self.wifiMirrorEnabled ? "on" : "off") wifi_drop=\(sample.wifiDropped) replaced=\(sample.replacedFrames) writes=\(rate(sample.writes))/s bursts=\(sample.bursts) burst_avg=\(String(format: "%.2f", burstAverage)) burst_max=\(sample.maxBurst) ready=\(sample.readyCallbacks) ready_writes=\(sample.readyWrites) ready_avg=\(String(format: "%.2f", readyAverage)) ready_gap_avg=\(String(format: "%.1f", readyGapAverage))ms ready_gap_max=\(sample.maxReadyGapMs)ms backpressure=\(sample.backpressureEvents) nav_wait=\(sample.navWaitMs)ms/\(sample.navWaitCount) hold_avg=\(String(format: "%.1f", holdAverage))ms hold_max=\(sample.maxNavHoldMs)ms inflight_max=\(sample.maxInflightFrames) queue=\(self.outboundFrames.count) pending=\(self.pendingNavFrame != nil) canSend=\(canSend) max_write=\(maximumWrite)"
                NSLog("%@", summary)
                self.onNavSample?(summary)
                self.navSample = NavSamplingCounters()
                self.navSampleWindowStartedAtMs = now
            }
        }
    }

    private func startNavFramePumpIfNeeded() {
        guard navFrameTask == nil, pendingNavFrame != nil else { return }
        // Wi-Fi 直传时没有 BLE 会话，能力协商和 codec 都不可用，只看热点连接。
        if !wifiMirrorEnabled {
            guard protocolReady, snapshot.supportsNavFrameMirror, codec != nil else { return }
        }
        navFrameTask = Task { @MainActor [weak self] in
            // 连接没就绪时不要立刻处理下一帧：主线程会被差分编码拖死。
            var connectionUnavailable = false
            MainWatchdog.mark("pump start")
            while true {
                guard let self, let frame = self.pendingNavFrame else { break }
                self.pendingNavFrame = nil
                // 拥塞时先丢帧，连编码都不做：在途帧越多，圆屏最终显示的画面
                // 越旧。直播画面宁可少画一帧，也不能把十几帧排进 TCP 里。
                if self.wifiMirrorEnabled, self.wifiNavSender.isConnected,
                   self.wifiNavSender.backlog >= WiFiNavSender.maxInFlightFrames {
                    self.navSample.wifiDropped += 1
                    continue
                }
                self.navFrameID &+= 1
                let frameID = self.navFrameID
                let now = Self.monotonicMs()
                let forceKeyframe = self.navReferenceFrame == nil ||
                    self.navReferenceFrameID == 0 || self.navLastKeyframeAtMs == 0 ||
                    now - self.navLastKeyframeAtMs >= Self.navKeyframeIntervalMs
                // App 内滞留时间（插件送达 → 交给链路）是投屏延迟里唯一
                // 自己能控制的一段，量出来才能判断卡在哪一侧。
                let holdMs = now > frame.arrivedAtMs ? now - frame.arrivedAtMs : 0
                self.navSample.navHoldCount += 1
                self.navSample.navHoldMs += holdMs
                self.navSample.maxNavHoldMs = max(self.navSample.maxNavHoldMs, holdMs)
                // Wi-Fi 直接转发插件的原始 466 JPEG，去掉整帧解码与图块重编码
                // 带来的数百毫秒滞留；蓝牙仍走原差分编码，不改变带宽策略。
                let prepared: NavDiffPreparedFrame
                if self.wifiMirrorEnabled && self.wifiNavSender.isConnected {
                    prepared = NavDiffPreparedFrame(
                        payload: frame.jpeg, format: 1, decoded: nil, tileCount: 0
                    )
                } else {
                    prepared = await encodeNavDiffOffMain(
                        jpeg: frame.jpeg,
                        width: frame.width,
                        height: frame.height,
                        reference: self.navReferenceFrame,
                        referenceFrameID: self.navReferenceFrameID,
                        forceKeyframe: forceKeyframe
                    )
                }
                let payload = prepared.payload
                if self.wifiMirrorEnabled && self.wifiNavSender.isConnected {
                    // Wi-Fi 一次写入整帧。send 里还有一次在途检查，覆盖编码
                    // 期间链路突然变慢的情况；这里不再 sleep 等空位，避免把
                    // 整条泵挂在拥塞的链路上。
                    self.navSample.maxInflightFrames = max(
                        self.navSample.maxInflightFrames, self.wifiNavSender.backlog
                    )
                    let sent = self.wifiNavSender.send(
                        payload: payload, frameID: frameID,
                        format: prepared.format,
                        width: frame.width, height: frame.height
                    )
                    guard sent else {
                        self.navSample.wifiDropped += 1
                        // 丢帧不会破坏差分基准：navReferenceFrame 只在发送成功
                        // 后才推进，下一帧仍然基于圆屏确实收到的那一帧。
                        // 链路仍然在线时按「这一帧太旧，扔掉」处理；只有掉线
                        // 才退出泵，否则继续会立刻重算下一帧的差分（16 次 JPEG
                        // 编码），主线程被占满、界面点不动甚至闪退。
                        if self.wifiNavSender.isConnected { continue }
                        connectionUnavailable = true
                        break
                    }
                    self.navSample.enqueuedFrames += 1
                    self.navSample.payloadBytes += payload.count
                    if prepared.format == 1 {
                        self.navSample.keyframes += 1
                        self.navLastKeyframeAtMs = Self.monotonicMs()
                    } else {
                        self.navSample.regionFrames += 1
                        self.navSample.regionTiles += prepared.tileCount
                    }
                    self.navReferenceFrame = prepared.decoded
                    self.navReferenceFrameID = prepared.decoded == nil ? 0 : frameID
                    // 编码已在后台线程完成，主线程只是发一包，不必再额外让出。
                    // 打点按 20 帧节流，避免诊断日志本身成为负担。
                    if self.navSample.enqueuedFrames % 20 == 0 {
                        MainWatchdog.mark("pump sent fmt=\(prepared.format) tiles=\(prepared.tileCount)")
                    }
                    continue
                }
                let total = UInt32(payload.count)
                var offset = 0
                var interrupted = false
                while offset < payload.count {
                    if Task.isCancelled {
                        interrupted = true
                        break
                    }
                    // 必须把当前帧发到最后一个分块：固件按 offset 顺序重组，
                    // 中途放弃会让这一帧永远收不齐（圆屏镜像超时退出）。
                    // 实时性靠「只保留最新待发帧」保证：发送期间新帧覆盖
                    // pendingNavFrame，本帧发完后循环自然取最新画面。
                    guard self.protocolReady, let codec = self.codec else {
                        interrupted = true
                        break
                    }
                    if self.outboundFrames.count > 16 {
                        let waitStartedAtMs = Self.monotonicMs()
                        try? await Task.sleep(for: .milliseconds(8))
                        self.navSample.navWaitCount += 1
                        self.navSample.navWaitMs += Self.monotonicMs() - waitStartedAtMs
                        continue
                    }
                    let end = min(offset + 2_048, payload.count)
                    do {
                        let frames = try codec.encodeNavFrameChunk(
                            withFrameID: frameID,
                            offset: UInt32(offset),
                            totalBytes: total,
                            width: frame.width,
                            height: frame.height,
                            format: prepared.format,
                            flags: 0,
                            data: payload.subdata(in: offset ..< end)
                        )
                        _ = try self.send(frames)
                    } catch {
                        self.trace("nav frame send failed: \(error.localizedDescription)")
                        interrupted = true
                        break
                    }
                    offset = end
                }
                if !interrupted {
                    self.navSample.enqueuedFrames += 1
                    self.navSample.payloadBytes += payload.count
                    if prepared.format == 1 {
                        self.navSample.keyframes += 1
                        self.navLastKeyframeAtMs = Self.monotonicMs()
                    } else {
                        self.navSample.regionFrames += 1
                        self.navSample.regionTiles += prepared.tileCount
                    }
                    self.navReferenceFrame = prepared.decoded
                    self.navReferenceFrameID = prepared.decoded == nil ? 0 : frameID
                }
                if interrupted { break }
            }
            guard let self else { return }
            self.navFrameTask = nil
            // 连接不可用时保留待发帧不再重跑，等 tweak 下一次送帧再触发。
            if self.pendingNavFrame != nil, !connectionUnavailable,
               self.wifiMirrorEnabled || self.protocolReady {
                self.startNavFramePumpIfNeeded()
            }
        }
    }

    /// Retains the newest Apple Music projection while disconnected and sends
    /// it as soon as the encrypted v1 session becomes ready.
    func sendMediaState(_ state: PhoneMediaState) {
        if pendingMediaState?.trackToken != state.trackToken ||
            pendingMediaState?.artworkRGB565 != state.artworkRGB565 {
            artworkRow = 0
        }
        pendingMediaState = state
        flushPendingMediaState()
    }

    func sendActionCameraState(_ state: ActionCameraDisplayState) {
        latestCameraState = state
        flushActionCameraState()
    }

    /// Map scenes are sparse, low-frequency replacements.  Retain only the
    /// newest local window while disconnected or while a prior write drains.
    func sendMapScene(_ scene: OfflineMapSceneWindow) {
        pendingMapScene = scene
        lastMapSceneOrigin = scene.origin
        flushPendingMapScene()
        scheduleRasterUpload(origin: scene.origin)
    }

    // MARK: - T4 OSM 离线包瓦片底图（0x2E RasterTileChunk）

    /// 按设备 0x29 宣告的 bit6 决定是否下发 OSM 底图。0.42 px/m 的 512px
    /// 马赛克覆盖 ±609 m，100 m 才需要换中心（旧 80 m 在 40 km/h 下每 7 s
    /// 就灌 ~80 KB BLE，导航快照被挤得一顿一顿）。
    ///
    /// 正在上传时**不取消**当前这张：只记下最新原点，发完立刻按最新位置补一张。
    /// 中途取消会留下半张马赛克——固件旧版直接清屏成 128px 黑块，新版也会
    /// 丢掉已收到的分片白忙一场。
    private func scheduleRasterUpload(origin: OfflineMapPointE6) {
        guard protocolReady, let codec,
              peerExtensions & MotoBLEProtocolCodec.rasterTilesExtension != 0
        else { return }
        if rasterUploadInFlight {
            pendingRasterOrigin = origin
            return
        }
        let now = Self.monotonicMs()
        if let previous = lastRasterOrigin {
            let latDelta = Double(origin.latitudeE6 - previous.latitudeE6) / 1e6 * 111_195
            let lonDelta = Double(origin.longitudeE6 - previous.longitudeE6) / 1e6
                * 111_195 * cos(Double(origin.latitudeE6) / 1e6 * .pi / 180)
            let distance = hypot(latDelta, lonDelta)
            guard distance > 100 || now &- lastRasterSentAtMs > 30_000 else { return }
        }
        lastRasterOrigin = origin
        lastRasterSentAtMs = now
        rasterRevision &+= 1
        let revision = rasterRevision == 0 ? 1 : rasterRevision
        trace("raster schedule rev=\(revision) latE6=\(origin.latitudeE6) lonE6=\(origin.longitudeE6)")
        rasterUploadInFlight = true
        rasterUploadTask?.cancel()
        rasterUploadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 渲染放在后台队列；UIGraphicsImageRenderer 与 SQLite 查询不占主线程。
            let mosaic = await Task.detached(priority: .utility) {
                SatelliteTileRenderer.render(origin: origin, revision: revision)
            }.value
            if let mosaic, !Task.isCancelled {
                do {
                    try await self.uploadRasterMosaic(mosaic, codec: codec)
                } catch is CancellationError {
                    // 被新的上传替换：仍然要收尾并补发积压的原点。
                } catch {
                    self.trace("raster upload failed: \(error.localizedDescription)")
                }
            } else {
                self.trace("raster render unavailable or cancelled rev=\(revision)")
            }
            // 不能放在 defer 里：Swift 5.7 会把 defer 体当作非隔离同步上下文。
            self.finishRasterUpload()
        }
    }

    /// 一张马赛克发完（成功/失败/取消）后收尾，并补发期间积压的最新原点。
    private func finishRasterUpload() {
        rasterUploadInFlight = false
        rasterUploadTask = nil
        guard let pending = pendingRasterOrigin else { return }
        pendingRasterOrigin = nil
        scheduleRasterUpload(origin: pending)
    }

    /// 先发 Reset 清旧底图，再按中心向外顺序逐块下发 JPEG 分片。
    /// 每片 <= 1536 B，远低于协议整包重组上限 4096 B；队列过深时让位给导航消息。
    private func uploadRasterMosaic(_ mosaic: OSMRasterMosaic,
                                    codec: MotoBLEProtocolCodec) async throws {
        let grid = OSMRasterTileRenderer.grid
        let chunkSize = 1_536
        let reset = MotoBLERasterTileChunkInput()
        reset.revision = mosaic.revision
        reset.originLatE6 = mosaic.origin.latitudeE6
        reset.originLonE6 = mosaic.origin.longitudeE6
        reset.pixelsPerMeterX100 = mosaic.pixelsPerMeterX100
        reset.flags = UInt8(motoRasterFlagReset)
        while outboundFrames.count > 32 {
            try await Task.sleep(for: .milliseconds(40))
        }
        _ = try send(codec.encodeRasterTileChunk(reset))
        trace("raster reset rev=\(mosaic.revision) origin=\(mosaic.origin)")

        let coords: [(x: Int, y: Int)] = {
            var items: [(x: Int, y: Int)] = []
            for y in 0 ..< grid {
                for x in 0 ..< grid { items.append((x: x, y: y)) }
            }
            return items.sorted { lhs, rhs in
                let dl = abs(lhs.x - 1) + abs(lhs.y - 1)
                let dr = abs(rhs.x - 1) + abs(rhs.y - 1)
                return dl < dr
            }
        }()
        var nonEmpty: [(index: Int, coord: (x: Int, y: Int))] = []
        for (index, coord) in coords.enumerated() {
            let tileIndex = coord.y * grid + coord.x
            if tileIndex < mosaic.tiles.count, mosaic.tiles[tileIndex] != nil {
                nonEmpty.append((index: index, coord: coord))
            }
        }
        for (orderIndex, entry) in nonEmpty.enumerated() {
            let coord = entry.coord
            guard let jpeg = mosaic.tiles[coord.y * grid + coord.x] else { continue }
            let total = UInt32(jpeg.count)
            var offset = 0
            while offset < jpeg.count {
                if Task.isCancelled { throw CancellationError() }
                while outboundFrames.count > 32 {
                    try await Task.sleep(for: .milliseconds(40))
                }
                let end = min(offset + chunkSize, jpeg.count)
                let isLastChunk = end == jpeg.count
                let isLastTile = orderIndex + 1 == nonEmpty.count
                let input = MotoBLERasterTileChunkInput()
                input.revision = mosaic.revision
                input.tileX = UInt16(coord.x)
                input.tileY = UInt16(coord.y)
                input.originLatE6 = mosaic.origin.latitudeE6
                input.originLonE6 = mosaic.origin.longitudeE6
                input.pixelsPerMeterX100 = mosaic.pixelsPerMeterX100
                input.offset = UInt32(offset)
                input.totalBytes = total
                input.data = jpeg.subdata(in: offset ..< end)
                var flags = UInt8(motoRasterFlagTileEnd)
                if isLastChunk && isLastTile { flags |= UInt8(motoRasterFlagMosaicEnd) }
                input.flags = flags
                _ = try send(codec.encodeRasterTileChunk(input))
                offset = end
            }
        }
        trace("raster uploaded rev=\(mosaic.revision) tiles=\(nonEmpty.count)")
    }

    /// 与 ble_protocol.hpp kRasterFlag* 对齐（bit0 tileEnd / bit1 reset / bit2 mosaicEnd）。
    private let motoRasterFlagTileEnd: UInt8 = 1 << 0
    private let motoRasterFlagReset: UInt8 = 1 << 1
    private let motoRasterFlagMosaicEnd: UInt8 = 1 << 2

    /// Lane and signal guidance is superseded wholesale, so only the newest
    /// copy is retained while the link is down.
    func sendAheadGuidance(_ guidance: PhoneAheadGuidance) {
        pendingAheadGuidance = guidance
        flushPendingAheadGuidance()
    }

    /// 天气页快照（0x26）：圆屏自己没有天气源，靠手机连上即推 + 15 分钟补一次。
    /// pageEnabled 带首页设置里「天气」的勾选，固件据此把天气页加进或摘出页序，
    /// 所以关掉时也要真的发一条，不能直接 return。
    func sendWeather(_ snapshot: RoundWeatherSnapshot, pageEnabled: Bool) {
        pendingWeather = snapshot
        weatherPageEnabled = pageEnabled
        flushPendingWeather()
    }

    /// 音乐页悬浮歌词样式（0x27）：低频设置项，改动即推，连上时补一份。
    /// 老固件收到未知类型是静默丢弃，所以这里不需要能力位门控。
    func sendLyricStyle(_ style: MotoLyricStyle) {
        pendingLyricStyle = style
        flushPendingLyricStyle()
    }

    /// 车辆信息（0x2F）：手机连 ELM327 盒读到的 PID 快照，圆屏「车辆信息」页
    /// 显示。pageEnabled 带「在圆屏显示车辆信息」的勾选，所以关掉时也要真的
    /// 发一条（flags=0），固件据此把该页摘出页序。
    func sendObd(_ snapshot: RoundObdSnapshot, pageEnabled: Bool) {
        pendingObd = snapshot
        obdPageEnabled = pageEnabled
        flushPendingObd()
    }

    /// Average-speed (区间测速) zone overlay for the round display's classic
    /// zone card. Sent as its own low-frequency message; the newest value is
    /// re-transmitted with every navigation snapshot, so a failed write is
    /// simply dropped and retried by the next snapshot.
    func sendZoneState(
        active: Bool, avgKPH: UInt8, limitKPH: UInt8, progress: UInt8
    ) {
        guard let codec else { return }
        guard protocolReady else { return }
        do {
            let input = MotoBLEZoneStateInput()
            input.active = active
            input.avgKPH = avgKPH
            input.limitKPH = limitKPH
            input.progress = progress
            try send(codec.encodeZoneState(input))
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    // MARK: - 导航扩展消息（0x29 CapabilityExt / 0x2A–0x2D）

    /// 手机侧宣告的扩展位。地图场景（bit2）同样走 0x21 包尾：现在随包发送
    /// 水面/绿地 feature 段（xian-water-v1.sqlite），所以按协议先宣告 bit2。
    /// 前方车道组（bit5）没有手机端数据源——宣告了却发不出内容，只会让固件
    /// 为空通路留缓冲，所以不宣告。
    /// bit6 由手机作为 0x2E 的发送方宣告，同时让固件串口日志能区分新旧 App：
    /// 旧版恒 0x1b，带 OSM 瓦片底图的版本为 0x5b，带水面/绿地为 0x5f。
    private static let phoneCapabilityExtensions: UInt32 =
        MotoBLEProtocolCodec.routeCamerasExtension |
        MotoBLEProtocolCodec.routeLightsExtension |
        MotoBLEProtocolCodec.mapSceneFeaturesExtension |
        MotoBLEProtocolCodec.ghostRouteExtension |
        MotoBLEProtocolCodec.navExtrasExtension |
        MotoBLEProtocolCodec.rasterTilesExtension

    /// 握手完成后手机必须先发 0x29，设备才会回送它自己的扩展位
    /// （ble-navigation-v1.md:525-529：设备绝不主动广播）。
    private func announceCapabilityExtensions(_ codec: MotoBLEProtocolCodec) {
        let input = MotoBLECapabilityExtInput()
        input.extensions = UInt(Self.phoneCapabilityExtensions)
        do {
            try send(codec.encodeCapabilityExt(input))
        } catch {
            trace("capability extension announce failed: \(error.localizedDescription)")
        }
    }

    /// 0x2A：整条替换语义，空数组 = 清空列表。`route_token`/`route_generation` 必须
    /// 与当前 NavigationSnapshot 完全同源且非 0，否则固件整条丢弃
    /// （ble-navigation-v1.md:560）。上限 kMaxRouteCameras = 16，超出按偏移升序截断。
    func sendRouteCameras(routeID: String, routeGeneration: UInt32,
                          cameras: [RouteCamera]) {
        guard protocolReady, let codec, routeGeneration != 0, !routeID.isEmpty else { return }
        guard peerExtensions & MotoBLEProtocolCodec.routeCamerasExtension != 0 else { return }
        let token = codec.routeToken(forRouteID: routeID)
        guard token != 0 else { return }
        let offsetCeiling = MotoBLEProtocolCodec.maximumRouteOffsetMetres
        let kindCeiling = MotoBLEProtocolCodec.maximumCameraKind
        let sorted = cameras
            .filter { $0.routeOffsetM.isFinite && $0.routeOffsetM >= 0
                && $0.routeOffsetM <= offsetCeiling }
            .sorted { $0.routeOffsetM < $1.routeOffsetM }
            .prefix(Int(MotoBLEProtocolCodec.maximumRouteCameras))
        var signature = "\(token):\(routeGeneration):\(sorted.count)"
        let items = sorted.map { camera -> MotoBLECameraItem in
            let kind = camera.kind <= kindCeiling ? camera.kind : kindCeiling
            // 线上 limit_kph 只有 u8，且桥接层对 >255 是拒绝整条而不是静默截断，所以
            // 超界值按「限速未知」发 0：圆屏只画电子眼图标，不画超速红圈。
            let rawLimit = camera.limitKPH ?? 0
            let limit = rawLimit <= 255 ? rawLimit : 0
            signature += "|\(kind):\(limit):\(Int(camera.routeOffsetM)):"
                + "\(camera.location.latitudeDeg.rounded()):"
                + "\(camera.location.longitudeDeg.rounded())"
            let item = MotoBLECameraItem()
            item.kind = kind
            item.limitKPH = limit
            item.routeOffsetM = camera.routeOffsetM
            item.latitudeDeg = camera.location.latitudeDeg
            item.longitudeDeg = camera.location.longitudeDeg
            return item
        }
        guard signature != sentCameraSignature else { return }
        let input = MotoBLERouteCamerasInput()
        input.routeToken = token
        input.routeGeneration = routeGeneration
        input.cameras = items
        do {
            try send(codec.encodeRouteCameras(input))
            sentCameraSignature = signature
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    /// 0x2B：`lightsAhead` 是前方未通过灯的总数，可以大于 `lights` 条数（列表只发
    /// 前方一段），固件行程行的灯数直接用它。上限 kMaxRouteLights = 32。
    func sendRouteLights(routeID: String, routeGeneration: UInt32, ahead: UInt16,
                         lights: [BLERouteLight]) {
        guard protocolReady, let codec, routeGeneration != 0, !routeID.isEmpty else { return }
        guard peerExtensions & MotoBLEProtocolCodec.routeLightsExtension != 0 else { return }
        let token = codec.routeToken(forRouteID: routeID)
        guard token != 0 else { return }
        let offsetCeiling = MotoBLEProtocolCodec.maximumRouteOffsetMetres
        let sorted = lights
            .filter { $0.routeOffsetM.isFinite && $0.routeOffsetM >= 0
                && $0.routeOffsetM <= offsetCeiling }
            .sorted { $0.routeOffsetM < $1.routeOffsetM }
            .prefix(Int(MotoBLEProtocolCodec.maximumRouteLights))
        var signature = "\(token):\(routeGeneration):\(ahead):\(sorted.count)"
        let items = sorted.map { light -> MotoBLERouteLightItem in
            signature += "|\(Int(light.routeOffsetM)):\(light.latitudeDeg.rounded()):"
                + "\(light.longitudeDeg.rounded())"
            let item = MotoBLERouteLightItem()
            item.routeOffsetM = light.routeOffsetM
            item.latitudeDeg = light.latitudeDeg
            item.longitudeDeg = light.longitudeDeg
            return item
        }
        guard signature != sentLightSignature else { return }
        let input = MotoBLERouteLightsInput()
        input.routeToken = token
        input.routeGeneration = routeGeneration
        input.lightsAhead = ahead
        input.lights = items
        do {
            try send(codec.encodeRouteLights(input))
            sentLightSignature = signature
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    /// 按协议上限切块，保持顺序、不重叠、不补点（ble-navigation-v1.md:606-621）。
    /// 单独抽出来是因为接龙关系（`first_point_index` 必须等于前面所有块点数之和）
    /// 错了固件会整条丢弃，而这只能靠纯函数用例守住。
    /// 一条 ghost 在蓝牙上实际允许占的点数。协议上限是 kMaxGhostPointsTotal = 6000
    /// （ble_protocol.hpp:71），但 6000 点等于 47 个分块、上百个 GATT 帧，会直接顶满
    /// `send(frames:)` 的 128 帧队列并把导航快照一起丢在溢出里——ghost 只是「刚才那条
    /// 路线」的参考线，为它牺牲主链路不划算，所以按链路预算再降采样一次。
    private static let maximumGhostPointsToSend = 512

    /// 均匀跨步降采样，首尾点必留（与 OpenStreetMapTileDownloader.simplified 同法）。
    /// 只删点、不增点也不重排，因此接龙关系仍然成立。
    nonisolated static func decimate(
        _ points: [GCJ02Point], to budget: Int
    ) -> [GCJ02Point] {
        guard points.count > budget, budget >= 2 else { return points }
        let step = Double(points.count - 1) / Double(budget - 1)
        var result: [GCJ02Point] = []
        result.reserveCapacity(budget)
        var position = 0.0
        while result.count < budget {
            result.append(points[min(points.count - 1, Int(position.rounded()))])
            position += step
        }
        return result
    }

    nonisolated static func ghostChunks(
        _ polyline: [GCJ02Point], perChunk: Int
    ) -> [[GCJ02Point]] {
        guard perChunk > 0 else { return [polyline] }
        var built: [[GCJ02Point]] = []
        var index = 0
        while index < polyline.count {
            built.append(Array(polyline[index ..< min(index + perChunk, polyline.count)]))
            index += perChunk
        }
        return built
    }

    /// 0x2C：ghost 原路线，逐块原子替换。`token == 0` 或点数不足 2 都按「清掉 ghost」
    /// 发 flags bit0 的空包（原版 `#o`）。分块规则（ble-navigation-v1.md:606-621）：
    /// 每块 ≤ kMaxGhostPointsPerChunk = 128 点、`first_point_index` 严格递增接龙、
    /// 所有块共用同一个 view_origin（取首点）与 ghost_token。
    func sendGhostRoute(token: UInt32, polyline: [GCJ02Point]) {
        guard protocolReady, let codec else { return }
        guard peerExtensions & MotoBLEProtocolCodec.ghostRouteExtension != 0 else { return }
        let usable = polyline.filter {
            $0.latitudeDeg.isFinite && $0.longitudeDeg.isFinite
        }
        let sendable = Self.decimate(usable, to: Self.maximumGhostPointsToSend)
        let clear = token == 0 || sendable.count < 2
        var signature: String
        if clear {
            signature = "clear"
        } else {
            signature = "g\(token):\(sendable.count):"
                + "\(sendable.first!.latitudeDeg.rounded()),\(sendable.first!.longitudeDeg.rounded())"
                + ":\(sendable.last!.latitudeDeg.rounded()),\(sendable.last!.longitudeDeg.rounded())"
        }
        guard signature != sentGhostSignature else { return }
        let origin = sendable.first ?? GCJ02Point(longitudeDeg: 0, latitudeDeg: 0)
        let perChunk = Int(MotoBLEProtocolCodec.maximumGhostPointsPerChunk)
        let chunks: [[GCJ02Point]] = clear ? [] : Self.ghostChunks(sendable,
                                                                   perChunk: perChunk)
        // 一次替换的多块必须整批进队列：中途掉线只发出去前几块，固件会因为
        // total_point_count 凑不齐而丢弃整个 ghost，下一次签名相同又不会重发。
        var frames: [Data] = []
        do {
            if clear {
                let input = MotoBLEGhostRouteInput()
                input.ghostToken = 0
                input.clear = true
                input.chunkIndex = 0
                input.chunkCount = 1
                input.firstPointIndex = 0
                input.totalPointCount = 0
                input.viewOriginLongitudeDeg = 0
                input.viewOriginLatitudeDeg = 0
                input.points = []
                frames = try codec.encodeGhostRoute(input)
            } else {
                for (index, chunk) in chunks.enumerated() {
                    let input = MotoBLEGhostRouteInput()
                    input.ghostToken = token
                    input.clear = false
                    input.chunkIndex = UInt16(clamping: index)
                    input.chunkCount = UInt16(clamping: chunks.count)
                    input.firstPointIndex = UInt16(clamping: index * perChunk)
                    input.totalPointCount = UInt16(clamping: sendable.count)
                    input.viewOriginLongitudeDeg = origin.longitudeDeg
                    input.viewOriginLatitudeDeg = origin.latitudeDeg
                    input.points = chunk.map { point in
                        let value = MotoNavPointValue()
                        value.longitudeDeg = point.longitudeDeg
                        value.latitudeDeg = point.latitudeDeg
                        return value
                    }
                    frames.append(contentsOf: try codec.encodeGhostRoute(input))
                }
            }
        } catch {
            recoverFromTransportError(error.localizedDescription)
            return
        }
        do {
            try send(frames)
            sentGhostSignature = signature
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    /// 0x2D：到达时刻 / 更快路线 / 行程开关。`route_token` 与 `route_generation` 必须
    /// 同为 0 或同为非 0；无路线时 arrival 与 faster 必须为 0（ble_protocol.cpp:1048-1067）。
    /// 固定 16 字节、随路线推进变化，所以按「分钟粒度 + 开关」做签名，避免 10 Hz
    /// 快照把队列挤爆。
    func sendNavExtras(routeID: String, routeGeneration: UInt32, arrivalUnixS: UInt32,
                       fasterMin: UInt8, tripOn: Bool, progressOn: Bool,
                       curveOn: Bool) {
        guard protocolReady, let codec else { return }
        guard peerExtensions & MotoBLEProtocolCodec.navExtrasExtension != 0 else { return }
        let hasRoute = !routeID.isEmpty && routeGeneration != 0
        let token = hasRoute ? codec.routeToken(forRouteID: routeID) : 0
        let generation = token != 0 ? routeGeneration : 0
        let faster = min(fasterMin, MotoBLEProtocolCodec.maximumFasterMin)
        // 手机时钟没同步（或算出的到达时刻早于协议下限）时发 0，让固件退回用
        // NavigationSnapshot 的 remaining_duration_s 现算；发一个不可信的绝对钟点
        // 会被 shared validator 整条拒绝（kMinArrivalUnixS，ble_protocol.hpp:78）。
        let arrival = token != 0 && arrivalUnixS >= MotoBLEProtocolCodec.minimumArrivalUnixS
            ? arrivalUnixS : 0
        let flags: UInt16 = (curveOn ? 1 : 0) | (progressOn ? 2 : 0) | (tripOn ? 4 : 0)
        // 到达时刻按分钟取整进签名：真秒级 ETA 每帧都变，圆屏只渲染到分钟，
        // 跟着秒重发等于白占队列。
        let signature = "\(token):\(generation):\(flags):\(faster):"
            + (arrival == 0 ? "0" : "\(Int(arrival / 60))")
        guard signature != sentExtrasSignature else { return }
        let input = MotoBLENavExtrasInput()
        input.routeToken = token
        input.routeGeneration = generation
        input.flags = flags
        input.arrivalUnixS = arrival
        input.fasterMin = faster
        do {
            try send(codec.encodeNavExtras(input))
            sentExtrasSignature = signature
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    /// 主题设置调色盘：固件落 NVS 后重启仍保留，这里只在保存/连接时下发。
    func sendThemeStyle(theme: Int, reset: Bool, values: ThemeStyleValues) {
        guard protocolReady, let codec else { return }
        let input = MotoBLEThemeStyleInput()
        input.theme = UInt8(clamping: theme)
        input.resetToDefault = reset
        input.speedBorderEnabled = values.speedBorderEnabled && !reset
        input.positionBorderPx = UInt8(clamping: values.positionBorderPx)
        input.speedBorderPx = UInt8(clamping: values.speedBorderPx)
        input.progressArc = UInt32(clamping: max(0, values.progressArc))
        input.roadName = UInt32(clamping: max(0, values.roadName))
        input.route = UInt32(clamping: max(0, values.route))
        input.roadNet = UInt32(clamping: max(0, values.roadNet))
        input.maneuver = UInt32(clamping: max(0, values.maneuver))
        input.remainDistance = UInt32(clamping: max(0, values.remainDistance))
        input.positionMarker = UInt32(clamping: max(0, values.positionMarker))
        input.positionBorder = UInt32(clamping: max(0, values.positionBorder))
        input.speed = UInt32(clamping: max(0, values.speed))
        input.speedBorder = UInt32(clamping: max(0, values.speedBorder))
        input.progressArcPx = UInt8(clamping: values.progressArcPx)
        input.progressBorderPx = UInt8(clamping: values.progressBorderPx)
        input.progressBorder = UInt32(clamping: max(0, values.progressBorder))
        input.maneuverSize = UInt8(clamping: values.maneuverSize)
        input.remainSize = UInt8(clamping: values.remainSize)
        input.timeFormat = UInt8(clamping: values.timeFormat)
        input.timeSize = UInt8(clamping: values.timeSize)
        input.timeColor = UInt32(clamping: max(0, values.timeColor))
        input.progressArcPos = UInt8(clamping: min(4, max(0, values.progressArcPos)))
        input.speedSize = UInt8(clamping: min(200, max(0, values.speedSize)))
        input.roadNameSize = UInt8(clamping: min(200, max(0, values.roadNameSize)))
        input.hideMask = UInt8(clamping: min(255, max(0, values.hideMask)))
        input.arcDotPx = UInt8(clamping: min(24, max(0, values.arcDotPx)))
        input.arcMarginPx = UInt8(clamping: min(40, max(0, values.arcMarginPx)))
        input.arcDotColor = UInt32(clamping: max(0, values.arcDotColor))
        input.mapBlock = UInt32(clamping: max(0, values.mapBlock))
        input.mapPark = UInt32(clamping: max(0, values.mapPark))
        input.mapWater = UInt32(clamping: max(0, values.mapWater))
        input.routeShadow = UInt32(clamping: max(0, values.routeShadow))
        input.remainBorderPx = UInt8(clamping: min(12, max(0, values.remainBorderPx)))
        input.remainBorder = UInt32(clamping: max(0, values.remainBorder))
        input.buildingsMode = UInt8(clamping: min(2, max(0, values.buildingsMode)))
        // 12-25（需求 20）：「路网范围」「支路网范围」已从设置里去掉，这里恒发
        // 完整路网 + 支路 100%，协议字段保留是为了旧固件仍能解析同一包。
        input.networkMode = 0
        input.branchRoadPct = 0
        input.branchRoadExplicit = false
        // v8：极简地图（只画路线 + 沿途路口交叉带）。
        input.mapMinimal = values.mapMinimal ? 1 : 0
        // v9：元素位置微调（下标与 hideMask 位一致）。复位包不需要带偏移，
        // 固件在 reset 标志下会自己清成默认版式，这里照常传全 0 也无害。
        input.elemDx = values.elemDx.map { NSNumber(value: $0) }
        input.elemDy = values.elemDy.map { NSNumber(value: $0) }
        do {
            _ = try send(codec.encodeThemeStyle(input))
        } catch {
            trace("theme style send failed: \(error.localizedDescription)")
        }
    }


    /// 把插件发来的图标 PNG 缩放成 48x48 RGB565+A8（布局与固件
    /// LV_COLOR_FORMAT_RGB565A8 一致：先 RGB 平面再 alpha 平面）。
    static func noticeIconPixels(from png: Data) -> Data? {
        let side = 48
        guard let image = UIImage(data: png), let cg = image.cgImage else {
            return nil
        }
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &rgba,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var pixels = Data(capacity: side * side * 3)
        var alpha = [UInt8](repeating: 0, count: side * side)
        // CGBitmapContext 的缓冲第 0 行就是图像顶行（Quartz 绘制已按此落盘），
        // 逐行再翻转会让圆屏图标上下颠倒。
        for y in 0..<side {
            for x in 0..<side {
                let base = (y * side + x) * 4
                alpha[y * side + x] = rgba[base + 3]
                let value = UInt16(rgba[base] >> 3) << 11
                    | UInt16(rgba[base + 1] >> 2) << 5
                    | UInt16(rgba[base + 2] >> 3)
                pixels.append(UInt8(value & 0xFF))
                pixels.append(UInt8(value >> 8))
            }
        }
        pixels.append(contentsOf: alpha)
        return pixels
    }

    /// CRC32 (IEEE) 用于与插件侧的 icon_crc 比对。
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        return ~crc
    }

    /// 越狱插件截获的系统通知/来电，经 App 转成 PhoneNotification (0x1B)
    /// 发给圆屏。旧固件没有对应能力位，直接忽略。固件支持图标时，先按
    /// PhoneNotificationIcon (0x1C) 分块发图标再发通知本体；插件这次没带
    /// PNG 也要从 NoticeIconLibrary 取到像素，否则圆屏横幅就没有图标。
    func sendPhoneNotification(kind: MotoBLENotificationKind, token: UInt32,
                               eventUnixS: UInt32, app: String, title: String,
                               body: String, iconPNG: Data? = nil,
                               iconCRC: UInt32 = 0) {
        guard let codec, protocolReady else { return }
        guard peerCapabilities & MotoBLEProtocolCodec.phoneNotificationCapability != 0 else {
            return
        }
        do {
            if kind != MotoBLENotificationKind.clear,
               peerCapabilities & MotoBLEProtocolCodec.noticeIconCapability != 0,
               let pixels = NoticeIconLibrary.pixels(app: app, png: iconPNG,
                                                     crc: iconCRC) {
                let total = UInt32(pixels.count)
                let chunkSize = 2_304
                var offset = 0
                while offset < pixels.count {
                    let end = min(offset + chunkSize, pixels.count)
                    let frames = try codec.encodeNoticeIconChunk(
                        withToken: token,
                        offset: UInt32(offset),
                        totalBytes: total,
                        data: pixels.subdata(in: offset..<end)
                    )
                    _ = try send(frames)
                    offset = end
                }
            }
            let input = MotoBLEPhoneNotificationInput()
            input.kind = kind
            input.token = token
            input.eventUnixS = eventUnixS
            input.app = app
            input.title = title
            input.body = body
            try send(codec.encodePhoneNotification(input))
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    /// 协议 kind=4：让圆屏立即删掉当前横幅，并清空通知页保留的最近几条消息。
    /// 固件只支持整体清空，没有按条删除。
    func sendNotificationClear() {
        let now = UInt32(Date().timeIntervalSince1970)
        sendPhoneNotification(kind: MotoBLENotificationKind.clear, token: now,
                              eventUnixS: now, app: "", title: "", body: "")
    }

    /// Demo-only synthetic junction guidance. The built-in ride has no AMap
    /// lane feed, so it mirrors the firmware demo: three lanes with the lane
    /// matching the next turn recommended, plus a red/green lamp inside 160 m.
    func sendDemoAheadGuidance(for state: MotoNavCoreSnapshot) {
        guard let codec else { return }
        let token = codec.routeToken(forRouteID: state.routeID)
        let isNavigating = state.stateName == "navigating"
        let hasManeuver = state.hasNextManeuver && state.distanceToManeuverM > 0
        guard isNavigating, hasManeuver else {
            clearDemoAheadGuidance()
            return
        }

        let demo = Self.demoLanes(for: state.maneuverTypeName)
        var guidance = PhoneAheadGuidance(
            routeToken: token,
            routeGeneration: state.routeGeneration,
            laneTurns: demo.turns,
            recommendedLaneMask: demo.recommended
        )
        if state.distanceToManeuverM <= 160 {
            // 14 s cycle, 8 s red then 6 s green, matching the device demo.
            let phase = Int(state.nowMs % 14_000)
            let red = phase < 8_000
            let half = red ? phase : phase - 8_000
            guidance.signalState = red ? 1 : 3
            guidance.signalCountdownSeconds =
                UInt8(max(1, (8_000 - half + 999) / 1_000))
            guidance.signalDistanceMeters =
                UInt16(clamping: Int(state.distanceToManeuverM.rounded()))
        }
        lastDemoAheadGuidance = guidance
        sendAheadGuidance(guidance)
    }

    /// Removes the synthetic overlay when the demo stops. Real phone guidance
    /// is untouched because the device clears it on route generation changes.
    func clearDemoAheadGuidance() {
        guard var guidance = lastDemoAheadGuidance else { return }
        lastDemoAheadGuidance = nil
        guidance.laneTurns = []
        guidance.recommendedLaneMask = 0
        guidance.signalState = 0
        guidance.signalCountdownSeconds = 0
        guidance.signalDistanceMeters = 0
        sendAheadGuidance(guidance)
    }

    private static func demoLanes(
        for maneuverType: String
    ) -> (turns: [UInt8], recommended: UInt8) {
        // 1 left, 3 straight, 5 right, matching the shared LaneTurn table.
        let lanes: [UInt8] = [1, 2, 3, 4, 5]
        if maneuverType.contains("left") || maneuverType.contains("uturn") {
            return (lanes, 0x01)
        }
        if maneuverType.contains("right") || maneuverType == "exit" ||
            maneuverType == "roundabout" {
            return (lanes, 0x10)
        }
        return (lanes, 0x04)
    }

    private func startScan() {
        guard central.state == .poweredOn else {
            trace("scan skipped; central=\(central.state.rawValue)")
            return
        }
        trace("scan start (ble)")
        snapshot.connection = .scanning
        trace("scan state applied")
        central.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        trace("scan request returned")
    }

    private func connectKnownPeripheralOrScan() {
        guard shouldMaintainConnection, !transportTeardownInProgress else { return }
        if let peripheral {
            if peripheral.state == .connecting {
                if connectionTimeoutTask == nil {
                    scheduleConnectionTimeout(for: peripheral)
                }
                return
            }
            if peripheral.state == .connected {
                beginGattSetup(for: peripheral)
                return
            }
        }
        if requiresFreshDiscovery {
            startScan()
            return
        }
        if let rawIdentifier = UserDefaults.standard.string(forKey: Self.knownPeripheralKey),
           let identifier = UUID(uuidString: rawIdentifier),
           let known = central.retrievePeripherals(withIdentifiers: [identifier]).first
        {
            attachAndConnect(known)
            return
        }
        if let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID]).first {
            attachAndConnect(connected)
            return
        }
        startScan()
    }

    private func attachAndConnect(_ peripheral: CBPeripheral) {
        guard shouldMaintainConnection, !transportTeardownInProgress else { return }
        requiresFreshDiscovery = false
        central.stopScan()
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        self.peripheral = peripheral
        peripheral.delegate = self
        snapshot.connection = .connecting(name: peripheral.name ?? "roundDisplay")
        if peripheral.state == .connected {
            peripheral.discoverServices([Self.serviceUUID])
        } else {
            central.connect(peripheral)
            scheduleConnectionTimeout(for: peripheral)
        }
    }

    private func scheduleConnectionTimeout(for candidate: CBPeripheral) {
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = Task { @MainActor [weak self, weak candidate] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled,
                  let self,
                  let candidate,
                  self.shouldMaintainConnection,
                  candidate === self.peripheral,
                  candidate.state != .connected
            else { return }

            // A stale retrievePeripherals result can otherwise remain pending
            // indefinitely and prevent discovery of a replacement device.
            // 但 Wi-Fi 通道下这条 BLE 超时不算故障：圆屏此时根本没跑蓝牙固件，
            // 误判会把刚完成的 Wi-Fi 握手清掉（日志里表现为切过去 3 秒就回退）。
            if self.wifiMirrorEnabled && self.wifiNavSender.isConnected { return }
            UserDefaults.standard.removeObject(forKey: Self.knownPeripheralKey)
            self.recoverFromTransportError("连接设备超时，正在重新扫描")
        }
    }

    /// State restoration can return an already-connected CBPeripheral while
    /// CBCentralManager is still `.unknown`. Starting discovery from
    /// `willRestoreState` is unreliable: CoreBluetooth may never deliver the
    /// discovery callback, and the old code then remained in Connecting
    /// forever. This entry point is only called after the central is powered on
    /// and can also resume from CoreBluetooth's restored GATT cache.
    private func beginGattSetup(for candidate: CBPeripheral) {
        guard shouldMaintainConnection,
              !transportTeardownInProgress,
              central.state == .poweredOn,
              candidate === peripheral,
              candidate.state == .connected,
              codec == nil,
              !gattSetupInProgress
        else { return }

        gattSetupInProgress = true
        scheduleGattSetupTimeout(for: candidate)

        if let service = candidate.services?.first(where: { $0.uuid == Self.serviceUUID }) {
            if hasRequiredCharacteristics(service) {
                configureCharacteristics(from: service, on: candidate)
            } else {
                trace("using restored navigation service; rediscovering characteristics")
                candidate.discoverCharacteristics(
                    [Self.phoneToDeviceUUID, Self.deviceToPhoneUUID],
                    for: service
                )
            }
        } else {
            trace("discovering navigation service")
            candidate.discoverServices([Self.serviceUUID])
        }
    }

    private func scheduleGattSetupTimeout(for candidate: CBPeripheral) {
        gattSetupTimeoutTask?.cancel()
        gattSetupTimeoutTask = Task { @MainActor [weak self, weak candidate] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled,
                  let self,
                  let candidate,
                  candidate === self.peripheral,
                  self.shouldMaintainConnection,
                  self.codec == nil
            else { return }
            self.recoverFromTransportError("恢复圆屏服务超时，正在重新连接")
        }
    }

    private func hasRequiredCharacteristics(_ service: CBService) -> Bool {
        let characteristics = service.characteristics ?? []
        return characteristics.contains(where: { $0.uuid == Self.phoneToDeviceUUID }) &&
            characteristics.contains(where: { $0.uuid == Self.deviceToPhoneUUID })
    }

    private func configureCharacteristics(
        from service: CBService,
        on candidate: CBPeripheral
    ) {
        guard shouldMaintainConnection,
              candidate === peripheral,
              service.uuid == Self.serviceUUID
        else { return }

        let characteristics = service.characteristics ?? []
        guard let rx = characteristics.first(where: { $0.uuid == Self.phoneToDeviceUUID }),
              rx.properties.contains(.writeWithoutResponse) || rx.properties.contains(.write),
              let tx = characteristics.first(where: { $0.uuid == Self.deviceToPhoneUUID }),
              tx.properties.contains(.notify)
        else {
            recoverFromTransportError("设备 BLE 特征或权限与 v1 不匹配")
            return
        }

        phoneToDeviceCharacteristic = rx
        deviceToPhoneCharacteristic = tx
        trace("characteristics ready; rx=\(rx.properties.rawValue) tx=\(tx.properties.rawValue) notifying=\(tx.isNotifying)")

        if tx.isNotifying {
            finishProtocolSetup(for: candidate)
        } else {
            candidate.setNotifyValue(true, for: tx)
        }
    }

    /// Wi-Fi 与 BLE 共用同一套 v1 握手。差别只在最外层承载：这里固定使用
    /// 512 字节协议帧，不需要 GATT MTU 协商，也不需要 CoreBluetooth 特征。
    private func beginWiFiProtocolSetup() {
        guard wifiMirrorEnabled, wifiNavSender.isConnected else { return }
        clearProtocolState()
        let maximumFrameSize = 512
        let codec = MotoBLEProtocolCodec(maximumFrameSize: UInt(maximumFrameSize))
        self.codec = codec
        sessionID = Self.makeSessionID()
        heartbeatClock.begin(sessionID: sessionID, nowMs: Self.monotonicMs())
        trace("starting Wi-Fi v1 handshake; session=\(sessionID)")
        do {
            var handshake = BLEHandshakeGate(localMaximumFrameSize: maximumFrameSize)
            try handshake.begin(sessionID: sessionID)
            self.handshake = handshake
            try sendHandshakeFrame(for: .awaitingInitialDeviceReady, codec: codec)
            scheduleHandshakeTimeout(for: .awaitingInitialDeviceReady)
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func finishProtocolSetup(for peripheral: CBPeripheral) {
        guard codec == nil,
              !protocolReady,
              let rx = phoneToDeviceCharacteristic,
              deviceToPhoneCharacteristic?.isNotifying == true
        else { return }
        gattSetupTimeoutTask?.cancel()
        gattSetupTimeoutTask = nil
        gattSetupInProgress = false
        let writeType: CBCharacteristicWriteType = rx.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        let maximum = peripheral.maximumWriteValueLength(for: writeType)
        let localMaximumFrameSize = max(
            BLEHandshakeGate.minimumFrameSize,
            min(BLEHandshakeGate.maximumFrameSize, maximum)
        )
        let codec = MotoBLEProtocolCodec(
            maximumFrameSize: UInt(localMaximumFrameSize)
        )
        self.codec = codec
        sessionID = Self.makeSessionID()
        heartbeatClock.begin(sessionID: sessionID, nowMs: Self.monotonicMs())
        trace("starting v1 handshake; session=\(sessionID) frame=\(localMaximumFrameSize) notify=\(deviceToPhoneCharacteristic?.isNotifying == true)")
        do {
            #if DEBUG
            try BLEProtocolGoldenCheck.verify(codec: codec)
            #endif
            var handshake = BLEHandshakeGate(
                localMaximumFrameSize: localMaximumFrameSize
            )
            try handshake.begin(sessionID: sessionID)
            self.handshake = handshake
            try sendHandshakeFrame(for: .awaitingInitialDeviceReady, codec: codec)
            scheduleHandshakeTimeout(for: .awaitingInitialDeviceReady)
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func acceptDeviceReady(_ value: MotoBLEConnectionStatus, fromWiFi: Bool) {
        guard var handshake, let codec else {
            recoverFromTransportError("设备在握手开始前发送了状态")
            return
        }

        let status = BLEDeviceHandshakeStatus(
            role: value.role,
            state: value.state,
            minimumVersion: value.minimumVersion,
            maximumVersion: value.maximumVersion,
            capabilities: value.capabilities,
            sessionID: value.sessionID,
            maximumFrameSize: value.maximumFrameSize,
            heartbeatIntervalMs: value.heartbeatIntervalMs
        )

        do {
            let transition = try handshake.acceptDeviceReady(status)
            self.handshake = handshake
            switch transition {
            case let .sendPhoneReady(maximumFrameSize):
                trace("received initial Device Ready; negotiated frame=\(maximumFrameSize)")
                codec.setMaximumFrameSize(UInt(maximumFrameSize))
                try sendHandshakeFrame(for: .awaitingFinalDeviceReady, codec: codec)
                scheduleHandshakeTimeout(for: .awaitingFinalDeviceReady)

            case let .protocolReady(maximumFrameSize):
                trace("received final Device Ready; protocol ready frame=\(maximumFrameSize)")
                codec.setMaximumFrameSize(UInt(maximumFrameSize))
                handshakeTask?.cancel()
                handshakeTask = nil
                protocolReady = true
                wifiSetupFailures = 0
                // 蓝牙能完成握手就说明圆屏此刻跑的是蓝牙固件：把 App 侧的画面
                // 通道纠正回来，圆屏切 Wi-Fi 失败自动回退时界面不会一直挂着
                // Wi-Fi 状态。
                if !fromWiFi, wifiMirrorEnabled {
                    trace("BLE ready; correcting transport preference to Bluetooth")
                    wifiMirrorEnabled = false
                    UserDefaults.standard.set(false, forKey: "rounddisplay.WiFiMirror")
                    wifiNavSender.stop()
                    onTransportModeCorrection?()
                }
                peerCapabilities = value.capabilities
                // T3 扩展位另起一个 u32，必须先由手机宣告才拿得到设备应答
                // （ble-navigation-v1.md:525-529）。每次重连都重新协商：固件升级可能
                // 新增通路，沿用上一会话的位会让 App 以为某条消息能发。
                peerExtensions = 0
                sentCameraSignature = nil
                sentLightSignature = nil
                sentGhostSignature = nil
                sentExtrasSignature = nil
                announceCapabilityExtensions(codec)
                // Send at most a few fragments of artwork ahead of navigation.
                artworkRowsPerChunk = max(1, min(8, (Int(maximumFrameSize) - 12) * 3 / (RoundDisplayArtwork.side * 2)))
                // A physical connection is not healthy until service discovery,
                // subscription and the full application handshake all succeed.
                // Keeping the attempt count until here gives repeated GATT or
                // handshake failures a real exponential backoff.
                reconnectAttempt = 0
                reconnectDueAtMs = 0
                deviceHeartbeatTimeoutMs = handshake.deviceLivenessTimeoutMs
                snapshot.supportsDisplaySettings = peerCapabilities & MotoBLEProtocolCodec.displaySettingsCapability != 0
                snapshot.supportsNavigationStyle = peerCapabilities & MotoBLEProtocolCodec.navigationStyleCapability != 0
                snapshot.supportsBootLogo = peerCapabilities & MotoBLEProtocolCodec.bootLogoCapability != 0
                snapshot.supportsBootImage = peerCapabilities & MotoBLEProtocolCodec.bootImageCapability != 0
                snapshot.supportsDisplayCalibration =
                    peerCapabilities & MotoBLEProtocolCodec.displayCalibrationCapability != 0
                snapshot.supportsDeviceReboot =
                    peerCapabilities & MotoBLEProtocolCodec.deviceRebootCapability != 0
                snapshot.supportsDisplayClock =
                    peerCapabilities & MotoBLEProtocolCodec.deviceClockCapability != 0
                snapshot.supportsSpeedStyle =
                    peerCapabilities & MotoBLEProtocolCodec.speedStyleCapability != 0
                snapshot.supportsNoticeHold =
                    peerCapabilities & MotoBLEProtocolCodec.noticeHoldCapability != 0
                snapshot.supportsDisplayPageOrder = peerCapabilities & Self.displayPageOrderCapability != 0
                snapshot.supportsActionCamera = peerCapabilities & MotoBLEProtocolCodec.actionCameraCapability != 0
                snapshot.supportsNotificationPage =
                    peerCapabilities & MotoBLEProtocolCodec.notificationPageCapability != 0
                snapshot.supportsGtaTheme =
                    peerCapabilities & MotoBLEProtocolCodec.navigationThemeGtaCapability != 0
                snapshot.supportsCarousel =
                    peerCapabilities & MotoBLEProtocolCodec.carouselCapability != 0
                snapshot.supportsThemeBackground =
                    peerCapabilities & MotoBLEProtocolCodec.themeBackgroundCapability != 0
                snapshot.supportsNavFrameMirror =
                    peerCapabilities & MotoBLEProtocolCodec.navFrameMirrorCapability != 0
                snapshot.supportsDeviceSettings =
                    peerCapabilities & MotoBLEProtocolCodec.deviceSettingsCapability != 0
                snapshot.supportsSettingsPage =
                    peerCapabilities & MotoBLEProtocolCodec.settingsPageCapability != 0
                snapshot.connection = .connected(
                    name: peripheral?.name ?? "roundDisplay"
                )
                snapshot.negotiatedProtocol = "V1"
                lastValidDeviceFrameAtMs = Self.monotonicMs()
                // Re-send the saved display preferences on every (re)connect so
                // a firmware update, which adds capabilities, picks them up.
                displaySettingsPending = true
                flushDisplaySettings()
                faceSettingsPending = true
                flushFaceSettings()
                startHeartbeat()
                // 投屏优先补发；核心快照此时会被 mirrorGuidanceActive 抑制，
                // 只暂存，等插件发来 inactive 帧再恢复。
                if pendingMirrorState != nil {
                    scheduleNavigationTransmit()
                }
                if let pendingNavigationState {
                    sendNavigationSnapshot(pendingNavigationState)
                }
                flushPendingMediaState()
                flushActionCameraState()
                flushPendingMapScene()
                flushPendingAheadGuidance()
                flushPendingWeather()
                flushPendingLyricStyle()
                flushPendingObd()
            }
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func scheduleHandshakeTimeout(for expectedStage: BLEHandshakeStage) {
        handshakeTask?.cancel()
        handshakeTask = Task { @MainActor [weak self] in
            // Notification delivery and write-without-response may briefly be
            // delayed while iOS restores encryption/CCCD state. Re-send the
            // idempotent session frame before tearing down a healthy radio
            // link. The ESP32 answers both Starting and Ready repeatedly.
            for attempt in 1 ... 5 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self.handshake?.stage == expectedStage,
                      !self.protocolReady,
                      let codec = self.codec
                else { return }
                do {
                    self.trace("retrying handshake stage=\(expectedStage) attempt=\(attempt)")
                    try self.sendHandshakeFrame(for: expectedStage, codec: codec)
                } catch {
                    self.recoverFromTransportError(error.localizedDescription)
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled,
                  let self,
                  self.handshake?.stage == expectedStage,
                  !self.protocolReady
            else { return }
            self.recoverFromTransportError("BLE v1 握手超时，正在重新连接")
        }
    }

    private func sendHandshakeFrame(
        for stage: BLEHandshakeStage,
        codec: MotoBLEProtocolCodec
    ) throws {
        let frames: [Data]
        switch stage {
        case .awaitingInitialDeviceReady:
            frames = try codec.encodePhoneStarting(withSessionID: sessionID)
        case .awaitingFinalDeviceReady:
            frames = try codec.encodePhoneReady(withSessionID: sessionID)
        case .idle, .ready:
            return
        }

        // ConnectionStatus is a single short frame. Prefer an acknowledged
        // GATT write here: canSendWriteWithoutResponse can remain false during
        // CoreBluetooth restoration without issuing its readiness callback,
        // which previously left every handshake frame queued forever.
        if wifiMirrorEnabled, wifiNavSender.isConnected {
            try send(frames)
            return
        }
        if frames.count == 1,
           let peripheral,
           let characteristic = phoneToDeviceCharacteristic,
           characteristic.properties.contains(.write),
           !writeWithResponseInFlight
        {
            writeWithResponseInFlight = true
            peripheral.writeValue(frames[0], for: characteristic, type: .withResponse)
            trace("sent reliable handshake frame stage=\(stage) bytes=\(frames[0].count)")
            return
        }
        try send(frames)
    }

    private func clearProtocolState() {
        gattSetupTimeoutTask?.cancel()
        gattSetupTimeoutTask = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        heartbeatClock.reset()
        navigationTransmitTask?.cancel()
        navigationTransmitTask = nil
        lastNavigationTransmitAtMs = 0
        lastTransmittedHeadingDeg = nil
        lastRouteGeometrySignature = nil
        artworkTask?.cancel()
        artworkTask = nil
        artworkRow = 0
        lastMediaLyricsSignature = nil
        lastMediaLyricsSentAtMs = 0
        mapSceneDelivery = BLEMapSceneDelivery()
        mapSceneFinalFrame = nil
        pendingAheadGuidance = nil
        pendingWeather = nil
        pendingLyricStyle = nil
        pendingObd = nil
        phoneToDeviceCharacteristic = nil
        deviceToPhoneCharacteristic = nil
        codec = nil
        handshake = nil
        protocolReady = false
        peerCapabilities = 0
        peerExtensions = 0
        sentCameraSignature = nil
        sentLightSignature = nil
        sentGhostSignature = nil
        sentExtrasSignature = nil
        lastValidDeviceFrameAtMs = 0
        deviceHeartbeatTimeoutMs = 5_000
        outboundFrames.removeAll()
        writeWithResponseInFlight = false
        commandIDBySequence.removeAll()
        commandStatusByID.removeAll()
        receivedCommandOrder.removeAll()
        gattSetupInProgress = false
        snapshot.negotiatedProtocol = "--"
        snapshot.supportsDisplaySettings = false
        snapshot.supportsNoticeHold = false
        displaySettingsPending = true
        displayRebootPending = false
        faceSettingsPending = true
        snapshot.supportsDisplayPageOrder = false
        snapshot.supportsActionCamera = false
        snapshot.supportsNotificationPage = false
        snapshot.supportsGtaTheme = false
        snapshot.supportsCarousel = false
        snapshot.supportsThemeBackground = false
        snapshot.supportsNavFrameMirror = false
        snapshot.supportsDeviceSettings = false
        navFrameTask?.cancel()
        navFrameTask = nil
        pendingNavFrame = nil
        navReferenceFrame = nil
        navReferenceFrameID = 0
        navLastKeyframeAtMs = 0
        sentCameraState = nil
        snapshot.lastCommandID = nil
    }

    /// GATT discovery, subscription and write failures cannot recover while the
    /// peripheral remains connected. Keep the failed object until CoreBluetooth
    /// confirms teardown, then didDisconnect/didFail enters the backoff path.
    /// A bounded fallback replaces the manager if that callback never arrives.
    private func recoverFromTransportError(_ message: String) {
        if wifiMirrorEnabled, wifiNavSender.isConnected {
            trace("Wi-Fi protocol recovery: \(message)")
            clearProtocolState()
            // 不能在这里 stop+start：停止会立刻触发 onLinkChange(false)，
            // 重新启动又触发 onLinkChange(true) 再次握手，一旦握手持续失败
            // 就是无限循环，主线程被拖死、App 被系统杀掉（闪退）。
            // 改为带退避的延迟重试，并且限制次数，之后只等链路事件驱动。
            wifiSetupFailures += 1
            guard wifiSetupFailures <= 6 else {
                trace("Wi-Fi handshake keeps failing; waiting for a link change")
                return
            }
            let delay = min(8.0, Double(wifiSetupFailures) * 1.5)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, self.wifiMirrorEnabled,
                      self.wifiNavSender.isConnected,
                      !self.protocolReady
                else { return }
                self.beginWiFiProtocolSetup()
            }
            return
        }
        guard !transportTeardownInProgress else { return }
        trace("transport recovery: \(message)")
        let failedPeripheral = peripheral
        central.stopScan()
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        clearProtocolState()

        // A late delegate callback can arrive after a user-requested disconnect.
        // It must not replace Idle with Failed or restart the connection loop.
        guard shouldMaintainConnection else {
            cancelTransportTeardown()
            failedPeripheral?.delegate = nil
            peripheral = nil
            snapshot.connection = .idle
            return
        }
        snapshot.connection = .failed(message: message)

        if let failedPeripheral,
           failedPeripheral.state != .disconnected
        {
            startTransportTeardownTimeout()
            central.cancelPeripheralConnection(failedPeripheral)
            return
        }
        cancelTransportTeardown()
        failedPeripheral?.delegate = nil
        peripheral = nil
        scheduleReconnect()
    }

    private func cancelTransportTeardown() {
        transportTeardownTask?.cancel()
        transportTeardownTask = nil
        transportTeardown.cancel()
    }

    private func startTransportTeardownTimeout() {
        guard let generation = transportTeardown.begin() else { return }
        transportTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(BLETransportTeardown.timeoutMs))
            guard !Task.isCancelled, let self,
                  self.shouldMaintainConnection,
                  self.transportTeardown.consumeTimeout(generation: generation)
            else { return }
            self.transportTeardownTask = nil
            self.trace("transport teardown timed out; replacing central and scanning afresh")
            // Reattaching the same cached peripheral would let a delayed old
            // disconnect callback tear down its new link. A new manager and
            // identity checks on its delegates isolate those old callbacks.
            self.peripheral?.delegate = nil
            self.peripheral = nil
            self.central.delegate = nil
            self.requiresFreshDiscovery = true
            self.allowsStateRestoration = false
            self.central = CBCentralManager(delegate: self, queue: .main)
            self.scheduleReconnect()
        }
    }

    @discardableResult
    private func send(_ frames: [Data]) throws -> Bool {
        if wifiMirrorEnabled, wifiNavSender.isConnected {
            wifiNavSender.sendProtocolFrames(frames)
            return false
        }
        guard phoneToDeviceCharacteristic != nil else { return false }
        var resetQueuedFrames = false
        if outboundFrames.count + frames.count > 128 {
            // Preserve the newest complete snapshot rather than growing without
            // bound while iOS waits for CoreBluetooth backpressure to clear.
            outboundFrames.removeAll(keepingCapacity: true)
            // A queued geometry frame may have been discarded. Force the next
            // coalesced navigation send to restore a complete route before we
            // resume snapshot-only updates.
            lastRouteGeometrySignature = nil
            lastMediaLyricsSignature = nil
            lastMediaLyricsSentAtMs = 0
            // 扩展消息同样是「整条替换」语义，被丢掉的半截 ghost 会让固件按
            // total_point_count 凑不齐而整条丢弃，所以签名一起作废，下一帧重发。
            sentCameraSignature = nil
            sentLightSignature = nil
            sentGhostSignature = nil
            sentExtrasSignature = nil
            artworkRow = 0
            scheduleArtworkIfNeeded()
            mapSceneDelivery.queueWasDiscarded()
            mapSceneFinalFrame = nil
            sentCameraState = nil
            displaySettingsPending = true
            faceSettingsPending = true
            resetQueuedFrames = true
        }
        outboundFrames.append(contentsOf: frames)
        flushWrites()
        return resetQueuedFrames
    }

    private func scheduleNavigationTransmit() {
        guard protocolReady,
              codec != nil,
              pendingNavigationState != nil || pendingMirrorState != nil
        else { return }

        let now = Self.monotonicMs()
        // The terminal only rotates the map for a phone turn once this snapshot
        // lands, so a deliberate turn is worth skipping the merge window for.
        // The floor keeps a sustained spin on the handlebar from turning the
        // snapshot channel into a 30 Hz firehose and starving map transfers.
        if let state = pendingNavigationState, headingJumped(state),
           now >= lastNavigationTransmitAtMs &+ Self.headingBypassFloorMs {
            navigationTransmitTask?.cancel()
            navigationTransmitTask = nil
            flushPendingNavigationState()
            return
        }

        guard navigationTransmitTask == nil else { return }

        let nextAllowed = lastNavigationTransmitAtMs &+
            Self.navigationTransmitIntervalMs
        if lastNavigationTransmitAtMs == 0 || now >= nextAllowed {
            flushPendingNavigationState()
            return
        }

        let delayMs = nextAllowed - now
        navigationTransmitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            self.navigationTransmitTask = nil
            self.flushPendingNavigationState()
        }
    }

    private func headingJumped(_ state: MotoNavCoreSnapshot) -> Bool {
        guard let previous = lastTransmittedHeadingDeg,
              state.headingDeg.isFinite
        else { return false }
        let raw = (state.headingDeg - previous)
            .truncatingRemainder(dividingBy: 360)
        let delta = abs((raw + 540).truncatingRemainder(dividingBy: 360) - 180)
        return delta >= Self.headingBypassDeltaDeg
    }

    private func flushPendingNavigationState() {
        guard protocolReady,
              let codec
        else { return }

        // 投屏帧优先：插件数据比 App 内导航更新，先把它送出去。
        if let mirror = pendingMirrorState {
            pendingMirrorState = nil
            do {
                let input = mirror.active
                    ? makeMirrorSnapshotInput(mirror)
                    : Self.makeIdleMirrorSnapshotInput()
                let frames = try BLEOutboundBatch.encodeNavigation(
                    geometryRequired: false,
                    encodeGeometry: { [] },
                    encodeSnapshot: {
                        try codec.encodeNavigationSnapshot(input)
                    }
                )
                try send(frames)
                // 投屏没有路线轮廓，队列被重置后也没有几何要补。
                lastRouteGeometrySignature = nil
                lastNavigationTransmitAtMs = Self.monotonicMs()
            } catch {
                // 保留最新投屏帧，等下一次握手完成再发。
                if pendingMirrorState == nil {
                    pendingMirrorState = mirror
                }
                recoverFromTransportError(error.localizedDescription)
                return
            }
            if !mirror.active, pendingNavigationState != nil {
                // 投屏刚结束：把最新的 App 内快照补回去，圆屏才不会停在 idle。
                scheduleNavigationTransmit()
            }
            return
        }

        // 投屏进行中，核心快照一律只暂存。
        guard !mirrorGuidanceActive,
              let state = pendingNavigationState
        else { return }

        // Take the newest immutable NavCore snapshot. Any update published
        // while encoding runs will become the next coalesced transmission.
        pendingNavigationState = nil
        let geometrySignature = Self.routeGeometrySignature(for: state)
        do {
            // NavigationSnapshot is at most 211 bytes in v1, hence at most two
            // 182-byte GATT values. Use that conservative upper bound before
            // touching the stateful codec so queue-reset recovery does not
            // require encoding the snapshot first and consuming its sequence.
            let geometryRequired = BLEOutboundBatch.requiresGeometry(
                hasGeometry: geometrySignature != nil,
                geometryChanged: geometrySignature != lastRouteGeometrySignature,
                pendingFrameCount: outboundFrames.count,
                snapshotFrameCount: 2
            )
            let frames = try BLEOutboundBatch.encodeNavigation(
                geometryRequired: geometryRequired,
                encodeGeometry: { try codec.encodeRouteGeometry(from: state) },
                encodeSnapshot: {
                    try codec.encodeNavigationSnapshot(
                        makeSnapshotInput(state, codec: codec)
                    )
                }
            )
            let didResetQueue = try send(frames)
            if geometrySignature == nil || geometryRequired || !didResetQueue {
                lastRouteGeometrySignature = geometrySignature
            } else {
                // Defensive fallback if batching rules change: never claim a
                // geometry survived a queue reset unless it was in this batch.
                lastRouteGeometrySignature = nil
            }
            lastNavigationTransmitAtMs = Self.monotonicMs()
            lastTransmittedHeadingDeg = state.headingDeg
            flushPendingMapScene()
        } catch {
            // Preserve the newest state for the next protocol-ready session.
            if pendingNavigationState == nil {
                pendingNavigationState = state
            }
            recoverFromTransportError(error.localizedDescription)
            return
        }

        if pendingNavigationState != nil {
            scheduleNavigationTransmit()
        }
    }

    private func flushPendingMediaState() {
        guard protocolReady,
              let codec,
              let state = pendingMediaState
        else { return }

        do {
            try send(codec.encodeMediaState(makeMediaStateInput(state)))
        } catch {
            // Keep the immutable latest state for the next healthy session.
            recoverFromTransportError(error.localizedDescription)
            return
        }

        // 歌词是装饰性数据：任何编码/发送失败都只跳过这一帧，绝不能走
        // transport 恢复流程，否则一首长歌词会把整条 BLE 会话拖垮，圆屏
        // 永远停在歌名/作者。
        if state.connected, state.trackToken != 0 {
            let signature = "\(state.trackToken)\u{1f}\(state.previousLyric)\u{1f}\(state.currentLyric)\u{1f}\(state.nextLyric)"
            let now = Self.monotonicMs()
            let changed = signature != lastMediaLyricsSignature
            // 无响应写仍可能被控制器丢弃；每 3 秒补发当前三行，避免一次
            // 丢包后圆屏长期停在歌名/作者。正常歌词变化仍立即发送。
            if changed || lastMediaLyricsSentAtMs == 0 ||
                now - lastMediaLyricsSentAtMs >= 3_000 {
                do {
                    try send(codec.encodeMediaLyrics(makeMediaLyricsInput(state)))
                    lastMediaLyricsSignature = signature
                    lastMediaLyricsSentAtMs = now
                    if changed {
                        Diag.log("lyrics send track=\(state.trackToken) currentLen=\(state.currentLyric.count)")
                    }
                } catch {
                    lastMediaLyricsSignature = nil
                    lastMediaLyricsSentAtMs = 0
                    Diag.log("lyrics encode skipped: \(error.localizedDescription)")
                }
            }
        } else {
            lastMediaLyricsSignature = nil
            lastMediaLyricsSentAtMs = 0
        }
        scheduleArtworkIfNeeded()
    }

    private func scheduleArtworkIfNeeded() {
        guard protocolReady, peerCapabilities & MotoBLEProtocolCodec.mediaArtworkCapability != 0,
              let state = pendingMediaState, state.connected, state.trackToken != 0,
              artworkRow < RoundDisplayArtwork.side, artworkTask == nil else { return }
        artworkTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.artworkTask = nil
            self.sendNextArtworkRows()
        }
    }

    private func sendNextArtworkRows() {
        guard protocolReady, let codec, let state = pendingMediaState, state.connected,
              state.trackToken != 0, artworkRow < RoundDisplayArtwork.side else { return }
        defer { scheduleArtworkIfNeeded() }
        guard outboundFrames.count < 5 else { return }
        let side = RoundDisplayArtwork.side
        let stride = side * 2
        let next = min(side, artworkRow + artworkRowsPerChunk)
        let pixels: Data
        if let cover = state.artworkRGB565, cover.count == side * stride {
            pixels = cover.subdata(in: artworkRow * stride ..< next * stride)
        } else {
            pixels = Data()
        }
        do {
            let frames = try codec.encodeArtwork(forTrack: state.trackToken,
                                                 firstRow: pixels.isEmpty ? 0 : UInt8(artworkRow),
                                                 pixels: pixels)
            try send(frames)
            artworkRow = pixels.isEmpty ? side : next
        } catch {
            // An optional picture must not interrupt the navigation session.
            artworkRow = side
            trace("Skipping media artwork: \(error.localizedDescription)")
        }
    }

    private func flushActionCameraState() {
        guard protocolReady, snapshot.supportsActionCamera, let codec,
              let state = latestCameraState, outboundFrames.count < 24 else { return }
        let now = Self.monotonicMs()
        // Camera adapters own telemetry freshness and invalidate stale sessions.
        // The display link periodically republishes their state even when it is unchanged.
        let needsRefresh = state.brand != nil && now - cameraStateSentAtMs >= 2_500
        guard state != sentCameraState || needsRefresh else { return }
        do {
            let input = state.makeWireInput(supportsPreRecording:
                peerCapabilities & MotoBLEProtocolCodec.cameraPreRecordingCapability != 0)
            try send(codec.encodeActionCameraState(input))
            sentCameraState = state
            cameraStateSentAtMs = now
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func flushPendingMapScene() {
        guard protocolReady,
              peerCapabilities & Self.mapSceneCapability != 0,
              let codec,
              let scene = pendingMapScene,
              mapSceneDelivery.shouldSend(revision: scene.revision,
                                          queuedFrames: outboundFrames.count)
        else { return }

        do {
            let frames = try codec.encodeMapScene(scene.makeBLEInput())
            let sequence = codec.lastEncodedSequence
            mapSceneDelivery.queued(revision: scene.revision, sequence: sequence)
            mapSceneFinalFrame = frames.last
            try send(frames)
            trace("map queued revision=\(scene.revision) roads=\(scene.roads.count) buildings=\(scene.buildings.count) frames=\(frames.count)")
            // Keep the latest complete scene so a later BLE reconnection can
            // restore the map even when the motorcycle has not moved 100 m.
        } catch {
            // Retain the newest window for a future protocol-ready session.
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func flushPendingAheadGuidance() {
        guard protocolReady,
              peerCapabilities & MotoBLEProtocolCodec.aheadGuidanceCapability != 0,
              let codec,
              let guidance = pendingAheadGuidance
        else { return }

        pendingAheadGuidance = nil
        do {
            try send(codec.encodeAheadGuidance(guidance.makeBLEInput()))
        } catch {
            // Keep the newest overlay for the next healthy session.
            pendingAheadGuidance = guidance
            recoverFromTransportError(error.localizedDescription)
        }
    }

    /// BLE 里温度是 i8、127 是「手机侧没有这个值」的哨兵；越界值钳到 -60..119，
    /// 免得补码转换后翻成另一个数，也不会和哨兵撞车。
    private static func weatherCelsius(_ value: Int) -> Int8 {
        if value == RoundWeatherSnapshot.noValue { return Int8(value) }
        return Int8(min(119, max(-60, value)))
    }

    private func flushPendingWeather() {
        guard protocolReady, let codec, let snapshot = pendingWeather else { return }

        pendingWeather = nil
        do {
            try send(codec.encodeWeatherInfoCond(
                UInt8(clamping: min(6, max(0, snapshot.cond))),
                tempC: Self.weatherCelsius(snapshot.tempC),
                feelsC: Self.weatherCelsius(snapshot.feelsC),
                highC: Self.weatherCelsius(snapshot.highC),
                lowC: Self.weatherCelsius(snapshot.lowC),
                pageEnabled: weatherPageEnabled ? 1 : 0,
                ageS: UInt32(clamping: max(0, snapshot.ageSeconds)),
                city: snapshot.city
            ))
        } catch {
            // 推失败就留到下一次 ready / 下一个定时周期再试。
            pendingWeather = snapshot
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func flushPendingLyricStyle() {
        guard protocolReady, let codec, let style = pendingLyricStyle else { return }

        pendingLyricStyle = nil
        do {
            try send(codec.encodeLyricStyleSize(
                UInt8(clamping: style.size),
                currentRGB: UInt32(clamping: style.currentRGB),
                nextRGB: UInt32(clamping: style.nextRGB),
                currentOpa: UInt8(clamping: style.currentOpa),
                nextOpa: UInt8(clamping: style.nextOpa),
                tiltDeg: UInt8(clamping: style.tiltDeg),
                gapPx: UInt8(clamping: style.gapPx),
                showNext: style.showNext ? 1 : 0
            ))
        } catch {
            // 写失败留到下一次 ready 再补，用户在手机上不用重做一遍。
            pendingLyricStyle = style
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private func flushPendingObd() {
        guard protocolReady, let codec, let snapshot = pendingObd else { return }

        pendingObd = nil
        do {
            try send(codec.encodeObdInfoFlags(
                snapshot.encodedFlags,
                connected: snapshot.connected ? 1 : 0,
                rpm: snapshot.encodedRPM(),
                speedKph: snapshot.encodedSpeed(),
                coolantC: snapshot.encodedCoolant(),
                intakeC: snapshot.encodedIntake(),
                throttlePct: snapshot.encodedThrottle(),
                loadPct: snapshot.encodedLoad(),
                mapKpa: snapshot.encodedMap(),
                batteryMv: snapshot.encodedBattery(),
                fuelPct: snapshot.encodedFuel(),
                fuelRateLph: snapshot.encodedFuelRate(),
                ambientC: snapshot.encodedAmbient(),
                odometerKm: snapshot.encodedOdometer(),
                dtcCount: UInt8(clamping: snapshot.dtcCount),
                mil: snapshot.mil ? 1 : 0,
                fuelType: snapshot.fuelType,
                tripKm: UInt16(clamping: snapshot.tripKm)
            ))
        } catch {
            // 写失败留到下一次 ready 再补。
            pendingObd = snapshot
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private static func routeGeometrySignature(
        for state: MotoNavCoreSnapshot
    ) -> RouteGeometrySignature? {
        guard state.hasRouteView,
              !state.routeID.isEmpty,
              !state.routeViewPoints.isEmpty
        else { return nil }

        var coordinates: [Int64] = []
        coordinates.reserveCapacity(state.routeViewPoints.count * 2)
        for point in state.routeViewPoints {
            coordinates.append(coordinateE6(point.longitudeDeg))
            coordinates.append(coordinateE6(point.latitudeDeg))
        }
        return RouteGeometrySignature(
            routeID: state.routeID,
            generation: state.routeGeneration,
            originLongitudeE6: coordinateE6(state.routeViewOriginLongitudeDeg),
            originLatitudeE6: coordinateE6(state.routeViewOriginLatitudeDeg),
            pointCoordinatesE6: coordinates
        )
    }

    private static func coordinateE6(_ value: Double) -> Int64 {
        guard value.isFinite else { return 0 }
        return Int64((value * 1_000_000).rounded())
    }

    private func flushWrites(trigger: WritePumpTrigger = .enqueue) {
        guard let peripheral,
              let characteristic = phoneToDeviceCharacteristic,
              !outboundFrames.isEmpty
        else { return }

        if characteristic.properties.contains(.writeWithoutResponse) {
            guard BLEWritePumpPolicy.canWrite(
                pendingFrameCount: outboundFrames.count,
                canSend: peripheral.canSendWriteWithoutResponse
            ) else {
                navSample.backpressureEvents += 1
                return
            }
            var sent = 0
            while !outboundFrames.isEmpty,
                  peripheral.canSendWriteWithoutResponse {
                let frame = outboundFrames.removeFirst()
                peripheral.writeValue(
                    frame,
                    for: characteristic,
                    type: .withoutResponse
                )
                markMapFragmentWritten(frame)
                sent += 1
            }
            navSample.writes += sent
            if sent > 0 {
                navSample.bursts += 1
                navSample.maxBurst = max(navSample.maxBurst, sent)
                if trigger == .ready { navSample.readyWrites += sent }
            }
            // 队列未空表示系统缓冲已满；只由 peripheralIsReady 继续驱动。
            return
        }

        guard characteristic.properties.contains(.write),
              !writeWithResponseInFlight
        else { return }
        writeWithResponseInFlight = true
        let frame = outboundFrames.removeFirst()
        peripheral.writeValue(
            frame,
            for: characteristic,
            type: .withResponse
        )
        markMapFragmentWritten(frame)
    }

    private func markMapFragmentWritten(_ frame: Data) {
        guard frame == mapSceneFinalFrame else { return }
        mapSceneFinalFrame = nil
        mapSceneDelivery.lastFragmentWritten(nowMs: Self.monotonicMs())
    }

    private func scheduleReconnect() {
        guard shouldMaintainConnection else { return }
        reconnectTask?.cancel()
        let delays: [UInt64] = [1, 2, 4, 8, 15, 30]
        let delay = delays[min(reconnectAttempt, delays.count - 1)]
        reconnectAttempt = min(reconnectAttempt + 1, delays.count - 1)
        reconnectDueAtMs = Self.monotonicMs() + delay * 1_000
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.reconnectDueAtMs = 0
            guard self.shouldMaintainConnection,
                  self.central.state == .poweredOn
            else { return }
            self.connectKnownPeripheralOrScan()
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self.protocolReady,
                      let codec = self.codec,
                      self.peripheral != nil ||
                          (self.wifiMirrorEnabled && self.wifiNavSender.isConnected)
                else { return }

                let now = Self.monotonicMs()
                guard let sessionElapsed = self.heartbeatClock.elapsedMs(sessionID: self.sessionID, nowMs: now)
                else { return }
                if self.lastValidDeviceFrameAtMs > 0,
                   now > self.lastValidDeviceFrameAtMs + self.deviceHeartbeatTimeoutMs
                {
                    self.recoverFromTransportError("设备心跳超时，正在重连")
                    return
                }

                do {
                    self.mapSceneDelivery.expire(nowMs: now)
                    if self.mapSceneDelivery.timeoutCount >= 3 {
                        self.recoverFromTransportError("周边地图传输未确认，正在重新连接")
                        return
                    }
                    try self.send(
                        codec.encodeHeartbeat(
                            withSessionID: self.sessionID,
                            monotonicMs: sessionElapsed,
                            displayPages: self.snapshot.supportsDisplayPageOrder && !self.snapshot.supportsDisplaySettings ? self.displayPageOrder : -1
                        )
                    )
                    self.flushDisplaySettings()
                    self.flushFaceSettings()
                    self.flushPendingMapScene()
                    self.flushActionCameraState()
                } catch {
                    self.recoverFromTransportError(error.localizedDescription)
                    return
                }
            }
        }
    }

    private func remember(
        commandID: UInt16,
        sequence: UInt16,
        status: BLECommandDisposition
    ) {
        commandIDBySequence[sequence] = commandID
        commandStatusByID[commandID] = status
        receivedCommandOrder.append(commandID)
        while receivedCommandOrder.count > 64 {
            let stale = receivedCommandOrder.removeFirst()
            commandStatusByID.removeValue(forKey: stale)
            commandIDBySequence = commandIDBySequence.filter { $0.value != stale }
        }
    }

    private func acknowledge(
        sequence: UInt16,
        commandID: UInt16,
        status: BLECommandDisposition
    ) {
        guard let codec else { return }
        do {
            try send(
                codec.encodeAck(
                    forSequence: sequence,
                    status: status.rawValue,
                    commandID: commandID
                )
            )
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    private static func monotonicMs() -> UInt64 {
        UInt64(ProcessInfo.processInfo.systemUptime * 1_000)
    }

    private static func makeSessionID() -> UInt32 {
        var value = UInt32.random(in: 1 ... .max)
        if value == 0 { value = 1 }
        return value
    }

    private func makeSnapshotInput(
        _ state: MotoNavCoreSnapshot,
        codec: MotoBLEProtocolCodec
    ) -> MotoBLENavigationSnapshotInput {
        let input = MotoBLENavigationSnapshotInput()
        input.stateName = state.stateName
        input.networkName = state.networkName
        input.displayPageName = state.displayPageName == "camera" && !snapshot.supportsDisplaySettings
            ? "navigation" : state.displayPageName
        input.hasDestination = state.hasDestination
        input.hasFix = state.hasUsableFix
        input.gnssStale = state.gnssStale
        input.offRoute = state.offRoute
        input.routeRequestInFlight = state.routeRequestInFlight
        input.trafficRequestInFlight = state.trafficRequestInFlight
        input.hasRouteView = state.hasRouteView
        input.routeToken = codec.routeToken(forRouteID: state.routeID)
        input.routeGeneration = state.routeGeneration
        input.maneuverID = state.maneuverID
        input.maneuverName = state.maneuverTypeName
        input.distanceToManeuverM = clampedUInt32(state.distanceToManeuverM)
        input.remainingDistanceM = clampedUInt32(state.remainingDistanceM)
        input.remainingDurationS = state.remainingDurationS
        input.routeProgressM = clampedUInt32(state.routeProgressM)
        input.totalDistanceM = clampedUInt32(state.totalDistanceM)
        input.speedDeciKPH = UInt16(clamping: Int((state.speedMPS * 36).rounded()))
        input.speedLimitKPH = state.speedLimitKPH
        if state.headingDeg.isFinite {
            let heading = state.headingDeg
            let normalized = heading.truncatingRemainder(dividingBy: 360) + (heading < 0 ? 360 : 0)
            input.headingCentiDegrees = UInt16(clamping: Int((normalized * 100).rounded()))
        }
        input.accuracyDecimeters = UInt16(clamping: Int((state.horizontalAccuracyM * 10).rounded()))
        input.crossTrackDecimeters = UInt16(clamping: Int((state.crossTrackDistanceM * 10).rounded()))
        input.roundaboutExit = state.roundaboutExit
        let roadName = state.roadName.trimmingCharacters(in: .whitespacesAndNewlines)
        input.roadName = roadName.isEmpty ? (navigationRoadNameFallback ?? "") : state.roadName
        input.instructionText = state.instructionText
        input.trafficName = state.trafficName
        return input
    }

    /// 高德投屏快照：字段几乎全部来自插件，App 只补协议要求的固定项。
    private func makeMirrorSnapshotInput(
        _ state: MirrorNavigationState
    ) -> MotoBLENavigationSnapshotInput {
        let input = MotoBLENavigationSnapshotInput()
        input.stateName = "navigating"
        input.networkName = "online"
        input.displayPageName = "navigation"
        input.maneuverName = state.maneuver
        input.hasDestination = true
        input.hasFix = true
        input.hasRouteView = false
        input.routeToken = Self.mirrorRouteToken
        input.routeGeneration = 1
        input.maneuverID = Self.mirrorManeuverID(
            instruction: state.instruction,
            maneuver: state.maneuver
        )
        input.distanceToManeuverM = state.distanceM
        input.remainingDistanceM = state.remainM
        input.remainingDurationS = state.remainS
        input.speedDeciKPH = UInt16(clamping: Int(state.speedKPH) * 10)
        input.speedLimitKPH = UInt16(clamping: state.limitKPH)
        let heading = state.headingDeg.isFinite
            ? state.headingDeg.truncatingRemainder(dividingBy: 360)
            : 0
        let normalized = heading < 0 ? heading + 360 : heading
        input.headingCentiDegrees = UInt16(clamping: Int((normalized * 100).rounded()))
        input.roundaboutExit = UInt8(clamping: state.exit)
        input.roadName = state.road
        input.instructionText = state.instruction
        return input
    }

    /// 投屏结束帧：显式 idle，圆屏才会收起导航卡片。
    private static func makeIdleMirrorSnapshotInput() -> MotoBLENavigationSnapshotInput {
        let input = MotoBLENavigationSnapshotInput()
        input.stateName = "idle"
        input.networkName = "online"
        input.displayPageName = "navigation"
        input.maneuverName = "unknown"
        input.hasDestination = false
        input.hasFix = false
        input.hasRouteView = false
        input.routeToken = mirrorRouteToken
        input.routeGeneration = 1
        input.maneuverID = 0
        input.roadName = ""
        input.instructionText = ""
        return input
    }

    /// 指令 + 转向做稳定 FNV-1a。固件只在 maneuverID 变化时刷新转向卡片，
    /// 用随机值会让每一帧都被当成新指令而反复重绘。
    private static func mirrorManeuverID(
        instruction: String,
        maneuver: String
    ) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in Array("\(maneuver)|\(instruction)".utf8) {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash == 0 ? 1 : hash
    }

    private func makeMediaStateInput(
        _ state: PhoneMediaState
    ) -> MotoBLEMediaStateInput {
        let input = MotoBLEMediaStateInput()
        input.connected = state.connected
        input.playing = state.playing
        input.likeAvailable = state.likeAvailable
        input.liked = state.liked
        input.trackToken = state.trackToken
        input.positionSeconds = state.positionSeconds
        input.durationSeconds = state.durationSeconds
        // 固件协议对每个字符串都有字节上限，超出会整帧编码失败（旧实现直接
        // 触发 BLE 会话恢复，媒体通道被长歌名打死）。
        input.sourceName = Self.protocolString(state.sourceName, maxBytes: 31)
        input.trackTitle = Self.protocolString(state.trackTitle, maxBytes: 63)
        input.artistName = Self.protocolString(state.artistName, maxBytes: 47)
        return input
    }

    private func makeMediaLyricsInput(
        _ state: PhoneMediaState
    ) -> MotoBLEMediaLyricsInput {
        let input = MotoBLEMediaLyricsInput()
        input.trackToken = state.trackToken
        input.previousLine = Self.protocolString(state.previousLyric, maxBytes: 95)
        input.currentLine = Self.protocolString(state.currentLyric, maxBytes: 95)
        input.nextLine = Self.protocolString(state.nextLyric, maxBytes: 95)
        return input
    }

    /// 按 UTF-8 字节上限截断，回退到字符边界，避免中文被截成半个码位。
    private static func protocolString(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
        while end > utf8.startIndex, (utf8[end] & 0xC0) == 0x80 {
            end = utf8.index(before: end)
        }
        return String(decoding: utf8[utf8.startIndex..<end], as: UTF8.self)
    }

    private func clampedUInt32(_ value: Double) -> UInt32 {
        UInt32(clamping: Int(max(0, min(value.rounded(), Double(UInt32.max)))))
    }
}

extension ESP32BLECentral: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        trace("central state changed to \(central.state.rawValue)")
        if central.state == .poweredOn, shouldMaintainConnection {
            if reconnectTask == nil { connectKnownPeripheralOrScan() }
        } else if central.state != .poweredOn {
            reconnectTask?.cancel()
            reconnectTask = nil
            connectionTimeoutTask?.cancel()
            connectionTimeoutTask = nil
            if let peripheral, peripheral.state != .disconnected {
                central.cancelPeripheralConnection(peripheral)
            }
            cancelTransportTeardown()
            peripheral?.delegate = nil
            peripheral = nil
            clearProtocolState()
            snapshot.connection = shouldMaintainConnection ? .bluetoothUnavailable : .idle
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        guard central === self.central, allowsStateRestoration,
              !transportTeardownInProgress
        else { return }
        shouldMaintainConnection = true
        UserDefaults.standard.set(true, forKey: Self.connectionDesiredKey)
        guard let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let peripheral = restored.first
        else {
            // Terminated while scanning leaves an empty peripheral list. Keep
            // the intent alive so didUpdateState resumes the scan instead of
            // leaving didDiscover blocked on shouldMaintainConnection.
            trace("restored without peripherals; resuming discovery")
            if central.state == .poweredOn { connectKnownPeripheralOrScan() }
            return
        }
        trace("restored peripheral \(peripheral.identifier); state=\(peripheral.state.rawValue) services=\(peripheral.services?.count ?? 0)")
        cancelTransportTeardown()
        self.peripheral = peripheral
        peripheral.delegate = self
        snapshot.connection = .connecting(name: peripheral.name ?? "roundDisplay")
        // Do not start GATT discovery while the restored central is still in
        // `.unknown`; centralManagerDidUpdateState will call
        // connectKnownPeripheralOrScan(), which resumes this peripheral.
        if peripheral.state == .connected, central.state == .poweredOn {
            beginGattSetup(for: peripheral)
        } else if central.state == .poweredOn {
            central.connect(peripheral)
            scheduleConnectionTimeout(for: peripheral)
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData _: [String: Any],
        rssi _: NSNumber
    ) {
        // stopScan is asynchronous; accept only the first callback already
        // queued on the main actor.
        guard central === self.central, shouldMaintainConnection,
              !transportTeardownInProgress, self.peripheral == nil else { return }
        attachAndConnect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central else { return }
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        cancelTransportTeardown()
        trace("physical link connected; peripheral=\(peripheral.identifier)")
        clearProtocolState()
        UserDefaults.standard.set(
            peripheral.identifier.uuidString,
            forKey: Self.knownPeripheralKey
        )
        // Physical BLE connection is only the first stage. Keep the UI in
        // Connecting until GATT discovery, subscription and the v1 handshake
        // have all completed in acceptDeviceReady().
        snapshot.connection = .connecting(name: peripheral.name ?? "roundDisplay")
        beginGattSetup(for: peripheral)
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        guard central === self.central, peripheral === self.peripheral else { return }
        trace("physical link disconnected; error=\(error?.localizedDescription ?? "none")")
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        clearProtocolState()
        cancelTransportTeardown()
        peripheral.delegate = nil
        self.peripheral = nil
        snapshot.connection = shouldMaintainConnection
            ? .failed(message: error?.localizedDescription ?? "无法连接设备")
            : .idle
        scheduleReconnect()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        guard central === self.central, peripheral === self.peripheral else { return }
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        clearProtocolState()
        cancelTransportTeardown()
        peripheral.delegate = nil
        self.peripheral = nil
        trace("link disconnected; error=\(error?.localizedDescription ?? "none") background=\(UIApplication.shared.applicationState == .background) desired=\(shouldMaintainConnection)")
        snapshot.connection = shouldMaintainConnection
            ? .failed(message: error?.localizedDescription ?? "设备连接已断开，等待重连")
            : .idle
        // 统一交给后台重连任务，避免这里裸 connect 与定时器重复发起连接。
        scheduleReconnect()
    }
}

extension ESP32BLECentral: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else { return }
        if let error {
            recoverFromTransportError(error.localizedDescription)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            recoverFromTransportError("设备缺少 roundDisplay 导航服务")
            return
        }
        trace("navigation service discovered")
        peripheral.discoverCharacteristics(
            [Self.phoneToDeviceUUID, Self.deviceToPhoneUUID],
            for: service
        )
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else { return }
        if let error {
            recoverFromTransportError(error.localizedDescription)
            return
        }
        configureCharacteristics(from: service, on: peripheral)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else { return }
        // CoreBluetooth may recreate equivalent CBCharacteristic objects
        // across restoration/reconnection. Object identity is not stable; the
        // delegate's current peripheral plus canonical UUIDs are the safe
        // boundary. Session validation below rejects restored payloads.
        guard characteristic.uuid == Self.deviceToPhoneUUID,
              characteristic.service?.uuid == Self.serviceUUID
        else { return }
        trace("notification state updated; enabled=\(characteristic.isNotifying) error=\(error?.localizedDescription ?? "none")")
        if let error {
            recoverFromTransportError(error.localizedDescription)
            return
        }
        guard characteristic.isNotifying, phoneToDeviceCharacteristic != nil else {
            recoverFromTransportError("设备通知订阅没有生效")
            return
        }
        finishProtocolSetup(for: peripheral)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else { return }
        guard characteristic.uuid == Self.deviceToPhoneUUID,
              characteristic.service?.uuid == Self.serviceUUID
        else { return }
        if let error {
            recoverFromTransportError(error.localizedDescription)
            return
        }
        // CoreBluetooth restoration can deliver a stale/empty notification
        // from the previous process before this connection has recreated its
        // codec. It is not a transport failure; the new handshake will start
        // as soon as notification subscription setup finishes.
        guard let frame = characteristic.value, !frame.isEmpty else { return }
        handleDeviceFrame(frame, fromWiFi: false)
    }

    /// BLE 通知和 Wi-Fi MWP1 包都进入这里，确保两种传输的设备命令、ACK、
    /// 触摸手势及心跳行为完全一致。
    private func handleDeviceFrame(_ frame: Data, fromWiFi: Bool) {
        guard let codec else { return }
        do {
            let inbound = try codec.pushDeviceFrame(
                frame,
                receivedAtMs: Self.monotonicMs()
            )
            lastValidDeviceFrameAtMs = Self.monotonicMs()

            if inbound.duplicate {
                if inbound.ackRequested,
                   let commandID = commandIDBySequence[inbound.sequence],
                   let originalStatus = commandStatusByID[commandID]
                {
                    acknowledge(
                        sequence: inbound.sequence,
                        commandID: commandID,
                        status: originalStatus
                    )
                }
                return
            }

            guard inbound.complete else { return }
            if let status = inbound.connectionStatus {
                trace("Device status received; state=\(status.state) session=\(status.sessionID) frame=\(status.maximumFrameSize)")
                guard status.sessionID == sessionID else {
                    trace("ignored stale Device status for session=\(status.sessionID)")
                    codec.resetInboundState()
                    return
                }
                guard !protocolReady else { return }
                acceptDeviceReady(status, fromWiFi: fromWiFi)
                return
            }
            if inbound.hasCapabilityExt {
                // 只在会话已建立后接受应答：握手前的野帧不该改动扩展通路开关。
                guard protocolReady else {
                    trace("ignored capability extension before handshake")
                    return
                }
                // 设备的 0x29 应答。未知位一律按 0 处理（ble-navigation-v1.md:531），
                // 所以先与 kKnownCapabilityExtensions 取交集。取并集而不是覆盖：同一
                // 会话内重复应答只会补位，不会把已确认可用的通路说成不可用。
                let bits = inbound.peerExtensions
                    & MotoBLEProtocolCodec.knownCapabilityExtensions
                let merged = peerExtensions | bits
                if merged != peerExtensions {
                    trace("device capability extensions: 0x"
                        + String(merged, radix: 16))
                    peerExtensions = merged
                }
                // 首帧 MapScene 常早于设备 0x29 应答到达，当时 bit6 未知、
                // scheduleRasterUpload 被门控跳过；这里在应答落地后补一次，
                // 否则整段导航都不会再有瓦片（下一帧场景要等窗口移动）。
                if let origin = lastMapSceneOrigin {
                    scheduleRasterUpload(origin: origin)
                }
                return
            }
            if let heartbeat = inbound.heartbeat {
                guard protocolReady, let handshake else {
                    trace("ignored heartbeat while establishing new session")
                    codec.resetInboundState()
                    return
                }
                try handshake.validateProtocolSession(heartbeat.sessionID)
                return
            }
            guard protocolReady else {
                trace("ignored restored business message before handshake")
                codec.resetInboundState()
                return
            }
            if let ack = inbound.acknowledgement {
                if mapSceneDelivery.acknowledge(sequence: ack.acknowledgedSequence,
                                                status: ack.status) {
                    trace("map acknowledged sequence=\(ack.acknowledgedSequence) status=\(ack.status)")
                    if mapSceneDelivery.timeoutCount >= 3 {
                        recoverFromTransportError("周边地图连续接收失败，正在重新连接")
                        return
                    }
                    flushPendingMapScene()
                }
                return
            }
            if let gesture = inbound.touchGesture {
                onTouchGesture?(gesture)
                return
            }
            guard let command = inbound.deviceCommand else { return }
            guard protocolReady else { return }
            snapshot.lastCommandID = command.commandID

            let status: BLECommandDisposition
            if commandStatusByID[command.commandID] != nil {
                status = .duplicate
                commandIDBySequence[command.sequence] = command.commandID
            } else {
                status = onDeviceCommand?(command) ?? .unsupported
                remember(
                    commandID: command.commandID,
                    sequence: command.sequence,
                    status: status
                )
            }
            if command.ackRequested {
                acknowledge(
                    sequence: command.sequence,
                    commandID: command.commandID,
                    status: status
                )
            }
        } catch {
            recoverFromTransportError(error.localizedDescription)
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else { return }
        navSample.readyCallbacks += 1
        let now = Self.monotonicMs()
        if navSampleLastReadyAtMs != 0 {
            let gap = now - navSampleLastReadyAtMs
            navSample.readyGapCount += 1
            navSample.readyGapMs += gap
            navSample.maxReadyGapMs = max(navSample.maxReadyGapMs, gap)
        }
        navSampleLastReadyAtMs = now
        flushWrites(trigger: .ready)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard shouldMaintainConnection, !transportTeardownInProgress,
              peripheral === self.peripheral else { return }
        guard characteristic.uuid == Self.phoneToDeviceUUID,
              characteristic.service?.uuid == Self.serviceUUID
        else { return }
        writeWithResponseInFlight = false
        // 这条每写一包都会来，不能进诊断日志（会瞬间把文件刷满）。
        #if DEBUG
        print("[MotoBLE] reliable write completed; error=\(error?.localizedDescription ?? "none")")
        #endif
        if let error {
            recoverFromTransportError(error.localizedDescription)
            return
        }
        flushWrites()
    }
}

/// Wi-Fi 画面直传通道：圆屏作为客户端连上手机个人热点，App 连它的 TCP
/// 47823 推镜像帧。手机仍留在热点这一侧（蜂窝上网照常），因此圆屏不需要
/// 抢占手机唯一的 Wi-Fi 连接。
final class WiFiNavSender {
    static let port = NWEndpoint.Port(rawValue: 47823)!
    /// Wi-Fi 直接转发插件已编码的 JPEG，不需要在 App 内再重叠编码与传输。
    /// 只允许一帧在途，防止 Network.framework 再排一张旧帧增加显示延迟。
    static let maxInFlightFrames = 1
    private static let headerBytes = 17
    /// 与 Info.plist 的 NSBonjourServices 保持一致。iOS 15+ 连局域网 IP 必须
    /// 先拿到「本地网络」授权，而单纯 connect 一个 IP 在这台设备上不会弹窗，
    /// 连接会一直挂在 preparing，所以这里用一次 Bonjour 浏览主动把弹窗逼出来。
    private static let probeServiceType = "_motonav._tcp"
    /// 圆屏连上手机热点后每秒广播："MWD1 <ip> <port>"。
    private static let discoveryPort: UInt16 = 47824

    private let queue = DispatchQueue(label: "moto.wifi.nav")
    private var connection: NWConnection?
    private var probe: NWBrowser?
    private var discoveryFD: Int32 = -1
    private var targetHost = NWEndpoint.Host("172.20.10.2")
    private var targetPort = WiFiNavSender.port
    /// 广播收不到时的兜底候选：上次成功地址 → 手机热点首个客户端。
    private var candidateHosts: [NWEndpoint.Host] = []
    private var candidateIndex = 0
    private var pendingWrites = 0
    /// 连接状态与在途帧数都被主线程（发送泵）和网络队列同时访问，
    /// 用锁保护而不是 queue.sync：主线程绝不能等网络队列。
    private let stateLock = NSLock()
    private var connectedFlag = false
    private var wantsConnection = false
    private var retryWork: DispatchWorkItem?
    private var watchdogWork: DispatchWorkItem?
    private var probeGaveUp = false
    var isConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return connectedFlag
    }

    private func setConnected(_ value: Bool) {
        stateLock.lock()
        let changed = connectedFlag != value
        connectedFlag = value
        stateLock.unlock()
        if changed {
            let callback = onLinkChange
            DispatchQueue.main.async { callback?(value) }
        }
    }
    /// 画面链路建立/断开时回调（主线程）。
    var onLinkChange: ((Bool) -> Void)?

    /// 由主线程读：发送泵据此节流，避免把帧堆在 TCP 发送缓冲里。
    var backlog: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingWrites
    }
    /// 连接状态文案回调，始终回到主线程。
    var onState: ((String) -> Void)?
    /// 圆屏经 Wi-Fi 透传的 BLE v1 协议帧；统一回原协议解码与命令处理。
    var onProtocolFrame: ((Data) -> Void)?

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsConnection = true
            self.startLocalNetworkProbeLocked()
            self.startDiscoveryLocked()
            self.rebuildCandidatesLocked()
            self.openLocked(announce: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsConnection = false
            self.retryWork?.cancel()
            self.retryWork = nil
            self.watchdogWork?.cancel()
            self.watchdogWork = nil
            self.probe?.cancel()
            self.probe = nil
            // shutdown 让收广播的线程退出（它会自己 close），避免重复关闭 fd。
            if self.discoveryFD >= 0 {
                shutdown(self.discoveryFD, SHUT_RDWR)
                self.discoveryFD = -1
            }
            self.connection?.cancel()
            self.connection = nil
            self.stateLock.lock()
            self.pendingWrites = 0
            self.connectedFlag = false
            self.stateLock.unlock()
            self.publish("已停止")
        }
    }

    /// 让圆屏切回蓝牙通道：4 字节 "MWB1"，圆屏收到后改写启动分区并重启，
    /// 之后 App 会重新扫到它的蓝牙广播。返回 false 表示当前没有 Wi-Fi 链路。
    func switchBackToBLE() -> Bool {
        stateLock.lock()
        let connection = self.connection
        let connected = connectedFlag
        stateLock.unlock()
        guard connected, let connection else { return false }
        connection.send(
            content: Data([0x4D, 0x57, 0x42, 0x31]),
            completion: .contentProcessed { _ in }
        )
        publish("已请求圆屏切回蓝牙…")
        return true
    }

    /// 整帧一次性写入；返回 false 表示当前没有可用连接，调用方应丢弃该帧。
    /// 设置、导航快照、心跳与设备命令都复用既有 BLE v1 编码；Wi-Fi 只改变
    /// 外层承载，不改变任何蓝牙帧内容或发送参数。
    @discardableResult
    func sendProtocolFrames(_ frames: [Data]) -> Bool {
        stateLock.lock()
        let connection = self.connection
        let connected = connectedFlag
        stateLock.unlock()
        guard connected, let connection, !frames.isEmpty else { return false }
        for frame in frames where !frame.isEmpty {
            var packet = Data("MWP1".utf8)
            appendNavDiffBE32(UInt32(frame.count), to: &packet)
            packet.append(frame)
            connection.send(
                content: packet,
                completion: .contentProcessed { _ in }
            )
        }
        return true
    }

    func send(payload: Data, frameID: UInt32, format: UInt8,
              width: UInt16, height: UInt16) -> Bool {
        stateLock.lock()
        // 只允许 maxInFlightFrames 帧在途。链路一慢，排队几十帧会让画面越拖
        // 越久（每帧 100ms 节拍，32 帧就是 3 秒），而直播画面只需要最新一帧，
        // 所以超上限直接丢帧，交给调用方计数，延迟因此被钉死在两帧以内。
        guard connectedFlag, pendingWrites < Self.maxInFlightFrames,
              let connection else {
            stateLock.unlock()
            return false
        }
        pendingWrites += 1
        stateLock.unlock()
        var packet = Data(capacity: Self.headerBytes + payload.count)
        packet.append(contentsOf: [0x4D, 0x57, 0x46, 0x31]) // MWF1
        appendNavDiffBE32(frameID, to: &packet)
        packet.append(format)
        appendNavDiffBE16(width, to: &packet)
        appendNavDiffBE16(height, to: &packet)
        appendNavDiffBE32(UInt32(payload.count), to: &packet)
        packet.append(payload)
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.stateLock.lock()
            self.pendingWrites = max(0, self.pendingWrites - 1)
            let lost = error != nil && self.connectedFlag
            if lost { self.connectedFlag = false }
            self.stateLock.unlock()
            guard lost else { return }
            self.publish("连接已断开，正在重连…")
            self.queue.async { self.scheduleRetryLocked() }
        })
        return true
    }

    private func receiveProtocolFrames(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] content, _, isComplete, error in
            guard let self, self.connection === connection else { return }
            var pending = buffer
            if let content, !content.isEmpty {
                pending.append(content)
                pending = self.drainProtocolPackets(from: pending)
            }
            if isComplete || error != nil {
                connection.cancel()
                self.setConnected(false)
                self.publish("圆屏 Wi-Fi 协议链路断开，正在重连")
                self.queue.async { self.scheduleRetryLocked() }
                return
            }
            // 连接异常时 completion 可能同步回调，直接尾递归会把调用栈压爆
            // （表现为热点一连上就闪退），所以必须换一个队列批次再挂接收。
            self.queue.async { [weak self] in
                guard let self, self.connection === connection else { return }
                self.receiveProtocolFrames(on: connection, buffer: pending)
            }
        }
    }

    private func drainProtocolPackets(from input: Data) -> Data {
        // Data 的 suffix/dropFirst 返回的是继承原索引的切片，startIndex 不为 0；
        // 若把它直接当作下一轮的输入并用 0 基下标继续 subdata，就会越界崩溃
        // （日志里正是 Data.subdata(in:) → EXC_BREAKPOINT）。所以只返回
        // subdata 生成的重新基址副本。
        let magicBytes: [UInt8] = [0x4D, 0x57, 0x50, 0x31] // "MWP1"
        var cursor = 0
        while input.count - cursor >= 8 {
            let magic = [UInt8](input.subdata(in: cursor ..< cursor + 4))
            let lengthValue = input.subdata(in: cursor + 4 ..< cursor + 8)
                .reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let length = Int(lengthValue)
            guard magic == magicBytes, length > 0, length <= 4096 else {
                cursor += 1
                continue
            }
            guard input.count - cursor >= 8 + length else { break }
            let begin = cursor + 8
            let frame = input.subdata(in: begin ..< begin + length)
            cursor = begin + length
            DispatchQueue.main.async { [weak self] in
                self?.onProtocolFrame?(frame)
            }
        }
        if cursor == 0 { return input }
        return input.subdata(in: cursor ..< input.count)
    }

    private func openLocked(announce: Bool = false) {
        guard wantsConnection else { return }
        MainWatchdog.mark("open \(targetHost.debugDescription):\(targetPort.rawValue)")
        connection?.cancel()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // 不能限制 requiredInterfaceType = .wifi：圆屏连的是**手机热点**，
        // 到 172.20.10.x 的路由走的是热点 bridge 接口，而不是 Wi-Fi 客户端
        // 接口，限定 .wifi 会让连接永远停在 waiting（等待圆屏加入热点）。
        // 目标是私网地址，系统自己会走局域网，不会绕到蜂窝上。
        let connection = NWConnection(
            host: targetHost, port: targetPort, using: parameters
        )
        self.connection = connection
        if announce {
            publish("正在连接圆屏 \(targetHost.debugDescription):\(targetPort.rawValue)…")
        }
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.queue.async {
                switch state {
                case .ready:
                    self.setConnected(true)
                    self.receiveProtocolFrames(on: connection, buffer: Data())
                    self.watchdogWork?.cancel()
                    self.watchdogWork = nil
                    self.retryWork?.cancel()
                    self.retryWork = nil
                    self.publish("已连接，画面走 Wi-Fi 直传")
                case let .failed(error):
                    self.setConnected(false)
                    self.publish("连接失败：\(error.localizedDescription)")
                    self.scheduleRetryLocked()
                case .cancelled:
                    self.setConnected(false)
                case .waiting:
                    self.setConnected(false)
                    self.publish("等待圆屏加入手机热点（\(self.targetHost.debugDescription)）…")
                    self.scheduleRetryLocked()
                default:
                    break
                }
            }
        }
        connection.start(queue: queue)
        armWatchdogLocked()
    }

    /// 本地网络授权没批下来之前，NWConnection 会一直停在 preparing：既不
    /// ready 也不 waiting，状态回调一次都不来。这里到点重开连接，用户一点
    /// 「允许」下一次尝试就能连上，不用杀 App。
    private func armWatchdogLocked() {
        watchdogWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.watchdogWork = nil
            guard self.wantsConnection, !self.isConnected else { return }
            self.publish("正在查找圆屏（当前 \(self.targetHost.debugDescription)）…")
            self.advanceCandidateLocked()
            self.openLocked()
        }
        watchdogWork = work
        queue.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// 主动触发一次「本地网络」授权。授权弹窗只在 App 前台第一次访问局域网
    /// 时出现，之前的纯 TCP connect 在越狱设备上不会触发，所以这里显式浏览
    /// 一个自定义 Bonjour 服务类型。
    private func startLocalNetworkProbeLocked() {
        guard probe == nil, !probeGaveUp else { return }
        let browser = NWBrowser(
            for: .bonjour(type: Self.probeServiceType, domain: "local."),
            using: .tcp
        )
        probe = browser
        browser.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.queue.async {
                switch state {
                case .ready:
                    // 拿到授权就撤掉探测，后续连接不再依赖它。
                    self.probe?.cancel()
                    self.probe = nil
                case let .failed(error):
                    self.probe?.cancel()
                    self.probe = nil
                    self.probeGaveUp = true
                    self.publish("本地网络被系统拦截（\(error.localizedDescription)），请在系统设置里允许 roundDisplay")
                default:
                    break
                }
            }
        }
        browser.start(queue: queue)
    }

    /// 反向架构的发现：圆屏连上手机热点后每秒广播 "MWD1 <ip> <port>"，
    /// 这里收包后把连接目标切到广播出来的地址（手机热点是 172.20.10.x）。
    private func startDiscoveryLocked() {
        guard discoveryFD < 0 else { return }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = Self.discoveryPort.bigEndian
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            return
        }
        discoveryFD = fd
        let queue = self.queue
        // 必须在独立线程收广播：一旦在 self.queue 上 recv，主线程每帧的
        // send()/backlog 都会排队等它，整个 App 会卡死。
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 128)
            while true {
                let count = buffer.withUnsafeMutableBytes { raw -> Int in
                    recv(fd, raw.baseAddress, raw.count, MSG_DONTWAIT)
                }
                if count <= 0 {
                    let code = errno
                    if code == EAGAIN || code == EWOULDBLOCK || code == EINTR {
                        usleep(200_000)
                        continue
                    }
                    break
                }
                let text = String(decoding: buffer[0 ..< count], as: UTF8.self)
                let parts = text.split(separator: " ")
                guard parts.count >= 3, parts[0] == "MWD1",
                      let portValue = UInt16(parts[2]),
                      let port = NWEndpoint.Port(rawValue: portValue)
                else { continue }
                let host = String(parts[1])
                queue.async {
                    self?.applyDiscoveredLocked(host: host, port: port)
                }
            }
            close(fd)
        }
    }

    private func applyDiscoveredLocked(host: String, port: NWEndpoint.Port) {
        let endpoint = NWEndpoint.Host(host)
        guard endpoint != targetHost || port != targetPort else { return }
        UserDefaults.standard.set(host, forKey: "rounddisplay.LastDeviceHost")
        targetHost = endpoint
        targetPort = port
        publish("发现圆屏 \(host):\(port.rawValue)，正在连接…")
        openLocked()
    }

    private func rebuildCandidatesLocked() {
        var hosts: [NWEndpoint.Host] = []
        if let last = UserDefaults.standard.string(forKey: "rounddisplay.LastDeviceHost"),
           !last.isEmpty {
            hosts.append(NWEndpoint.Host(last))
        }
        // iOS 个人热点给第一个客户端的地址固定是 172.20.10.2，广播收不到时靠它兜底。
        hosts.append(NWEndpoint.Host("172.20.10.2"))
        candidateHosts = hosts
        candidateIndex = 0
        targetHost = hosts[0]
        targetPort = Self.port
    }

    private func advanceCandidateLocked() {
        if candidateHosts.isEmpty {
            rebuildCandidatesLocked()
            return
        }
        candidateIndex = (candidateIndex + 1) % candidateHosts.count
        targetHost = candidateHosts[candidateIndex]
        targetPort = Self.port
    }

    private func scheduleRetryLocked() {
        guard wantsConnection, retryWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWork = nil
            self.openLocked()
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + 2, execute: work)
    }

    private func publish(_ text: String) {
        MainWatchdog.mark("publish \(text)")
        DispatchQueue.main.async { [weak self] in
            self?.onState?(text)
        }
    }
}
