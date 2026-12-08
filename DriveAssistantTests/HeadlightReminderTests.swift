import XCTest
import CoreLocation
@testable import DriveAssistant

/// Unit tests for low-light headlight reminder feature (Issue #6).
/// Verifies speed gate (< 15 km/h suppressed), 3s persistence, and re-arm hysteresis (30s daylight).
@MainActor
final class HeadlightReminderTests: XCTestCase {

    var model: DriveAssistantModel!

    override func setUp() {
        super.setUp()
        model = DriveAssistantModel()
        model.headlightReminderEnabled = true
        model.voiceAlertsEnabled = false  // avoid speech synthesis in tests
        // Reset camera brightness state
        model.camera.setCameraBrightnessForTest(hasValid: false, isLowLight: false)
    }

    override func tearDown() {
        model = nil
        super.tearDown()
    }

    // MARK: - Speed Gate (< 15 km/h suppressed)

    func testHeadlightReminder_Suppressed_Below15kmh() {
        // Given: speed < 15 km/h, low light persists for > 3s
        model.speedKMPH = 10.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        // When: simulate 4 seconds of low light
        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should NOT trigger (speed gate)
        XCTAssertFalse(model.isHeadlightReminderActive, "Reminder should be suppressed when speed < 15 km/h")
        XCTAssertTrue(model.headlightReminderArmed, "Should remain armed when speed gate fails")
    }

    func testHeadlightReminder_Triggers_At15kmh() {
        // Given: speed >= 15 km/h, low light persists for > 3s
        model.speedKMPH = 15.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        // When: simulate 4 seconds of low light
        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should trigger
        XCTAssertTrue(model.isHeadlightReminderActive, "Reminder should trigger when speed >= 15 km/h and low light persists")
        XCTAssertFalse(model.headlightReminderArmed, "Should disarm after trigger")
    }

    func testHeadlightReminder_Triggers_Above15kmh() {
        // Given: speed > 15 km/h, low light persists for > 3s
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        // When: simulate 4 seconds of low light
        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should trigger
        XCTAssertTrue(model.isHeadlightReminderActive)
    }

    // MARK: - 3s Persistence Requirement

    func testHeadlightReminder_Requires3sPersistence() {
        // Given: speed >= 15 km/h, low light for only 2s (< 3s persistence)
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        // When: simulate 2 seconds of low light
        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 2.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should NOT trigger yet (persistence not met)
        XCTAssertFalse(model.isHeadlightReminderActive, "Reminder should not trigger before 3s persistence")
        XCTAssertTrue(model.headlightReminderArmed, "Should remain armed when persistence not met")
    }

    func testHeadlightReminder_TriggersAfter3sPersistence() {
        // Given: speed >= 15 km/h, low light for exactly 3s
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        // When: simulate exactly 3 seconds of low light
        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 3.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should trigger
        XCTAssertTrue(model.isHeadlightReminderActive, "Reminder should trigger at 3s persistence")
    }

    func testHeadlightReminder_PersistenceResets_WhenLightReturns() {
        // Given: low light for 2s, then light returns
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 2.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)
        XCTAssertFalse(model.isHeadlightReminderActive)

        // When: light returns (daylight)
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: false)
        model.updateHeadlightReminder(isLowLightScene: false, hasValidCameraBrightness: true)

        // Then: persistence timer should reset
        XCTAssertNil(model.lowLightStartTime, "Persistence timer should reset when light returns")
    }

    // MARK: - Re-arm Hysteresis (30s daylight required)

    func testHeadlightReminder_ReArms_After30sDaylight() {
        // Given: reminder was triggered, now in daylight
        model.speedKMPH = 20.0
        model.headlightReminderArmed = false  // disarmed after trigger
        model.lowLightEndTime = CACurrentMediaTime() - 31.0  // 31s ago

        // When: check re-arm
        model.checkHeadlightReminderReArm()

        // Then: should re-arm after 30s
        XCTAssertTrue(model.headlightReminderArmed, "Should re-arm after 30s of daylight")
        XCTAssertNil(model.lowLightEndTime, "Re-arm timer should clear after re-arm")
    }

    func testHeadlightReminder_DoesNotReArm_Before30sDaylight() {
        // Given: reminder was triggered, now in daylight for only 10s
        model.speedKMPH = 20.0
        model.headlightReminderArmed = false
        model.lowLightEndTime = CACurrentMediaTime() - 10.0  // 10s ago

        // When: check re-arm
        model.checkHeadlightReminderReArm()

        // Then: should NOT re-arm yet
        XCTAssertFalse(model.headlightReminderArmed, "Should not re-arm before 30s of daylight")
        XCTAssertNotNil(model.lowLightEndTime)
    }

    func testHeadlightReminder_ReArmTimerResets_OnLowLightReturn() {
        // Given: in daylight for 10s (re-arm timer running)
        model.headlightReminderArmed = false
        model.lowLightEndTime = CACurrentMediaTime() - 10.0

        // When: low light returns
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: re-arm timer should reset
        XCTAssertNil(model.lowLightEndTime, "Re-arm timer should reset when low light returns")
        // And armed state should remain false (already triggered)
        XCTAssertFalse(model.headlightReminderArmed)
    }

    // MARK: - Feature Toggle

    func testHeadlightReminder_RespectsToggle_Off() {
        // Given: feature disabled
        model.headlightReminderEnabled = false
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should NOT trigger
        XCTAssertFalse(model.isHeadlightReminderActive, "Reminder should not trigger when feature disabled")
    }

    func testHeadlightReminder_RespectsToggle_On() {
        // Given: feature enabled (default)
        model.headlightReminderEnabled = true
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)

        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)

        // Then: reminder should trigger
        XCTAssertTrue(model.isHeadlightReminderActive)
    }

    // MARK: - Valid Brightness Gate

    func testHeadlightReminder_RequiresValidBrightness() {
        // Given: low light but invalid brightness data
        model.speedKMPH = 20.0
        model.camera.setCameraBrightnessForTest(hasValid: false, isLowLight: true)

        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.headlightReminderArmed = true
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: false)

        // Then: reminder should NOT trigger
        XCTAssertFalse(model.isHeadlightReminderActive, "Reminder should not trigger without valid brightness data")
    }

    // MARK: - Integration: Full cycle

    func testHeadlightReminder_FullCycle_TriggerReArmTrigger() {
        // Given: armed, speed >= 15
        model.speedKMPH = 20.0
        model.headlightReminderEnabled = true
        model.headlightReminderArmed = true

        // Phase 1: Enter low light - wait 3s - trigger
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)
        let now = CACurrentMediaTime()
        model.lowLightStartTime = now - 4.0
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)
        XCTAssertTrue(model.isHeadlightReminderActive, "Phase 1: Should trigger")
        XCTAssertFalse(model.headlightReminderArmed)

        // Phase 2: Exit to daylight - wait 30s - re-arm
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: false)
        model.lowLightEndTime = now - 31.0  // 31s ago
        model.updateHeadlightReminder(isLowLightScene: false, hasValidCameraBrightness: true)
        model.checkHeadlightReminderReArm()
        XCTAssertTrue(model.headlightReminderArmed, "Phase 2: Should re-arm")

        // Phase 3: Re-enter low light - wait 3s - trigger again
        model.camera.setCameraBrightnessForTest(hasValid: true, isLowLight: true)
        model.lowLightStartTime = now - 4.0  // simulate new 3s persistence
        model.updateHeadlightReminder(isLowLightScene: true, hasValidCameraBrightness: true)
        XCTAssertTrue(model.isHeadlightReminderActive, "Phase 3: Should trigger again after re-arm")
    }
}