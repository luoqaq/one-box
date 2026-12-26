import Combine
import Foundation
import Testing
import ToolRegistry

/// ToolRegistry 测试：搜索命中（含拼音简拼）、置顶/排序/启用语义、持久化。
@MainActor
final class ToolRegistryTests {
    // Swift Testing 为每个测试创建独立实例。
    private let suite = "toolregistry-tests-\(UUID().uuidString)"

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: suite)!
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    @Test("首次启动启用字幕，保留原有两个置顶工具")
    func defaultState() {
        let registry = ToolRegistry(defaults: makeDefaults())
        #expect(registry.isEnabled("clipboard"))
        #expect(registry.isEnabled("screenshots"))
        #expect(!registry.isEnabled("color-picker"))
    }

    @Test("电脑管家保留旧工具状态，可通过防休眠找到入口")
    func computerManagerMigration() throws {
        let defaults = makeDefaults()
        let legacy = ToolRuntimeState(enabled: true, pinned: true, order: 3, uses: 7)
        defaults.set(try JSONEncoder().encode(["disk-cleanup": legacy]), forKey: "onebox.tools.runtime-state.v1")
        let registry = ToolRegistry(defaults: defaults)
        #expect(registry.search("防休眠").map(\.id) == ["computer-manager"])
        #expect(registry.tool(id: "computer-manager")?.destination == .computerManager)
        #expect(registry.states["computer-manager"] == legacy)
        #expect(registry.states["disk-cleanup"] == nil)
    }

    @Test func selectionIsIndependent() {
        let registry = ToolRegistry(defaults: makeDefaults())
        #expect(!registry.isEnabled("selection"))
        #expect(registry.search("划词").first?.destination == .selectionAssistant)
        registry.toggleEnabled("selection")
        registry.toggleEnabled("captions")
        #expect(registry.isEnabled("selection"))
        #expect(!registry.isEnabled("captions"))
    }

    @Test func builtins() {
        let registry = ToolRegistry(defaults: makeDefaults())
        #expect(registry.builtinTools.map(\.id) == ["clipboard", "screenshots", "computer-manager", "color-picker", "selection", "captions"])
        #expect(registry.enabledCount == 3)
        #expect(registry.isEnabled("captions"))
        for query in ["实时字幕", "字幕", "CC", "cc"] {
            #expect(registry.search(query).map(\.id) == ["captions"])
        }
        #expect(registry.disabledCount == 3)
    }

    @Test func captionsMigrateIntoLauncherAndPopoverAndRespectDisable() throws {
        let defaults = makeDefaults()
        let old = ["clipboard": ToolRuntimeState(enabled: true, pinned: true, order: 1, uses: 8)]
        defaults.set(try JSONEncoder().encode(old), forKey: "onebox.tools.runtime-state.v1")
        let registry = ToolRegistry(defaults: defaults)
        #expect(registry.states["clipboard"] == old["clipboard"])
        #expect(registry.tool(id: "captions")?.destination == .captions)
        #expect(registry.states["captions"]?.pinned == false)
        #expect(registry.isEnabled("captions"))
        for enabled in [false, true] {
            registry.setEnabled("captions", enabled)
            let restored = ToolRegistry(defaults: defaults)
            for filter in [LauncherFilter.all, .enabled] {
                let items = restored.filteredTools(filter: filter, search: "", sortMode: .pinned, showInactive: false)
                #expect(items.contains { $0.id == "captions" } == enabled)
            }
            #expect(restored.builtinTools.contains { $0.id == "captions" && $0.isInstalled })
        }
    }

    @Test("拼音简拼与全拼搜索命中")
    func pinyinSearch() {
        let registry = ToolRegistry(defaults: makeDefaults())
        #expect(registry.search("jtb").map(\.id) == ["clipboard"])       // 剪贴板简拼
        #expect(registry.search("jt").contains { $0.id == "screenshots" }) // 截图简拼
        #expect(registry.search("截图").contains { $0.id == "screenshots" })
        #expect(registry.search("取色").contains { $0.id == "color-picker" })
        #expect(registry.search("bucunzai").isEmpty)
    }

    @Test("置顶隐含启用，停用取消置顶")
    func pinEnableSemantics() {
        let registry = ToolRegistry(defaults: makeDefaults())
        registry.setEnabled("color-picker", false)
        registry.togglePinned("color-picker")
        #expect(registry.isEnabled("color-picker"))
        #expect(registry.state(of: registry.tool(id: "color-picker")!).pinned)

        registry.setEnabled("color-picker", false)
        #expect(!registry.state(of: registry.tool(id: "color-picker")!).pinned)
        #expect(!registry.isEnabled("color-picker"))
    }

    @Test("置顶序列内上下移与拖拽交换")
    func reorder() {
        let registry = ToolRegistry(defaults: makeDefaults())
        let order0 = registry.pinnedTools().map(\.id)
        #expect(order0 == ["clipboard", "screenshots"])

        registry.movePinned("screenshots", offset: -1)
        #expect(registry.pinnedTools().map(\.id) == ["screenshots", "clipboard"])

        registry.reorderPinned(dragID: "clipboard", ontoID: "screenshots")
        #expect(registry.pinnedTools().map(\.id) == ["clipboard", "screenshots"])
    }

    @Test("上下移发布 states，供 UI 观察刷新")
    func movePinnedPublishes() {
        let registry = ToolRegistry(defaults: makeDefaults())
        var emissions = 0
        let sub = registry.$states.dropFirst().sink { _ in emissions += 1 }
        registry.movePinned("screenshots", offset: -1)
        #expect(emissions >= 1)
        #expect(registry.pinnedTools().map(\.id) == ["screenshots", "clipboard"])
        _ = sub
    }

    @Test("置顶优先排序 + 状态过滤")
    func filterAndSort() {
        let registry = ToolRegistry(defaults: makeDefaults())
        let disabled = registry.filteredTools(filter: .disabled, search: "", sortMode: .pinned, showInactive: true)
        #expect(disabled.allSatisfy { registry.availability(of: $0) == .disabled })
        #expect(disabled.count == 3)

        let enabled = registry.filteredTools(filter: .enabled, search: "", sortMode: .frequent, showInactive: true)
        #expect(enabled.count == 3)

        // showInactive=false 时 all 过滤器只显示启用工具。
        let activeOnly = registry.filteredTools(filter: .all, search: "", sortMode: .pinned, showInactive: false)
        #expect(activeOnly.allSatisfy { registry.availability(of: $0) == .enabled })
    }

    @Test("使用次数与状态持久化到 UserDefaults")
    func persistence() {
        let d = makeDefaults()

        let first = ToolRegistry(defaults: d)
        first.togglePinned("color-picker")
        first.registerUse("clipboard")
        first.registerUse("clipboard")

        let second = ToolRegistry(defaults: d)
        #expect(second.isEnabled("color-picker"))
        #expect(second.state(of: second.tool(id: "color-picker")!).pinned)
        #expect(second.state(of: second.tool(id: "clipboard")!).uses == 2)
    }

    @Test("工具图标颜色定义符合浅色透明规范且剪贴板颜色匹配")
    func toolColors() {
        let registry = ToolRegistry(defaults: makeDefaults())
        let clipboard = registry.tool(id: "clipboard")!
        #expect(clipboard.fgHex == "#007aff")
        #expect(clipboard.bgHex == "#007aff1c")

        for tool in registry.builtinTools {
            #expect(tool.fgHex.hasPrefix("#"))
            #expect(tool.bgHex.hasPrefix("#"))
            #expect(tool.bgHex.count == 9) // #RRGGBBAA
        }
    }
}
