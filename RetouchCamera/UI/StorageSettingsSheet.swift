import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 数字底片输出目录与 RetouchStudio 零导入直连设置页
internal struct StorageSettingsSheet: View {
    @Bindable internal var store: NegativeStore
    @Environment(\.dismiss) private var dismiss: DismissAction
    @State private var showFolderPicker: Bool = false

    internal init(store: NegativeStore) {
        self.store = store
    }

    internal var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    currentOutputCard
                    workflowBindingCard
                    photoLibraryMirrorCard
                }
                .padding(16)
            }
        }
        .background(CameraTheme.bodyBackground.ignoresSafeArea())
        .sheet(isPresented: $showFolderPicker) {
            FolderDocumentPicker(
                initialDirectoryURL: store.outputFolder,
                onPickFolder: { pickedURL in
                    _ = store.selectSharedFolder(pickedURL)
                    CameraTheme.lightTick()
                    showFolderPicker = false
                },
                onCancel: {
                    showFolderPicker = false
                }
            )
            .ignoresSafeArea()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("底片存储与 RS 目录直连")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                Text("RetouchCamera 专注采集原片 · 修图交由 RetouchStudio")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CameraTheme.secondaryText)
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Text("完成")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(CameraTheme.amberAccent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(CameraTheme.deckBackground)
    }

    // MARK: - Current Output Folder Status

    private var currentOutputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: store.isUsingSharedFolder ? "link.circle.fill" : "internaldrive.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(store.isUsingSharedFolder ? CameraTheme.levelGreen : CameraTheme.amberAccent)

                    Text(store.isUsingSharedFolder ? "已绑定共享输出目录" : "默认本机底片目录")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                }

                Spacer()

                Text("\(store.recentNegatives.count) 张近期底片")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(CameraTheme.secondaryText)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(formattedFolderTitle)
                    .font(.system(size: 14, weight: .heavy, design: .monospaced))
                    .foregroundStyle(store.isUsingSharedFolder ? CameraTheme.levelGreen : CameraTheme.amberAccent)

                Text(store.outputFolder.path)
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(CameraTheme.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CameraTheme.bodyBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            if let banner = store.statusBanner {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(CameraTheme.amberAccent)
                    Text(banner)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.9))
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(CameraTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(
                    store.isUsingSharedFolder ? CameraTheme.levelGreen.opacity(0.45) : CameraTheme.subtleStroke,
                    lineWidth: 1
                )
        )
    }

    // MARK: - Zero-Import Shared Folder Actions

    private var workflowBindingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("RetouchStudio 零导入直通工作流")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)

            workflowStepRow(
                badge: "本机直修",
                title: "我的 iPhone › RetouchStudio › 图库",
                detail: "快门落盘即刻写入 iPhone 端 RetouchStudio 图库，无需相册中转或二次拷贝，DNG / 16-bit TIFF 与 .xmp 星级色标原位互通。"
            )

            workflowStepRow(
                badge: "双端同步",
                title: "iCloud 云盘共享摄影文件夹",
                detail: "绑定 iCloud Drive 中的工作目录，iPhone 端 RetouchStudio-iOS 与 Mac 端 RetouchStudio 均可直接打开同一批数字底片协同精修。"
            )

            Button {
                CameraTheme.lightTick()
                showFolderPicker = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 14, weight: .bold))
                    Text("绑定 RetouchStudio / iCloud 共享文件夹…")
                        .font(.system(size: 13, weight: .heavy))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(CameraTheme.amberAccent)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                store.resetToDefaultFolder()
                store.statusBanner = "已恢复默认目录：本机 › RetouchCamera › 底片"
                CameraTheme.lightTick()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .bold))
                    Text("恢复默认目录（本机 › RetouchCamera › 底片）")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(store.isUsingSharedFolder ? .white : CameraTheme.secondaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(CameraTheme.bodyBackground)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(CameraTheme.subtleStroke, lineWidth: 0.9)
                )
            }
            .buttonStyle(.plain)
            .disabled(!store.isUsingSharedFolder)
            .opacity(store.isUsingSharedFolder ? 1.0 : 0.55)
        }
        .padding(14)
        .background(CameraTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 1)
        )
    }

    private func workflowStepRow(badge: String, title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(badge)
                    .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(CameraTheme.amberAccent.opacity(0.9))
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                Text(title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }

            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(CameraTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CameraTheme.bodyBackground.opacity(0.7))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - System Photo Library Mirror Toggle

    private var photoLibraryMirrorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $store.mirrorToPhotoLibrary) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("同步保存副本到系统相册")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                    Text("开启后每次拍摄除写入上方底片目录外，同时向 iOS「照片」图库备份一份原始 DNG 或 16-bit TIFF。")
                        .font(.system(size: 11))
                        .foregroundStyle(CameraTheme.secondaryText)
                }
            }
            .tint(CameraTheme.amberAccent)
        }
        .padding(14)
        .background(CameraTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(CameraTheme.subtleStroke, lineWidth: 1)
        )
    }

    private var formattedFolderTitle: String {
        if store.isUsingSharedFolder {
            return "共享目录 › \(store.outputFolder.lastPathComponent)"
        }
        return "本机 › RetouchCamera › 底片"
    }
}

/// 封装系统文件夹选择器（`UIDocumentPickerViewController(forOpeningContentTypes: [.folder])`）
internal struct FolderDocumentPicker: UIViewControllerRepresentable {
    internal let initialDirectoryURL: URL?
    internal let onPickFolder: (URL) -> Void
    internal let onCancel: () -> Void

    internal init(
        initialDirectoryURL: URL? = nil,
        onPickFolder: @escaping (URL) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        self.initialDirectoryURL = initialDirectoryURL
        self.onPickFolder = onPickFolder
        self.onCancel = onCancel
    }

    internal func makeCoordinator() -> Coordinator {
        Coordinator(onPickFolder: onPickFolder, onCancel: onCancel)
    }

    internal func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.directoryURL = initialDirectoryURL
        picker.delegate = context.coordinator
        return picker
    }

    internal func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    internal final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPickFolder: (URL) -> Void
        private let onCancel: () -> Void

        internal init(onPickFolder: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPickFolder = onPickFolder
            self.onCancel = onCancel
            super.init()
        }

        internal func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let firstURL = urls.first else {
                onCancel()
                return
            }
            onPickFolder(firstURL)
        }

        internal func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
