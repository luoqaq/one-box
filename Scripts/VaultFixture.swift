import Cocoa

final class Panel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func accessibilitySubrole() -> NSAccessibility.Subrole? { .dialog }
}
final class Fixture: NSObject {
    let expected = FileHandle.standardInput.readDataToEndOfFile()
    let panel = Panel(contentRect:NSRect(x:0,y:0,width:330,height:170),styleMask:[.titled,.nonactivatingPanel],backing:.buffered,defer:false)
    let field = NSSecureTextField(frame:NSRect(x:110,y:65,width:190,height:25))
    func show() {
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.01
        panel.isReleasedWhenClosed = false
        for (i,title) in ["锁定账户：","交易密码："].enumerated() {
            let label = NSTextField(labelWithString:title)
            label.frame = NSRect(x:10,y:110-45*i,width:95,height:25)
            panel.contentView!.addSubview(label)
        }
        panel.contentView!.addSubview(field)
        let button = NSButton(title:"解锁", target:self, action:#selector(unlock))
        button.frame = NSRect(x:110,y:15,width:95,height:30)
        panel.contentView!.addSubview(button)
        panel.orderBack(nil)
        print("ready"); fflush(stdout)
    }
    @objc func unlock() {
        guard !expected.isEmpty, Data(field.stringValue.utf8) == expected else { exit(4) }
        print("matched"); fflush(stdout)
        if !CommandLine.arguments.contains("fail") { panel.close() }
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let fixture = Fixture()
fixture.show()
DispatchQueue.main.asyncAfter(deadline:.now()+35) { exit(3) }
app.run()
