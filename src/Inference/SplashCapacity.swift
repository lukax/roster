// One contract for admission, the settings preview and the sealed HTTP worker.
// Only the automatic profile uses 8-wide Metal commands with resident state
// for more requests than a single command can process.
enum SplashContextPreference {
    static let minimumTokens = 4096
    static let options = [minimumTokens, 8192, 16384, 32768, 65536, 131072, 262144, 524288]
    static let automaticCeiling = 65_536
    static let rotationLanes = 8
    static let rotationResidents = 32

    static func residents(lanes: Int) -> Int {
        lanes == rotationLanes ? rotationResidents : lanes
    }

    // The largest reviewed BF16 build (AtomicChat AD-IQ4_XS) needs 23,016 MiB
    // for weights, arenas and reserves plus 218 MiB of minimum dynamic memory.
    // KV costs 675,840 bytes per 32-token page. Keep a 32K side prefix plus
    // 25% for cached states and whole extents, and 512 MiB for runtime slack.
    private static let residentBaseMiB = 23_234
    private static func kvMiB(tokens: Int) -> Int { (tokens * 165 + 8191) / 8192 }
    private static let sidePrefixMiB = kvMiB(tokens: 32_768) * 5 / 4
    private static let runtimeMarginMiB = 512
    // A resident request retains recurrent and draft state between dispatches.
    // Charge the measured per-lane envelope even for slots not yet in use.
    static let additionalLaneMiB = 320
    // Vision adds a separate allowance for the projector, Metal vision
    // workspace and bounded image staging. Only staging is outside the cap.
    static func outsideEngineMiB(vision: Bool) -> Int { vision ? 768 : 512 }

    static func reservationMiB(for tokens: Int, lanes: Int, vision: Bool = false) -> Int {
        let states = residents(lanes: lanes)
        let mib = residentBaseMiB + kvMiB(tokens: tokens) + sidePrefixMiB + runtimeMarginMiB
            + (states - 1) * additionalLaneMiB + outsideEngineMiB(vision: false)
        return (mib + 1023) / 1024 * 1024 + (vision ? 3072 : 0)
    }
}
