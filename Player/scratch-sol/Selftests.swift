import Darwin

@main
enum Selftests {
    static func main() {
        let video = Video.selftest()
        print("Video.selftest: \(video ? "PASS" : "FAIL")")
        let presenter = Presenter.selftest()
        print("Presenter.selftest: \(presenter ? "PASS" : "FAIL")")
        exit(video && presenter ? 0 : 1)
    }
}
