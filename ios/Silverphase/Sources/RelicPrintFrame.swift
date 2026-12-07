import Foundation
import UIKit
import SwiftUI
import ImageIO

// MARK: - 成片表现层（阶段 C16 / C19）
//
// 对齐安卓 develop 包：
//   WhiteBorderRenderer.kt       四边绝对等宽 = 短边 × 6%，暖白 #F7F5F0，无描边/阴影
//   EditActivity.drawFilmEdgePreview  片边回落：深片基 + 上下齿孔条 + 画幅内母片
//   ContaxExif.kt                CONTAX T3 模拟 EXIF + 胶卷/冲洗元数据
//
// 与安卓的差别（刻意的）：安卓的片边/日期由引擎 overscan_*/date_imprint_* 在渲染期
// 合成，切档要重渲一次（1~4s/帧）。iOS 这边统一收敛到「母片 → 带框成片」的 2D
// 后处理层：母片永远保持引擎导出的无框原样，切档/开关日期只需重跑本文件，
// 不碰引擎、不重渲、不增加冲洗内存压力（13 mini 上是硬约束）；已有成片也能立刻改。
// 预览与存相册读的是同一份 Framed 文件，天然一致，不会出现安卓早期「预览和成片
// 对不上」的问题。
//
// C19（对齐安卓 EditExportService 的失败帧计数 + ExportVerifier 导出验真）：
//   - 逐帧渲染失败不再静默跳过：记录原因、UI 可单帧重试 / 删除；
//   - 落盘后回读校验（非空 / 可解码 / 尺寸），坏文件立即删除，展示回退无框母片；
//   - 母片纯净自检：母片一旦被写入 frame_style/date_imprint（安卓 vc114 的坑），
//     拒绝生成带框版并显式报错，绝不把档位烤回母片。

/// 三档，数值对齐安卓 EditsCodec：0=无框 / 1=片边 / 2=白边（默认白边）。
enum RelicFrameStyle: Int, CaseIterable, Sendable {
    case none = 0
    case film = 1
    case white = 2

    var label: String {
        switch self {
        case .none: return "无框"
        case .film: return "片边"
        case .white: return "白边"
        }
    }
}

/// 全局成片设置（UserDefaults 持久化，对齐安卓 EditsStore 的整卷同款）。
enum RelicFrameSettings {
    private static let styleKey = "relic_frame_style"
    private static let dateKey = "relic_date_on"
    private static let revKey = "relic_frame_revision"

    static var style: RelicFrameStyle {
        get { RelicFrameStyle(rawValue: UserDefaults.standard.integer(forKey: styleKey)) ?? .white }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: styleKey) }
    }

    /// 默认关，对齐安卓 FrameEdit 的 dateOn=false。
    static var dateOn: Bool {
        get { UserDefaults.standard.bool(forKey: dateKey) }
        set { UserDefaults.standard.set(newValue, forKey: dateKey) }
    }

    /// 每次改设置 +1：让成片墙 ForEach 的 identity 变化，强制缩略图重新解码。
    static var revision: Int { UserDefaults.standard.integer(forKey: revKey) }
    static func bumpRevision() {
        UserDefaults.standard.set(revision + 1, forKey: revKey)
    }
}

// MARK: - 失败帧记录（C19）

/// 一帧带框失败的持久化记录。key = `<rollId>-<frameIndex>`，与成片文件名同源。
struct RelicFrameFailure: Codable, Sendable, Equatable, Identifiable {
    let key: String
    let rollId: String
    let frameIndex: Int
    let reason: String
    let revision: Int

    var id: String { key }

    init(rollId: String, frameIndex: Int, reason: String) {
        self.key = "\(rollId)-\(frameIndex)"
        self.rollId = rollId
        self.frameIndex = frameIndex
        self.reason = reason
        self.revision = RelicFrameSettings.revision
    }
}

enum RelicFrameFailures {
    private static let key = "relic_frame_failures"

    static func load() -> [RelicFrameFailure] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([RelicFrameFailure].self, from: data) else { return [] }
        return list
    }

    static func replace(_ list: [RelicFrameFailure]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func clearAll() { UserDefaults.standard.removeObject(forKey: key) }

    static func remove(rollId: String, frameIndex: Int) {
        let key = "\(rollId)-\(frameIndex)"
        replace(load().filter { $0.key != key })
    }
}

struct RelicPrintMeta: Sendable {
    let rollId: String
    let frameIndex: Int
    let takenAtMs: Int64
    let iso: Int?
    let filmDisplayName: String
    let filmStockId: String
    let printStockId: String
    /// C28：原片真实落盘格式（dng/heic/jpg/arw/nef…），取自 frame.handle 扩展名。
    /// 不是开关状态——降级成 HEIC 就写 heic，导出后可从 EXIF 反查拍摄时到底出了什么。
    let sourceFormat: String
}

private struct RelicRenderJob: Sendable {
    let name: String
    let masterPath: String
    let outPath: String
    /// C32：RAW 原片路径——引擎真片框必须从 RAW 渲染。母片是已印相的 JPG，
    /// 再送引擎会二次调色，且丢失 gate 裁切需要的 RAW 几何。
    let rawPath: String
    let meta: RelicPrintMeta
    /// C30：帧级编辑配方（相框/日期/漏光）。替代原来读全局 RelicFrameSettings。
    let edit: RelicFrameEdit
    /// C32：引擎配方（主线程构造，避免 StockCatalog 进后台闭包）。
    /// 用纯 String 字典而非 WireValue，绕开 Swift 6 的 Sendable 约束。
    let engineRecipe: [String: String]

    var style: RelicFrameStyle { RelicFrameStyle(rawValue: edit.style) ?? .white }
    var dateOn: Bool { edit.dateOn }
}

/// 一次 rebuild 的产物：待渲染任务 + 母片已被污染（不能生成带框版）的帧。
private struct RelicRenderPlan: Sendable {
    let jobs: [RelicRenderJob]
    let dirty: [RelicFrameFailure]
}

enum RelicPrintRenderer {

    /// 为所有已冲洗成片补齐带框版本，并全量校验已有带框版；返回本次失败帧。
    /// 失败帧的带框文件会被删除，`RelicPaths.printURL` 自动回退无框母片——
    /// 用户看到的是原始成片而不是空白格，暗房主页同时给出「重试 / 删除」入口。
    /// 放后台线程跑，避免几十张 1.5MP 图的解码/绘制卡住主线程。
    @discardableResult
    static func rebuild(rolls: [RollRecord]) async -> [RelicFrameFailure] {
        let plan = jobs(for: rolls)

        // 已存在的带框版做元数据级验真（不解码整图，几十张也在毫秒级）。
        // 坏文件直接删掉，让它进入本轮重渲。
        var failures = plan.dirty
        var toRetry: [RelicRenderJob] = []
        for job in plan.jobs {
            let url = URL(fileURLWithPath: job.outPath)
            if FileManager.default.fileExists(atPath: job.outPath),
               let reason = verifyFramed(at: url, decoding: false) {
                try? FileManager.default.removeItem(at: url)
                RelicDarkroomLog.write("FRAME INVALID \(job.name): \(reason)")
                failures.append(RelicFrameFailure(rollId: job.meta.rollId,
                                                  frameIndex: job.meta.frameIndex,
                                                  reason: "导出校验失败：\(reason)"))
            }
            if !FileManager.default.fileExists(atPath: job.outPath) { toRetry.append(job) }
        }
        let jobs = toRetry

        if !jobs.isEmpty {
            let fresh = await Task.detached(priority: .utility) { () -> [RelicFrameFailure] in
                var out: [RelicFrameFailure] = []
                for job in jobs {
                    // C32：片边档引擎渲染是 actor async，autoreleasepool 不能包 async 调用。
                    if let reason = await render(job: job) {
                        out.append(RelicFrameFailure(rollId: job.meta.rollId,
                                                     frameIndex: job.meta.frameIndex,
                                                     reason: reason))
                    }
                }
                return out
            }.value
            failures += fresh
        }

        // 仅保留当前 revision 的失败：切档后旧失败已随 invalidateAll 清空。
        let current = RelicFrameSettings.revision
        let result = failures.filter { $0.revision == current }
        RelicFrameFailures.replace(result)
        return result
    }

    /// 清掉所有带框成片与失败记录；下次 rebuild 会按当前设置全部重生成。
    static func invalidateAll() {
        try? FileManager.default.removeItem(at: RelicPaths.framedDirectory())
        RelicFrameFailures.clearAll()
    }

    /// 单帧重试（对齐安卓 EditActivity 的失败帧重试）：强制重渲一帧。
    /// 主线程构造 job（StockCatalog 不是 Sendable），后台渲染，返回失败原因（nil=成功）。
    @discardableResult
    static func retryOne(roll: RollRecord, frameIndex: Int) async -> String? {
        guard let job = job(roll: roll, frameIndex: frameIndex) else {
            return "找不到该帧的母片"
        }
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: job.outPath))
        let reason = await Task.detached(priority: .utility) {
            await render(job: job)
        }.value
        if reason == nil {
            RelicFrameFailures.remove(rollId: roll.rollId, frameIndex: frameIndex)
        } else if let reason {
            RelicFrameFailures.replace(RelicFrameFailures.load().filter {
                $0.key != "\(roll.rollId)-\(frameIndex)"
            } + [RelicFrameFailure(rollId: roll.rollId, frameIndex: frameIndex, reason: reason)])
        }
        return reason
    }

    /// 单帧删除：母片 / 备份 / 带框版三处一起删，清掉「已存入相册」与失败标记。
    /// 系统相册里已存的那份保持不动（和看图页长按删除口径一致）。
    static func discard(rollId: String, frameIndex: Int) {
        let name = "relic-\(rollId)-\(frameIndex).jpg"
        for dir in [RelicPaths.framedDirectory(), RelicPaths.developedDirectory(),
                    RelicPaths.printsBackupDirectory()] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        RelicSavedPrints.remove(rollId: rollId, frameIndex: frameIndex)
        RelicFrameFailures.remove(rollId: rollId, frameIndex: frameIndex)
        RelicDarkroomLog.write("DISCARD \(name)")
    }

    // MARK: 任务构造（主线程：StockCatalog 不是 Sendable，不能进 detached 闭包）

    private static func jobs(for rolls: [RollRecord]) -> RelicRenderPlan {
        let fm = FileManager.default
        var jobs: [RelicRenderJob] = []
        var dirty: [RelicFrameFailure] = []
        for roll in rolls where roll.status != RollContract.statusShooting &&
                                roll.status != RollContract.statusDeveloping {
            let display = StockCatalog.shared.stock(roll.filmStockId)?.name ?? roll.filmStockId
            let edits = RelicEditsStore.load(rollId: roll.rollId)  // C30：按卷配方
            for frame in roll.frames {
                let name = "relic-\(roll.rollId)-\(frame.index).jpg"
                guard let master = RelicPaths.masterPrintURL(name: name) else { continue }
                // 母片纯净契约（C19 / 安卓 vc114 MotherPurityContractTest）：
                // 母片一旦带 frame_style / date_imprint，说明档位被烤进母片——
                // 拒绝生成带框版，避免二次套框，并把原因报给用户。
                if let impurity = auditMother(path: master.path) {
                    dirty.append(RelicFrameFailure(rollId: roll.rollId,
                                                   frameIndex: frame.index,
                                                   reason: impurity))
                    continue
                }
                let out = RelicPaths.framedDirectory().appendingPathComponent(name)
                let edit = edits[frame.index] ?? .default
                guard let meta = meta(roll: roll, frame: frame, display: display) else { continue }
                // 已有带框版也要加入计划：rebuild 里会做元数据验真。
                jobs.append(RelicRenderJob(name: name, masterPath: master.path,
                                           outPath: out.path,
                                           rawPath: rawPath(for: frame), meta: meta,
                                           edit: edit, engineRecipe: engineRecipe(for: roll)))
            }
        }
        return RelicRenderPlan(jobs: jobs, dirty: dirty)
    }

    private static func job(roll: RollRecord, frameIndex: Int) -> RelicRenderJob? {
        guard let frame = roll.frames.first(where: { $0.index == frameIndex }) else { return nil }
        let name = "relic-\(roll.rollId)-\(frame.index).jpg"
        guard let master = RelicPaths.masterPrintURL(name: name) else { return nil }
        let display = StockCatalog.shared.stock(roll.filmStockId)?.name ?? roll.filmStockId
        guard let meta = meta(roll: roll, frame: frame, display: display) else { return nil }
        let edit = RelicEditsStore.edit(rollId: roll.rollId, frameIndex: frameIndex)
        return RelicRenderJob(name: name, masterPath: master.path,
                              outPath: RelicPaths.framedDirectory()
                                  .appendingPathComponent(name).path,
                              rawPath: rawPath(for: frame), meta: meta,
                              edit: edit, engineRecipe: engineRecipe(for: roll))
    }

    /// C32：RAW 原片路径（冲洗时从 undeveloped/frame.handle 读，带框版也要用它重渲）。
    private static func rawPath(for frame: FrameRecord) -> String {
        RelicPaths.undevelopedDirectory().appendingPathComponent(frame.handle).path
    }

    /// C32：从卷配方生成引擎参数（纯 String，主线程构造）。
    /// 与 RelicDeveloper.recipe(for:) 同源；新增 overscan 由 renderEngineFramed 叠加。
    private static func engineRecipe(for roll: RollRecord) -> [String: String] {
        var r: [String: String] = [:]
        if let film = StockCatalog.shared.stock(roll.filmStockId) {
            r["film_stock"] = film.id
            r["scan_film"] = film.isPositive ? "1" : "0"
            r["digital_intermediate"] = "0"
            if let p = film.targetPrint { r["print_stock"] = p }
        } else {
            r["film_stock"] = roll.filmStockId
        }
        if let paper = StockCatalog.shared.stock(roll.printStockId) {
            r["print_stock"] = paper.id  // 用户选纸优先
        }
        return r
    }

    /// C30：重建指定卷的全部带框版（编辑页保存后调用）。
    /// 先删掉本卷旧带框版，再按新配方重建——避免验真通过而残留旧档位的图。
    @discardableResult
    static func rebuildRoll(_ roll: RollRecord) async -> [RelicFrameFailure] {
        let name = "relic-\(roll.rollId)-"  // 前缀匹配本卷所有帧文件
        if let fm = try? FileManager.default.contentsOfDirectory(
            at: RelicPaths.framedDirectory(), includingPropertiesForKeys: nil) {
            for url in fm where url.lastPathComponent.hasPrefix(name) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return await rebuild(rolls: [roll])
    }

    private static func meta(roll: RollRecord, frame: FrameRecord,
                             display: String) -> RelicPrintMeta? {
        RelicPrintMeta(rollId: roll.rollId, frameIndex: frame.index,
                       takenAtMs: frame.takenAtMs, iso: frame.iso,
                       filmDisplayName: display, filmStockId: roll.filmStockId,
                       printStockId: roll.printStockId,
                       sourceFormat: (frame.handle as NSString).pathExtension.lowercased())
    }

    /// 母片纯净自检：只查元数据，不解码像素。返回 nil=干净；非 nil=污染原因。
    static func auditMother(path: String) -> String? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return nil // 读不了由 render 阶段报错，这里不误判
        }
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let comment = exif?[kCGImagePropertyExifUserComment as String] as? String ?? ""
        let desc = tiff?["ImageDescription"] as? String ?? ""
        if comment.contains("frame_style") || comment.contains("date_imprint") ||
           desc.contains("frame_style") {
            return "母片被相框档位污染，拒绝二次套框"
        }
        return nil
    }

    // MARK: 合成（预览与成片共用，保证所见即所得）

    /// 把母片按配方合成为带框图。maxSide 限制输入长边（成片 2400、预览更小）。
    /// 返回 (image, size)。纯内存、主线程可调用（预览）也可后台调用（成片）。
    static func composeImage(image src: UIImage, style: RelicFrameStyle,
                             edit: RelicFrameEdit, meta: RelicPrintMeta,
                             maxSide: CGFloat) -> (image: UIImage, size: CGSize) {
        // 老卷可能是 6MP 母片；先降到限制长边再画，避免外扩画布后内存翻倍。
        var image = src
        let srcMax = max(src.size.width, src.size.height)
        if srcMax > maxSide {
            let scale = maxSide / srcMax
            let sz = CGSize(width: src.size.width * scale, height: src.size.height * scale)
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
            image = UIGraphicsImageRenderer(size: sz, format: f).image { _ in
                src.draw(in: CGRect(origin: .zero, size: sz))
            }
        }

        let w = image.size.width, h = image.size.height
        // 白边/无框四边等宽；片边按真实 135 负片：左右窄片基、上下齿孔 + 橙色印刷带。
        // 不再沿用安卓「预览示意版」的等宽深底 + 米白小方块。
        let mx: CGFloat, my: CGFloat
        switch style {
        case .none:  mx = 0; my = 0
        case .white: mx = max(1, (min(w, h) * 0.06).rounded()); my = mx
        case .film:
            mx = max(3, (w * 0.025).rounded())     // 左右窄片基
            my = max(10, (w * 0.115).rounded())    // 上下齿孔 + 印刷带
        }
        let outSize = CGSize(width: w + mx * 2, height: h + my * 2)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true

        let rendered = UIGraphicsImageRenderer(size: outSize, format: format).image { _ in
            switch style {
            case .none:
                UIColor.black.setFill()
                UIRectFill(CGRect(origin: .zero, size: outSize))
            case .white:
                UIColor(red: 0.969, green: 0.961, blue: 0.941, alpha: 1).setFill()
                UIRectFill(CGRect(origin: .zero, size: outSize))
            case .film:
                drawFilmEdge(brand: meta.filmDisplayName, frame: meta.frameIndex + 1,
                             in: outSize, marginX: mx, marginY: my)
            }

            let picture = CGRect(x: mx, y: my, width: w, height: h)
            image.draw(in: picture)
            if style == .film {
                // 画面与片基交界处的橙色暗边（halation 印刷），预览与成片同源。
                UIColor(red: 0.757, green: 0.490, blue: 0.259, alpha: 0.42).setStroke()
                let edge = UIBezierPath(rect: picture)
                edge.lineWidth = max(1, w * 0.002)
                edge.stroke()
            }
            // C31：漏光只允许落在画面区，绝不涂到白边 / 片基上。
            if edit.leakOn, edit.leakSeed != 0 {
                drawLeak(seed: edit.leakSeed, in: picture)
            }
            if edit.dateOn { drawDate(meta: meta, in: picture) }
        }
        return (rendered, outSize)
    }

    /// 编辑页即时预览（主线程同步版，C30 遗留）：纯 2D 合成，快。
    /// C32 起编辑页改用 `previewImageAsync`，片边档走引擎真底片；本函数保留给
    /// 不需要引擎的调用点（以及异步引擎失败时的即时回落）。
    static func previewImage(roll: RollRecord, frameIndex: Int,
                             edit: RelicFrameEdit) -> UIImage? {
        guard let frame = roll.frames.first(where: { $0.index == frameIndex }) else { return nil }
        let name = "relic-\(roll.rollId)-\(frame.index).jpg"
        guard let master = RelicPaths.masterPrintURL(name: name),
              let src = UIImage(contentsOfFile: master.path) else { return nil }
        let display = StockCatalog.shared.stock(roll.filmStockId)?.name ?? roll.filmStockId
        guard let meta = meta(roll: roll, frame: frame, display: display) else { return nil }
        let style = RelicFrameStyle(rawValue: edit.style) ?? .white
        return composeImage(image: src, style: style, edit: edit,
                            meta: meta, maxSide: 1200).image
    }

    /// C33：引擎底图缓存。片边真底片只依赖 RAW + 胶卷配方 + 帧号，与日期/漏光无关；
    /// 缓存未叠加的「净底片」，切日期/漏光只重做一次廉价 2D 叠加，不再重跑引擎。
    /// NSCache 线程安全且自动响应内存警告，13 mini 上不会无限堆积。
    /// NSCache 本身线程安全，但 Swift 类型系统未标记 Sendable；显式包装以满足严格并发检查。
    private final class PreviewBaseCache: @unchecked Sendable {
        private let storage: NSCache<NSString, UIImage> = {
            let cache = NSCache<NSString, UIImage>()
            // 13 mini 内存是硬约束：1200px 底图约 5MB/帧，只留最近几帧。
            cache.countLimit = 6
            return cache
        }()
        func object(forKey key: NSString) -> UIImage? { storage.object(forKey: key) }
        func setObject(_ object: UIImage, forKey key: NSString) {
            storage.setObject(object, forKey: key)
        }
    }

    private static let previewBaseCache = PreviewBaseCache()

    private static func baseCacheKey(job: RelicRenderJob) -> NSString {
        "\(job.meta.rollId)-\(job.meta.frameIndex)-\(job.meta.filmStockId)-\(job.meta.printStockId)" as NSString
    }

    /// C33：编辑页异步预览。主线程构造 Sendable 的 job，后台渲染——
    /// 片边档走引擎交互预览（live 重印 + 草稿解码 + 免写盘），其余档走 2D。
    @MainActor
    static func previewImageAsync(roll: RollRecord, frameIndex: Int,
                                  edit: RelicFrameEdit) async -> UIImage? {
        guard let frame = roll.frames.first(where: { $0.index == frameIndex }) else { return nil }
        let name = "relic-\(roll.rollId)-\(frame.index).jpg"
        guard let master = RelicPaths.masterPrintURL(name: name) else { return nil }
        let display = StockCatalog.shared.stock(roll.filmStockId)?.name ?? roll.filmStockId
        guard let meta = meta(roll: roll, frame: frame, display: display) else { return nil }
        let style = RelicFrameStyle(rawValue: edit.style) ?? .white
        let raw = RelicPaths.undevelopedDirectory().appendingPathComponent(frame.handle)
        let job = RelicRenderJob(name: name, masterPath: master.path,
                                 outPath: "", rawPath: raw.path, meta: meta,
                                 edit: edit, engineRecipe: engineRecipe(for: roll))

        // 命中缓存：连后台任务都不用起，主线程直接叠加，切日期/漏光即时响应。
        if style == .film, FileManager.default.fileExists(atPath: raw.path),
           let base = previewBaseCache.object(forKey: baseCacheKey(job: job)) {
            return overlayDateLeak(on: base, edit: edit, meta: meta)
        }
        return await Task.detached(priority: .userInitiated) {
            await previewJob(job)
        }.value
    }

    /// 后台预览渲染：片边档优先引擎快路径，失败/RAW 缺失回落 2D。
    private static func previewJob(_ job: RelicRenderJob) async -> UIImage? {
        let style = job.style
        if style == .film, FileManager.default.fileExists(atPath: job.rawPath) {
            let key = baseCacheKey(job: job)
            let base: UIImage
            if let cached = previewBaseCache.object(forKey: key) {
                base = cached
            } else if let fresh = await engineFramedPreview(job: job) {
                previewBaseCache.setObject(fresh, forKey: key)
                base = fresh
            } else {
                guard let src = UIImage(contentsOfFile: job.masterPath) else { return nil }
                return composeImage(image: src, style: style, edit: job.edit,
                                    meta: job.meta, maxSide: 1200).image
            }
            return overlayDateLeak(on: base, edit: job.edit, meta: job.meta)
        }
        guard let src = UIImage(contentsOfFile: job.masterPath) else { return nil }
        return composeImage(image: src, style: style, edit: job.edit,
                            meta: job.meta, maxSide: 1200).image
    }

    /// C32：调用引擎从 RAW 渲染 135 真底片扫描件（overscan strip）。
    ///
    /// 与冲洗侧 `RelicDeveloper.recipe(for:)` 同源的配方 + 引擎原生 overscan 参数：
    ///   active=true / mode=strip / format=135 / holes=white / fog=1 / leaks=0 /
    ///   frame_number=本帧帧号 / edge_text=胶卷名（引擎侧自动从 film_stock 取显示名）。
    /// 引擎 `decode()` 会在 `prepared()` 里自动把输入裁到 3:2 片门，输出整条带片基的
    /// 底片——这就是安卓成片的同一条路径，不再用 UIKit 画示意齿孔。
    ///
    /// 漏光 / 日期不交给引擎（引擎的 overscan_leaks 是片基漏光、语义不同）：
    /// 引擎出图后再 2D 叠加，裁剪到画面矩形内，保持 C31 的「漏光不涂片基」契约。
    /// 引擎底片配方（成片与预览同源，只有渲染路径/分辨率不同）。
    private static func overscanRecipe(base: [String: WireValue],
                                       frameIndex: Int) -> [String: WireValue] {
        var recipe = base
        recipe["overscan_active"] = .bool(true)
        recipe["overscan_mode"] = .string("strip")
        recipe["overscan_format"] = .string("135")
        recipe["overscan_gate"] = .string("auto")
        recipe["overscan_holes"] = .string("white")
        recipe["overscan_carrier"] = .string("none")
        recipe["overscan_fog"] = .double(1)
        recipe["overscan_leaks"] = .double(0)
        recipe["overscan_pair"] = .bool(false)
        recipe["overscan_frame_number"] = .double(Double(frameIndex + 1))
        // 日期用 2D 叠加（与漏光同一条路径），避免引擎 date_imprint 依赖 EXIF 拍摄时间。
        recipe["date_imprint_active"] = .bool(false)
        return recipe
    }

    /// C33：编辑页预览专用——引擎 `render()` + `_interactivePreview` 快路径：
    /// live 重印、kernel 复用、草稿解码，直接拿 CGImage，不写盘、不做 JPEG 编解码。
    /// 与 MobileDocument 的交互预览同一条已在用的路径。
    private static func engineFramedPreview(job: RelicRenderJob) async -> UIImage? {
        var recipe = overscanRecipe(base: wireValues(from: job.engineRecipe, meta: job.meta),
                                    frameIndex: job.meta.frameIndex)
        recipe["_interactivePreview"] = .bool(true)
        recipe["_interactiveEdge"] = .double(1200)
        let geometry = MobileGeometry()

        let engine = MobileEngine()
        let display: CGImage
        do {
            let result = try await engine.render(url: URL(fileURLWithPath: job.rawPath),
                                                 recipe: recipe, megapixels: 1.5,
                                                 geometry: geometry)
            let working: CGImage
            if MobileFilmGate.presents(recipe) {
                working = result.image
            } else if let cropped = try? geometry.apply(to: result.image) {
                working = cropped
            } else {
                working = result.image
            }
            display = try await engine.canvasImage(working)
            await engine.close()
        } catch {
            await engine.close()
            RelicDarkroomLog.write("FRAME PREVIEW FAIL \(job.meta.rollId)-\(job.meta.frameIndex): \(error)")
            return nil
        }
        return UIImage(cgImage: display)
    }

    /// 成片路径：仍走 exportFiles（_exporting 色彩管线 + 内存预算校验），
    /// 只负责出「净底片」；日期/漏光交给调用方 overlayDateLeak 叠加。
    private static func engineFramedImage(job: RelicRenderJob) async -> UIImage? {
        await engineFramedImage(rawURL: URL(fileURLWithPath: job.rawPath),
                                recipe: overscanRecipe(
                                    base: wireValues(from: job.engineRecipe, meta: job.meta),
                                    frameIndex: job.meta.frameIndex),
                                meta: job.meta, megapixels: 6)
    }

    private static func engineFramedImage(rawURL: URL, recipe: [String: WireValue],
                                          meta: RelicPrintMeta,
                                          megapixels: Double) async -> UIImage? {
        let engine = MobileEngine()
        var options = MobileExportRecipe()
        options.format = .jpeg
        options.sizeMode = "megapixels"
        options.maximumMegapixels = megapixels
        options.quality = 0.95
        options.metadata = false
        options.location = false
        let files: [URL]
        do {
            files = try await engine.exportFiles(url: rawURL, recipe: recipe,
                                                 geometry: MobileGeometry(),
                                                 options: options, stem: "relic-framed")
            await engine.close()
        } catch {
            await engine.close()
            RelicDarkroomLog.write("FRAME ENGINE FAIL \(meta.rollId)-\(meta.frameIndex): \(error)")
            return nil
        }
        guard let out = files.first,
              let cg = CGImageSourceCreateWithURL(out as CFURL, nil)
                .flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) else { return nil }
        defer { try? FileManager.default.removeItem(at: out.deletingLastPathComponent()) }
        return UIImage(cgImage: fitLongEdge(cg, maxSide: 2400))
    }

    /// 日期/漏光 2D 叠加：裁剪到画面区，不涂到片基（C31 契约）。
    /// 两者都关时直接返回原图，省掉一次全尺寸渲染。
    private static func overlayDateLeak(on image: UIImage, edit: RelicFrameEdit,
                                        meta: RelicPrintMeta) -> UIImage {
        guard edit.leakOn || edit.dateOn else { return image }
        let w = image.size.width, h = image.size.height
        // 引擎输出整条底片：左右窄片基 + 上下齿孔/印刷带。画面区按安卓 FrameBorderLock
        // 实测口径（上带 0.059~0.141、下带 0.866~0.946、左右各 1%）取中间安全矩形。
        let picture = CGRect(x: w * 0.012, y: h * 0.146,
                             width: w * 0.976, height: h * 0.708)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
            if edit.leakOn, edit.leakSeed != 0 { drawLeak(seed: edit.leakSeed, in: picture) }
            if edit.dateOn { drawDate(meta: meta, in: picture) }
        }
    }

    /// 编辑页预览用（主线程）：直接从 StockCatalog 取胶卷/相纸配方。
    private static func engineRecipeValues(meta: RelicPrintMeta) -> [String: WireValue] {
        var r: [String: WireValue] = [:]
        r["film_stock"] = .string(meta.filmStockId)
        r["print_stock"] = .string(meta.printStockId)
        if let film = StockCatalog.shared.stock(meta.filmStockId) {
            r["scan_film"] = .bool(film.isPositive)
            r["digital_intermediate"] = .bool(false)
        }
        return r
    }

    /// 后台渲染用：把 jobs(for:) 在主线程预构造的纯 String 配方还原成 WireValue，
    /// 避免在 Task.detached 里访问非 Sendable 的 StockCatalog。
    private static func wireValues(from raw: [String: String],
                                   meta: RelicPrintMeta) -> [String: WireValue] {
        var r: [String: WireValue] = [:]
        for (key, value) in raw {
            switch value {
            case "1": r[key] = .bool(true)
            case "0": r[key] = .bool(false)
            default:  r[key] = .string(value)
            }
        }
        if r["film_stock"] == nil { r["film_stock"] = .string(meta.filmStockId) }
        if r["print_stock"] == nil { r["print_stock"] = .string(meta.printStockId) }
        return r
    }

    /// 长边限幅（引擎输出可能大于展示/成片目标）。
    private static func fitLongEdge(_ cg: CGImage, maxSide: CGFloat) -> CGImage {
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let long = max(w, h)
        guard long > maxSide else { return cg }
        let scale = maxSide / long
        let sz = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: sz, format: format).image { _ in
            UIImage(cgImage: cg).draw(in: CGRect(origin: .zero, size: sz))
        }.cgImage!
    }

    // MARK: 渲染（后台线程）

    /// C30：回读当前帧配方，用于渲染前/写盘前的「旧任务过期」守卫。
    private static func currentEdit(for job: RelicRenderJob) -> RelicFrameEdit {
        RelicEditsStore.edit(rollId: job.meta.rollId, frameIndex: job.meta.frameIndex)
    }

    /// 返回 nil=成功；非 nil=失败原因（会进失败列表、UI 可重试/删除）。
    /// C32：MobileEngine 是 actor，引擎渲染路径需 async。
    private static func render(job: RelicRenderJob) async -> String? {
        // 连续改配方时旧任务可能还在跑：开头回读当前配方比对，过期就放弃。
        guard currentEdit(for: job) == job.edit else { return nil }

        // C32：片边档改由引擎从 RAW 渲染「真底片扫描件」（135 overscan strip）。
        // 引擎从 RAW 出片，母片保持纯净；2D 只在引擎图上叠加漏光/日期。
        // RAW 缺失（老卷 / 用户清理未冲洗目录）时回落 2D 片边，保证成片不丢。
        let rendered: UIImage
        let outSize: CGSize
        if job.style == .film,
           FileManager.default.fileExists(atPath: job.rawPath),
           let engineBase = await engineFramedImage(job: job) {
            rendered = overlayDateLeak(on: engineBase, edit: job.edit, meta: job.meta)
            outSize = rendered.size
        } else {
            guard let src = UIImage(contentsOfFile: job.masterPath) else { return "母片无法解码" }
            if let impurity = auditMother(path: job.masterPath) { return impurity }
            let composed = composeImage(image: src, style: job.style, edit: job.edit,
                                        meta: job.meta, maxSide: 2400)
            rendered = composed.image
            outSize = composed.size
        }

        guard let jpeg = rendered.jpegData(compressionQuality: 0.95) else { return "JPEG 编码失败" }
        // 写盘前再查一次：防止慢一步的旧配方任务覆盖新配方的结果。
        guard currentEdit(for: job) == job.edit else { return nil }
        let url = URL(fileURLWithPath: job.outPath)
        guard writeWithExif(jpeg: jpeg, to: url, meta: job.meta,
                            size: outSize, style: job.style, dateOn: job.dateOn,
                            edit: job.edit) else {
            return "带框成片写盘失败"
        }
        // C19 导出验真：落盘后立即回读，解码失败 / 空文件 / 尺寸异常一律视为失败，
        // 删掉半成品 → 展示层回退无框母片，不会留空白格。
        if let reason = verifyFramed(at: url, decoding: true) {
            try? FileManager.default.removeItem(at: url)
            return "导出校验失败：\(reason)"
        }
        return nil
    }

    /// 导出验真：对齐安卓 ExportVerifier 的「可解码 / 尺寸 / 非空」三项。
    /// decoding=false 用于 rebuild 时已有文件的元数据级快检（不解码整图）。
    private static func verifyFramed(at url: URL, decoding: Bool) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return "文件不存在" }
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        guard size > 4096 else { return "文件为空" }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return "无法打开" }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int, w > 0,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int, h > 0 else {
            return "尺寸异常"
        }
        if decoding, CGImageSourceCreateImageAtIndex(source, 0, nil) == nil {
            return "无法解码"
        }
        return nil
    }

    /// C31：135 负片真片边（对齐安卓引擎 overscan 成片，不再用早期「预览示意版」）。
    /// 实测口径来自安卓 FrameBorderLock：白齿孔 L≥215、橙字 (193,125,66)、暗片基 R≤90；
    /// 齿孔几何按 135 标准 2.8×1.98mm、pitch 3.81mm（相对 36mm 画幅宽）。
    /// 纯 2D 绘制，母片不动，预览与成片共用同一函数。
    private static func drawFilmEdge(brand: String, frame: Int,
                                     in outSize: CGSize, marginX: CGFloat, marginY: CGFloat) {
        // 暗片基：略带暖棕，避免死黑；左右窄边 + 上下片边一次铺满，画面随后覆盖。
        UIColor(red: 0.071, green: 0.063, blue: 0.055, alpha: 1).setFill()
        UIRectFill(CGRect(origin: .zero, size: outSize))

        let pictureW = outSize.width - marginX * 2
        let holeW = max(4, (pictureW * 0.075).rounded())
        let holeH = max(3, (pictureW * 0.045).rounded())
        let pitch = max(holeW + 2, (pictureW * 0.105).rounded())
        let radius = min(holeW, holeH) * 0.2
        let bandH = min(marginY * 0.5, pictureW * 0.055)  // 齿孔带高度
        let holeColor = UIColor(red: 0.94, green: 0.93, blue: 0.90, alpha: 1)
        let orange = UIColor(red: 0.757, green: 0.490, blue: 0.259, alpha: 0.95)

        // 上齿孔带贴外缘，下齿孔带贴外缘；印刷带都紧贴画面。
        let pictureBottom = outSize.height - marginY
        let lowerBandY = pictureBottom + (marginY - bandH)
        for bandY in [(bandH - holeH) / 2, lowerBandY] {
            holeColor.setFill()
            var x = marginX + (pitch - holeW) / 2
            while x < outSize.width - marginX - holeW {
                let r = CGRect(x: x, y: bandY, width: holeW, height: holeH)
                UIBezierPath(roundedRect: r, cornerRadius: radius).fill()
                x += pitch
            }
        }

        // 橙色印刷：品牌 + 帧号 + 刻度，上下两条带对称（对齐引擎「KODAK 字 / 刻度 / 帧号」）。
        let fontSize = max(8, (marginY * 0.30).rounded())
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: orange,
            .kern: fontSize * 0.08,
        ]
        let code = String(format: "%02dA", frame)
        let inset = marginX + fontSize * 0.4
        let printH = marginY - bandH
        for bandTop in [bandH, pictureBottom] {
            let textY = bandTop + (printH - fontSize) / 2
            (brand as NSString).draw(at: CGPoint(x: inset, y: textY), withAttributes: attrs)
            let codeW = (code as NSString).size(withAttributes: attrs).width
            (code as NSString).draw(
                at: CGPoint(x: outSize.width - marginX - codeW - fontSize * 0.4, y: textY),
                withAttributes: attrs)
            orange.setFill()
            var tickX = inset
            while tickX < outSize.width - marginX {
                UIRectFill(CGRect(x: tickX, y: bandTop + printH - fontSize * 0.22,
                                  width: max(1, fontSize * 0.06), height: fontSize * 0.22))
                tickX += pitch
            }
        }
    }

    /// C30：2D 漏光合成（对齐安卓 LeakRenderer 的视觉口径，但用确定性 seed）。
    /// seed → 伪随机数决定：漏光从哪条边进入、色相（琥珀/暖红/青）、宽度与强度。
    /// 必须确定性——同一 seed 在编辑页预览与最终成片必须完全一致。
    private static func drawLeak(seed: Int64, in rect: CGRect) {
        var rng = LeakRNG(seed: seed)
        let edges = [0, 1, 2, 3]  // 左 / 右 / 上 / 下
        let edge = edges[Int(rng.next() % 4)]
        let hues: [CGFloat] = [0.08, 0.02, 0.55]  // 琥珀 / 暖红 / 青
        let hue = hues[Int(rng.next() % UInt64(hues.count))]
        let warm = hue < 0.3
        let strength: CGFloat = 0.28 + CGFloat(rng.next() % 100) / 100 * 0.34  // 0.28~0.62
        let band: CGFloat = 0.18 + CGFloat(rng.next() % 100) / 100 * 0.22      // 短边占比

        let shortSide = min(rect.width, rect.height)
        let thickness = shortSide * band
        let base = UIColor(hue: hue, saturation: warm ? 0.9 : 0.55,
                           brightness: 1.0, alpha: strength)
        let color = base.cgColor
        let clear = base.withAlphaComponent(0).cgColor

        let ctx = UIGraphicsGetCurrentContext()
        ctx?.saveGState()
        // C31 根因修复：渐变起点前会继续铺色（drawsBeforeStartLocation），
        // 不裁剪就会把白边 / 片基一起染上。只让漏光落在画面矩形内。
        UIBezierPath(rect: rect).addClip()
        // 渐变从漏光边往画面内衰减，模拟光线从片盒缝隙斜射进来。
        let start: CGPoint, end: CGPoint
        switch edge {
        case 0: start = CGPoint(x: rect.minX, y: rect.midY); end = CGPoint(x: rect.minX + thickness, y: rect.midY)
        case 1: start = CGPoint(x: rect.maxX, y: rect.midY); end = CGPoint(x: rect.maxX - thickness, y: rect.midY)
        case 2: start = CGPoint(x: rect.midX, y: rect.minY); end = CGPoint(x: rect.midX, y: rect.minY + thickness)
        default: start = CGPoint(x: rect.midX, y: rect.maxY); end = CGPoint(x: rect.midX, y: rect.maxY - thickness)
        }
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [color, clear] as CFArray,
                                     locations: [0, 1]) {
            ctx?.drawLinearGradient(gradient, start: start, end: end,
                                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        ctx?.restoreGState()
    }

    /// 轻量确定性伪随机（splitmix64），避免引入 Foundation 之外依赖。
    private struct LeakRNG {
        private var state: UInt64
        init(seed: Int64) { state = UInt64(bitPattern: seed) &+ 0x9E3779B97F4A7C15 }
        mutating func next() -> UInt64 {
            state = state &+ 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    /// CONTAX T3 风格日期戳：画面内右下角、橙黄点阵感、按该帧真实拍摄时刻。
    /// 不写到白边/片边上（安卓明确口径：日期属于画面层）。
    private static func drawDate(meta: RelicPrintMeta, in rect: CGRect) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yy.MM.dd"
        let taken = Date(timeIntervalSince1970: Double(meta.takenAtMs) / 1000.0)
        let text = f.string(from: taken)

        let shortSide = min(rect.width, rect.height)
        let size = max(11, shortSide * 0.034)
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .bold)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor(red: 1.0, green: 0.55, blue: 0.12, alpha: 0.96),
            .kern: 1.4,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let sz = s.size()
        let point = CGPoint(x: rect.maxX - sz.width - shortSide * 0.045,
                            y: rect.maxY - sz.height - shortSide * 0.035)

        // 极淡的橙色光晕，模拟机身 LED 在底片上的轻微扩散。
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.orange.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = size * 0.4
        shadow.shadowOffset = .zero
        attrs[.shadow] = shadow
        NSAttributedString(string: text, attributes: attrs).draw(at: point)
        s.draw(at: point)
    }

    // MARK: EXIF（对齐 ContaxExif.kt，全部为模拟值，无真实机型信息）

    private static func writeWithExif(jpeg: Data, to url: URL, meta: RelicPrintMeta,
                                      size: CGSize, style: RelicFrameStyle,
                                      dateOn: Bool, edit: RelicFrameEdit) -> Bool {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return false }
        let buffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            buffer, "public.jpeg" as CFString, 1, nil) else { return false }

        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        // 文件时间用冲洗/生成时刻，避免系统相册按拍摄时间把成片排到历史位置。
        let fileDate = f.string(from: Date())
        let taken = Date(timeIntervalSince1970: Double(meta.takenAtMs) / 1000.0)
        let takenDate = f.string(from: taken)

        let comment: [String: Any] = [
            "film": meta.filmStockId,
            "print": meta.printStockId,
            "roll": meta.rollId,
            "frame": meta.frameIndex,
            "film_name": meta.filmDisplayName,
            "orig_taken_at": meta.takenAtMs,
            "orig_taken_at_text": takenDate,
            "frame_style": style.rawValue,
            "date_imprint": dateOn,
            "engine": "Relic Cam + SpektraLab Engine",
            // C28：原片真实格式，导出到电脑后查 EXIF UserComment.source_format 即可确认真伪。
            "source_format": meta.sourceFormat,
            // C30：按卷编辑配方——漏光开关与 seed（每次保存换新，成片可追溯）。
            "leak_on": edit.leakOn,
            "leak_seed": edit.leakSeed,
        ]
        let commentJSON = (try? JSONSerialization.data(withJSONObject: comment, options: []))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        // ImageDescription 在 ImageIO 里没有独立的顶层常量；放 TIFF 字典里。
        // 用字面量键：ImageIO 对未知 key 直接忽略，不会因 SDK 差异编译失败。
        let tiff: [String: Any] = [
            kCGImagePropertyTIFFMake as String: "CONTAX",
            kCGImagePropertyTIFFModel as String: "T3",
            kCGImagePropertyTIFFSoftware as String: "Relic Cam + SpektraLab Engine",
            "ImageDescription": "film=\(meta.filmStockId) print=\(meta.printStockId)",
        ]
        var exif: [String: Any] = [
            kCGImagePropertyExifDateTimeOriginal as String: fileDate,
            kCGImagePropertyExifDateTimeDigitized as String: fileDate,
            kCGImagePropertyExifFNumber as String: 2.8,
            kCGImagePropertyExifFocalLength as String: 35.0,
            kCGImagePropertyExifUserComment as String: commentJSON,
            "LensModel": meta.filmDisplayName,
            "BodySerialNumber": meta.rollId,
        ]
        if let iso = meta.iso, iso > 0 {
            exif[kCGImagePropertyExifISOSpeedRatings as String] = [iso]
        }
        let props: [String: Any] = [
            kCGImagePropertyTIFFDictionary as String: tiff,
            kCGImagePropertyExifDictionary as String: exif,
        ]

        CGImageDestinationAddImageFromSource(dest, source, 0, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return false }
        return buffer.write(to: url, atomically: true)
    }
}

// MARK: - 暗房里的成片相框设置卡

struct RelicFrameSettingsCard: View {
    /// 同步闭包：父视图自己起 Task 重建数据并直接进成片大图页，避免把非 Sendable
    /// 的 async 闭包捕获进 @Sendable 的 Task 初始化器（Swift 6 strict concurrency）。
    let onChange: () -> Void

    @State private var style: RelicFrameStyle = RelicFrameSettings.style
    @State private var dateOn: Bool = RelicFrameSettings.dateOn

    // T3 机身的黄铜/暖白色，和暗房配色统一；不用系统 Picker/Toggle 的蓝绿控件。
    private let brass = Color(red: 0.95, green: 0.84, blue: 0.45)

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                Text("相框")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.5))
                ForEach(RelicFrameStyle.allCases, id: \.rawValue) { s in
                    Button {
                        guard style != s else { return }
                        style = s
                        apply(style: s, date: dateOn)
                    } label: {
                        Text(s.label)
                            .font(.system(size: 12, weight: style == s ? .bold : .regular))
                            .foregroundColor(style == s
                                ? Color(red: 0.12, green: 0.07, blue: 0.06)
                                : .white.opacity(0.65))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(style == s ? brass : Color.white.opacity(0.07))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 6) {
                Button {
                    dateOn.toggle()
                    apply(style: style, date: dateOn)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: dateOn ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 13))
                        Text("日期戳")
                            .font(.system(size: 12))
                    }
                    .foregroundColor(dateOn ? brass : .white.opacity(0.55))
                }
                .buttonStyle(.plain)
                Spacer()
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color.white.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                )
        )
    }

    private func apply(style s: RelicFrameStyle, date d: Bool) {
        RelicFrameSettings.style = s
        RelicFrameSettings.dateOn = d
        RelicFrameSettings.bumpRevision()
        RelicPrintRenderer.invalidateAll() // 同时清掉旧失败记录，切档后全部重新验真
        // 不再原地转进度圈：父视图重建完数据后直接进成片大图页看新效果。
        onChange()
    }
}

// MARK: - 失败帧卡片（C19，对齐安卓 EditActivity 的失败帧计数 + 重试/删除）

/// 只在有失败帧时出现。紧凑暗红底 + 黄铜按钮，与暗房 T3 风格统一；
/// 不堆说明文字、不用系统 Segmented/Toggle（C17 用户反馈）。
struct RelicFrameFailureCard: View {
    let failures: [RelicFrameFailure]
    let rolls: [RollRecord]
    let onRetry: (RelicFrameFailure) -> Void
    let onDelete: (RelicFrameFailure) -> Void
    let onRetryAll: () -> Void

    private let brass = Color(red: 0.95, green: 0.84, blue: 0.45)

    private func name(of rollId: String) -> String {
        guard let roll = rolls.first(where: { $0.rollId == rollId }) else { return rollId }
        return StockCatalog.shared.stock(roll.filmStockId)?.name ?? roll.filmStockId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 1.0, green: 0.62, blue: 0.45))
                Text("成片异常 · \(failures.count) 张")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color(red: 1.0, green: 0.84, blue: 0.77))
                Spacer()
                Button("全部重试") { onRetryAll() }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(brass)
                    .buttonStyle(.plain)
            }
            ForEach(failures) { f in
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("第 \(f.frameIndex + 1) 张 · \(name(of: f.rollId))")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.85))
                        Text(f.reason)
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.5))
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 5) {
                        Button("重试") { onRetry(f) }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(brass)
                            .buttonStyle(.plain)
                        Button("删除") { onDelete(f) }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.red.opacity(0.85))
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color(red: 0.16, green: 0.055, blue: 0.055))
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .stroke(Color(red: 1.0, green: 0.62, blue: 0.45).opacity(0.2), lineWidth: 0.5))
        )
    }
}
