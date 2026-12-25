import AVFoundation
import Darwin
import Foundation
import MediaPlayer
import UIKit

/// The media projection sent to the round display.  It intentionally models
/// only state that Apple's public system-music API can read reliably.
struct PhoneMediaState: Equatable, Sendable {
    var connected = false
    var playing = false
    var trackToken: UInt32 = 0
    var positionSeconds: UInt16 = 0
    var durationSeconds: UInt16 = 0
    /// 亚秒精度的播放位置（秒）。BLE 线上协议只有整秒位，但歌词换行要在
    /// 手机侧算，用精确值才能对准 LRC 时间戳；0 = 无精确值（用整秒兜底）。
    var positionSecondsExact: Double = 0
    /// 位置是否可信：true 表示这一帧的进度来自手机端按「播放器推送时刻」
    /// 算出的实时位置（tweak 1.4.0 起），会正常往前走。可信时不再启用
    /// 「歌词行脉冲」那条兜底路径——它按歌词行切换的量化时刻对齐，
    /// 正是「能显示但不同步」的观感来源。
    var positionAuthoritative: Bool = false
    var sourceName = "APPLE MUSIC"
    var trackTitle = "尚未播放"
    var artistName = ""
    var artworkRGB565: Data?

    // Apple does not expose a public API for changing the Apple Music
    // favourite state of the Music app's current item.
    var likeAvailable = false
    var liked = false
    var previousLyric = ""
    var currentLyric = ""
    var nextLyric = ""
}

private struct MusicLyricLine: Sendable {
    let seconds: TimeInterval
    let text: String
}

/// 按当前曲目缓存歌词；联网和解析由任务挂起完成，切歌立即作废旧任务。
@MainActor
private final class MusicLyricsService {
    var onUpdate: (() -> Void)?
    /// 认曲用「歌名+歌手」而不是 trackToken：网易云、汽水这类第三方播放器的镜像
    /// 曲目每次读到的 persistentID 都可能变，token 一变就等于重新联网匹配，圆屏
    /// 于是每隔一会闪一次「正在匹配歌词」。
    private var identity = ""
    private var lines: [MusicLyricLine] = []
    private var fetchTask: Task<Void, Never>?
    /// 上一帧真正送出去的三行，用来在镜像读空的那一两拍上顶住，不让画面跳回第一句。
    private var lastShown = ("", "", "")
    /// 上一帧看到的「标题+歌手」键。标题变化检测用它，而不是 identity：
    /// identity 是「当前时间轴属于哪首歌」，被播放器换成歌词行后不该跟着变。
    private var lastObservedKey = ""
    /// 当前时间轴所属曲目的指纹（歌手+时长）。换歌时指纹几乎必然改变；
    /// 标题在网易云里是当前歌词行、逐行变化，不能用来判断换歌。
    private var songFingerprint = ""
    /// 连续多少帧标题都没命中时间轴里的任何一行。用来识别「时间轴不是这首歌」
    /// （LRC 版本不同 / 翻译行 / 纯音乐段），但重试次数有限，不会反复重连。
    private var unmatchedStreak = 0
    /// 已经发起过几次认曲请求。超过上限后不再因为标题没命中就重连，
    /// 避免清空时间轴→重新联网→还是没命中→再清空 的死循环。
    private var searchAttempts = 0
    /// 当前是否有认曲请求在飞。
    private var isSearching = false
    /// 上一次认曲请求发起时刻，用于限流。
    private var lastSearchUptime: TimeInterval = 0
    /// 连续读不到曲目的拍数，超过阈值才认定真的停了，别把切歌的抖动当停播。
    private var blankSamples = 0
    /// 12-20 歌词行脉冲：汽水/网易云这类播放器在播放中会把「歌名」实时换成
    /// 当前唱的那句歌词，而镜像的进度却冻结在曲目开头。把「播放中且进度
    /// 连续多拍不动」判定为冻结源，此后标题命中已获取时间轴的某一行时，
    /// 把进度锚定到该行 LRC 时间戳并按挂钟外推——既不重新匹配，也不冻结。
    private var pulseIdentity = ""
    private var pulseSeconds: Double = 0
    private var pulseUptime: TimeInterval = 0
    private var lastPositionSample: Double = -1
    private var frozenSamples = 0
    /// 12-21 定位互校：镜像进度号称可信（tweak 给了推送时刻），可网易云/汽水有
    /// 时候推来的 elapsed 一直冻在曲目开头——每换一句歌词位置就被拽回 0，圆屏于是
    /// 永远停在第一句、上一句永远是空的。标题命中歌词行时把两个来源对一次：连续
    /// 两拍偏差超过 2.5 秒就认定本曲的进度源不可信，改用该行自己的 LRC 时间戳锚定
    /// 挂钟。换歌（指纹变化）后重新给进度源一次机会。
    private var sourcePositionTrusted = true
    private var positionMismatchStreak = 0
    /// 最近播放中看到的标题（含歌词行），供「按歌手搜歌→歌词文本匹配」兜底：
    /// 网易云等播放器播放中把标题换成当前歌词行，按标题搜索必然失败，
    /// 只有歌手名可信，观察到的行文本就是认曲依据。
    private var recentLineTitles: [String] = []

    /// 12-21：镜像通道把前台 App 的 now-playing 原样搬过来，刷短视频时标题也照样是
    /// 一句话，于是圆屏会在「打开抖音」时冒出一行和画面无关的字。这些音源一律当作
    /// 「没在放歌」：歌词三行清空，标题/进度照常。协议里没有媒体类型位，只能按名字判。
    private static let nonMusicSources = [
        "抖音", "tiktok", "douyin", "快手", "kuaishou", "视频号", "哔哩", "bilibili",
        "小红书", "rednote", "微博", "weibo", "微信", "wechat", "youtube", "直播",
        "播客", "podcast",
    ]

    func apply(to input: PhoneMediaState) -> PhoneMediaState {
        var state = input
        let source = state.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if Self.nonMusicSources.contains(where: { source.contains($0) }) {
            reset()
            state.previousLyric = ""
            state.currentLyric = ""
            state.nextLyric = ""
            return state
        }
        let title = state.trackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = state.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = state.connected && state.trackToken != 0 && !title.isEmpty
            && title != "尚未播放"
        guard usable else {
            blankSamples += 1
            if !state.connected || blankSamples >= 8 { reset() }
            state.previousLyric = lastShown.0
            state.currentLyric = lastShown.1
            state.nextLyric = lastShown.2
            return state
        }
        blankSamples = 0
        // 播放中的标题都记下来（去重、最多 6 条），给歌手兜底搜索当认曲依据。
        if state.playing, recentLineTitles.last != title {
            recentLineTitles.append(title)
            if recentLineTitles.count > 6 {
                recentLineTitles.removeFirst(recentLineTitles.count - 6)
            }
        }
        let key = Self.normalize("\(title)\u{1f}\(artist)")
        // ---- 认曲决策 --------------------------------------------------------
        // 播放器（网易云/汽水）播放中会把「标题」实时换成当前唱的那句歌词，
        // 标题于是每几秒变一次。以前要靠「进度冻结」当触发条件才敢认定这是
        // 歌词行；进度一旦可信（不再冻结），那条触发条件永远不成立，每换
        // 一句歌词都会清空时间轴重新联网，圆屏一直闪「正在匹配歌词」。
        // 现在直接判断：标题命中已获取时间轴里的某一行 = 同一首歌的歌词行。
        let normalizedTitle = Self.normalize(title)
        let knownIndex = lines.firstIndex { Self.normalize($0.text) == normalizedTitle }
        let knownLine = knownIndex.map { lines[$0] }
        let observedChanged = key != lastObservedKey
        lastObservedKey = key
        let fingerprint = Self.normalize("\(artist)\u{1f}\(state.durationSeconds)")
        let fingerprintChanged = !songFingerprint.isEmpty
            && fingerprint != songFingerprint
        let now = ProcessInfo.processInfo.systemUptime
        // 命中歌词行就把挂钟锚在这一句的 LRC 时间戳上：无论进度源可不可信都维护，
        // 下面还要拿它反过来校验进度源。
        if let line = knownLine {
            unmatchedStreak = 0
            pulseIdentity = identity
            pulseSeconds = line.seconds
            pulseUptime = now
        } else {
            unmatchedStreak += 1
        }
        // 「手机端给了推送时刻」不等于「位置真的在走」：网易云、汽水有时把 elapsed
        // 冻在曲目开头，每换一句都被拽回 0，圆屏于是永远停在第一句、上一句永远是空的。
        // 拿刚命中的歌词行对一次表：位置必须落在这一句自己的时间窗里（下一句开始为止），
        // 前后各留 2.5 秒余量。连续两拍对不上就把本曲的进度源降级，改按歌词行的时间戳
        // 锚定挂钟；换歌后重新给进度源一次机会。
        if state.playing, let index = knownIndex, let line = knownLine,
           state.positionAuthoritative {
            let windowEnd = index + 1 < lines.count
                ? lines[index + 1].seconds
                : line.seconds + 8
            let position = state.positionSecondsExact
            if position < line.seconds - 2.5 || position > windowEnd + 2.5 {
                positionMismatchStreak += 1
                if positionMismatchStreak >= 2 { sourcePositionTrusted = false }
            } else {
                positionMismatchStreak = 0
            }
        }
        if fingerprintChanged {
            sourcePositionTrusted = true
            positionMismatchStreak = 0
        }
        // 位置可信时进度一定会正常推进，冻结检测与「歌词行脉冲」这条兜底路径都要停用：
        // 脉冲按歌词行切换的量化时刻对齐，位置准了再套一层反而会把歌词拽偏。
        let authoritative = state.positionAuthoritative && sourcePositionTrusted
        if authoritative {
            frozenSamples = 0
            lastPositionSample = state.positionSecondsExact
        } else {
            // 12-20 位置冻结检测：播放中连续 3 拍进度不动（±1.5s 内）即视为冻结源。
            // 冻结源启用歌词行脉冲；直连通道进度正常推进时脉冲永不触发。
            let positionSample = state.positionSecondsExact > 0
                ? state.positionSecondsExact
                : Double(state.positionSeconds)
            if state.playing, abs(positionSample - lastPositionSample) < 1.5 {
                frozenSamples += 1
            } else {
                frozenSamples = 0
            }
            lastPositionSample = positionSample
        }
        var shouldSearch = false
        if lines.isEmpty {
            // 还没有时间轴：标题真的变了、且距上次请求超过 5 秒才重试，
            // 避免每换一句歌词就连一次网。
            if !isSearching, observedChanged || fingerprintChanged,
               now - lastSearchUptime > 5 {
                shouldSearch = true
            }
        } else if fingerprintChanged {
            // 歌手或时长变了 → 换歌了，重新认曲。
            shouldSearch = true
        } else if unmatchedStreak >= 4, searchAttempts < 3 {
            // 标题一直命中不了时间轴：多半是 LRC 版本不同、或当前这句没收录。
            // 有限次重试即可，绝不能陷入「清空→重连→还是没命中→再清空」的死循环。
            shouldSearch = true
        }
        if shouldSearch {
            if fingerprintChanged { searchAttempts = 0 }
            searchAttempts += 1
            lastSearchUptime = now
            songFingerprint = fingerprint
            unmatchedStreak = 0
            isSearching = true
            // 上一首歌的匹配成功过 → 这次标题变化是真切歌：把属于旧歌的观察
            // 行丢掉，避免旧歌的歌词行稀释新歌的匹配度。但换歌瞬间刚观察到
            // 的那一行属于新歌，必须留下——按歌手兜底匹配全靠它。
            // 同一首歌只是没命中（LRC 版本不同、这句没收录）时不丢观察行。
            if fingerprintChanged, !lines.isEmpty {
                let oldTexts = Set(lines.map { Self.normalize($0.text) })
                recentLineTitles.removeAll { oldTexts.contains(Self.normalize($0)) }
            }
            identity = key
            // 只有真的换歌才清空时间轴。原来这里无条件清空，于是「没命中→重连」
            // 的几秒钟里圆屏三行全空，用户看到的就是「上下两句经常没有」。
            if fingerprintChanged || lines.isEmpty {
                lastShown = ("", "", "")
                pulseIdentity = ""
                pulseSeconds = 0
                pulseUptime = 0
                lines = []
            }
            fetchTask?.cancel()
            let duration = state.durationSeconds
            let observed = recentLineTitles
            fetchTask = Task { [weak self] in
                var fetched = await Self.fetch(title: title, artist: artist,
                                               durationSeconds: duration)
                if fetched.isEmpty {
                    // 按标题搜不到（镜像标题是歌词行时必然失败）：
                    // 按歌手名搜热门曲目，用观察到的歌词行文本认曲。
                    fetched = await Self.fetchByArtist(artist: artist,
                                                       observed: observed)
                }
                guard !Task.isCancelled, let self else { return }
                self.isSearching = false
                guard self.identity == key else { return }
                self.lines = fetched
                Diag.log("lyrics lines=\(fetched.count) title=\(title)")
                self.onUpdate?()
            }
        }
        state.previousLyric = ""
        // 取不到歌词就送空串，让圆屏保持「没有歌词行」的原样：以前这里塞的是
        // 「正在匹配歌词 / 暂无匹配歌词」，会被当成一句真歌词推上屏（12-21 用户
        // 明确要求圆屏不要再出现这类提示文案）。
        state.currentLyric = ""
        state.nextLyric = ""
        guard !lines.isEmpty else { return state }
        // 暂停时歌词必须停在原地：冻结源的暂停位置会掉回曲目开头，直接沿用
        // 上一帧的三行，绝不能按冻结位置重算索引。
        if !state.playing, lastShown.1.isEmpty == false {
            state.previousLyric = lastShown.0
            state.currentLyric = lastShown.1
            state.nextLyric = lastShown.2
            return state
        }
        // 位置取值优先级：亚秒精确位置（可信）> 歌词行脉冲锚定的挂钟外推
        // （仅镜像进度冻结时它是唯一可靠来源）> 整秒位置。脉冲超过 30 秒未
        // 刷新视为失效，回落到普通位置，避免暂停后凭空往前漂。
        var position = state.positionSecondsExact > 0
            ? state.positionSecondsExact
            : Double(state.positionSeconds)
        let uptime = ProcessInfo.processInfo.systemUptime
        if !authoritative, pulseUptime > 0, uptime - pulseUptime < 30, state.playing {
            position = pulseSeconds + max(0, uptime - pulseUptime)
        }
        let index = lines.lastIndex { $0.seconds <= position } ?? 0
        let shown = (index > 0 ? lines[index - 1].text : "",
                     lines[index].text,
                     index + 1 < lines.count ? lines[index + 1].text : "")
        lastShown = shown
        state.previousLyric = shown.0
        state.currentLyric = shown.1
        state.nextLyric = shown.2
        return state
    }

    private func reset() {
        blankSamples = 0
        identity = ""
        lines = []
        lastShown = ("", "", "")
        lastObservedKey = ""
        songFingerprint = ""
        unmatchedStreak = 0
        searchAttempts = 0
        lastSearchUptime = 0
        isSearching = false
        pulseIdentity = ""
        pulseSeconds = 0
        pulseUptime = 0
        lastPositionSample = -1
        frozenSamples = 0
        sourcePositionTrusted = true
        positionMismatchStreak = 0
        recentLineTitles = []
        fetchTask?.cancel()
        fetchTask = nil
    }

    private static func fetch(title: String, artist: String,
                              durationSeconds: UInt16) async -> [MusicLyricLine] {
        if let lines = try? await fetchNetEase(title: title, artist: artist,
                                               durationSeconds: durationSeconds),
           !lines.isEmpty {
            return lines
        }
        guard !Task.isCancelled else { return [] }
        if let lines = try? await fetchLrcLib(title: title, artist: artist,
                                              durationSeconds: durationSeconds) {
            return lines
        }
        return []
    }

    private static func fetchNetEase(title: String, artist: String,
                                     durationSeconds: UInt16) async throws -> [MusicLyricLine] {
        var search = URLComponents(string: "https://music.163.com/api/search/get")!
        search.queryItems = [
            URLQueryItem(name: "s", value: "\(title) \(artist)"),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "5"),
        ]
        let searchData = try await request(search.url!, referer: "https://music.163.com")
        guard let root = try JSONSerialization.jsonObject(with: searchData) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]], !songs.isEmpty
        else { return [] }
        // 只按时长挑最近的一条经常选中翻唱/伴奏，而这类条目的歌词文件整篇是
        // 制作名单，圆屏就一直显示「作词/作曲」。现在先要求歌手名对得上，再比时长。
        let targetMs = Double(durationSeconds) * 1000
        let wantArtist = normalize(artist)
        let song = songs.min { lhs, rhs in
            searchScore(lhs, targetMs: targetMs, wantArtist: wantArtist)
                < searchScore(rhs, targetMs: targetMs, wantArtist: wantArtist)
        } ?? songs[0]
        guard let id = (song["id"] as? NSNumber)?.int64Value else { return [] }
        return try await fetchNetEaseLyric(id: id).lines
    }

    /// 网易云取歌词原文（解析后的时间轴 + 归一化原文）。制作名单行在 parse 阶段
    /// 被丢弃，但匹配观察行时要连名单一起比——播放器开场的标题正是这些行。
    private static func fetchNetEaseLyric(id: Int64) async throws
        -> (lines: [MusicLyricLine], raw: String) {
        var lyric = URLComponents(string: "https://music.163.com/api/song/lyric")!
        lyric.queryItems = [
            URLQueryItem(name: "id", value: String(id)),
            URLQueryItem(name: "lv", value: "1"),
            URLQueryItem(name: "kv", value: "1"),
            URLQueryItem(name: "tv", value: "1"),
        ]
        let data = try await request(lyric.url!, referer: "https://music.163.com")
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let lrc = root["lrc"] as? [String: Any],
              let text = lrc["lyric"] as? String
        else { return ([], "") }
        return (parse(text), normalize(text))
    }

    /// 按歌手搜热门曲目 → 逐个取歌词 → 用观察到的歌词行文本认曲。
    /// 镜像播放器播放中标题=当前歌词行，按标题搜索必然失败，只有歌手可信。
    private static func fetchByArtist(artist: String,
                                      observed: [String]) async -> [MusicLyricLine] {
        let needles = observed.map { normalize($0) }.filter { !$0.isEmpty }
        guard !artist.isEmpty, !needles.isEmpty else { return [] }
        var search = URLComponents(string: "https://music.163.com/api/search/get")!
        search.queryItems = [
            URLQueryItem(name: "s", value: artist),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "10"),
        ]
        guard let searchData = try? await request(search.url!, referer: "https://music.163.com"),
              let root = try? JSONSerialization.jsonObject(with: searchData) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]]
        else { return [] }
        for song in songs.prefix(10) {
            guard let id = (song["id"] as? NSNumber)?.int64Value else { continue }
            guard let lyric = try? await fetchNetEaseLyric(id: id),
                  !lyric.lines.isEmpty else { continue }
            let hits = needles.filter { lyric.raw.contains($0) }.count
            // 一半以上观察行命中才认对歌，防止单行巧合。
            if hits * 2 >= needles.count { return lyric.lines }
        }
        return []
    }

    private static func fetchLrcLib(title: String, artist: String,
                                    durationSeconds: UInt16) async throws -> [MusicLyricLine] {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "duration", value: String(durationSeconds)),
        ]
        let data = try await request(components.url!, referer: nil)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = root["syncedLyrics"] as? String
        else { return [] }
        return parse(text)
    }

    private static func request(_ url: URL, referer: String?) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("MotoGPS/1.0", forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode), data.count <= 512 * 1024
        else { throw URLError(.badServerResponse) }
        return data
    }

    private static func parse(_ text: String) -> [MusicLyricLine] {
        var result: [MusicLyricLine] = []
        for raw in text.components(separatedBy: .newlines) {
            var rest = Substring(raw)
            var timestamps: [TimeInterval] = []
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest.dropFirst().prefix { $0 != "]" }
                let parts = tag.split(separator: ":")
                if parts.count == 2, let minutes = Double(parts[0]),
                   let seconds = Double(parts[1]) {
                    timestamps.append(minutes * 60 + seconds)
                }
                rest = rest[rest.index(after: close)...]
            }
            let line = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // 12-18 用户反馈「圆屏只显示作词作曲、没有歌词」：网易云与 LRCLIB 的
            // 歌词文件开头就是制作名单（作词 : 周杰伦 / 曲：周杰伦 / 编曲：…），
            // 翻唱条目更是整篇只有名单。这类行不是歌词，解析阶段直接丢掉。
            guard !isCreditLine(line) else { continue }
            for timestamp in timestamps where timestamp >= 0 {
                result.append(MusicLyricLine(seconds: timestamp, text: line))
                if result.count >= 500 { return result.sorted { $0.seconds < $1.seconds } }
            }
        }
        return result.sorted { $0.seconds < $1.seconds }
    }

    /// 制作名单行的关键词表（冒号左侧、去空格与标点后小写比较）。只按整词匹配，
    /// 避免把「歌曲」这类正常歌词误删。
    private static let creditKeys: Set<String> = [
        "作词", "作詞", "作曲", "编曲", "編曲", "作词作曲", "作詞作曲", "词", "詞", "曲",
        "歌词", "歌詞", "歌词制作", "歌詞製作", "制作", "製作", "制作人", "製作人", "配唱",
        "和声", "合声", "和聲", "演唱", "主唱", "原唱", "出品", "发行", "發行", "混音",
        "录音", "錄音", "录音师", "母带", "吉他", "贝斯", "貝斯", "鼓", "弦乐", "监制",
        "監製", "编配", "音乐制作", "program", "programming", "lyrics", "lyric",
        "lyricist", "composer", "arranger", "arranged", "producer", "written",
        "writer", "words", "music", "vocal", "vocals", "choir", "drums", "bass",
        "guitar", "strings", "mixed", "mix", "recorded", "recording", "engineer",
        "op", "sp", "isrc", "lrc", "kp",
    ]

    private static func isCreditLine(_ text: String) -> Bool {
        var head: [Character] = []
        var colon = false
        for character in text {
            if character == ":" || character == "：" {
                colon = true
                break
            }
            head.append(character)
        }
        guard colon else { return false }
        let key = normalize(String(head))
        return !key.isEmpty && key.count <= 12 && creditKeys.contains(key)
    }

    /// 搜索候选打分：时长差（毫秒）为主，歌手名对不上直接加 10 分钟，等于淘汰。
    /// 第三方播放器（汽水、网易云在线曲）有时不下发时长，这时只按歌手筛，
    /// 保留搜索接口自己的相关度顺序，别拿「最短的那条」当答案。
    private static func searchScore(_ song: [String: Any], targetMs: Double,
                                    wantArtist: String) -> Double {
        let duration = (song["duration"] as? NSNumber)?.doubleValue ?? 0
        var score = targetMs > 0 ? abs(duration - targetMs) : 0
        if !wantArtist.isEmpty {
            let matched = songArtistNames(song).contains { name in
                name.contains(wantArtist) || wantArtist.contains(name)
            }
            if !matched { score += 600_000 }
        }
        return score
    }

    /// 网易云搜索结果里歌手名可能出现的位置不止一处，逐个取出来比较。
    private static func songArtistNames(_ song: [String: Any]) -> [String] {
        var names: [String] = []
        if let artists = song["artists"] as? [[String: Any]] {
            names += artists.compactMap { $0["name"] as? String }
        }
        if let artist = song["artist"] as? [String: Any],
           let name = artist["name"] as? String {
            names.append(name)
        }
        if let album = song["album"] as? [String: Any],
           let artist = album["artist"] as? [String: Any],
           let name = artist["name"] as? String {
            names.append(name)
        }
        return names.map(normalize).filter { !$0.isEmpty }
    }

    /// 比较歌名/歌手用的归一化：小写并去掉空白、标点与符号。
    private static func normalize(_ text: String) -> String {
        let dropped = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        var output = ""
        for scalar in text.lowercased().unicodeScalars where !dropped.contains(scalar) {
            output.unicodeScalars.append(scalar)
        }
        return output
    }
}

/// Controls only the built-in Music app through
/// MPMusicPlayerController.systemMusicPlayer.
///
/// This is deliberately not presented as a global iOS media remote:
/// MPRemoteCommandCenter receives commands for an app's own player; it cannot
/// inject commands into NetEase Cloud Music or another third-party player.
@MainActor
final class AppleMusicRemoteController: NSObject {
    var onStateChange: ((PhoneMediaState) -> Void)?

    private let player = MPMusicPlayerController.systemMusicPlayer
    private var started = false
    private var artworkToken: UInt32?
    private var cachedArtwork: Data?
    private var artworkAttempt: TimeInterval = 0
    private var progressTask: Task<Void, Never>?
    private let lyricsService = MusicLyricsService()
    private var thirdPartyTask: Task<Void, Never>?
    /// 镜像样本：解析后的状态 + 采集时刻 + 原始字段快照（rawTitle/rawConnected/
    /// rawKeys 用于屏上诊断：镜像状态无效时把 tweak 写进 plist 的原始内容
    /// 直接显示到圆屏，一眼看清 tweak 到底写了什么）。
    private var thirdPartySample: (state: PhoneMediaState, updatedUptime: TimeInterval,
                                   rawTitle: String, rawConnected: String, rawKeys: Int,
                                   rawPosition: Double, diagSB: String, diagCAP: String,
                                   positionUptime: TimeInterval)?
    // 镜像位置冻结锚定：tweak 常把 plist 的 positionSeconds 冻在曲目开头，
    // 歌词就永远停在第一句。检测到同一首歌在播但位置连续不变时，以首次
    // 观察点为锚按挂钟外推；换歌或暂停即重置。
    private var mirrorPosAnchor: (identity: String, base: Double, uptime: TimeInterval)?
    private var mirrorPosRawPosition: Double = -1
    private var mirrorPosStaleCount = 0
    private var positionIdentity = ""
    private var positionSampled: Double = -1
    private var positionUptime: TimeInterval = 0

    override init() {
        super.init()
        lyricsService.onUpdate = { [weak self] in self?.publishCurrentState() }
    }

    deinit {
        progressTask?.cancel()
        thirdPartyTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        if started {
            player.endGeneratingPlaybackNotifications()
        }
    }

    /// Begins observing Apple Music and requests media-library access once.
    /// The required explanation is supplied by NSAppleMusicUsageDescription.
    func start() {
        guard !started else {
            publishCurrentState()
            return
        }
        started = true
        startThirdPartyMonitoring()
        player.beginGeneratingPlaybackNotifications()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerStateDidChange),
            name: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: player
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerStateDidChange),
            name: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: player
        )

        switch MPMediaLibrary.authorizationStatus() {
        case .authorized:
            publishCurrentState()
        case .notDetermined:
            MPMediaLibrary.requestAuthorization { [weak self] _ in
                Task { @MainActor in
                    self?.publishCurrentState()
                }
            }
        case .denied, .restricted:
            publishCurrentState()
        @unknown default:
            publishCurrentState()
        }
    }

    /// Handles the DeviceCommand raw kinds defined by BLE protocol v1.
    /// Like is intentionally unsupported rather than showing a false success.
    func handleDeviceCommand(kind: UInt8) -> BLECommandDisposition {
        if thirdPartyMediaState()?.connected == true {
            return .unsupported
        }
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            publishCurrentState()
            return .invalidState
        }

        switch kind {
        case 16:
            player.skipToPreviousItem()
        case 17:
            if isActivelyPlaying(player.playbackState) {
                player.pause()
            } else {
                player.play()
            }
        case 18:
            player.skipToNextItem()
        case 19:
            return .unsupported
        default:
            return .unsupported
        }

        // MPMusicPlayerController applies queue changes asynchronously.  Send
        // one immediate acknowledgement projection and one settled projection.
        publishCurrentState()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self?.publishCurrentState()
        }
        return .accepted
    }

    func publishCurrentState() {
        // 12-20 修复「歌词冻在第一句」：tweak 镜像的 positionSeconds 经常冻结
        // 在曲目开头（且无时长），一旦镜像存在就会抢占发布并取消 250ms 高频
        // 循环，歌词位置永远停在第一句附近。判定规则：
        //   · 本机资料库认到真实曲目（persistentID != 0）且正在播放 → 直连；
        //   · 直连有真实曲目但没在播，而镜像也没有在播 → 仍走直连（暂停态）；
        //   · 其余（第三方播放器镜像曲目 / 直连认不到曲目）→ 回落镜像。
        let localItem = player.nowPlayingItem
        let localTrack = localItem != nil && localItem?.persistentID != 0
        let localLive = localTrack && isActivelyPlaying(player.playbackState)
        let mirror = thirdPartyMediaState()
        let mirrorLive = mirror?.playing == true
        // 12-20 修复「音乐页完全无数据」：镜像必须在真正可用（已连接且认到
        // 曲目）时才允许抢占直连。实测有 tweak 版本每秒刷新 plist 却写
        // connected=0 + 空标题，原逻辑「镜像文件存在就抢占」把 systemMusicPlayer
        // 里完整的第三方曲目镜像（网易云的「正在播放」会映进 systemMusicPlayer，
        // 拿得到歌名/歌手/时长）整个堵死，音乐页只剩等待图标。
        let mirrorUsable = (mirror?.connected == true) && (mirror?.trackToken != 0)
        if mirrorUsable, !(localTrack && (localLive || !mirrorLive)),
           let state = mirror {
            progressTask?.cancel()
            progressTask = nil
            emit(state)
            return
        }
        let authorized = MPMediaLibrary.authorizationStatus() == .authorized
        guard authorized else {
            artworkToken = nil
            cachedArtwork = nil
            progressTask?.cancel()
            progressTask = nil
            // 12-20 诊断：权限缺失此前发 connected=false，圆屏只会停在等待
            // 图标、看不到原因。改为 connected=true 让圆屏直接显示提示文字。
            emit(PhoneMediaState(
                connected: true,
                playing: false,
                sourceName: "APPLE MUSIC",
                trackTitle: "请在设置允许媒体资料库权限"
            ))
            return
        }

        let item = player.nowPlayingItem
        let playing = isPlaybackLive(player.playbackState, item: item)
        let title = item?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = item?.artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = item?.playbackDuration ?? 0
        let token = Self.trackToken(for: item)
        // 位置外推的基准按歌名+歌手认曲，不能按 trackToken：镜像曲目的
        // persistentID 会变，token 一变就把挂钟基准重置回冻结的系统位置，
        // 歌词永远停在第一句。
        let identity = token == 0 ? ""
            : "\(title ?? "")\u{1f}\(artist ?? "")"
        let exactPosition = resolvedPosition(
            player.currentPlaybackTime, duration: duration,
            identity: identity, playing: playing
        )
        emit(PhoneMediaState(
            connected: true,
            playing: playing,
            trackToken: token,
            positionSeconds: Self.clampedSeconds(
                exactPosition
            ),
            durationSeconds: Self.clampedSeconds(duration),
            positionSecondsExact: exactPosition,
            // 本机资料库里的真实曲目，currentPlaybackTime 是准的 → 位置可信。
            // 第三方播放器镜像过来的曲目系统进度经常是冻的，不能标可信。
            positionAuthoritative: localTrack,
            sourceName: "APPLE MUSIC",
            trackTitle: title?.isEmpty == false ? title! : "尚未播放",
            artistName: artist?.isEmpty == false ? artist! : "",
            artworkRGB565: artwork(for: item, token: token),
            likeAvailable: false,
            liked: false
        ))
        configureProgressUpdates(playing: playing)
    }
    @objc private func playerStateDidChange() {
        publishCurrentState()
    }

    private func configureProgressUpdates(playing: Bool) {
        if !playing {
            progressTask?.cancel()
            progressTask = nil
            return
        }
        guard progressTask == nil else { return }
        // 歌词换行要及时：发布周期从 1s 提到 250ms。MediaState 帧很小，
        // 4Hz 的 BLE 流量可忽略；歌词行签名没变时固件端不会重画。
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                self.publishCurrentState()
            }
        }
    }

    private func emit(_ state: PhoneMediaState) {
        onStateChange?(lyricsService.apply(to: state))
    }

    private func startThirdPartyMonitoring() {
        guard thirdPartyTask == nil else { return }
        thirdPartyTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshThirdPartySnapshot()
                self.publishCurrentState()
                // 镜像路径也提到 250ms：位置是按「手机端算的位置 + 传输延迟」
                // 实时外推的，内容永远准，刷新率只决定歌词行切换的及时程度。
                // 1s 一次会让每句歌词最多晚 1 秒才翻到圆屏上。
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func refreshThirdPartySnapshot() {
        var paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .map { $0.appendingPathComponent("MotoMediaState.plist") }
        paths.append(URL(fileURLWithPath: "/var/mobile/Documents/MotoMediaState.plist"))
        var newest: (state: PhoneMediaState, updatedUptime: TimeInterval,
                     rawTitle: String, rawConnected: String, rawKeys: Int,
                     rawPosition: Double, diagSB: String, diagCAP: String,
                     positionUptime: TimeInterval)?
        for url in paths {
            guard let data = try? Data(contentsOf: url),
                  let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let dictionary = object as? [String: Any],
                  let updated = (dictionary["updatedUptime"] as? NSNumber)?.doubleValue,
                  updated <= ProcessInfo.processInfo.systemUptime + 1
            else { continue }
            let rawTitle = dictionary["trackTitle"] as? String ?? ""
            let rawConnected: String
            if dictionary["connected"] == nil {
                rawConnected = "无键"
            } else if let number = dictionary["connected"] as? NSNumber {
                rawConnected = number.boolValue ? "1" : "0"
            } else {
                rawConnected = "类型错"
            }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (dictionary["artistName"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let source = (dictionary["sourceName"] as? String ?? "手机音乐")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // 12-20 容错：tweak 早期版本不写 connected 键，缺键但有标题就
            // 认为已连接；一律按 false 处理会把整个镜像通道判死。
            // 12-20 屏上诊断解码（圆屏显示「镜像0s题=xx连=0」）：实测有 tweak
            // 版本在播放中仍显式写 connected=false，但文件每秒都在刷新、标题
            // 有效、系统确实在出声。此时以「有标题 + 系统在出声」为准，
            // 不让写坏的 connected 键杀掉整条镜像通道。
            let declaredConnected = (dictionary["connected"] as? NSNumber)?.boolValue ?? true
            let audioPlaying = AVAudioSession.sharedInstance().isOtherAudioPlaying
            let connected = declaredConnected || (!title.isEmpty && audioPlaying)
            let usable = connected && !title.isEmpty
            let token = usable ? Self.trackToken(identity: "\(source)\u{1f}\(title)\u{1f}\(artist)") : 0
            let playingFlag = (dictionary["playing"] as? NSNumber)?.boolValue ?? false
            let rawPosition = (dictionary["positionSeconds"] as? NSNumber)?.doubleValue ?? 0
            // 手机端算好的是带小数的真实进度；positionSeconds 是 UInt16，
            // 取整到秒会让歌词行最多差 1 秒（这正是「不同步」的观感来源）。
            // 这里把精确值单独存下来，歌词定位用它，不走整秒。
            let rawExactPosition = rawPosition
            let state = PhoneMediaState(
                connected: usable,
                playing: usable && (playingFlag || audioPlaying),
                trackToken: token,
                positionSeconds: Self.clampedSeconds(rawPosition),
                durationSeconds: Self.clampedSeconds(
                    (dictionary["durationSeconds"] as? NSNumber)?.doubleValue ?? 0
                ),
                positionSecondsExact: rawExactPosition,
                sourceName: source.isEmpty ? "手机音乐" : source,
                trackTitle: usable ? title : "尚未播放",
                artistName: artist
            )
            // 采集链路诊断：tweak 1.3.8 起写入，屏显可读，定位断在哪一环。
            let diagSB = dictionary["diagSB"] as? String ?? "-"
            let diagCAP = dictionary["diagCAP"] as? String ?? "-"
            // 位置算出来的那一刻（tweak 1.4.0 起）：手机端已经按「锚点 +
            // 经过的时间」算好实时进度，这里记录那一刻，用于补传输延迟。
            let positionUptime = (dictionary["positionUpdatedUptime"] as? NSNumber)?
                .doubleValue ?? 0
            if newest == nil || updated > newest!.updatedUptime {
                newest = (state, updated, rawTitle, rawConnected, dictionary.count,
                          rawPosition, diagSB, diagCAP, positionUptime)
            }
        }
        thirdPartySample = newest
        updateMirrorPositionAnchor()
    }

    /// 镜像进度锚点的归属键只能用「歌手+时长」。网易云、汽水播放中会把标题换成
    /// 当前唱的那句歌词，按「标题+歌手」建锚等于每换一句就把锚点重置回被冻住的
    /// 开头位置，外推结果永远在 0 附近——歌词于是停在第一句、上一句永远是空的。
    private static func mirrorPosKey(_ state: PhoneMediaState) -> String {
        "\(state.artistName)\u{1f}\(state.durationSeconds)"
    }

    /// 镜像位置冻结检测：同一首歌在播、但 plist 的 positionSeconds 连续多个
    /// 样本不变（tweak 常把进度冻在曲目开头），就把锚点留在首次观察位置，
    /// 由 thirdPartyMediaState 按挂钟外推。位置有更新、换歌或暂停都会重置。
    private func updateMirrorPositionAnchor() {
        guard let sample = thirdPartySample, sample.state.playing else {
            mirrorPosAnchor = nil
            mirrorPosRawPosition = -1
            mirrorPosStaleCount = 0
            return
        }
        let identity = Self.mirrorPosKey(sample.state)
        let now = ProcessInfo.processInfo.systemUptime
        if mirrorPosAnchor?.identity != identity {
            mirrorPosAnchor = (identity, sample.rawPosition, now)
            mirrorPosRawPosition = sample.rawPosition
            mirrorPosStaleCount = 0
            return
        }
        if sample.rawPosition != mirrorPosRawPosition {
            mirrorPosRawPosition = sample.rawPosition
            mirrorPosStaleCount = 0
            mirrorPosAnchor = (identity, sample.rawPosition, now)
            return
        }
        mirrorPosStaleCount += 1
    }

    private func thirdPartyMediaState() -> PhoneMediaState? {
        guard let sample = thirdPartySample else { return nil }
        let age = ProcessInfo.processInfo.systemUptime - sample.updatedUptime
        guard age >= -1, age <= 12 else { return nil }
        var state = sample.state
        if state.playing {
            let now = ProcessInfo.processInfo.systemUptime
            // 优先用手机端算好的实时位置（tweak 1.4.0 起）：
            // 手机端 hook 了播放器的 setNowPlayingInfo:，知道「推送那一刻」
            // 的 elapsed 与 rate，位置 = elapsed + (now - pushTime) * rate，
            // 与系统锁屏进度条同源。这里按同一个 uptime 时钟补上从手机算完
            // 到现在的传输延迟，歌词行就能与播放器严格对齐。
            // 旧版 tweak 没有这个键时，回落到下面的锚点外推逻辑。
            if sample.positionUptime > 0 {
                // 用手机端的精确位置（带小数）加传输延迟，取整到秒会差 1 秒。
                var exact = sample.state.positionSecondsExact
                    + max(0, now - sample.positionUptime)
                if exact < 0 { exact = 0 }
                if state.durationSeconds > 0 {
                    exact = min(exact, Double(state.durationSeconds))
                }
                state.positionSecondsExact = exact
                state.positionSeconds = Self.clampedSeconds(exact)
                // 这一帧的进度来自手机端按播放器推送时刻算出的实时位置，
                // 会正常往前走 → 标记为可信，歌词定位直接用它。
                state.positionAuthoritative = true
            } else if let anchor = mirrorPosAnchor,
               anchor.identity == Self.mirrorPosKey(state) {
                // 位置被 tweak 冻结时（锚点存在且样本位置不再更新），从锚点
                // 按挂钟外推；位置正常更新的样本锚点会跟随最新值，结果一致。
                var exact = anchor.base + max(0, now - anchor.uptime)
                if state.durationSeconds > 0 {
                    exact = min(exact, Double(state.durationSeconds))
                }
                state.positionSecondsExact = exact
                state.positionSeconds = Self.clampedSeconds(exact)
            } else {
                let exact = Double(state.positionSeconds) + max(0, age)
                state.positionSecondsExact = exact
                state.positionSeconds = Self.clampedSeconds(exact)
            }
        }
        return state
    }

    private func isActivelyPlaying(_ state: MPMusicPlaybackState) -> Bool {
        state == .playing || state == .seekingForward || state == .seekingBackward
    }

    /// 第三方播放器只把曲目镜像进「正在播放」，systemMusicPlayer 自己的
    /// playbackState 往往还停在 stopped/interrupted。判成没播就不再外推位置，
    /// 歌词于是冻在第一句。本机的 Apple Music 曲目 playbackState 是可信的，
    /// 只有镜像曲目（persistentID == 0）才借「系统里有别的 App 在出声」兜底。
    private func isPlaybackLive(_ state: MPMusicPlaybackState, item: MPMediaItem?) -> Bool {
        if isActivelyPlaying(state) { return true }
        guard let item, item.persistentID == 0 else { return false }
        return AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    /// 网易云、汽水这类第三方播放器是通过系统「正在播放」镜像读到标题和时长的，
    /// 但它们的 currentPlaybackTime 经常不往前走。位置一旦固定在 0，歌词就永远停在
    /// 第一句（而第一句通常是制作名单），圆屏看起来就是「只有作词作曲、没有歌词」。
    /// 系统位置有变化时以系统为准；连续不变且确实在播放时按挂钟外推，上限是时长。
    private func resolvedPosition(_ systemSeconds: Double, duration: Double,
                                  identity: String, playing: Bool) -> Double {
        guard systemSeconds.isFinite else { return 0 }
        let now = ProcessInfo.processInfo.systemUptime
        guard playing, !identity.isEmpty else {
            positionIdentity = identity
            positionSampled = systemSeconds
            positionUptime = now
            return systemSeconds
        }
        if identity != positionIdentity || systemSeconds != positionSampled {
            positionIdentity = identity
            positionSampled = systemSeconds
            positionUptime = now
            return systemSeconds
        }
        let estimate = systemSeconds + max(0, now - positionUptime)
        return duration > 0 ? min(estimate, duration) : estimate
    }

    private func artwork(for item: MPMediaItem?, token: UInt32) -> Data? {
        let now = ProcessInfo.processInfo.systemUptime
        if artworkToken != token {
            artworkToken = token
            cachedArtwork = nil
            artworkAttempt = -.infinity
        }
        guard let item, cachedArtwork == nil, now - artworkAttempt >= 5 else { return cachedArtwork }
        artworkAttempt = now
        let size = CGSize(width: RoundDisplayArtwork.side, height: RoundDisplayArtwork.side)
        guard let image = item.artwork?.image(at: size) else { return nil }
        cachedArtwork = RoundDisplayArtwork.pixels(from: image)
        return cachedArtwork
    }

    private static func clampedSeconds(_ value: TimeInterval) -> UInt16 {
        guard value.isFinite, value > 0 else { return 0 }
        return UInt16(clamping: Int(value.rounded()))
    }

    private static func trackToken(for item: MPMediaItem?) -> UInt32 {
        guard let item else { return 0 }
        if item.persistentID != 0 {
            let id = item.persistentID
            let token = UInt32(truncatingIfNeeded: id ^ (id >> 32))
            return token == 0 ? 1 : token
        }
        return trackToken(identity: "\(item.title ?? "")\u{1f}\(item.artist ?? "")")
    }

    private static func trackToken(identity: String) -> UInt32 {
        var value: UInt32 = 2_166_136_261
        for byte in identity.utf8 {
            value ^= UInt32(byte)
            value = value &* 16_777_619
        }
        return value == 0 ? 1 : value
    }
}
