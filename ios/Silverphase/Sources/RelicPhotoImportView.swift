import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

// MARK: - 相册导入 RAW（C26）
//
// 把 iPhone 已经拍好的 ProRAW / 普通照片从系统照片图库导进来，新建一卷
// 「待冲洗」胶卷，直接进暗房冲洗。对齐安卓 GalleryActivity 的导入流程：
//   - 先用 PHPicker 优先取原始 RAW 资源（LibraryPhotoPicker.loadOriginalRAW），
//     拿不到再退回兼容格式（JPEG/HEIC）——绝不把 RAW 的 JPEG 预览当原片。
//   - 导入的文件落到未冲洗目录，帧记录 handle 指向它，引擎冲洗时
//     MobileEngine 按 metadata.isRaw → CIRAWFilter 走 RAW 会话。
//
// 胶卷选择：导入的照片用所选胶卷的配方冲洗（film_stock / print_stock）。

struct RelicPhotoImportView: View {
    @Environment(\.dismiss) private var dismiss
    private let store = RelicRollStore.shared

    let onImported: (String, Int) -> Void   // (rollId, 成功张数)

    @State private var films = RelicFilmCatalog.pickerFilms
    @State private var selectedFilmID: String = ""
    @State private var showingPicker = false
    @State private var importing = false
    @State private var progress = ""
    @State private var resultMessage: String? = nil
    @State private var importedRollID: String? = nil
    @State private var importedCount = 0

    private var selectedFilm: Stock? {
        films.first { $0.id == selectedFilmID } ?? films.first
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.08, green: 0.055, blue: 0.06).ignoresSafeArea()
                VStack(spacing: 20) {
                    Text("从照片图库导入")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(.white)
                    Text("选好的照片会装进一卷新胶卷，回暗房即可冲洗。\niPhone 的 ProRAW（DNG）会按 RAW 原片冲洗。")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.55))
                        .multilineTextAlignment(.center)

                    // 胶卷选择
                    VStack(alignment: .leading, spacing: 6) {
                        Text("用哪卷胶片冲洗").font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.yellow.opacity(0.85))
                        Picker("胶卷", selection: $selectedFilmID) {
                            ForEach(films) { stock in
                                Text(stock.name).tag(stock.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.yellow)
                        .onAppear {
                            if selectedFilmID.isEmpty { selectedFilmID = films.first?.id ?? "" }
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.06)).cornerRadius(10)

                    if importing {
                        VStack(spacing: 8) {
                            ProgressView().tint(.yellow)
                            Text(progress).font(.system(size: 12)).foregroundColor(.white.opacity(0.7))
                        }
                        .frame(height: 60)
                    } else {
                        Button {
                            showingPicker = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "photo.on.rectangle.angled")
                                Text("选择照片 / RAW")
                            }
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 28).padding(.vertical, 13)
                            .background(Color.yellow).cornerRadius(9)
                        }
                    }

                    Spacer()
                }
                .padding(.top, 24).padding(.horizontal, 20)
            }
            .navigationTitle("导入照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundColor(.yellow)
                }
            }
            .sheet(isPresented: $showingPicker) {
                LibraryPhotoPicker(
                    isPresented: $showingPicker,
                    onStart: { count in
                        importing = true
                        progress = "读取 \(count) 张…"
                        return true
                    },
                    onProgress: { idx, total, name in
                        progress = "读取 \(idx)/\(total)：\(name)"
                    },
                    onFinish: { files, skipped, errors in
                        Task { @MainActor in
                            await importFiles(files, skipped: skipped, errors: errors)
                        }
                    }
                )
            }
            .alert("导入结果", isPresented: Binding(
                get: { resultMessage != nil },
                set: { if !$0 { resultMessage = nil } }
            )) {
                Button("好") {
                    if importedRollID != nil, importedCount > 0 {
                        onImported(importedRollID!, importedCount)
                    }
                    dismiss()
                }
            } message: {
                Text(resultMessage ?? "")
            }
        }
    }

    /// 把选中的照片写成一卷待冲洗卷。RAW 原片按扩展名落盘，交给引擎 RAW 会话。
    @MainActor
    private func importFiles(_ files: [LibraryPhotoImport], skipped: Int, errors: [String]) async {
        importing = false
        guard !files.isEmpty else {
            let detail = errors.first ?? "没有选中可用的照片。"
            resultMessage = "导入失败：\(detail)"
            return
        }
        guard let stock = selectedFilm else {
            resultMessage = "导入失败：没有可用胶卷。"
            return
        }
        let printID = stock.targetPrint ?? StockCatalog.shared.papers.first?.id ?? ""
        // 新建一卷 — loadFilm 是同步 actor 方法，返回 status=shooting 的卷。
        let roll = await store.loadFilm(filmStockId: stock.id, printStockId: printID)
        let dir = RelicPaths.undevelopedDirectory()
        var ok = 0
        for file in files {
            let ext = (file.name as NSString).pathExtension.lowercased()
            // 保留 RAW 的真实扩展名（dng/arw/nef/cr3…），引擎靠 UTType 判定 isRaw。
            let safeExt = ext.isEmpty ? "dng" : ext
            let name = "frame-\(roll.rollId)-\(ok).\(safeExt)"
            let dest = dir.appendingPathComponent(name)
            do {
                try FileManager.default.removeItemIfExists(at: dest)
                try FileManager.default.copyItem(at: file.url, to: dest)
                let added = await store.appendFrame(to: roll.rollId, handle: name, iso: nil, shot: "")
                if added { ok += 1 }
                else { try? FileManager.default.removeItem(at: dest) }
            } catch {
                try? FileManager.default.removeItem(at: dest)
            }
        }
        if ok == 0 {
            resultMessage = "导入失败：照片无法写入底片目录。\n\(errors.first ?? "")"
            return
        }
        importedRollID = roll.rollId
        importedCount = ok
        var rawCount = 0
        for file in files {
            let info = await Task.detached(priority: .utility) {
                MobileImageMetadata.read(file.url)
            }.value
            if info.isRaw { rawCount += 1 }
        }
        let extra = skipped > 0 ? "，跳过 \(skipped) 张" : ""
        let rawNote = rawCount > 0 ? "（其中 \(rawCount) 张 RAW 原片）" : ""
        resultMessage = "已装进「\(stock.name)」\(ok) 张\(rawNote)\(extra)。\n回暗房点「冲洗」即可。"
    }
}

// MARK: - FileManager 小工具
private extension FileManager {
    func removeItemIfExists(at url: URL) {
        guard fileExists(atPath: url.path) else { return }
        try? removeItem(at: url)
    }
}
