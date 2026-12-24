import Foundation

@main
struct AudioSelftestDriver {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--probe-default-output" {
            probeDefaultOutput()
            return
        }
        let passed = AudioOut.selftest()
        print("AudioOut.selftest() = \(passed)")
        exit(passed ? 0 : 1)
    }

    private static func probeDefaultOutput() {
        do {
            let output = try AudioOut(Config())
            print(output.status)
            output.stop()
            print(output.status)
        } catch {
            fputs("AudioOut default route probe: \(error)\n", stderr)
            exit(1)
        }
    }
}
