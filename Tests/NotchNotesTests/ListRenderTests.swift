import AppKit
import XCTest
@testable import MarkdownEngine
@testable import NotchNotes

@MainActor
final class ListRenderTests: XCTestCase {
    func testLayoutAndToggle() throws {
        let f = try ListEnterFixture.make(text: "正文\n\n- [ ] 甲乙\n- 甲乙\n10. 甲乙\n  - 甲乙")
        defer { f.cleanup() }
        let tv = try XCTUnwrap(f.textView() as? NativeTextView)
        func rect(_ offset: Int) -> CGRect {
            tv.firstRect(forCharacterRange: NSRange(location: offset, length: 1), actualRange: nil)
        }
        let left = rect(0).minX
        XCTAssertEqual(rect(0).height, 26)
        XCTAssertEqual(rect(3).height, 18)
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        f.spin()
        XCTAssertEqual(rect(3).height, 18)
        for offset in [10, 15, 22, 29] {
            XCTAssertEqual(rect(offset).minX - left, offset == 29 ? 44 : 22, accuracy: 0.5)
        }
        for (dx, dy) in [(1.0, -10.0), (21.0, 10.0)] {
            let point = f.window.convertPoint(fromScreen: NSPoint(x: left + dx, y: rect(4).midY + dy))
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: 0, windowNumber: f.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            XCTAssertEqual(tv.toggleTaskCheckboxIfHit(event: event), true)
            XCTAssertEqual(tv.string.contains("[x]"), dx == 1)
        }
    }

    func testSnapshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["NOTCH_LIST_RENDER_DIR"] else {
            throw XCTSkip("仅离屏截图时运行")
        }
        for light in [false, true] {
            let sample = "# 1111\n\n- [ ] 好的好的好的\n- [ ] 大家都觉得电话\n- [ ] 大家觉得基督教\n\n- 几点几点到家\n\t- 就嗲嗲\n\t- 打卡机大家"
            let nested = "# 1111\n\n- [x] 好的好的好的\n- [ ] 大家都觉得电话\n\t- 几点几点到家\n\t\t- [ ] 这是一条很长很长的待办，换行之后应该仍然和上方文字的左边对齐，不能跑到圆圈下面。\n\n9. 大家觉得基督教\n10. 有序列表也对齐\n11. 打卡机大家"
            for (name, text) in [("原文", sample), ("三级", nested), ("回车", "- [ ] 大家觉得基督教")] {
                let f = try ListEnterFixture.make(text: text, theme: light ? .light : .dark)
                defer { f.cleanup() }
                let host = try XCTUnwrap(f.window.contentView)
                let tv = try XCTUnwrap(f.textView())
                f.window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                f.window.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
                if light && name == "三级" { f.drawer.focusTimer.start(title: "测试") }
                defer { f.drawer.focusTimer.stop() }
                for step in 1...(name == "回车" ? 3 : 1) {
                    if step > 1 { f.pressReturn(tv) }
                    f.spin()
                    host.layoutSubtreeIfNeeded()
                    if light && name == "三级" {
                        let alt = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: alt)).cgContext
                        context.translateBy(x: 0, y: host.bounds.height)
                        context.scaleBy(x: 1, y: -1)
                        host.layer?.render(in: context)
                        try alt.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("图层.png"))
                    }
                    if name == "回车" {
                        let caret = tv.firstRect(forCharacterRange: tv.selectedRange(), actualRange: nil)
                        XCTAssertEqual(caret.height, step == 3 ? 18 : 26)
                        if step > 1 { XCTAssertEqual(caret.minX, step == 2 ? 42 : 20, accuracy: 0.5) }
                    }
                    let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    let file = (light ? "浅色" : "深色") + name + String(step) + ".png"
                    try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
                }
            }
        }
    }
}
