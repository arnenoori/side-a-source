import SideACore
import Testing

@Test(arguments: [
    ("iPhone18,1", "iPhone 17 Pro", DeviceModel.Kind.phone),
    ("iPhone11,6", "iPhone XS Max", .phone),
    ("iPhone18,10", "iPhone", .phone),
    ("iPhone77,1", "iPhone", .phone),
    ("iPad16,3", "iPad Pro 11-inch (M4)", .tablet),
    ("iPad77,1", "iPad", .tablet),
    ("Mac", "Mac", .computer),
    ("Computer", "Computer", .computer),
    ("", "iPhone", .phone),
])
func aModelHasItsNameAndOneNewerThanTheTableItsKind(identifier: String, name: String, kind: DeviceModel.Kind) {
    let model = DeviceModel(identifier)
    #expect(model.name == name && model.kind == kind)
}

@Test(arguments: [
    ("iPhone", "iPhone 17 Pro"),
    (" iPhone\n", "iPhone 17 Pro"),
    ("", "iPhone 17 Pro"),
    ("\u{202E}\u{200B}", "iPhone 17 Pro"),
    ("\u{200D}\u{3164}", "iPhone 17 Pro"),
    ("Alex’s iPhone", "Alex’s iPhone"),
    ("Alex\u{202E}enohPi\u{2066}\u{7}", "AlexenohPi"),
    ("Alex\r\n\tphone", "Alex phone"),
    ("Alex 👩‍💻", "Alex 👩‍💻"),
])
func aPhoneIsCalledByItsOwnNameOrElseItsModel(own: String, shown: String) {
    #expect(DeviceName.shown(own: own, model: "iPhone18,1") == shown)
}

@Test func aNameLongerThanARowIsCut() {
    #expect(DeviceName.shown(own: String(repeating: "a", count: 300), model: "iPhone18,1").count == DeviceName.limit)
}
