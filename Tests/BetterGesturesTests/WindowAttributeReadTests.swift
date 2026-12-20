import ApplicationServices
import WindowFocusKit
import Foundation
import Testing
@testable import BetterGestures

struct WindowAttributeReadTests {
    @Test func elementDecodingRequiresTheExactTypeForEveryChild() {
        let app = AXUIElementCreateApplication(getpid())
        guard case .value(let decoded) = WindowRead<CFTypeRef>.value(app).element,
              case .value(let children) = WindowRead<CFTypeRef>.value([app] as CFArray).elements else {
            Issue.record("A real AX reference must decode"); return
        }
        #expect(CFEqual(decoded, app) && children == [app])
        guard case .unavailable(.invalidValue) = WindowRead<CFTypeRef>.value("AXWindow" as CFString).element,
              case .unavailable(.invalidValue) = WindowRead<CFTypeRef>.value([app, kCFBooleanTrue!] as CFArray).elements,
              case .unavailable(.noValue) = WindowRead<CFTypeRef>.unavailable(.noValue).elements else {
            Issue.record("Malformed children cannot collapse into an absent or partial list"); return
        }
    }

    @Test func numericVisibilityCannotAuthorizeAFocusedWindow() {
        let target = PendingWindowShortcut.Window(id: 4, pid: 6)
        let record: NSDictionary = [kCGWindowOwnerPID as String: target.pid, kCGWindowNumber as String: target.id,
                                    kCGWindowIsOnscreen as String: NSNumber(value: 1)]
        #expect(!target.isOnScreen(info: { _ in [record] }))
        #expect(CloseWindowPresence.read(target, records: [record], all: { nil }) == .unknown)
    }

    @Test func successfulAXReadWithoutAValueIsMalformedRatherThanAbsentFocus() {
        let read = WindowRead<CFTypeRef>.attribute(error: .success, value: nil)
        guard case .unavailable(.invalidValue) = read else {
            Issue.record("Only AXError.noValue may authorize the absent-focus compatibility path"); return
        }
    }

    @Test func AXErrorsCannotBeOverriddenByAValueLeftInTheOutputParameter() {
        for (error, expected) in [(AXError.noValue, WindowReadFailure.noValue),
                                  (.cannotComplete, .axError(AXError.cannotComplete.rawValue)),
                                  (.attributeUnsupported, .unsupported)] {
            let read = WindowRead<CFTypeRef>.attribute(error: error, value: kCFBooleanTrue)
            guard case .unavailable(let actual) = read else {
                Issue.record("An error cannot expose its output parameter as a successful read"); continue
            }
            #expect(actual == expected)
        }
    }

    @Test func onlyCFBooleansCanProveBooleanWindowAttributes() {
        for (raw, expected) in [(kCFBooleanTrue!, true), (kCFBooleanFalse!, false)] {
            guard case .value(let actual) = WindowRead<CFTypeRef>.attribute(error: .success, value: raw).boolean else {
                Issue.record("A CFBoolean must decode"); continue
            }
            #expect(actual == expected)
        }
        for raw: CFTypeRef in [NSNumber(value: 1), NSNumber(value: 0), "true" as CFString, [] as CFArray] {
            guard case .unavailable(.invalidValue) = WindowRead<CFTypeRef>.attribute(error: .success, value: raw).boolean else {
                Issue.record("A numeric, textual or collection value cannot prove a Boolean attribute"); continue
            }
        }
    }

    @Test func onlyCFStringsCanProveAWindowSubrole() {
        let text = WindowRead<CFTypeRef>.attribute(error: .success, value: kAXStandardWindowSubrole as CFString).string
        guard case .value(kAXStandardWindowSubrole) = text else {
            Issue.record("A CFString subrole must decode"); return
        }
        for raw: CFTypeRef in [kCFBooleanTrue!, NSNumber(value: 1), [] as CFArray] {
            guard case .unavailable(.invalidValue) = WindowRead<CFTypeRef>.attribute(error: .success, value: raw).string else {
                Issue.record("A non-string cannot prove a window subrole"); continue
            }
        }
    }
}
