import SwiftUI

// MARK: - 安卓式成片编辑页（阶段 C30）
//
// 对齐安卓 EditActivity：冲洗完成后进编辑页，逐卷选「相框 / 日期 / 漏光」，
// 切换即时预览，底部「保存」应用整卷。
//
// 与安卓的刻意差异（保留 C16 架构）：
//   - 安卓把框/日期烤进引擎重渲（overscan/date_imprint），保存要重导原片 1~4s/帧；
//     iOS 保持「母片纯净 + Framed/ 2D 后处理」，保存只重建本卷带框版，不碰引擎。
//   - 漏光 seed 在编辑页内固定（预览=成片所见即所得）；提供「换一个」按钮手动换形态，
//     而不是安卓「每次保存必换」——后者会让用户保存后成片与刚看的预览对不上。

@MainActor
struct RelicEditView: View {
    let roll: RollRecord
    let onSave: () -> Void
    let onClose: () -> Void

    private let brass = Color(red: 0.95, green: 0.84, blue: 0.45)
    private let redBg = Color(red: 0.10, green: 0.0, blue: 0.0)

    @State private var pos: Int = 0
    @State private var style: Int = RelicFrameStyle.white.rawValue
    @State private var dateOn: Bool = false
    @State private var leakOn: Bool = false
    @State private var leakSeed: Int64 = 0
    @State private var preview: UIImage? = nil
    /// C32：异步预览的去抖令牌，只有最后一次请求能覆盖预览。
    @State private var previewToken: UInt64 = 0
    @State private var dirty = false
    @State private var saving = false
    @State private var showDiscard = false
    @State private var notice: String? = nil

    private var indices: [Int] { roll.frames.sorted { $0.index < $1.index }.map(\.index) }
    private var currentIndex: Int { indices.indices.contains(pos) ? indices[pos] : (indices.first ?? 0) }

    var body: some View {
        NavigationStack {
            ZStack {
                redBg.ignoresSafeArea()
                VStack(spacing: 12) {
                    if indices.isEmpty {
                        Spacer()
                        Text("这一卷没有可编辑的成片").foregroundColor(.white.opacity(0.6))
                        Spacer()
                    } else {
                        // 帧计数 + 左右滑提示
                        HStack(spacing: 10) {
                            Button {
                                if pos > 0 { withAnimation { pos -= 1 } }
                            } label: {
                                Image(systemName: "chevron.left")
                            }
                            .disabled(pos <= 0)
                            .foregroundColor(pos > 0 ? brass : .white.opacity(0.2))

                            Text("\(pos + 1) / \(indices.count)")
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundColor(brass)

                            Button {
                                if pos < indices.count - 1 { withAnimation { pos += 1 } }
                            } label: {
                                Image(systemName: "chevron.right")
                            }
                            .disabled(pos >= indices.count - 1)
                            .foregroundColor(pos < indices.count - 1 ? brass : .white.opacity(0.2))
                        }
                        .padding(.top, 4)

                        // 预览（TabView 手势切帧）
                        TabView(selection: $pos) {
                            ForEach(indices.indices, id: \.self) { i in
                                ZStack {
                                    if let preview {
                                        Image(uiImage: preview)
                                            .resizable().scaledToFit()
                                    } else {
                                        Image(systemName: "photo")
                                            .font(.system(size: 40))
                                            .foregroundColor(.white.opacity(0.25))
                                    }
                                }
                                .tag(i)
                            }
                        }
                        .tabViewStyle(.page(indexDisplayMode: .never))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 16)

                        // 三档相框 pill
                        VStack(spacing: 8) {
                            HStack(spacing: 8) {
                                Text("相框")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.5))
                                    .frame(width: 36, alignment: .leading)
                                ForEach(RelicFrameStyle.allCases, id: \.rawValue) { s in
                                    pill(label: s.label, selected: style == s.rawValue) {
                                        guard style != s.rawValue else { return }
                                        style = s.rawValue; markDirty(); refreshPreview()
                                    }
                                }
                            }
                            HStack(spacing: 10) {
                                pill(label: "日期戳", selected: dateOn) {
                                    dateOn.toggle(); markDirty(); refreshPreview()
                                }
                                pill(label: "漏光", selected: leakOn) {
                                    leakOn.toggle()
                                    if leakOn && leakSeed == 0 { leakSeed = RelicFrameEdit.freshLeakSeed() }
                                    markDirty(); refreshPreview()
                                }
                                if leakOn {
                                    Button {
                                        leakSeed = RelicFrameEdit.freshLeakSeed()
                                        markDirty(); refreshPreview()
                                    } label: {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .foregroundColor(brass)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 16)

                        if let notice {
                            Text(notice).font(.system(size: 11)).foregroundColor(.red.opacity(0.9))
                        }

                        // 底部保存
                        Button {
                            Task { await save() }
                        } label: {
                            HStack(spacing: 7) {
                                if saving { ProgressView().tint(.black) }
                                Image(systemName: "checkmark.circle.fill")
                                Text("保存编辑 · 应用到整卷")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(brass)
                            .cornerRadius(9)
                        }
                        .disabled(saving)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                    }
                }
            }
            .navigationTitle("成片编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("返回") { attemptClose() }.foregroundColor(brass)
                }
            }
        }
        .task { loadCurrent() }
        .onChange(of: pos) { _, _ in loadCurrent() }
        .confirmationDialog("放弃本次编辑？", isPresented: $showDiscard, titleVisibility: .visible) {
            Button("放弃", role: .destructive) { onClose() }
            Button("继续编辑", role: .cancel) {}
        }
    }

    // MARK: UI 组件

    private func pill(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: selected ? .bold : .regular))
                .foregroundColor(selected ? Color(red: 0.12, green: 0.07, blue: 0.06)
                                          : .white.opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(Capsule().fill(selected ? brass : Color.white.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    // MARK: 逻辑

    private func markDirty() { dirty = true }

    /// 载入当前帧的已存配方（没存过 = 默认白边/日期关/漏光关）。
    private func loadCurrent() {
        let edit = RelicEditsStore.edit(rollId: roll.rollId, frameIndex: currentIndex)
        style = edit.style
        dateOn = edit.dateOn
        leakOn = edit.leakOn
        leakSeed = edit.leakSeed
        refreshPreview()
    }

    /// C32：先给一张 2D 快预览占位，再后台跑引擎真片框覆盖。
    /// 片边档引擎渲染是同步 Metal 管线，不能在主线程跑；去抖避免快速切帧时
    /// 旧任务晚到覆盖新帧的预览。
    private func refreshPreview() {
        let edit = RelicFrameEdit(style: style, dateOn: dateOn,
                                  leakOn: leakOn, leakSeed: leakSeed)
        let frameIndex = currentIndex
        let quick = RelicPrintRenderer.previewImage(roll: roll,
                                                    frameIndex: frameIndex, edit: edit)
        preview = quick
        // 非片边档 2D 合成已是最终结果，不必再起后台任务重复一次。
        // 片边档：缓存命中时 previewImageAsync 会在主线程直接叠加返回，也不会起后台任务。
        guard (RelicFrameStyle(rawValue: edit.style) ?? .white) == .film else {
            previewToken &+= 1
            return
        }
        let token = previewToken
        previewToken &+= 1
        Task { @MainActor in
            guard let image = await RelicPrintRenderer.previewImageAsync(
                roll: roll, frameIndex: frameIndex, edit: edit), token == self.previewToken
            else { return }
            self.preview = image
        }
    }

    private func attemptClose() {
        if dirty { showDiscard = true } else { onClose() }
    }

    private func save() async {
        saving = true
        notice = nil
        let edit = RelicFrameEdit(style: style, dateOn: dateOn,
                                  leakOn: leakOn, leakSeed: leakSeed)
        RelicEditsStore.applyTo(rollId: roll.rollId, frameIndices: indices, edit: edit)
        _ = await RelicPrintRenderer.rebuildRoll(roll)
        saving = false
        dirty = false
        onSave()
    }
}
