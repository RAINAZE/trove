import Foundation

@MainActor
func verifyComputePacing() throws {
    for thermal in [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical] {
        for power in [false, true] {
            for interaction in [false, true] {
                let policy = ComputePacing.resolve(
                    thermal: thermal, fullSpeed: true, pauseOnHeat: true,
                    limitForPower: power, yieldToInteraction: interaction
                )
                let hot = thermal == .serious || thermal == .critical
                try E2EProbeUtil.expect(policy.level == (hot ? .paused : (interaction ? .elevated : .normal)), "Unexpected full-speed badge")
                try E2EProbeUtil.expect(policy.taskState == (hot ? .pausedThermal : (interaction ? .pausedInteraction : .running)), "Incorrect task state")
                try E2EProbeUtil.expect(policy.concurrency(base: 4) == (hot ? 0 : (interaction ? 1 : 4)), "Incorrect semantic concurrency")
                try E2EProbeUtil.expect(policy.concurrency(base: 2) == (hot ? 0 : (interaction ? 1 : 2)), "Incorrect face concurrency")
            }
        }
    }
    let warm = ComputePacing.resolve(
        thermal: .fair, fullSpeed: false, pauseOnHeat: true, limitForPower: false, yieldToInteraction: false
    )
    try E2EProbeUtil.expect(warm.level == .elevated && warm.concurrency(base: 4) == 2, "Adaptive mode failed")
    let scheduler = TroveBackgroundScheduler()
    let key = "trove.ai.scheduler.fullSpeed"
    let previous = UserDefaults.standard.object(forKey: key)
    defer {
        UserDefaults.standard.set(previous, forKey: key)
        scheduler.finishTask(id: "probe.full-speed")
    }
    scheduler.fullSpeed = false
    scheduler.setUserInteracting(true)
    scheduler.registerTask(id: "probe.full-speed", kind: .semanticIndex, title: "Probe")
    scheduler.pauseTask(id: "probe.full-speed")
    scheduler.fullSpeed = true
    try E2EProbeUtil.expect(scheduler.activeTasks.first?.state == .pausedUser, "Manual pause was lost")
    scheduler.setMemoryPressure(true)
    try E2EProbeUtil.expect(scheduler.activeTasks.first?.state == .pausedUser, "Pressure lost manual pause")
    scheduler.resumeTask(id: "probe.full-speed")
    scheduler.updateTask(id: "probe.full-speed", processed: 1, total: 3, state: .running)
    try E2EProbeUtil.expect(scheduler.recommendedConcurrency(base: 4, kind: .silentIncremental) == 0
        && scheduler.activeTasks.first?.state == (scheduler.isPausedForThermal() ? .pausedThermal : .pausedMemory)
        && scheduler.recommendedConcurrency(base: 2, kind: .importAssets) > 0, "Memory pressure not respected")
    scheduler.setMemoryPressure(false)
    try E2EProbeUtil.expect(TroveBackgroundScheduler().fullSpeed, "Full-speed preference did not persist")
    try E2EProbeUtil.expect(scheduler.throttleLevel == scheduler.currentThrottleLevel(), "UI and workers disagree")
    let thermal = scheduler.thermalState
    let hot = thermal == .serious || thermal == .critical
    let cap = scheduler.recommendedConcurrency(base: 4, kind: .semanticIndex)
    let base = TroveBackgroundScheduler.architectureCappedBaseConcurrency(base: 4, kind: .semanticIndex)
    try E2EProbeUtil.expect(cap == (hot ? 0 : (scheduler.throttleDuringInteraction ? 1 : base)), "Worker concurrency mismatch")
    print("PASS full speed, memory and heat protection, interaction, manual pause, persistence and worker state. Current cap \(cap)")
}
