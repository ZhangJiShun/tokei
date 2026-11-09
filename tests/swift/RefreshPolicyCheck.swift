import Foundation

@main
struct RefreshPolicyCheck {
    static func main() {
        func check(_ c: Bool, _ m: String) { if !c { FileHandle.standardError.write(Data("FAIL: \(m)\n".utf8)); exit(1) } }
        typealias P = RefreshPolicy
        check(P.interval(visible: true, watching: false, hadActivityEvent: false, sinceLastActive: nil) == 30, "visible unwatched 30")
        check(P.interval(visible: true, watching: true, hadActivityEvent: true, sinceLastActive: 1) == 30, "visible with activity 30")
        check(P.interval(visible: true, watching: true, hadActivityEvent: false, sinceLastActive: 1) == 60, "visible quiet 60")
        check(P.interval(visible: false, watching: false, hadActivityEvent: false, sinceLastActive: nil) == 120, "closed unwatched 120")
        check(P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 10) == 120, "closed recently active 120")
        check(P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: 2000) == 300, "closed quiet 300")
        check(P.interval(visible: false, watching: true, hadActivityEvent: false, sinceLastActive: nil) == 300, "closed no record 300")
        print("refresh policy checks passed")
    }
}
