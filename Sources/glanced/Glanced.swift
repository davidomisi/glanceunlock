// glanced: the root LaunchDaemon app.glanceunlock.glance.daemon. Start-up only; the decisions are in
// Daemon.swift. Refuses to run when anything it trusts could have been written by a non-root user.
import CIRCap
import Foundation
import GlanceCore

@main
enum Glanced {
  static func die(_ why: String) -> Never {
    FileHandle.standardError.write(Data("glanced: \(why)\n".utf8))
    exit(78)   // EX_CONFIG
  }

  /// Why the installed files cannot be trusted, or nil.
  static func permissionProblem() -> String? {
    let open = [Tuning.binDir, Tuning.daemonPath, Tuning.helperPath, Tuning.modelPath, Tuning.logDir]
    guard let inside = try? FileManager.default.subpathsOfDirectory(atPath: Tuning.modelPath) else { return "\(Tuning.modelPath): unreadable" }
    let model = inside.map { Tuning.modelPath + "/" + $0 }
    for path in open + model { if let problem = SafeFile.ownershipProblem(path) { return problem } }
    for path in [Tuning.base, Tuning.stateDir] { if let problem = SafeFile.ownershipProblem(path, closed: true) { return problem } }
    return nil
  }

  static func main() {
    signal(SIGPIPE, SIG_IGN)
    guard getuid() == 0 else { die("must run as root") }
    if let problem = permissionProblem() { die(problem) }
    // tools/build.sh links the app certificate's hash into this binary; without it nobody may connect.
    guard let hash = Bundle.main.infoDictionary?[Tuning.leafHashKey] as? String,
          let requirement = ClientCheck.requirement(leafHash: hash) else { die("no client certificate hash in this build") }
    guard let boot = System.bootID() else { die("no boot session id") }
    let capture: Capture
    do { capture = try Capture() } catch { die("model does not load: \(error)") }

    let (jobs, continuation) = AsyncStream<Job>.makeStream()
    let post = Post(continuation: continuation)
    // Before the camera is touched for the first time: no attach or detach goes unseen.
    guard let cameraEvents = CameraEvents(post: post) else { die("no USB notifications") }
    let daemon = Daemon(boot: boot, post: post, capture: capture)
    Task.detached { for await job in jobs { await daemon.run(job) } }

    // SIGTERM and SIGINT hand the camera back through the same clean-up path before leaving.
    let signals = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { @Sendable in ircap_cancel(); capture.drain(); exit(0) }
      source.resume()
      return source
    }

    let timer = DispatchSource.makeTimerSource(queue: .global())
    timer.schedule(deadline: .now(), repeating: 1)
    // @Sendable: without it the closure inherits main-actor isolation and the runtime warns on every tick.
    timer.setEventHandler { @Sendable in post { $0.tick() } }
    timer.resume()

    let service = Service(post: post)
    let listener = NSXPCListener(machServiceName: GlanceXPC.machService)
    listener.setConnectionCodeSigningRequirement(requirement)   // checked by audit token, before any message
    listener.delegate = service
    listener.resume()
    withExtendedLifetime((signals, timer, service, listener, cameraEvents)) { dispatchMain() }
  }
}
