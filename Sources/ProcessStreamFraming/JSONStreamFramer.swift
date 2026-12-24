import Foundation

/// Splits a `Data` blob containing one or more concatenated top-level JSON
/// **objects** (`{ ... }{ ... }`) into individual object frames, using a
/// string/escape-aware brace-depth scan.
///
/// This is the shared extraction of two byte-identical implementations that
/// previously lived in `ClaudeNativeProcessSessionController`
/// (`splitConcatenatedJSONObjectPayloads`) and `CodexAppServerClient`
/// (`splitConcatenatedJSONObjects`); promoted from the app into ProcessCore
/// (2026-07-17) as neutral stream-framing machinery alongside `LineFramer`.
/// The behavior of `frames` is identical to those originals, except that the
/// scan is byte-wise: the originals compared `Character`s and so missed a `"`,
/// `{` or `}` that a following combining scalar (accent, vowel sign,
/// variation selector, emoji modifier) joined into one grapheme.
/// - Non-UTF-8 or empty input yields no frames.
/// - Only `{`/`}` delimit frames; a top-level JSON *array* is treated as noise.
///   Its brackets and commas are skipped, but any objects inside it are framed.
/// - Leading noise (before the first `{`) and inter-frame noise (between a
///   closed object and the next `{`) are discarded.
/// - An unterminated trailing object (a `{` that never returns to depth 0) is
///   NOT emitted as a frame.
///
/// `remainder` is additive information the legacy implementations did not expose
/// (they returned only the frames): it is the unconsumed tail after the last
/// complete frame — an unterminated trailing object and/or trailing noise — and
/// is empty when the input ends exactly on a closed frame. Callers that need the
/// exact legacy behavior use `.frames` and ignore `.remainder`.
///
/// ## Buffering across reads
///
/// The framer keeps no state, so the caller owns the buffer between reads.
/// Append each read to it, split the whole buffer, then replace the buffer with
/// `remainder` only if the result has a frame or a non-empty remainder. If both
/// are empty, keep the buffer: it holds only noise so far, or it is not valid
/// UTF-8, which is what a read that ends inside a multi-byte scalar looks like
/// until the next read completes it. Replacing the buffer then would lose data.
///
/// ```swift
/// buffer.append(read)
/// let result = JSONStreamFramer.splitConcatenatedObjects(buffer)
/// objects += result.frames
/// if !result.frames.isEmpty || !result.remainder.isEmpty {
///     buffer = result.remainder
/// }
/// ```
///
/// Cap the buffer's size. An object that never closes, or a byte that no later
/// read can make valid UTF-8, otherwise keeps it growing, and every call scans
/// the whole buffer again. At end of stream there is nothing to flush: a
/// non-empty buffer is a truncated object, noise, or invalid UTF-8. In the last
/// case it can still contain complete objects that were never returned.
///
/// Use ``LineFramer`` instead when the producer ends each record with a newline.
public enum JSONStreamFramer {
	/// The complete objects found in one input, and the bytes left after them.
	public struct FramingResult: Sendable {
		/// Complete objects in input order, each from its `{` to the matching
		/// `}`. Only braces and strings are checked, so a frame can still fail
		/// to decode as JSON.
		public let frames: [Data]
		/// Bytes to put in front of the next read: an unterminated object, or
		/// whatever follows the last frame.
		///
		/// Empty does not always mean that the input was consumed. When
		/// `frames` is empty too, keep the input; see "Buffering across reads"
		/// in ``JSONStreamFramer``.
		public let remainder: Data

		/// Explicit because the synthesized memberwise initializer would be
		/// `internal`: once this type left RepoPromptCore (2026-07-24) an
		/// external consumer could no longer build a result for fixtures or
		/// stubs. Additive only — no behavior change.
		public init(frames: [Data], remainder: Data) {
			self.frames = frames
			self.remainder = remainder
		}
	}

	/// Splits everything buffered so far into complete top-level objects.
	///
	/// Each call is independent and starts outside any object, so pass the
	/// previous remainder and the new read together, never the new read alone.
	///
	/// - Parameter data: The whole buffer. All of it must be valid UTF-8 for any
	///   frame to be returned, even one that precedes the invalid bytes.
	/// - Returns: The frames and the remainder. Both are empty for empty or
	///   non-UTF-8 input, and for input that contains no `{`.
	public static func splitConcatenatedObjects(_ data: Data) -> FramingResult {
		// Non-UTF-8 input yields nothing (legacy contract). The scan itself is
		// byte-wise: `"`, `\`, `{` and `}` are ASCII and never occur inside a
		// multi-byte UTF-8 sequence, whereas comparing `Character`s misses a
		// quote or brace that a following combining scalar joins into one
		// grapheme.
		guard !data.isEmpty, String(data: data, encoding: .utf8) != nil else {
			return FramingResult(frames: [], remainder: Data())
		}
		var results: [Data] = []
		var start: Data.Index?
		var depth = 0
		var inString = false
		var escaping = false
		var lastFrameEnd: Data.Index?

		for index in data.indices {
			let byte = data[index]
			if start == nil {
				if byte == 0x7B { // {
					start = index
					depth = 1
					inString = false
					escaping = false
				}
				continue
			}

			if inString {
				if escaping {
					escaping = false
				} else if byte == 0x5C { // \
					escaping = true
				} else if byte == 0x22 { // "
					inString = false
				}
			} else {
				if byte == 0x22 {
					inString = true
				} else if byte == 0x7B {
					depth += 1
				} else if byte == 0x7D { // }
					depth -= 1
					if depth == 0, let segmentStart = start {
						let segmentEnd = index + 1
						results.append(data.subdata(in: segmentStart..<segmentEnd))
						start = nil
						lastFrameEnd = segmentEnd
					}
				}
			}
		}

		let remainder: Data
		if let openStart = start {
			// Unterminated trailing object: everything from its `{` to end.
			remainder = data.subdata(in: openStart..<data.endIndex)
		} else if let lastFrameEnd, lastFrameEnd < data.endIndex {
			// Trailing noise after the last complete frame.
			remainder = data.subdata(in: lastFrameEnd..<data.endIndex)
		} else {
			remainder = Data()
		}
		return FramingResult(frames: results, remainder: remainder)
	}
}
