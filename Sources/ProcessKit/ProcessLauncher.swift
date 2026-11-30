// Spawning is a macOS capability; iOS consumers compile the module without it.
#if canImport(AppKit)
import Foundation
import Darwin
import Darwin.POSIX.fcntl

/// A child process spawned by `ProcessLauncher`.
///
/// ## Ownership
/// The launcher's caller owns the child: exactly ONE owner may reap the
/// PID (via `ProcessTermination.waitForTermination` /
/// `terminateAndReap`); reaping from multiple places races `waitpid` and
/// can mis-attribute exit codes. The same owner is responsible for the
/// pipe `FileHandle`s. `stdinDescriptor` is `stdin`'s own file descriptor
/// (not a duplicate), for use with `FDWriteSupport.writeAll(_:to:)`; it is
/// valid only while `stdin` is open, and closing `stdin` closes it.
///
/// The child leads its own process group (`pgid == pid`); `ProcessTermination`
/// signals that group, so grandchildren that inherited the pipes are
/// terminated with it. Only the pipes are inherited: every other descriptor
/// is closed in the child. The child starts with no signal blocked and with
/// default dispositions for SIGPIPE, SIGTERM, SIGINT, SIGHUP, SIGQUIT and
/// SIGCHLD, whatever the spawning thread's mask and the parent's handlers.
/// `@unchecked Sendable`: all stored properties are immutable; FileHandle
/// is documented thread-safe for independent handles.
public struct SpawnedProcess: @unchecked Sendable {
	public let pid: pid_t
	public let stdin: FileHandle?
	public let stdinDescriptor: Int32?
	public let stdout: FileHandle
	public let stderr: FileHandle

	public init(
		pid: pid_t,
		stdin: FileHandle?,
		stdinDescriptor: Int32?,
		stdout: FileHandle,
		stderr: FileHandle
	) {
		self.pid = pid
		self.stdin = stdin
		self.stdinDescriptor = stdinDescriptor
		self.stdout = stdout
		self.stderr = stderr
	}
}

public enum ProcessLauncherError: Error {
	case pipeCreationFailed(String)
	case changeDirectoryFailed(path: String, errno: Int32)
	case spawnAttributesFailed(operation: String, errno: Int32)
	case spawnFailed(errno: Int32)
}

public enum ProcessLauncher {
	public static func spawn(
		command: String,
		arguments: [String],
		environment: [String: String],
		workingDirectory: String?
	) throws -> SpawnedProcess {
		var stdinPipe: [Int32] = [-1, -1]
		var stdoutPipe: [Int32] = [-1, -1]
		var stderrPipe: [Int32] = [-1, -1]

		func setCloexec(_ fd: Int32) {
			let flags = fcntl(fd, F_GETFD)
			if flags != -1 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
		}

		func closePipe(_ pipe: inout [Int32]) {
			if pipe[0] != -1 { close(pipe[0]) }
			if pipe[1] != -1 { close(pipe[1]) }
			pipe = [-1, -1]
		}

		guard pipe(&stdinPipe) == 0 else {
			throw ProcessLauncherError.pipeCreationFailed("stdin")
		}
		guard pipe(&stdoutPipe) == 0 else {
			closePipe(&stdinPipe)
			throw ProcessLauncherError.pipeCreationFailed("stdout")
		}
		guard pipe(&stderrPipe) == 0 else {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			throw ProcessLauncherError.pipeCreationFailed("stderr")
		}

		// Prevent leakage of our ends into any grandchildren.
		setCloexec(stdinPipe[0]); setCloexec(stdinPipe[1])
		setCloexec(stdoutPipe[0]); setCloexec(stdoutPipe[1])
		setCloexec(stderrPipe[0]); setCloexec(stderrPipe[1])
		_ = FDWriteSupport.configureNoSigPipe(fd: stdinPipe[1])
		
		var fileActions: posix_spawn_file_actions_t? = nil
		posix_spawn_file_actions_init(&fileActions)
		defer { posix_spawn_file_actions_destroy(&fileActions) }
		
		posix_spawn_file_actions_adddup2(&fileActions, stdinPipe[0], STDIN_FILENO)
		posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
		posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
		posix_spawn_file_actions_addclose(&fileActions, stdinPipe[1])
		posix_spawn_file_actions_addclose(&fileActions, stdoutPipe[0])
		posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])
		
		if let workingDirectory {
			// `posix_spawn_file_actions_addchdir(3)` superseded the `_np`
			// spelling in macOS 26.0 (same syscall, standardized name). The
			// package's floor is macOS 15, so the standardized name is used
			// where it exists (macOS 26 and later, unchanged behaviour) and
			// the `_np` spelling, which is deprecated from 26, only below
			// that. The platform list is unchanged: both spellings are
			// `__API_UNAVAILABLE(ios, tvos, watchos)`, and this whole file is
			// `#if canImport(AppKit)`, so only macOS ever compiles it.
			let result = workingDirectory.withCString { pointer -> Int32 in
		#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
				if #available(macOS 26.0, *) {
					return posix_spawn_file_actions_addchdir(&fileActions, pointer)
				} else {
					return posix_spawn_file_actions_addchdir_np(&fileActions, pointer)
				}
		#else
				return 0
		#endif
			}
			if result != 0 {
				closePipe(&stdinPipe)
				closePipe(&stdoutPipe)
				closePipe(&stderrPipe)
				throw ProcessLauncherError.changeDirectoryFailed(path: workingDirectory, errno: result)
			}
		}
		
		var attributes: posix_spawnattr_t? = nil
		posix_spawnattr_init(&attributes)
		defer { posix_spawnattr_destroy(&attributes) }

		// The child starts with default dispositions for the signals a parent
		// commonly ignores: SIGPIPE (parent-side write paths use no-SIGPIPE
		// hardening, but CLI/tool processes keep normal pipe semantics), the
		// termination signals `ProcessTermination` and terminals send, and
		// SIGCHLD (an ignored SIGCHLD makes the child's own children reap
		// themselves, breaking its waits).
		var defaultSignals = sigset_t()
		sigemptyset(&defaultSignals)
		for signal in [SIGPIPE, SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGCHLD] {
			sigaddset(&defaultSignals, signal)
		}
		// ...and with no signal blocked. `posix_spawn` otherwise copies the
		// calling thread's mask, and Swift-concurrency and GCD worker threads
		// block most asynchronous signals (SIGTERM, SIGINT and SIGHUP among
		// them): a child spawned from one ignored every SIGTERM and was only
		// ever ended by SIGKILL after the grace.
		var emptyMask = sigset_t()
		sigemptyset(&emptyMask)

		var spawnFlags: Int16 = 0
		let getFlagsResult = posix_spawnattr_getflags(&attributes, &spawnFlags)
		if getFlagsResult != 0 {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			closePipe(&stderrPipe)
			throw ProcessLauncherError.spawnAttributesFailed(operation: "getflags", errno: getFlagsResult)
		}

		let setSigDefaultResult = posix_spawnattr_setsigdefault(&attributes, &defaultSignals)
		if setSigDefaultResult != 0 {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			closePipe(&stderrPipe)
			throw ProcessLauncherError.spawnAttributesFailed(operation: "setsigdefault", errno: setSigDefaultResult)
		}

		let setSigMaskResult = posix_spawnattr_setsigmask(&attributes, &emptyMask)
		if setSigMaskResult != 0 {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			closePipe(&stderrPipe)
			throw ProcessLauncherError.spawnAttributesFailed(operation: "setsigmask", errno: setSigMaskResult)
		}

		// The child leads a new process group (pgid == pid) so
		// `ProcessTermination` can signal grandchildren that inherited its
		// pipes. CLOEXEC_DEFAULT closes every descriptor the file actions
		// above do not set up: our own pipe ends are FD_CLOEXEC only after
		// `fcntl`, so without it a concurrent spawn on another thread could
		// inherit them and hold the other child's stdin/stdout open.
		let setPGroupResult = posix_spawnattr_setpgroup(&attributes, 0)
		if setPGroupResult != 0 {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			closePipe(&stderrPipe)
			throw ProcessLauncherError.spawnAttributesFailed(operation: "setpgroup", errno: setPGroupResult)
		}

		let setFlagsResult = posix_spawnattr_setflags(
			&attributes,
			spawnFlags | Int16(POSIX_SPAWN_SETSIGDEF) | Int16(POSIX_SPAWN_SETSIGMASK) | Int16(POSIX_SPAWN_SETPGROUP) | Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
		)
		if setFlagsResult != 0 {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			closePipe(&stderrPipe)
			throw ProcessLauncherError.spawnAttributesFailed(operation: "setflags", errno: setFlagsResult)
		}
		
		var argv: [UnsafeMutablePointer<CChar>?] = []
		argv.reserveCapacity(arguments.count + 2)
		argv.append(strdup(command))
		for argument in arguments {
			argv.append(strdup(argument))
		}
		argv.append(nil)
		defer {
			for pointer in argv where pointer != nil {
				free(pointer)
			}
		}
		
		var envp: [UnsafeMutablePointer<CChar>?] = []
		envp.reserveCapacity(environment.count + 1)
		for (key, value) in environment {
			envp.append(strdup("\(key)=\(value)"))
		}
		envp.append(nil)
		defer {
			for pointer in envp where pointer != nil {
				free(pointer)
			}
		}
		
		var pid: pid_t = 0
		let spawnResult = posix_spawnp(
			&pid,
			command,
			&fileActions,
			&attributes,
			argv,
			envp
		)
		
		if spawnResult != 0 {
			closePipe(&stdinPipe)
			closePipe(&stdoutPipe)
			closePipe(&stderrPipe)
			throw ProcessLauncherError.spawnFailed(errno: spawnResult)
		}
		
		close(stdinPipe[0])
		close(stdoutPipe[1])
		close(stderrPipe[1])
		
		let stdinHandle = FileHandle(fileDescriptor: stdinPipe[1], closeOnDealloc: true)
		let stdoutHandle = FileHandle(fileDescriptor: stdoutPipe[0], closeOnDealloc: true)
		let stderrHandle = FileHandle(fileDescriptor: stderrPipe[0], closeOnDealloc: true)
		
		return SpawnedProcess(
			pid: pid,
			stdin: stdinHandle,
			stdinDescriptor: stdinPipe[1],
			stdout: stdoutHandle,
			stderr: stderrHandle
		)
	}
}
#endif
