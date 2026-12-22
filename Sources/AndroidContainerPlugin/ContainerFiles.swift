import Foundation
import SwiftUI

// ContainerFiles — w71 container file manager, shared by
// Settings (whole container data area per app) and each
// app's settings page (that app's data folder only).
// Browse / search / edit text / delete / rename, strictly
// inside the given root: every path is canonicalized and
// must stay under the root (symlinks resolved), nothing
// outside the sandbox is touched. Locked apps are gated
// by callers (app-lock verify) before this view opens.
struct ContainerFileBrowserView: View {
    let root: URL
    let title: String

    @State private var current: URL
    @State private var query = ""
    @State private var entries: [Entry] = []
    @State private var editing: Entry?
    @State private var editText = ""
    @State private var renameTarget: Entry?
    @State private var renameText = ""
    @State private var deleteTarget: Entry?
    @State private var errorText: String?

    struct Entry: Identifiable {
        var id: String { url.path }
        let url: URL
        let isDirectory: Bool
        let size: Int64
        let modified: Date?
        var name: String { url.lastPathComponent }
    }

    init(root: URL, title: String) {
        self.root = root
        self.title = title
        _current = State(initialValue: root)
    }

    private var canonicalRoot: URL {
        root.resolvingSymlinksInPath().standardizedFileURL
    }

    private func insideSandbox(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath()
            .standardizedFileURL.path
        let base = canonicalRoot.path
        return path == base || path.hasPrefix(base + "/")
    }

    var body: some View {
        List {
            if current.path != canonicalRoot.path
                && query.isEmpty {
                Button {
                    current = current.deletingLastPathComponent()
                    reload()
                } label: {
                    Label(T("上一级"),
                          systemImage: "arrow.up.left")
                }
            }
            ForEach(entries) { entry in
                Button {
                    open(entry)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: entry.isDirectory
                              ? "folder.fill" : "doc")
                            .foregroundStyle(entry.isDirectory
                                             ? ACTheme.accent
                                             : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(detail(entry))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if entry.isDirectory {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .contextMenu {
                    Button(T("重命名")) {
                        renameTarget = entry
                        renameText = entry.name
                    }
                    Button(T("删除"), role: .destructive) {
                        deleteTarget = entry
                    }
                }
                .swipeActions {
                    Button(T("删除"), role: .destructive) {
                        deleteTarget = entry
                    }
                    Button(T("重命名")) {
                        renameTarget = entry
                        renameText = entry.name
                    }
                }
            }
            if entries.isEmpty {
                Text(query.isEmpty ? T("空文件夹") : T("没找到"))
                    .foregroundStyle(.secondary)
            }
        }
        .searchable(text: $query, prompt: T("搜索文件"))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reload() }
        .onChange(of: query) { _ in reload() }
        .sheet(item: $editing) { entry in
            NavigationStack {
                TextEditor(text: $editText)
                    .font(.system(.footnote, design: .monospaced))
                    .navigationTitle(entry.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(
                            placement: .cancellationAction) {
                            Button(T("取消")) { editing = nil }
                        }
                        ToolbarItem(
                            placement: .confirmationAction) {
                            Button(T("保存")) {
                                save(entry)
                            }
                        }
                    }
            }
        }
        .alert(T("重命名"), isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }),
               presenting: renameTarget) { entry in
            TextField(T("名称"), text: $renameText)
            Button(T("取消"), role: .cancel) {
                renameTarget = nil
            }
            Button(T("好")) { rename(entry) }
        }
        .alert(T("删除"), isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }),
               presenting: deleteTarget) { entry in
            Button(T("取消"), role: .cancel) {
                deleteTarget = nil
            }
            Button(T("删除"), role: .destructive) {
                delete(entry)
            }
        } message: { entry in
            Text(entry.name)
        }
        .alert(T("提示"), isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }),
               presenting: errorText) { _ in
            Button(T("好"), role: .cancel) { errorText = nil }
        } message: { text in
            Text(text)
        }
    }

    private func detail(_ entry: Entry) -> String {
        let rel = entry.url.path.hasPrefix(
            canonicalRoot.path + "/")
            ? String(entry.url.path.dropFirst(
                canonicalRoot.path.count + 1))
            : entry.name
        if entry.isDirectory {
            return query.isEmpty ? T("文件夹") : rel
        }
        let size = ByteCountFormatter.string(
            fromByteCount: entry.size, countStyle: .file)
        return query.isEmpty ? size : "\(rel) · \(size)"
    }

    private func makeEntry(_ url: URL) -> Entry? {
        guard insideSandbox(url) else { return nil }
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey, .fileSizeKey,
            .contentModificationDateKey])
        return Entry(
            url: url,
            isDirectory: values?.isDirectory ?? false,
            size: Int64(values?.fileSize ?? 0),
            modified: values?.contentModificationDate)
    }

    private func reload() {
        let fm = FileManager.default
        var found: [Entry] = []
        if query.isEmpty {
            let urls = (try? fm.contentsOfDirectory(
                at: current,
                includingPropertiesForKeys: nil)) ?? []
            found = urls.compactMap(makeEntry)
        } else {
            // Recursive name search inside the sandbox.
            if let en = fm.enumerator(
                at: canonicalRoot,
                includingPropertiesForKeys: nil) {
                for case let url as URL in en {
                    if url.lastPathComponent
                        .localizedCaseInsensitiveContains(query),
                       let entry = makeEntry(url) {
                        found.append(entry)
                        if found.count >= 500 { break }
                    }
                }
            }
        }
        entries = found.sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory
            }
            return $0.name.localizedCaseInsensitiveCompare(
                $1.name) == .orderedAscending
        }
    }

    private func open(_ entry: Entry) {
        guard insideSandbox(entry.url) else {
            errorText = T("不在容器内")
            return
        }
        if entry.isDirectory {
            current = entry.url
            query = ""
            reload()
            return
        }
        // Text edit only: small UTF-8 files.
        guard entry.size <= 2_000_000,
              let data = try? Data(contentsOf: entry.url),
              let text = String(data: data, encoding: .utf8),
              !text.contains("\0")
        else {
            errorText = T("不是文本文件")
            return
        }
        editText = text
        editing = entry
    }

    private func save(_ entry: Entry) {
        guard insideSandbox(entry.url) else {
            errorText = T("不在容器内")
            return
        }
        do {
            try Data(editText.utf8)
                .write(to: entry.url, options: .atomic)
            editing = nil
            reload()
            NSLog("apkcontainer files: edit=1 src=0a894934")
        } catch {
            errorText = ErrorZh.map(
                error, fallback: T("保存失败，请重试"))
        }
    }

    private func rename(_ entry: Entry) {
        let name = renameText.trimmingCharacters(
            in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !name.isEmpty, !name.contains("/"),
              name != ".", name != ".." else {
            errorText = T("名称不对")
            return
        }
        let dest = entry.url.deletingLastPathComponent()
            .appendingPathComponent(name)
        guard insideSandbox(entry.url),
              insideSandbox(dest) else {
            errorText = T("不在容器内")
            return
        }
        guard !FileManager.default
            .fileExists(atPath: dest.path) else {
            errorText = T("已有同名文件")
            return
        }
        do {
            try FileManager.default.moveItem(
                at: entry.url, to: dest)
            reload()
            NSLog("apkcontainer files: rename=1 src=0a894934")
        } catch {
            errorText = ErrorZh.map(
                error, fallback: T("重命名失败，请重试"))
        }
    }

    private func delete(_ entry: Entry) {
        deleteTarget = nil
        guard insideSandbox(entry.url),
              entry.url.path != canonicalRoot.path else {
            errorText = T("不在容器内")
            return
        }
        do {
            try FileManager.default.removeItem(at: entry.url)
            reload()
            NSLog("apkcontainer files: delete=1 src=0a894934")
        } catch {
            errorText = ErrorZh.map(
                error, fallback: T("删除失败，请重试"))
        }
    }
}
