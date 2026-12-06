import SwiftUI
import UniformTypeIdentifiers

/// 探索 → 桌宠, in the settings look as 模型设置 is: the switches, the pets to pick from, the way
/// to add one, size and position, and where 大肥鱼 comes from.
struct DeskPetSettingsPage: View {
    var onCreate: (() -> Void)?
    var onRevise: ((StoredDeskPet.CreationOrigin) -> Void)?
    @Environment(AppModel.self) private var app
    @State private var imports = DeskPetImports()
    @State private var choosingFile = false
    @AppStorage(PetDefaults.standby) private var standbyEnabled = true
    @AppStorage(PetDefaults.enabled) private var enabled = PetDefaults.initiallyEnabled
    @AppStorage(PetDefaults.style) private var style = PetDefaults.initialStyle
    @AppStorage(PetDefaults.size) private var size = PetDefaults.initialSize
    @AppStorage(PetDefaults.x) private var x = 0.0
    @AppStorage(PetDefaults.y) private var y = 1.0
    var body: some View {
        let selected = DeskPetStyle(id: style, library: .shared)
        let shown = enabled && selected != nil
        List {
            Section {
                Toggle(isOn: Binding(get: { shown }, set: { enabled = $0 })) {
                    Label("显示桌宠", systemImage: "pawprint")
                }
                .disabled(selected == nil)
                // Greyed out the switch alone; the label fades with it.
                Toggle(isOn: $standbyEnabled) { Label("待机动作", systemImage: "moon.zzz").opacity(shown ? 1 : 0.4) }
                    .disabled(!shown)
            } footer: {
                Text("桌宠显示在会话和 Bot 聊天里，跟着你打字、陪 AI 干活，拖动可以换位置。开着待机动作时，10 秒没有动静它会打个盹。")
            }

            Section {
                DeskPetGallery(style: $style, enabled: $enabled, onRevise: onRevise)
            } header: {
                Text("桌宠外观")
            }

            Section {
                Button { choosingFile = true } label: {
                    row("从文件导入", "folder", detail: "图片（PNG、JPEG、GIF、WebP），动图会动起来") {
                        if imports.busy { ProgressView() }
                    }
                }
                .disabled(imports.busy)
            } header: {
                Text("添加宠物")
            }

            if shown, let selected {
                Section {
                    selected.sprite(activity: .resting)
                        .frame(width: CGFloat(size), height: CGFloat(size))
                        .frame(maxWidth: .infinity, minHeight: PetDefaults.sizes.upperBound / 2)
                        .padding(.vertical, 8)
                        .accessibilityHidden(true)
                    HStack(spacing: 12) {
                        Image(systemName: "pawprint").font(.caption2).foregroundStyle(.secondary)
                        // Whole points without `step`: from iOS 26 a stepped slider draws a dot per step.
                        Slider(value: Binding(get: { size }, set: { size = $0.rounded() }), in: PetDefaults.sizes) { Text("大小") }
                        Image(systemName: "pawprint").font(.title3).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .contain)
                    Button { x = 0; y = 1 } label: { Label("重置位置", systemImage: "arrow.counterclockwise") }
                } header: {
                    Text("大小和位置")
                } footer: {
                    Text("在会话里拖动桌宠来换位置，重置后回到左下角。")
                }
            }

            Section {
                Link(destination: URL(string: "https://github.com/PC2005-cloud/dsh-pet")!) {
                    outbound("dsh-pet GitHub", "chevron.left.forwardslash.chevron.right")
                }
            } header: {
                Text("关于大肥鱼")
            } footer: {
                Text("大肥鱼是 DeepSeek 社区二创的鲸鱼娘：角色原型「溟月」由 B 站 UP 主上善无形创作，女仆鲸鱼娘设定来自 ZipZipPipe，形象素材按 CC BY-NC-SA 4.0 共享。动画来自开源桌宠项目 dsh-pet（作者 PC2005-cloud，项目代码 MIT）。")
            }
        }
        .groupedList()
        .navigationTitle("桌宠")
        .navigationBarTitleDisplayMode(.inline)
        .deskPetImports(imports, choosingFile: $choosingFile)
    }

    private func row(_ title: LocalizedStringKey, _ icon: String, detail: LocalizedStringKey) -> some View {
        row(title, icon, detail: detail) { EmptyView() }
    }

    /// A row's name with a line on what it does under it, as on 模型设置.
    private func row(_ title: LocalizedStringKey, _ icon: String, detail: LocalizedStringKey,
                     @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: icon)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .contentShape(Rectangle())
    }

    private func outbound(_ title: LocalizedStringKey, _ icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon).foregroundStyle(Palette.ink)
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
    }
}

/// Installing from a picked file: an image goes straight into the gallery.
@MainActor
@Observable
final class DeskPetImports {
    private(set) var busy = false
    @ObservationIgnored fileprivate var app: AppModel?

    func open(_ result: Result<URL, Error>) {
        run {
            let file = try result.get()
            try await DeskPetLibrary.shared.importFile(file)
            self.app?.showToast(String(localized: "宠物已加入桌宠外观"), tone: .success)
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() }
            catch is CancellationError { }
            catch {
                if (error as NSError).code != NSUserCancelledError {
                    app?.showToast(error.localizedDescription, tone: .warning)
                }
            }
        }
    }
}

private struct DeskPetImportsModifier: ViewModifier {
    @Bindable var imports: DeskPetImports
    @Binding var choosingFile: Bool
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .onAppear { imports.app = app }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item]) { imports.open($0) }
    }
}

private extension View {
    func deskPetImports(_ imports: DeskPetImports, choosingFile: Binding<Bool>) -> some View {
        modifier(DeskPetImportsModifier(imports: imports, choosingFile: choosingFile))
    }
}
