import AppKit
import AVFoundation
import Vision
import ApplicationServices
import CoreGraphics
import CoreImage

private let minimumPointConfidence: VNConfidence = 0.30
private let mirrorCameraFeed = true
private let cameraFrameLimit: CFTimeInterval = 1.0 / 30.0

private enum GameKey: String, CaseIterable, Hashable {
    case forward = "W"
    case left = "A"
    case back = "S"
    case right = "D"
    case jump = "Space"
    case interact = "E"
    case zoomIn = "I"
    case zoomOut = "O"

    var keyCode: CGKeyCode {
        switch self {
        case .forward:
            return 13
        case .left:
            return 0
        case .back:
            return 1
        case .right:
            return 2
        case .jump:
            return 49
        case .interact:
            return 14
        case .zoomIn:
            return 34
        case .zoomOut:
            return 31
        }
    }

    var sortOrder: Int {
        switch self {
        case .forward:
            return 0
        case .left:
            return 1
        case .back:
            return 2
        case .right:
            return 3
        case .jump:
            return 4
        case .interact:
            return 5
        case .zoomIn:
            return 6
        case .zoomOut:
            return 7
        }
    }
}

private enum FingerName: String, CaseIterable {
    case index
    case middle
    case ring
    case little

    var displayName: String {
        switch self {
        case .index:
            return "index"
        case .middle:
            return "middle"
        case .ring:
            return "ring"
        case .little:
            return "pinky"
        }
    }

    var movementKey: GameKey {
        switch self {
        case .index:
            return .left
        case .middle:
            return .forward
        case .ring:
            return .right
        case .little:
            return .back
        }
    }

    var tipJoint: VNHumanHandPoseObservation.JointName {
        switch self {
        case .index:
            return .indexTip
        case .middle:
            return .middleTip
        case .ring:
            return .ringTip
        case .little:
            return .littleTip
        }
    }

    var pipJoint: VNHumanHandPoseObservation.JointName {
        switch self {
        case .index:
            return .indexPIP
        case .middle:
            return .middlePIP
        case .ring:
            return .ringPIP
        case .little:
            return .littlePIP
        }
    }
}

private enum FingerBendState {
    case folded
    case neutral
    case extended
}

private struct FingerStateSnapshot {
    let states: [FingerName: FingerBendState]

    var foldedCount: Int {
        states.values.filter { $0 == .folded }.count
    }

    var extendedCount: Int {
        states.values.filter { $0 == .extended }.count
    }

    var isFist: Bool {
        foldedCount == FingerName.allCases.count
    }

    var isOpenStop: Bool {
        extendedCount == FingerName.allCases.count
    }

    var movementKeys: Set<GameKey> {
        Set(FingerName.allCases.compactMap { finger in
            states[finger] == .folded ? finger.movementKey : nil
        })
    }
}

private enum PinchGesture {
    case index
    case middle
    case ring

    var fingerName: FingerName {
        switch self {
        case .index:
            return .index
        case .middle:
            return .middle
        case .ring:
            return .ring
        }
    }

    var tappedKey: GameKey {
        switch self {
        case .index:
            return .jump
        case .middle:
            return .zoomIn
        case .ring:
            return .zoomOut
        }
    }

    var suppressedMovementKey: GameKey {
        fingerName.movementKey
    }
}

private enum ControlMode: String {
    case starting = "starting"
    case waiting = "waiting"
    case calibrating = "calibrating"
    case active = "active"
    case stopped = "stopped"
    case paused = "paused"
    case blocked = "blocked"
}

private struct HandPose {
    let points: [VNHumanHandPoseObservation.JointName: CGPoint]

    func point(_ joint: VNHumanHandPoseObservation.JointName) -> CGPoint? {
        points[joint]
    }

    var center: CGPoint? {
        let palmJoints: [VNHumanHandPoseObservation.JointName] = [
            .wrist,
            .indexMCP,
            .middleMCP,
            .ringMCP,
            .littleMCP
        ]
        let available = palmJoints.compactMap { point($0) }
        guard !available.isEmpty else {
            return nil
        }

        let total = available.reduce(CGPoint.zero) { current, next in
            CGPoint(x: current.x + next.x, y: current.y + next.y)
        }
        return CGPoint(x: total.x / CGFloat(available.count), y: total.y / CGFloat(available.count))
    }
}

private struct ControlIntent {
    let heldKeys: Set<GameKey>
    let tappedKeys: [GameKey]
}

private struct ControlSnapshot {
    let mode: ControlMode
    let handCount: Int
    let heldKeys: Set<GameKey>
    let lastTap: GameKey?
    let details: String
    let canSendKeys: Bool
    let neutralPoint: CGPoint?
    let currentPoint: CGPoint?
    let isPinching: Bool
    let isFist: Bool
}

private func poseDistance(_ first: CGPoint, _ second: CGPoint) -> CGFloat {
    hypot(first.x - second.x, first.y - second.y)
}

private func aspectFitRect(contentSize: CGSize, in bounds: CGRect) -> CGRect {
    guard contentSize.width > 0, contentSize.height > 0, bounds.width > 0, bounds.height > 0 else {
        return bounds
    }

    let scale = min(bounds.width / contentSize.width, bounds.height / contentSize.height)
    let width = contentSize.width * scale
    let height = contentSize.height * scale

    return CGRect(
        x: bounds.midX - width / 2,
        y: bounds.midY - height / 2,
        width: width,
        height: height
    )
}

private func displayPoint(_ point: CGPoint) -> CGPoint {
    mirrorCameraFeed ? CGPoint(x: 1 - point.x, y: point.y) : point
}

private func displayCenter(for hand: HandPose) -> CGPoint? {
    hand.center.map(displayPoint)
}

private func sortedKeyNames(_ keys: Set<GameKey>) -> String {
    let names = keys.sorted { $0.sortOrder < $1.sortOrder }.map(\.rawValue)
    return names.isEmpty ? "none" : names.joined(separator: " ")
}

private func curledFingerCount(_ hand: HandPose) -> Int? {
    fingerStateSnapshot(for: hand)?.foldedCount
}

private func extendedFingerCount(_ hand: HandPose) -> Int? {
    fingerStateSnapshot(for: hand)?.extendedCount
}

private func fingerStateSnapshot(for hand: HandPose) -> FingerStateSnapshot? {
    guard
        let wrist = hand.point(.wrist),
        let indexMCP = hand.point(.indexMCP)
    else {
        return nil
    }

    let palmScale = max(poseDistance(wrist, indexMCP), 0.001)
    var states: [FingerName: FingerBendState] = [:]

    for finger in FingerName.allCases {
        guard
            let tip = hand.point(finger.tipJoint),
            let pip = hand.point(finger.pipJoint)
        else {
            return nil
        }

        let extensionAmount = poseDistance(wrist, tip) - poseDistance(wrist, pip)
        let extendedThreshold: CGFloat = finger == .little ? 0.12 : 0.14
        let foldedThreshold: CGFloat = finger == .little ? 0.08 : 0.10

        if extensionAmount > palmScale * extendedThreshold {
            states[finger] = .extended
        } else if extensionAmount < palmScale * foldedThreshold {
            states[finger] = .folded
        } else {
            states[finger] = .neutral
        }
    }

    return FingerStateSnapshot(states: states)
}

private func isOpenPose(_ hand: HandPose) -> Bool {
    guard let extended = extendedFingerCount(hand) else {
        return false
    }
    return extended >= 2
}

private func isFistPose(_ hand: HandPose) -> Bool {
    fingerStateSnapshot(for: hand)?.isFist ?? false
}

private func closestPinchGesture(for hand: HandPose) -> PinchGesture? {
    guard
        let thumbTip = hand.point(.thumbTip),
        let indexMCP = hand.point(.indexMCP),
        let littleMCP = hand.point(.littleMCP)
    else {
        return nil
    }

    let palmWidth = max(poseDistance(indexMCP, littleMCP), 0.001)
    let candidates: [(PinchGesture, FingerName)] = [
        (.index, .index),
        (.middle, .middle),
        (.ring, .ring)
    ]
    let distances = candidates.compactMap { gesture, finger -> (PinchGesture, CGFloat)? in
        guard let tip = hand.point(finger.tipJoint) else {
            return nil
        }
        return (gesture, poseDistance(thumbTip, tip))
    }

    guard let closest = distances.min(by: { $0.1 < $1.1 }),
          closest.1 < palmWidth * 0.46
    else {
        return nil
    }

    return closest.0
}

private func isPinchedPose(_ hand: HandPose) -> Bool {
    closestPinchGesture(for: hand) != nil
}

private final class GameGestureController {
    private var lastPinchGesture: PinchGesture?
    private var pinchCooldownUntil: CFTimeInterval = 0
    private var lastFistState = false
    private var fistCooldownUntil: CFTimeInterval = 0
    private var lastTap: GameKey?
    private var lastTapUntil: CFTimeInterval = 0
    private var heldKeys: Set<GameKey> = []

    func recalibrate() {
        lastPinchGesture = nil
        lastFistState = false
        heldKeys.removeAll()
    }

    func update(hands: [HandPose], isPaused: Bool, now: CFTimeInterval = CACurrentMediaTime()) -> (ControlSnapshot, ControlIntent) {
        if now > lastTapUntil {
            lastTap = nil
        }

        guard !isPaused else {
            heldKeys.removeAll()
            lastPinchGesture = nil
            lastFistState = false
            return makeSnapshot(
                mode: .paused,
                hands: hands,
                heldKeys: [],
                details: "paused",
                currentPoint: nil,
                isPinching: false,
                isFist: false
            )
        }

        guard let hand = hands.first, let current = displayCenter(for: hand) else {
            heldKeys.removeAll()
            lastPinchGesture = nil
            lastFistState = false
            return makeSnapshot(
                mode: .waiting,
                hands: hands,
                heldKeys: [],
                details: "show one hand",
                currentPoint: nil,
                isPinching: false,
                isFist: false
            )
        }

        guard let fingerStates = fingerStateSnapshot(for: hand) else {
            heldKeys.removeAll()
            lastPinchGesture = nil
            lastFistState = false
            return makeSnapshot(
                mode: .waiting,
                hands: hands,
                heldKeys: [],
                details: "show all fingers",
                currentPoint: current,
                isPinching: false,
                isFist: false
            )
        }

        let pinchGesture = closestPinchGesture(for: hand)
        let pinching = pinchGesture != nil
        let fist = fingerStates.isFist

        if fingerStates.isOpenStop {
            heldKeys.removeAll()
            lastPinchGesture = nil
            lastFistState = false
            return makeSnapshot(
                mode: .stopped,
                hands: hands,
                heldKeys: [],
                details: "open hand: stopped",
                currentPoint: current,
                isPinching: pinching,
                isFist: false
            )
        }

        if fist {
            heldKeys.removeAll()
            lastPinchGesture = nil
            var taps: [GameKey] = []

            if !lastFistState && now >= fistCooldownUntil {
                taps.append(.interact)
                rememberTap(.interact, now: now)
                fistCooldownUntil = now + 0.55
            }

            lastFistState = true
            let result = makeSnapshot(
                mode: .active,
                hands: hands,
                heldKeys: [],
                details: taps.isEmpty ? "fist: E ready" : "tap E",
                currentPoint: current,
                isPinching: false,
                isFist: true
            )
            return (result.0, ControlIntent(heldKeys: [], tappedKeys: taps))
        }

        lastFistState = false
        var desiredKeys = fingerStates.movementKeys
        var taps: [GameKey] = []

        if let pinchGesture {
            desiredKeys.remove(pinchGesture.suppressedMovementKey)

            if pinchGesture != lastPinchGesture && now >= pinchCooldownUntil {
                let key = pinchGesture.tappedKey
                taps.append(key)
                rememberTap(key, now: now)
                pinchCooldownUntil = now + 0.45
            }
            lastPinchGesture = pinchGesture
        } else {
            lastPinchGesture = nil
        }

        heldKeys = desiredKeys

        let detail: String
        if let tap = taps.last {
            detail = "tap \(tap.rawValue)"
        } else if desiredKeys.isEmpty {
            detail = "fold fingers for movement"
        } else {
            detail = "holding \(sortedKeyNames(desiredKeys))"
        }

        let result = makeSnapshot(
            mode: .active,
            hands: hands,
            heldKeys: desiredKeys,
            details: detail,
            currentPoint: current,
            isPinching: pinching,
            isFist: false
        )

        return (result.0, ControlIntent(heldKeys: desiredKeys, tappedKeys: taps))
    }

    private func rememberTap(_ key: GameKey, now: CFTimeInterval) {
        lastTap = key
        lastTapUntil = now + 0.8
    }

    private func makeSnapshot(
        mode: ControlMode,
        hands: [HandPose],
        heldKeys: Set<GameKey>,
        details: String,
        currentPoint: CGPoint?,
        isPinching: Bool,
        isFist: Bool
    ) -> (ControlSnapshot, ControlIntent) {
        let snapshot = ControlSnapshot(
            mode: mode,
            handCount: hands.count,
            heldKeys: heldKeys,
            lastTap: lastTap,
            details: details,
            canSendKeys: KeyboardDriver.hasAccessibilityPermission,
            neutralPoint: nil,
            currentPoint: currentPoint,
            isPinching: isPinching,
            isFist: isFist
        )
        return (snapshot, ControlIntent(heldKeys: heldKeys, tappedKeys: []))
    }
}

private final class KeyboardDriver {
    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    private let source = CGEventSource(stateID: .hidSystemState)
    private var heldKeys: Set<GameKey> = []

    func requestAccessibilityIfNeeded() {
        guard !Self.hasAccessibilityPermission else {
            return
        }

        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func updateHeldKeys(_ desiredKeys: Set<GameKey>) {
        guard Self.hasAccessibilityPermission else {
            releaseAll()
            return
        }

        for key in heldKeys.subtracting(desiredKeys) {
            post(key, keyDown: false)
        }

        for key in desiredKeys.subtracting(heldKeys) {
            post(key, keyDown: true)
        }

        heldKeys = desiredKeys
    }

    func tap(_ key: GameKey) {
        guard Self.hasAccessibilityPermission else {
            return
        }

        post(key, keyDown: true)
        Thread.sleep(forTimeInterval: 0.035)
        post(key, keyDown: false)
    }

    func releaseAll() {
        for key in heldKeys {
            post(key, keyDown: false)
        }
        heldKeys.removeAll()
    }

    private func post(_ key: GameKey, keyDown: Bool) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: keyDown) else {
            return
        }
        event.post(tap: .cghidEventTap)
    }
}

private final class HandTracker: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    private let request = VNDetectHumanHandPoseRequest()
    private let imageContext = CIContext()
    private let queue = DispatchQueue(label: "local.codex.mac-finger-game-control.camera")
    private let gestures = GameGestureController()
    private let keyboard = KeyboardDriver()
    private var lastFrameAt: CFTimeInterval = 0
    private var didStart = false
    private var isPaused = false

    var onFrame: ((CGImage) -> Void)?
    var onHands: (([HandPose], ControlSnapshot) -> Void)?

    override init() {
        super.init()
        request.maximumHandCount = 2
    }

    func start() {
        guard !didStart else {
            return
        }
        didStart = true

        publish(hands: [], snapshot: ControlSnapshot(
            mode: .starting,
            handCount: 0,
            heldKeys: [],
            lastTap: nil,
            details: startupPermissionDetails(),
            canSendKeys: KeyboardDriver.hasAccessibilityPermission,
            neutralPoint: nil,
            currentPoint: nil,
            isPinching: false,
            isFist: false
        ))

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard granted else {
                    self?.publishPermissionBlocked()
                    return
                }
                self?.configureAndStart()
            }
        case .denied, .restricted:
            publishPermissionBlocked()
        @unknown default:
            publishPermissionBlocked()
        }
    }

    func setPaused(_ paused: Bool) {
        queue.async { [weak self] in
            guard let self else {
                return
            }
            self.isPaused = paused
            if paused {
                self.keyboard.releaseAll()
            }
        }
    }

    func recalibrate() {
        queue.async { [weak self] in
            self?.gestures.recalibrate()
            self?.keyboard.releaseAll()
        }
    }

    func releaseAllKeys() {
        queue.async { [weak self] in
            self?.keyboard.releaseAll()
        }
    }

    func stop() {
        queue.sync {
            keyboard.releaseAll()
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    private func startupPermissionDetails() -> String {
        let cameraStatus: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraStatus = "camera:on"
        case .notDetermined:
            cameraStatus = "camera:ask"
        case .denied, .restricted:
            cameraStatus = "camera:off"
        @unknown default:
            cameraStatus = "camera:unknown"
        }

        return "\(cameraStatus) / \(KeyboardDriver.hasAccessibilityPermission ? "AX:on" : "AX:off")"
    }

    private func publishPermissionBlocked() {
        publish(hands: [], snapshot: ControlSnapshot(
            mode: .blocked,
            handCount: 0,
            heldKeys: [],
            lastTap: nil,
            details: "camera permission blocked",
            canSendKeys: KeyboardDriver.hasAccessibilityPermission,
            neutralPoint: nil,
            currentPoint: nil,
            isPinching: false,
            isFist: false
        ))
    }

    private func configureAndStart() {
        queue.async { [weak self] in
            guard let self else {
                return
            }

            self.session.beginConfiguration()
            self.session.sessionPreset = .medium

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(for: .video)
            else {
                self.session.commitConfiguration()
                self.publish(hands: [], snapshot: ControlSnapshot(
                    mode: .blocked,
                    handCount: 0,
                    heldKeys: [],
                    lastTap: nil,
                    details: "no camera found",
                    canSendKeys: KeyboardDriver.hasAccessibilityPermission,
                    neutralPoint: nil,
                    currentPoint: nil,
                    isPinching: false,
                    isFist: false
                ))
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                }

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.queue)

                if self.session.canAddOutput(output) {
                    self.session.addOutput(output)
                }

                self.session.commitConfiguration()
                self.session.startRunning()
            } catch {
                self.session.commitConfiguration()
                self.publish(hands: [], snapshot: ControlSnapshot(
                    mode: .blocked,
                    handCount: 0,
                    heldKeys: [],
                    lastTap: nil,
                    details: "camera setup failed",
                    canSendKeys: KeyboardDriver.hasAccessibilityPermission,
                    neutralPoint: nil,
                    currentPoint: nil,
                    isPinching: false,
                    isFist: false
                ))
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = CACurrentMediaTime()
        guard now - lastFrameAt >= cameraFrameLimit else {
            return
        }
        lastFrameAt = now

        publishFrame(from: sampleBuffer)

        let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
            let hands = (request.results ?? []).compactMap(makeHandPose)
            let (snapshot, intent) = gestures.update(hands: hands, isPaused: isPaused, now: now)

            keyboard.updateHeldKeys(intent.heldKeys)
            for key in intent.tappedKeys {
                keyboard.tap(key)
            }

            publish(hands: hands, snapshot: snapshot)
        } catch {
            keyboard.releaseAll()
            publish(hands: [], snapshot: ControlSnapshot(
                mode: .blocked,
                handCount: 0,
                heldKeys: [],
                lastTap: nil,
                details: "Vision hand tracking failed",
                canSendKeys: KeyboardDriver.hasAccessibilityPermission,
                neutralPoint: nil,
                currentPoint: nil,
                isPinching: false,
                isFist: false
            ))
        }
    }

    private func makeHandPose(from observation: VNHumanHandPoseObservation) -> HandPose? {
        guard let recognizedPoints = try? observation.recognizedPoints(.all) else {
            return nil
        }

        var points: [VNHumanHandPoseObservation.JointName: CGPoint] = [:]
        for (joint, point) in recognizedPoints where point.confidence >= minimumPointConfidence {
            points[joint] = point.location
        }

        return points.isEmpty ? nil : HandPose(points: points)
    }

    private func publish(hands: [HandPose], snapshot: ControlSnapshot) {
        DispatchQueue.main.async { [weak self] in
            self?.onHands?(hands, snapshot)
        }
    }

    private func publishFrame(from sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = imageContext.createCGImage(image, from: image.extent) else {
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.onFrame?(cgImage)
        }
    }
}

private final class CameraPreviewView: NSView {
    var frameImage: CGImage? {
        didSet {
            needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()

        guard let frameImage, let context = NSGraphicsContext.current?.cgContext else {
            return
        }

        let imageSize = CGSize(width: frameImage.width, height: frameImage.height)
        let imageRect = aspectFitRect(contentSize: imageSize, in: bounds)

        context.saveGState()
        context.interpolationQuality = .high
        context.clip(to: bounds)

        if mirrorCameraFeed {
            context.translateBy(x: imageRect.midX, y: imageRect.midY)
            context.scaleBy(x: -1, y: 1)
            context.draw(
                frameImage,
                in: CGRect(x: -imageRect.width / 2, y: -imageRect.height / 2, width: imageRect.width, height: imageRect.height)
            )
        } else {
            context.draw(frameImage, in: imageRect)
        }

        context.restoreGState()
    }
}

private final class SkeletonOverlayView: NSView {
    var videoFrameSize: CGSize? {
        didSet {
            needsDisplay = true
        }
    }

    var hands: [HandPose] = [] {
        didSet {
            needsDisplay = true
        }
    }

    var snapshot: ControlSnapshot? {
        didSet {
            needsDisplay = true
        }
    }

    private let chains: [[VNHumanHandPoseObservation.JointName]] = [
        [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
        [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
        [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
        [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
        [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip],
        [.indexMCP, .middleMCP, .ringMCP, .littleMCP]
    ]

    override var isOpaque: Bool {
        false
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        for (index, hand) in hands.enumerated() {
            let color = index == 0 ? NSColor.systemCyan : NSColor.systemPink
            drawHand(hand, color: color)
        }
    }

    private func drawHand(_ hand: HandPose, color: NSColor) {
        color.withAlphaComponent(0.86).setStroke()

        for chain in chains {
            let path = NSBezierPath()
            path.lineWidth = 4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            var started = false
            for joint in chain {
                guard let point = hand.point(joint) else {
                    continue
                }
                let converted = convertVisionPoint(point)
                if started {
                    path.line(to: converted)
                } else {
                    path.move(to: converted)
                    started = true
                }
            }
            path.stroke()
        }

        for point in hand.points.values {
            let converted = convertVisionPoint(point)
            let dot = NSBezierPath(ovalIn: CGRect(x: converted.x - 5.5, y: converted.y - 5.5, width: 11, height: 11))
            NSColor.white.withAlphaComponent(0.95).setFill()
            dot.fill()
        }

        drawPinchReadout(for: hand)
        drawFistReadout(for: hand)
        drawOpenStopReadout(for: hand)
        drawFingerBadges(for: hand)
    }

    private func drawPinchReadout(for hand: HandPose) {
        guard
            let thumbTip = hand.point(.thumbTip),
            let gesture = closestPinchGesture(for: hand),
            let fingerTip = hand.point(gesture.fingerName.tipJoint)
        else {
            return
        }

        let thumb = convertVisionPoint(thumbTip)
        let finger = convertVisionPoint(fingerTip)

        let pinchPath = NSBezierPath()
        pinchPath.lineWidth = 6
        pinchPath.lineCapStyle = .round
        pinchPath.move(to: thumb)
        pinchPath.line(to: finger)
        NSColor.systemYellow.setStroke()
        pinchPath.stroke()

        let midpoint = CGPoint(x: (thumb.x + finger.x) / 2, y: (thumb.y + finger.y) / 2)
        let halo = NSBezierPath(ovalIn: CGRect(x: midpoint.x - 20, y: midpoint.y - 20, width: 40, height: 40))
        NSColor.systemYellow.withAlphaComponent(0.30).setFill()
        halo.fill()
        drawTag(gesture.tappedKey.rawValue, at: CGPoint(x: midpoint.x + 18, y: midpoint.y + 8), color: .systemYellow)
    }

    private func drawFistReadout(for hand: HandPose) {
        guard isFistPose(hand), let center = hand.center else {
            return
        }
        let point = convertVisionPoint(center)
        let halo = NSBezierPath(ovalIn: CGRect(x: point.x - 24, y: point.y - 24, width: 48, height: 48))
        NSColor.systemOrange.withAlphaComponent(0.36).setFill()
        halo.fill()
        drawTag("E", at: CGPoint(x: point.x + 18, y: point.y + 8), color: .systemOrange)
    }

    private func drawOpenStopReadout(for hand: HandPose) {
        guard fingerStateSnapshot(for: hand)?.isOpenStop == true, let center = hand.center else {
            return
        }
        let point = convertVisionPoint(center)
        let halo = NSBezierPath(ovalIn: CGRect(x: point.x - 28, y: point.y - 28, width: 56, height: 56))
        NSColor.systemRed.withAlphaComponent(0.30).setFill()
        halo.fill()
        drawTag("STOP", at: CGPoint(x: point.x + 18, y: point.y + 8), color: .systemRed)
    }

    private func drawFingerBadges(for hand: HandPose) {
        guard let states = fingerStateSnapshot(for: hand) else {
            return
        }

        for finger in FingerName.allCases {
            guard let tip = hand.point(finger.tipJoint), let state = states.states[finger] else {
                continue
            }

            let point = convertVisionPoint(tip)
            let active = state == .folded && !states.isFist
            let rect = CGRect(x: point.x - 16, y: point.y + 10, width: 32, height: 26)
            let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
            (active ? NSColor.systemGreen : NSColor.black.withAlphaComponent(0.48)).setFill()
            path.fill()

            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold),
                .foregroundColor: active ? NSColor.black : NSColor.white
            ]
            let text = finger.movementKey.rawValue as NSString
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        }
    }

    private func drawTag(_ text: String, at point: CGPoint, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold),
            .foregroundColor: NSColor.black,
            .backgroundColor: color
        ]
        (text as NSString).draw(at: point, withAttributes: attributes)
    }

    private func convertVisionPoint(_ point: CGPoint) -> CGPoint {
        convertNormalizedPoint(displayPoint(point))
    }

    private func convertNormalizedPoint(_ point: CGPoint) -> CGPoint {
        let rect = videoRect()
        return CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
    }

    private func videoRect() -> CGRect {
        aspectFitRect(contentSize: videoFrameSize ?? bounds.size, in: bounds)
    }
}

private final class StatusOverlayView: NSView {
    private let titleLabel = NSTextField(labelWithString: "Mac Finger Game Control")
    private let modeLabel = NSTextField(labelWithString: "starting")
    private let keysLabel = NSTextField(labelWithString: "keys: none")
    private let detailLabel = NSTextField(labelWithString: "camera + accessibility permission required")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.50).cgColor
        layer?.cornerRadius = 10

        [titleLabel, modeLabel, keysLabel, detailLabel].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            $0.textColor = .white
            $0.lineBreakMode = .byTruncatingTail
            addSubview($0)
        }

        titleLabel.font = .systemFont(ofSize: 15, weight: .bold)
        modeLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        keysLabel.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
        keysLabel.textColor = NSColor.systemGreen
        detailLabel.font = .systemFont(ofSize: 12, weight: .medium)
        detailLabel.textColor = NSColor.white.withAlphaComponent(0.78)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            modeLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            modeLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            modeLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            keysLabel.topAnchor.constraint(equalTo: modeLabel.bottomAnchor, constant: 4),
            keysLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            keysLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.topAnchor.constraint(equalTo: keysLabel.bottomAnchor, constant: 4),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(_ snapshot: ControlSnapshot) {
        let access = snapshot.canSendKeys ? "AX:on" : "AX:off"
        modeLabel.stringValue = "\(snapshot.handCount) hands / \(snapshot.mode.rawValue) / \(access)"
        keysLabel.stringValue = "keys: \(sortedKeyNames(snapshot.heldKeys))"

        let tapPart = snapshot.lastTap.map { " / last tap: \($0.rawValue)" } ?? ""
        detailLabel.stringValue = "\(snapshot.details)\(tapPart)"
    }
}

private final class ControlPanelView: NSView {
    var onEnableAccessibility: (() -> Void)?
    var onResetGestures: (() -> Void)?
    var onReleaseKeys: (() -> Void)?
    var onTogglePause: (() -> Void)?

    private let accessLabel = NSTextField(labelWithString: "AX:checking")
    private let pauseButton = NSButton(title: "Pause", target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.50).cgColor
        layer?.cornerRadius = 10

        let enableButton = makeButton(title: "Enable AX", action: #selector(enableAccessibility))
        let resetButton = makeButton(title: "Reset", action: #selector(resetGestures))
        let releaseButton = makeButton(title: "Release", action: #selector(releaseKeys))

        pauseButton.target = self
        pauseButton.action = #selector(togglePause)
        pauseButton.bezelStyle = .rounded
        pauseButton.font = .systemFont(ofSize: 13, weight: .semibold)

        let buttonStack = NSStackView(views: [enableButton, resetButton, releaseButton, pauseButton])
        buttonStack.translatesAutoresizingMaskIntoConstraints = false
        buttonStack.orientation = .horizontal
        buttonStack.spacing = 8
        buttonStack.distribution = .fillEqually

        accessLabel.translatesAutoresizingMaskIntoConstraints = false
        accessLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        accessLabel.textColor = .white
        accessLabel.lineBreakMode = .byTruncatingTail

        [buttonStack, accessLabel].forEach {
            addSubview($0)
        }

        NSLayoutConstraint.activate([
            buttonStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            buttonStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            buttonStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            buttonStack.heightAnchor.constraint(equalToConstant: 30),
            accessLabel.topAnchor.constraint(equalTo: buttonStack.bottomAnchor, constant: 8),
            accessLabel.leadingAnchor.constraint(equalTo: buttonStack.leadingAnchor),
            accessLabel.trailingAnchor.constraint(equalTo: buttonStack.trailingAnchor),
            accessLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAccessibilityStatus(_ status: String) {
        accessLabel.stringValue = status
    }

    func setPaused(_ paused: Bool) {
        pauseButton.title = paused ? "Resume" : "Pause"
    }

    private func makeButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 13, weight: .semibold)
        return button
    }

    @objc private func enableAccessibility() {
        onEnableAccessibility?()
    }

    @objc private func resetGestures() {
        onResetGestures?()
    }

    @objc private func releaseKeys() {
        onReleaseKeys?()
    }

    @objc private func togglePause() {
        onTogglePause?()
    }
}

private final class RootViewController: NSViewController {
    var onPauseChanged: ((Bool) -> Void)?

    private let tracker: HandTracker
    private let keyboard = KeyboardDriver()
    private let previewView = CameraPreviewView()
    private let overlayView = SkeletonOverlayView()
    private let statusView = StatusOverlayView()
    private let controlPanel = ControlPanelView()
    private var accessibilityTimer: Timer?
    private var isPaused = false

    init(tracker: HandTracker) {
        self.tracker = tracker
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        view = root

        [previewView, overlayView, controlPanel, statusView].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            previewView.topAnchor.constraint(equalTo: root.topAnchor),
            previewView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            previewView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            previewView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            overlayView.topAnchor.constraint(equalTo: root.topAnchor),
            overlayView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            overlayView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            controlPanel.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            controlPanel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            controlPanel.widthAnchor.constraint(equalToConstant: 420),
            statusView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            statusView.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -18),
            statusView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            statusView.widthAnchor.constraint(equalToConstant: 380)
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        tracker.onFrame = { [weak self] frameImage in
            self?.previewView.frameImage = frameImage
            self?.overlayView.videoFrameSize = CGSize(width: frameImage.width, height: frameImage.height)
        }
        tracker.onHands = { [weak self] hands, snapshot in
            self?.overlayView.hands = hands
            self?.overlayView.snapshot = snapshot
            self?.statusView.update(snapshot)
        }

        controlPanel.onEnableAccessibility = { [weak self] in
            self?.enableAccessibility()
        }
        controlPanel.onResetGestures = { [weak self] in
            self?.tracker.recalibrate()
        }
        controlPanel.onReleaseKeys = { [weak self] in
            self?.tracker.releaseAllKeys()
        }
        controlPanel.onTogglePause = { [weak self] in
            self?.togglePause()
        }

        refreshAccessibilityStatus()
        accessibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.refreshAccessibilityStatus()
        }

        tracker.start()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        controlPanel.setPaused(paused)
        tracker.setPaused(paused)
    }

    private func togglePause() {
        let nextValue = !isPaused
        setPaused(nextValue)
        onPauseChanged?(nextValue)
    }

    private func enableAccessibility() {
        keyboard.requestAccessibilityIfNeeded()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshAccessibilityStatus(prefix: "open Settings")
    }

    private func refreshAccessibilityStatus(prefix: String? = nil) {
        let access = KeyboardDriver.hasAccessibilityPermission ? "AX:on" : "AX:off"
        controlPanel.setAccessibilityStatus(prefix.map { "\(access) / \($0)" } ?? access)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let tracker = HandTracker()
    private var window: NSWindow?
    private var rootController: RootViewController?
    private var statusItem: NSStatusItem?
    private var pauseMenuItem: NSMenuItem?
    private var isPaused = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        createStatusItem()
        showDebugWindow()
    }

    func applicationWillTerminate(_ notification: Notification) {
        tracker.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDebugWindow()
        return true
    }

    private func createStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Finger"

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Debug Window", action: #selector(showDebugWindowFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Reset Gestures", action: #selector(resetGesturesFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Release Keys", action: #selector(releaseKeysFromMenu), keyEquivalent: ""))
        let pause = NSMenuItem(title: "Pause", action: #selector(togglePauseFromMenu), keyEquivalent: "")
        menu.addItem(pause)
        menu.addItem(NSMenuItem(title: "Request Accessibility Permission", action: #selector(requestAccessibilityFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }

        pauseMenuItem = pause
        item.menu = menu
        statusItem = item
    }

    private func showDebugWindow() {
        if let window {
            window.orderFrontRegardless()
            return
        }

        let controller = RootViewController(tracker: tracker)
        controller.onPauseChanged = { [weak self] paused in
            self?.isPaused = paused
            self?.pauseMenuItem?.title = paused ? "Resume" : "Pause"
        }
        controller.setPaused(isPaused)
        let frame = NSRect(x: 220, y: 180, width: 980, height: 620)
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )

        window.title = "Mac Finger Game Control"
        window.minSize = NSSize(width: 760, height: 500)
        window.setFrame(frame, display: true)
        window.contentViewController = controller
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        rootController = controller
        self.window = window
    }

    @objc private func showDebugWindowFromMenu() {
        showDebugWindow()
    }

    @objc private func resetGesturesFromMenu() {
        tracker.recalibrate()
    }

    @objc private func releaseKeysFromMenu() {
        tracker.releaseAllKeys()
    }

    @objc private func togglePauseFromMenu() {
        isPaused.toggle()
        pauseMenuItem?.title = isPaused ? "Resume" : "Pause"
        rootController?.setPaused(isPaused)
        tracker.setPaused(isPaused)
    }

    @objc private func requestAccessibilityFromMenu() {
        KeyboardDriver().requestAccessibilityIfNeeded()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

let application = NSApplication.shared
private let delegate = AppDelegate()
application.delegate = delegate
application.run()
