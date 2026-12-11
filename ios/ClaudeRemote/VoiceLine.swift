import Foundation

// Forge's voice line: a call from a Forge chat to Aster, the assistant that runs on the Mac's local
// models (`forge-voice`). The phone opens /api/voice/forge on Omni's server with its Omni key, and the
// server passes the call through to forge-voice untouched. Ported from Forge's own app
// (ForgeKit/VoiceLine.swift and VoiceCallHealth.swift), keeping only what the call screen uses.
//
// Binary frames are audio, mono little-endian Int16 PCM: 16 kHz from the phone, 24 kHz back.
// Text frames are JSON objects with a `type` field.
enum VoiceLine {
    static let path = "/api/voice/forge"
    /// What the phone sends: 16 kHz mono Int16.
    static let micSampleRate = 16_000
    /// What the Mac sends back: 24 kHz mono Int16.
    static let speechSampleRate = 24_000
}

/// Where the call is, as the Mac sees it.
enum VoiceCallState: String, Codable {
    /// Waiting for you to talk.
    case listening
    /// You're talking.
    case hearing
    /// Turning what you said into an answer.
    case thinking
    /// Its answer is playing.
    case speaking
}

/// Phone → Mac.
enum VoiceClientMessage: Equatable {
    /// First message on each connection. `resume`: the call this phone was on before its line dropped
    /// (`ready`'s `call`). On a resume, `received` (Aster's audio bytes this call has had) and `playing`
    /// (some of it is still queued) let the Mac tell whether the phone missed any of the answer.
    case hello(device: String, resume: String? = nil, received: Int? = nil, playing: Bool? = nil)
    /// The phone has played all the audio it was sent.
    case playbackFinished
    /// The mic is muted or unmuted; muted audio isn't sent.
    case muted(Bool)
    case hangUp
}

/// Mac → phone. Types the phone doesn't know are skipped.
enum VoiceServerMessage: Equatable {
    /// The Mac is listening. `call` names the call, for picking it up again if the line drops.
    case ready(call: String?)
    case state(VoiceCallState)
    /// What the Mac heard you say.
    case heard(String)
    /// A sentence of its answer, sent just before its audio.
    case said(String)
    /// Drop the audio not played yet: you talked over it.
    case stopAudio
    /// Milliseconds from the end of your speech to its first audio.
    case timing(firstAudioMs: Int)
    case problem(String)
    /// What the Mac is busy with, so a slow Mac isn't taken for a weak line.
    case progress(VoiceProgress)
    /// The call can't go on, and why. The Mac hangs up after it.
    case unavailable(VoiceProblem)
    /// The line came back mid-answer: the answer is sent again from its start.
    case replay
    /// A tool Aster or its background job is using or has used. Sent again with the same id when it ends.
    case tool(VoiceToolUse)
    /// Aster's background job started or ended.
    case job(VoiceJob)
}

/// What the Mac is busy with during a call.
struct VoiceProgress: Codable, Equatable {
    enum Step: String, Codable {
        /// The call reached the Mac and Aster is getting ready.
        case preparing
        /// oMLX is loading a model into memory.
        case loadingModels
        /// Turning what you said into words.
        case transcribing
        /// The answer model is writing the answer.
        case answering
    }

    var step: Step
    /// For `loadingModels`, which ones ("the answer model").
    var detail: String?
}

/// Why a call can't start or go on, in words for the person holding the phone.
struct VoiceProblem: Codable, Equatable {
    var part: String
    var title: String
    var advice: String
}

/// One tool call, as the call screen lists it.
struct VoiceToolUse: Codable, Equatable, Identifiable {
    enum State: String, Codable {
        case running, done, failed, needsYes
    }

    var id: String
    /// "aster" or "job".
    var source: String?
    /// "Looked at TextEdit", "Git status".
    var title: String
    var detail: String?
    var state: State
}

/// A background job Aster started on the call.
struct VoiceJob: Codable, Equatable, Identifiable {
    enum State: String, Codable {
        case running, done, stopped
    }

    var id: String
    var title: String
    var state: State
    var summary: String?
}

// MARK: Wire

extension VoiceClientMessage: Encodable {
    private enum Keys: String, CodingKey { case type, device, resume, received, playing, muted }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .hello(let device, let resume, let received, let playing):
            try c.encode("hello", forKey: .type)
            try c.encode(device, forKey: .device)
            try c.encodeIfPresent(resume, forKey: .resume)
            try c.encodeIfPresent(received, forKey: .received)
            try c.encodeIfPresent(playing, forKey: .playing)
        case .playbackFinished: try c.encode("playbackFinished", forKey: .type)
        case .muted(let muted):
            try c.encode("muted", forKey: .type)
            try c.encode(muted, forKey: .muted)
        case .hangUp: try c.encode("hangUp", forKey: .type)
        }
    }
}

extension VoiceServerMessage: Decodable {
    private enum Keys: String, CodingKey { case type, call, state, text, ms, progress, problem, tool, job }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "ready": self = .ready(call: try c.decodeIfPresent(String.self, forKey: .call))
        case "state": self = .state(try c.decode(VoiceCallState.self, forKey: .state))
        case "heard": self = .heard(try c.decode(String.self, forKey: .text))
        case "said": self = .said(try c.decode(String.self, forKey: .text))
        case "stopAudio": self = .stopAudio
        case "timing": self = .timing(firstAudioMs: try c.decode(Int.self, forKey: .ms))
        case "problem": self = .problem(try c.decode(String.self, forKey: .text))
        case "progress": self = .progress(try c.decode(VoiceProgress.self, forKey: .progress))
        case "unavailable": self = .unavailable(try c.decode(VoiceProblem.self, forKey: .problem))
        case "replay": self = .replay
        case "tool": self = .tool(try c.decode(VoiceToolUse.self, forKey: .tool))
        case "job": self = .job(try c.decode(VoiceJob.self, forKey: .job))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unknown type \(other)")
        }
    }
}
