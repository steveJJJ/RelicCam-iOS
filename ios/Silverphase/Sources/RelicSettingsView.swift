import SwiftUI

// MARK: - 相机设置（C27）
//
// 顶栏第三个键（三条滑杆「设置」）点开的面板。此前 RAW 拍摄只能靠
// RelicRollStore 里的工程师开关 rawNegativeEnabled 改存储文件，App 内没有入口。
// 本面板把该开关暴露成可见的 Toggle：
//   - 开：快门同时保存 ProRAW / Bayer DNG 作未冲洗底片，暗房冲洗走 CIRAWFilter RAW 会话；
//   - 关：快门保存 HEIC/JPEG。
// 切换后由 RelicCameraView 的 onChange 落盘 + updateCapturePreferences 立即生效，
// 不重启 AVCaptureSession（对齐安卓工程师模式的即时切换口径）。
//
// 另附「从相册导入 RAW」入口：iOS 上 iPhone 已拍好的 ProRAW 由暗房导入页处理，
// 这里只做跳转，避免把 PhotoKit 权限/选取器逻辑重复搬进相机页。

struct RelicSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    /// 面板内自持开关状态：出现时用当前生效值初始化，只有用户拨动才回调外层。
    /// 不走 Binding，避免外层镜像值初始化时误触发落盘/提示。
    @State private var rawEnabled = false
    let currentRAW: Bool
    let onRAWChanged: (Bool) -> Void
    let onOpenImport: () -> Void

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.08, green: 0.055, blue: 0.06).ignoresSafeArea()
                VStack(alignment: .leading, spacing: 20) {
                    Text("拍摄设置")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.white)

                    // RAW 原片底片开关
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("RAW 原片底片")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                            Text(rawEnabled
                                 ? "快门保存 ProRAW / DNG 底片，冲洗走 RAW 会话。支持的机型才可用。"
                                 : "快门保存 HEIC/JPEG 底片。开启后可用 iPhone 拍的 RAW 原片冲洗。")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.6))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Toggle("", isOn: $rawEnabled)
                            .labelsHidden()
                            .tint(.yellow)
                            .onChange(of: rawEnabled) { _, enabled in onRAWChanged(enabled) }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.06)).cornerRadius(10)

                    // 相册导入入口（iPhone 已拍好的 ProRAW）
                    Button {
                        dismiss()
                        onOpenImport()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "square.and.arrow.down")
                                .foregroundColor(.yellow)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("从相册导入 RAW")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.white)
                                Text("把已拍好的 ProRAW / DNG 装成新胶卷，回暗房冲洗。")
                                    .font(.system(size: 12))
                                    .foregroundColor(.white.opacity(0.6))
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white.opacity(0.45))
                        }
                        .padding(14)
                        .background(Color.white.opacity(0.06)).cornerRadius(10)
                    }
                    .buttonStyle(.plain)

                    Spacer()
                }
                .padding(20)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { rawEnabled = currentRAW }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.foregroundColor(.yellow)
                }
            }
        }
    }
}
