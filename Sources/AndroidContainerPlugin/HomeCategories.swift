import Combine
import Foundation

// 主页自建分类（w71，Moss 定版）：默认只有「全部」，无预设类目；
// 分类由用户新建/改名/删除，应用可加入/移出（可多属）。
// 持久化 PluginHome/categories.json（双包各自数据区，互不影响）。
struct HomeCategory: Codable, Identifiable, Equatable {
    var id: String
    var name: String
}

final class HomeCategoryStore: ObservableObject {
    static let shared = HomeCategoryStore()

    @Published private(set) var categories: [HomeCategory] = []
    /// packageName -> category ids
    @Published private(set) var assignments: [String: [String]] = [:]

    private struct File: Codable {
        var categories: [HomeCategory]
        var assignments: [String: [String]]
    }

    private var fileURL: URL {
        PluginHome.directory
            .appendingPathComponent("categories.json")
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let f = try? JSONDecoder().decode(File.self, from: data) {
            categories = f.categories
            assignments = f.assignments
        }
    }

    private func save() {
        let f = File(categories: categories,
                     assignments: assignments)
        if let data = try? JSONEncoder().encode(f) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func clean(_ name: String) -> String {
        String(name.trimmingCharacters(
            in: .whitespacesAndNewlines).prefix(12))
    }

    @discardableResult
    func create(name: String) -> HomeCategory? {
        let n = clean(name)
        guard !n.isEmpty, n != "全部",
              !categories.contains(where: { $0.name == n })
        else { return nil }
        let c = HomeCategory(id: UUID().uuidString, name: n)
        categories.append(c)
        save()
        NSLog("apkcontainer category: create name=%@ total=%d src=0a894934",
              n, categories.count)
        return c
    }

    func rename(id: String, name: String) {
        let n = clean(name)
        guard !n.isEmpty, n != "全部",
              !categories.contains(where: {
                  $0.name == n && $0.id != id
              }),
              let i = categories.firstIndex(where: { $0.id == id })
        else { return }
        categories[i].name = n
        save()
        NSLog("apkcontainer category: rename name=%@ total=%d src=0a894934",
              n, categories.count)
    }

    func delete(id: String) {
        guard let c = categories.first(where: { $0.id == id })
        else { return }
        categories.removeAll { $0.id == id }
        for k in assignments.keys {
            assignments[k]?.removeAll { $0 == id }
        }
        assignments = assignments.filter { !$0.value.isEmpty }
        save()
        NSLog("apkcontainer category: delete name=%@ total=%d src=0a894934",
              c.name, categories.count)
    }

    func contains(package: String, categoryID: String) -> Bool {
        assignments[package]?.contains(categoryID) == true
    }

    func toggle(package: String, categoryID: String) {
        var ids = assignments[package] ?? []
        let on: Bool
        if ids.contains(categoryID) {
            ids.removeAll { $0 == categoryID }
            on = false
        } else {
            ids.append(categoryID)
            on = true
        }
        if ids.isEmpty {
            assignments.removeValue(forKey: package)
        } else {
            assignments[package] = ids
        }
        save()
        let name = categories.first { $0.id == categoryID }?.name ?? "?"
        NSLog("apkcontainer category: assign pkg=%@ cat=%@ on=%d src=0a894934",
              package, name, on ? 1 : 0)
    }
}
