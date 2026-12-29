import Foundation

enum PerformanceTests {
    static func run() throws {
        let quiet = GenerationMeter()
        quiet.firstText("")
        quiet.outputTokens(-1)
        let empty = quiet.finish()
        precondition(empty.firstTextMs == nil && empty.outputTokens == nil)
        precondition(empty.elapsedMs >= 0 && (empty.peakRSSBytes ?? 0) > 0)
        quiet.firstText("late")
        quiet.outputTokens(9)
        precondition(quiet.finish().firstTextMs == nil && quiet.finish().outputTokens == nil)
        precondition(quiet.finish().elapsedMs == empty.elapsedMs)

        let meter = GenerationMeter()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            meter.firstText("text")
            meter.outputTokens(3)
        }
        let sample = meter.finish()
        precondition(sample.outputTokens == 3)
        precondition(sample.firstTextMs.map { (0...sample.elapsedMs).contains($0) } == true)
        let decoded = try JSONDecoder().decode(GenerationSample.self, from: JSONEncoder().encode(sample))
        precondition(decoded.firstTextMs == sample.firstTextMs && decoded.elapsedMs == sample.elapsedMs &&
                     decoded.outputTokens == sample.outputTokens && decoded.peakRSSBytes == sample.peakRSSBytes)

        for (usage, expected): (String?, Int?) in [
            (#"{"input_tokens":31,"output_tokens":7,"total_tokens":38}"#, 7),
            (#"{"output_tokens":0}"#, 0),
            (#"{"input_tokens":31,"total_tokens":38}"#, nil),
            (#"{"output_tokens":true}"#, nil),
            (#"{"output_tokens":2.5}"#, nil),
            (#"{"output_tokens":-1}"#, nil),
            (nil, nil)
        ] {
            try checkResponses(usage: usage, expected: expected)
        }

        let toolOnly = GenerationMeter()
        let response = #"{"status":"completed","output":[{"type":"function_call","call_id":"c1","name":"lookup","arguments":"{}"}],"usage":{"output_tokens":11}}"#
        let reply = try OpenAIResponses.complete(Data(response.utf8),
            options: LocalOptions(onOutputTokens: { toolOnly.outputTokens($0) }), onText: toolOnly.firstText)
        let toolSample = toolOnly.finish()
        precondition(reply.calls.count == 1 && toolSample.firstTextMs == nil && toolSample.outputTokens == 11)
    }

    private static func checkResponses(usage: String?, expected: Int?) throws {
        let output = #""output":[{"type":"message","content":[{"type":"output_text","text":"Hello"}]}]"#
        let measured = usage.map { #","usage":"# + $0 } ?? ""
        let response = #"{"status":"completed","# + output + measured + "}"
        let complete = GenerationMeter()
        let completed = try OpenAIResponses.complete(Data(response.utf8),
            options: LocalOptions(onOutputTokens: { complete.outputTokens($0) }), onText: complete.firstText)
        precondition(completed.text == "Hello" && complete.finish().outputTokens == expected)

        let streaming = GenerationMeter()
        var stream = OpenAIResponses.Stream()
        let options = LocalOptions(onOutputTokens: { streaming.outputTokens($0) })
        let delta = #"{"type":"response.output_text.delta","delta":"Hel","usage":{"output_tokens":99}}"#
        let partial = try stream.accept(Data(delta.utf8), options: options, onText: streaming.firstText)
        precondition(partial == nil)
        let terminal = #"{"type":"response.completed","response":"# + response + "}"
        let streamed = try stream.accept(Data(terminal.utf8), options: options, onText: streaming.firstText)
        precondition(streamed?.text == "Hello")
        let sample = streaming.finish()
        precondition(sample.firstTextMs != nil && sample.outputTokens == expected)
    }
}
