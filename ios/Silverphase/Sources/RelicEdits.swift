import Foundation

// MARK: - 按卷编辑配方（阶段 C30）
//
// 对齐安卓 EditsCodec / EditsStore：每卷一个 edits/<rollId>.json，
// 帧级 {style, dateOn, leakOn, leakSeed}。配方与像素解耦、JSON 持久化。
//
// 与安卓的刻意差异：安卓把框/日期烤进引擎重渲（overscan/date_imprint），
// iOS 保持 C16 的「母片纯净 + Framed/ 2D 后处理」——这里只存配方，
// 由 RelicPrintRenderer 读配方重建带框版，不碰引擎、不重导原片。
//
// 相框三档 rawValue 与 RelicFrameStyle 对齐：0=无框 / 1=片边 / 2=白边。
// 默认 = 白边 + 日期关 + 漏光关，对齐安卓 FrameEdit() 默认。

/// 单帧编辑配方。Codable + Sendable，可直接进 JSON 与后台 Task。
struct RelicFrameEdit: Codable, Equatable, Sendable {
    var style: Int = RelicFrameStyle.white.rawValue
    var dateOn: Bool = false
    var leakOn: Bool = false
    /// 漏光随机种子：每次「保存」换新，让同一卷同一档每次成片漏光形态不同
    /// （模拟安卓 vc115「不知道这次从哪漏」）。0 = 无漏光。
    var leakSeed: Int64 = 0

    static let `default` = RelicFrameEdit()

    var isDefault: Bool {
        style == RelicFrameStyle.white.rawValue && !dateOn && !leakOn && leakSeed == 0
    }

    /// 换一个非零漏光种子（保存时用）。范围 1...999999，对齐安卓 overscan_frame_seed 口径。
    static func freshLeakSeed() -> Int64 {
        Int64.random(in: 1...999_999)
    }
}

/// 一卷的编辑配方：帧号 → 编辑项。
private struct RelicRollEdits: Codable, Sendable {
    let rollId: String
    var frames: [Int: RelicFrameEdit]

    init(rollId: String, frames: [Int: RelicFrameEdit] = [:]) {
        self.rollId = rollId
        self.frames = frames
    }
}

/// 按卷编辑配方的持久化（仿安卓 EditsStore）。
///
/// 存储位置：Application Support/RelicCam/edits/<rollId>.json——不进相册、不可见。
/// 老卷没有 edits 文件 → 读回空表 → 取帧时用默认配方（白边/日期关/漏光关），
/// 与 C16 之前全局设置的默认口径一致。
enum RelicEditsStore {
    private static let dirName = "RelicCam/edits"

    private static func directory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = support.appendingPathComponent(dirName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func fileURL(rollId: String) -> URL {
        // rollId 是引擎生成的安全 id，但仍清洗掉路径分隔符，防止越界写。
        let safe = rollId.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        return directory().appendingPathComponent("\(safe).json")
    }

    /// 读整卷配方。文件缺失/损坏 → 空表（取帧时回落默认）。
    static func load(rollId: String) -> [Int: RelicFrameEdit] {
        let url = fileURL(rollId: rollId)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(RelicRollEdits.self, from: data),
              decoded.rollId == rollId else {
            return [:]
        }
        return decoded.frames
    }

    private static func save(rollId: String, frames: [Int: RelicFrameEdit]) {
        let doc = RelicRollEdits(rollId: rollId, frames: frames)
        guard let data = try? JSONEncoder().encode(doc) else { return }
        try? data.write(to: fileURL(rollId: rollId), options: .atomic)
    }

    /// 取某帧配方，缺省 = 默认。
    static func edit(rollId: String, frameIndex: Int) -> RelicFrameEdit {
        load(rollId: rollId)[frameIndex] ?? .default
    }

    /// 把同一份配方应用到整卷所有帧（对齐安卓 EditsStore.applyTo：编辑整卷全量生效）。
    static func applyTo(rollId: String, frameIndices: [Int], edit: RelicFrameEdit) {
        var frames = load(rollId: rollId)
        for i in frameIndices { frames[i] = edit }
        save(rollId: rollId, frames: frames)
    }

    /// 删除整卷配方（删卷时调用）。
    static func remove(rollId: String) {
        try? FileManager.default.removeItem(at: fileURL(rollId: rollId))
    }

    /// 该卷是否存过配方（有编辑过）。默认配方不落盘，所以这能区分「改过」与「没动过」。
    static func hasEdits(rollId: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(rollId: rollId).path)
    }
}
