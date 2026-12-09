// A child process glanced can take back at any moment: started in its own process group with
// an empty environment and no descriptors but two pipes, and killed and reaped as one step.
// glance-session runs as one of these; the tests run /bin/sleep.
import Foundation

public final class Child: @unchecked Sendable {
  public let pid: pid_t
  /// The read end of the child's stdout. Whoever reads it closes it.
  public let output: Int32
  private let input: Int32
  private let lock = NSLock()
  private var gone = false

  private init(pid: pid_t, input: Int32, output: Int32) { self.pid = pid; self.input = input; self.output = output }

  /// `arguments[0]` is an absolute path. nil when the process cannot be started.
  public static func spawn(_ arguments: [String]) -> Child? {
    guard let path = arguments.first else { return nil }
    var down: [Int32] = [-1, -1], up: [Int32] = [-1, -1]
    guard pipe(&down) == 0 else { return nil }
    guard pipe(&up) == 0 else { close(down[0]); close(down[1]); return nil }
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
    posix_spawn_file_actions_adddup2(&actions, down[0], 0)
    posix_spawn_file_actions_adddup2(&actions, up[1], 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    // Every descriptor not named above is closed in the child, whatever the parent has open.
    // Its own process group: terminate() takes whatever it forked along with it.
    posix_spawnattr_setpgroup(&attributes, 0)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
    var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var envp: [UnsafeMutablePointer<CChar>?] = [nil]
    var spawned: pid_t = 0
    let failed = posix_spawn(&spawned, path, &actions, &attributes, &argv, &envp) != 0
    close(down[0]); close(up[1])
    guard !failed else { close(down[1]); close(up[0]); return nil }
    return Child(pid: spawned, input: down[1], output: up[0])
  }

  /// Writes all of it to the child's stdin. False once the child is gone or the pipe fails.
  public func write(_ bytes: [UInt8]) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !gone else { return false }
    var off = 0
    while off < bytes.count {
      let n = bytes.withUnsafeBytes { Darwin.write(input, $0.baseAddress! + off, $0.count - off) }
      if n < 0 && errno == EINTR { continue }
      if n <= 0 { return false }
      off += n
    }
    return true
  }

  /// SIGKILL to the child's process group, then the reap. When this returns the child runs no
  /// more code. Safe to call from any thread, any number of times: the pid is only ever reaped
  /// here, under the lock, so the signal cannot reach a process that inherited the number.
  public func terminate() {
    lock.lock(); defer { lock.unlock() }
    guard !gone else { return }
    kill(-pid, SIGKILL)
    kill(pid, SIGKILL)
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
    close(input)
    gone = true
  }
}
