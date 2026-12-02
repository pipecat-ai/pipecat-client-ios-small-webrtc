import Foundation
import WebRTC
import PipecatClientIOS

protocol SmallWebRTCConnectionDelegate: AnyObject {
    func onConnectionStateChanged(state: RTCIceConnectionState)
    func onMsgReceived(msg: Value)
    func onTracksUpdated()
    func onNewIceCandidate(iceCandidate: RTCIceCandidate)
}

public enum SmallWebRTCTransceiverIndex: Int {
    case audio = 0
    case video = 1
}

final class SmallWebRTCConnection: NSObject {

    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let videoEncoderFactory = RTCDefaultVideoEncoderFactory()
        let videoDecoderFactory = RTCDefaultVideoDecoderFactory()
        // Run WebRTC's software echo canceller (AEC3) on top of the iOS
        // Voice-Processing I/O unit, as Daily's iOS SDK does. With the
        // built-in canceller alone, the loudspeaker reaches the mic in
        // speakerphone mode and the bot hears itself.
        let audioProcessingConfig = RTCAudioProcessingConfig()
        audioProcessingConfig.isEchoCancellationEnabled = true
        audioProcessingConfig.isNoiseSuppressionEnabled = true
        audioProcessingConfig.isHighpassFilterEnabled = true
        let audioProcessingModule = RTCDefaultAudioProcessingModule(
            config: audioProcessingConfig,
            capturePostProcessingDelegate: nil,
            renderPreProcessingDelegate: nil
        )
        return RTCPeerConnectionFactory(
            audioDeviceModuleType: .platformDefault,
            bypassVoiceProcessing: false,
            encoderFactory: videoEncoderFactory,
            decoderFactory: videoDecoderFactory,
            audioProcessingModule: audioProcessingModule
        )
    }()

    weak var delegate: SmallWebRTCConnectionDelegate?

    private let peerConnection: RTCPeerConnection
    private let mediaConstraints = [
        kRTCMediaConstraintsOfferToReceiveAudio: kRTCMediaConstraintsValueTrue,
        kRTCMediaConstraintsOfferToReceiveVideo: kRTCMediaConstraintsValueTrue
    ]

    private var signallingDataChannel: RTCDataChannel?
    private var dataChannelOpenHandler: (() -> Void)?

    private var localAudioTrack: RTCAudioTrack?
    private var remoteAudioTrack: RTCAudioTrack?

    private var videoCapturer: RTCVideoCapturer?
    private var localVideoTrack: RTCVideoTrack?
    private var remoteVideoTrack: RTCVideoTrack?

    private var iceGatheringCompleted = false
    private var waitForIceGathering = false

    private var enableCam: Bool
    private var enableMic: Bool

    @available(*, unavailable)
    override init() {
        fatalError("SmallWebRTCConnection:init is unavailable")
    }

    required init(iceConfig: IceConfig?, enableCam: Bool, enableMic: Bool, waitForIceGathering: Bool=false) {
        self.enableCam = enableCam
        self.enableMic = enableMic
        self.waitForIceGathering = waitForIceGathering

        let config = RTCConfiguration()
        if iceConfig != nil && !iceConfig!.rtcIceServers.isEmpty {
            config.iceServers = iceConfig!.rtcIceServers
        }

        // Unified plan is more superior than planB
        config.sdpSemantics = .unifiedPlan

        // Define media constraints. DtlsSrtpKeyAgreement is required to be true to be able to connect with web browsers.
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["DtlsSrtpKeyAgreement": kRTCMediaConstraintsValueTrue]
        )

        guard
            let peerConnection = SmallWebRTCConnection.factory.peerConnection(
                with: config,
                constraints: constraints,
                delegate: nil
            )
        else {
            fatalError("Could not create new RTCPeerConnection")
        }

        self.peerConnection = peerConnection
        super.init()

        self.addInitialTransceivers()
        self.createMediaSenders()
        self.peerConnection.delegate = self
    }

    // MARK: Signaling
    func offer(completion: @escaping (_ sdp: RTCSessionDescription) -> Void) {
        // 1. Create the offer
        let constrains = RTCMediaConstraints(mandatoryConstraints: self.mediaConstraints, optionalConstraints: nil)

        self.peerConnection.offer(for: constrains) { (sdp, error) in
            guard let sdp = sdp else {
                Logger.shared.debug("Error creating offer: \(String(describing: error))")
                return
            }

            // 2. Set the local description to trigger ICE gathering
            self.peerConnection.setLocalDescription(sdp) { (error) in
                if let error = error {
                    Logger.shared.debug("Error setting local description: \(error)")
                    return
                }
                
                func createOfferAndComplete() {
                    // Manipulating so we can choose the codec
                    var offer = SmallWebRTCSessionDescription.init(from: self.peerConnection.localDescription!)
                    // It seems aiortc it is working a lot better when receiving VP8 from iOS
                    offer.sdp = self.filterCodec(kind: "video", codec: "VP8", in: offer.sdp)
                    completion(offer.rtcSessionDescription)
                }

                if self.waitForIceGathering {
                    self.waitForIceCandidates { _ in
                        createOfferAndComplete()
                    }
                } else {
                    createOfferAndComplete()
                }
            }
        }
    }
    
    private func waitForIceCandidates(timeout: TimeInterval = 2.0, completion: @escaping (Bool) -> Void) {
        // Wait until ICE gathering is complete or timeout occurs
        DispatchQueue.global()
            .async {
                let startTime = Date()

                while self.peerConnection.iceGatheringState != .complete {
                    if Date().timeIntervalSince(startTime) > timeout {
                        // Timed out
                        DispatchQueue.main.async {
                            completion(false)
                        }
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                }

                // ICE gathering completed before timeout
                DispatchQueue.main.async {
                    completion(true)
                }
            }
    }

    func offer() async throws -> RTCSessionDescription {
        return try await withCheckedThrowingContinuation { continuation in
            self.offer { sdp in
                continuation.resume(returning: sdp)
            }
        }
    }

    func answer(completion: @escaping (_ sdp: RTCSessionDescription) -> Void) {
        let constrains = RTCMediaConstraints(
            mandatoryConstraints: self.mediaConstraints,
            optionalConstraints: nil
        )
        self.peerConnection.answer(for: constrains) { (sdp, _) in
            guard let sdp = sdp else {
                return
            }

            self.peerConnection.setLocalDescription(
                sdp,
                completionHandler: { (_) in
                    completion(sdp)
                }
            )
        }
    }

    func answer() async throws -> RTCSessionDescription {
        return try await withCheckedThrowingContinuation { continuation in
            self.answer { sdp in
                continuation.resume(returning: sdp)
            }
        }
    }

    func set(remoteSdp: RTCSessionDescription, completion: @escaping (Error?) -> Void) {
        self.peerConnection.setRemoteDescription(remoteSdp, completionHandler: completion)
    }

    func set(remoteCandidate: RTCIceCandidate, completion: @escaping (Error?) -> Void) {
        self.peerConnection.add(remoteCandidate, completionHandler: completion)
    }

    func getLocalAudioTrack() -> RTCAudioTrack? {
        return self.localAudioTrack
    }

    func getRemoteAudioTrack() -> RTCAudioTrack? {
        return self.remoteAudioTrack
    }

    func getLocalVideoTrack() -> RTCVideoTrack? {
        return self.localVideoTrack
    }

    func getRemoteVideoTrack() -> RTCVideoTrack? {
        return self.remoteVideoTrack
    }

    // MARK: Media
    func stopLocalVideoCapturer() {
        guard let capturer = self.videoCapturer as? RTCCameraVideoCapturer else {
            return
        }
        capturer.stopCapture()
    }

    func startOrSwitchLocalVideoCapturer(deviceID: String? = nil) {
        guard let capturer = self.videoCapturer as? RTCCameraVideoCapturer else {
            return
        }

        let captureDevices = RTCCameraVideoCapturer.captureDevices()

        // Select device: use provided deviceID or default to front camera
        let selectedDevice: AVCaptureDevice?
        if let deviceID = deviceID {
            selectedDevice = captureDevices.first(where: { $0.uniqueID == deviceID })
            if selectedDevice == nil {
                Logger.shared.warn("Device with ID \(deviceID) not found")
                return
            }
        } else {
            selectedDevice = captureDevices.first(where: { $0.position == .front })
            if selectedDevice == nil {
                Logger.shared.warn("Front camera not found")
                return
            }
        }

        guard let device = selectedDevice else { return }

        // Choose highest resolution format
        guard
            let format = RTCCameraVideoCapturer.supportedFormats(for: device)
                .sorted(by: { f1, f2 in
                    let width1 = CMVideoFormatDescriptionGetDimensions(f1.formatDescription).width
                    let width2 = CMVideoFormatDescriptionGetDimensions(f2.formatDescription).width
                    return width1 < width2
                })
                .last,

            // Choose highest fps
            let fps = format.videoSupportedFrameRateRanges
                .sorted(by: { $0.maxFrameRate < $1.maxFrameRate }).last
        else {
            return
        }

        Logger.shared.info("Starting capture on: \(device.localizedName) at \(fps.maxFrameRate) FPS")

        capturer.startCapture(with: device, format: format, fps: Int(fps.maxFrameRate))
    }

    func getCurrentCamera() -> Device? {
        guard let capturer = self.videoCapturer as? RTCCameraVideoCapturer else {
            return nil
        }

        guard
            let currentDevice = capturer.captureSession.inputs.compactMap({ ($0 as? AVCaptureDeviceInput)?.device })
                .first
        else {
            return nil
        }

        return Device(
            deviceID: currentDevice.uniqueID,
            groupID: "",
            kind: DeviceKind.videoInput,
            label: currentDevice.localizedName
        )
    }

    private func addInitialTransceivers() {
        // Adding an audio transceiver with sendrecv direction
        let transceiverInit = RTCRtpTransceiverInit()
        transceiverInit.direction = .sendRecv
        self.peerConnection.addTransceiver(of: .audio, init: transceiverInit)
        // Adding a video transceiver with sendrecv direction
        self.peerConnection.addTransceiver(of: .video, init: transceiverInit)
    }

    private func getAudioTransceiver() -> RTCRtpTransceiver? {
        // Transceivers are created in order, so the first one should be audio
        return self.peerConnection.transceivers.first
    }

    private func getVideoTransceiver() -> RTCRtpTransceiver? {
        // The second transceiver should be video
        return self.peerConnection.transceivers.dropFirst().first
    }

    private func createMediaSenders() {
        // Audio
        if self.enableMic {
            self.maybeCreateLocalAudioTrack()
        }

        // Video
        if self.enableCam {
            self.maybeCreateLocalVideoTrack()
        }

        // Data
        if let dataChannel = self.createDataChannel(label: "rtvi-events") {
            dataChannel.delegate = self
            self.signallingDataChannel = dataChannel
        }
    }

    private func maybeCreateLocalAudioTrack() {
        if self.localAudioTrack != nil {
            return
        }
        let audioTrack = self.createAudioTrack()
        self.getAudioTransceiver()?.sender.track = audioTrack
        self.localAudioTrack = audioTrack
        self.notifyDelegate { $0.onTracksUpdated() }
    }

    private func maybeCreateLocalVideoTrack() {
        if self.localVideoTrack != nil {
            return
        }
        let videoTrack = self.createVideoTrack()
        self.getVideoTransceiver()?.sender.track = videoTrack
        self.localVideoTrack = videoTrack
        self.remoteVideoTrack = self.getVideoTransceiver()?.receiver.track as? RTCVideoTrack
        self.notifyDelegate { $0.onTracksUpdated() }
    }

    private func createAudioTrack() -> RTCAudioTrack {
        let audioConstrains = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let audioSource = SmallWebRTCConnection.factory.audioSource(with: audioConstrains)
        let audioTrack = SmallWebRTCConnection.factory.audioTrack(with: audioSource, trackId: UUID().uuidString)
        return audioTrack
    }

    private func createVideoTrack() -> RTCVideoTrack {
        let videoSource = SmallWebRTCConnection.factory.videoSource()
        self.videoCapturer = RTCCameraVideoCapturer(delegate: videoSource)
        let videoTrack = SmallWebRTCConnection.factory.videoTrack(with: videoSource, trackId: UUID().uuidString)
        return videoTrack
    }

    // MARK: Data Channels
    private func createDataChannel(label: String) -> RTCDataChannel? {
        let config = RTCDataChannelConfiguration()
        guard let dataChannel = self.peerConnection.dataChannel(forLabel: label, configuration: config) else {
            Logger.shared.debug("Warning: Couldn't create data channel.")
            return nil
        }
        return dataChannel
    }

    func sendMessage(message: Encodable) throws {
        let jsonData = try JSONEncoder().encode(message)
        Logger.shared.debug("Sending message: \(String(data: jsonData, encoding: .utf8) ?? "")")
        let buffer = RTCDataBuffer(data: jsonData, isBinary: true)
        self.signallingDataChannel?.sendData(buffer)
    }

    func disconnect() {
        self.signallingDataChannel?.close()
        self.peerConnection.close()

        self.signallingDataChannel = nil
        self.localAudioTrack = nil
        self.remoteAudioTrack = nil
        self.localVideoTrack = nil
        self.remoteVideoTrack = nil
    }
}

// MARK: - Delegate

extension SmallWebRTCConnection {
    /// Calls the delegate on the main thread, in the order the events happen. WebRTC reports the peer
    /// connection's events on its own threads, and the transport's state belongs to the main thread.
    private func notifyDelegate(_ call: @escaping (SmallWebRTCConnectionDelegate) -> Void) {
        DispatchQueue.main.async { [weak self] in
            if let delegate = self?.delegate {
                call(delegate)
            }
        }
    }
}

extension SmallWebRTCConnection: RTCPeerConnectionDelegate {

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        Logger.shared.debug("peerConnection new signaling state: \(stateChanged)")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {
        Logger.shared.debug("peerConnection did add stream")
        if !stream.audioTracks.isEmpty {
            self.remoteAudioTrack = stream.audioTracks[0]
            self.notifyDelegate { $0.onTracksUpdated() }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {
        Logger.shared.debug("peerConnection did remove stream")
        if !stream.audioTracks.isEmpty && self.remoteAudioTrack != nil
            && self.remoteAudioTrack?.trackId == stream.audioTracks[0].trackId {
            self.remoteAudioTrack = nil
            self.notifyDelegate { $0.onTracksUpdated() }
        }
    }

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {
        Logger.shared.debug("peerConnection should negotiate")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        Logger.shared.debug("peerConnection new connection state: \(newState)")
        self.notifyDelegate { $0.onConnectionStateChanged(state: newState) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        Logger.shared.debug("peerConnection new gathering state: \(newState)")
        if newState == .complete {
            self.iceGatheringCompleted = true
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        Logger.shared.debug("peerConnection did discover new ice candidate \(candidate.sdp)")
        self.notifyDelegate { $0.onNewIceCandidate(iceCandidate: candidate) }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {
        Logger.shared.debug("peerConnection did remove candidate(s)")
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        Logger.shared.debug("peerConnection did receive new data channel")
    }

}
extension SmallWebRTCConnection {
    private func setTrackEnabled<T: RTCMediaStreamTrack>(_ type: T.Type, isEnabled: Bool) {
        peerConnection.transceivers
            .compactMap { return $0.sender.track as? T }
            .forEach { $0.isEnabled = isEnabled }
    }
}

// MARK: - Audio and Video control
extension SmallWebRTCConnection {
    func muteAudio() {
        self.setAudioEnabled(false)
    }

    func unmuteAudio() {
        self.maybeCreateLocalAudioTrack()
        self.setAudioEnabled(true)
    }

    func isAudioEnabled() -> Bool {
        return self.localAudioTrack?.isEnabled ?? true
    }

    private func setAudioEnabled(_ isEnabled: Bool) {
        setTrackEnabled(RTCAudioTrack.self, isEnabled: isEnabled)
    }

    func hideVideo() {
        guard self.localVideoTrack?.isEnabled == true else {
            // nothing to do here
            return
        }
        self.setVideoEnabled(false)
    }

    func showVideo() {
        self.maybeCreateLocalVideoTrack()
        guard self.localVideoTrack?.isEnabled == false else {
            // nothing to do here
            return
        }
        self.setVideoEnabled(true)
    }

    func isVideoEnabled() -> Bool {
        return self.localVideoTrack?.isEnabled ?? false
    }

    private func setVideoEnabled(_ isEnabled: Bool) {
        setTrackEnabled(RTCVideoTrack.self, isEnabled: isEnabled)
    }
}

extension SmallWebRTCConnection: RTCDataChannelDelegate {

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        Logger.shared.debug("dataChannel did change state: \(dataChannel.readyState)")
        if dataChannel.readyState == .open {
            // Call the handler when the channel opens
            dataChannelOpenHandler?()
            // Clear the handler after it's called
            dataChannelOpenHandler = nil
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        do {
            let receivedValue = try JSONDecoder().decode(Value.self, from: buffer.data)
            self.notifyDelegate { $0.onMsgReceived(msg: receivedValue) }
        } catch {
            Logger.shared.error("Error decoding JSON into Value: \(error.localizedDescription)")
        }
    }

    public func waitForDataChannelOpen() async throws {
        return try await withCheckedThrowingContinuation { continuation in
            if self.signallingDataChannel?.readyState == .open {
                continuation.resume()
                return
            }

            // Set up an observer or callback to be notified when data channel opens
            dataChannelOpenHandler = {
                continuation.resume()
            }
        }
    }

}

// handle codecs manipulation
extension SmallWebRTCConnection {

    func filterCodec(kind: String, codec: String, in sdp: String) -> String {
        var allowedPayloadTypes: [String] = []
        let lines = sdp.components(separatedBy: "\n")
        var isMediaSection = false
        var modifiedLines: [String] = []

        let codecPattern = "a=rtpmap:(\\d+) \(NSRegularExpression.escapedPattern(for: codec))"
        let rtxPattern = "a=fmtp:(\\d+) apt=(\\d+)"
        let mediaPattern = "m=\(kind) \\d+ [A-Z/]+(?: (\\d+))*"

        guard let codecRegex = try? NSRegularExpression(pattern: codecPattern),
            let rtxRegex = try? NSRegularExpression(pattern: rtxPattern),
            let mediaRegex = try? NSRegularExpression(pattern: mediaPattern)
        else {
            return sdp
        }

        for line in lines {
            if line.starts(with: "m=\(kind) ") {
                isMediaSection = true
            } else if line.starts(with: "m=") {
                isMediaSection = false
            }

            if isMediaSection {
                if let match = codecRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                    let payloadRange = Range(match.range(at: 1), in: line) {
                    allowedPayloadTypes.append(String(line[payloadRange]))
                }

                if let match = rtxRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                    let payloadTypeRange = Range(match.range(at: 1), in: line),
                    let aptRange = Range(match.range(at: 2), in: line),
                    allowedPayloadTypes.contains(String(line[aptRange])) {
                    allowedPayloadTypes.append(String(line[payloadTypeRange]))
                }
            }
        }

        isMediaSection = false
        for line in lines {
            if line.starts(with: "m=\(kind) ") {
                isMediaSection = true
                if let match = mediaRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                    let mediaLineRange = Range(match.range(at: 0), in: line) {
                    let mediaLine = String(line[mediaLineRange])
                    let newMediaLine = mediaLine + " " + allowedPayloadTypes.joined(separator: " ")
                    modifiedLines.append(newMediaLine)
                    continue
                }
            } else if line.starts(with: "m=") {
                isMediaSection = false
            }

            if isMediaSection {
                let skipPatterns = ["a=rtpmap:", "a=fmtp:", "a=rtcp-fb:"]
                if skipPatterns.contains(where: { line.starts(with: $0) }),
                    let payloadType = line.split(separator: ":").last?.split(separator: " ").first,
                    !allowedPayloadTypes.contains(String(payloadType)) {
                    continue
                }
            }

            modifiedLines.append(line)
        }

        return modifiedLines.joined(separator: "\n")
    }

}
