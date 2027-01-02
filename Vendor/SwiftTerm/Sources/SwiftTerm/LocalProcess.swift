//
//  LocalProcess.swift
//  
// This file contains the supporting infrastructure to run local processes that can be connected
// to a Termianl
//
//  Created by Miguel de Icaza on 4/5/20.
//
#if !os(iOS) && !os(Windows)
import Foundation
import Dispatch
#if canImport(Subprocess)
import Subprocess
import System
#endif

/// Delegate that is invoked by the ``LocalProcess`` class in response to various
/// process-related events.
public protocol LocalProcessDelegate: AnyObject {
    /// This method is invoked on the delegate when the process has exited
    /// - Parameter source: the local process that terminated
    /// - Parameter exitCode: the exit code returned by the process, or nil if this was an error caused during the IO reading/writing
    func processTerminated (_ source: LocalProcess, exitCode: Int32?)
    
    /// This method is invoked when data has been received from the local process that should be send to the terminal for processing.
    func dataReceived (slice: ArraySlice<UInt8>)

    /// This method should return the window size to report to the local process.
    func getWindowSize () -> winsize
}

/**
 * This class provides the capabilities to launch a local Unix process, and connect it to a `Terminal`
 * class or subclass.
 *
 * The `MacLocalTerminalView` is an example of this, it is a subclass of the
 * `MacTerminalView` NSView, and it connects that view to the local system, providing a complete
 * terminal emulator connected to running local commands.
 *
 * When you create an instance of `LocalProcess`, you provide a delegate that is used to notify
 * your application when data is received from the lcoal process, to request the desired window size
 * that you would like to give to the child process, and when the process terminates.
 *
 * Once you create this instance, you can start a child process by calling the `startProcess` method
 * which will start the process.   You can then send data to this underlying process using the
 * `send(data:)` method, and you will receive the output on the provided delegate with the
 * `dataReceived(slice:)` method.
 *
 * Received data is dispatched via the queue that you provide in the LocalProcess constructor, if none
 * is provided, this will default to `DispatchQueue.main`.  Generally, this is a good default, but if you
 * have your own main loop or a different dispatching system, you will need to pass your own (for example,
 * the `HeadlessTerminal` implementation in the test suite does this.
 *
 * The `terminate` call will send the `SIGTERM` signal to the child process.
 *
 * The `shellPid` property has the PID for the child process, and this can be used to send signals
 * to it using the `kill` API.
 *
 * The `childfd` property has the Unix file descriptor for the primary side of the created pseudo-terminal.
 *
 * This implementation uses swift-subprocess with openpty/login_tty for pseudo-terminal support.
 */
public class LocalProcess {
    private var externalSend: ((ArraySlice<UInt8>) -> Void)?
    private var externalResize: ((Int,Int) -> Void)?
    private var externalTerminate: (() -> Void)?
    /// A transport owned outside the view process can retain its PTY across GUI crashes.
    public func attachExternal(shellPID: pid_t, send: @escaping (ArraySlice<UInt8>) -> Void, resize: @escaping (Int,Int) -> Void, terminate: @escaping () -> Void) {
        precondition(!running)
        lifecycleGeneration &+= 1
        observedExit = nil; exitNotified = false
        shellPid = shellPID; running = true
        externalSend = send; externalResize = resize; externalTerminate = terminate
    }
    public func updateExternalPID(_ pid: pid_t) { if externalSend != nil { shellPid = pid } }
    public func resize(rows: Int, cols: Int) {
        if let externalResize { externalResize(rows,cols); return }
        guard running,childfd >= 0 else { return }
        var size = delegate?.getWindowSize() ?? winsize()
        size.ws_row = UInt16(clamping:rows); size.ws_col = UInt16(clamping:cols)
        _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor:childfd,windowSize:&size)
    }
    public func receiveExternal(data: ArraySlice<UInt8>) {
        if let dir = loggingDir { try? Data(data).write(to:URL(fileURLWithPath:dir).appendingPathComponent("log-\(logFileCounter)")); logFileCounter += 1 }
        delegate?.dataReceived(slice:data)
    }
    public func externalExited(_ code: Int32?) {
        running = false; externalSend = nil; externalResize = nil; externalTerminate = nil
        delegate?.processTerminated(self,exitCode:code)
    }
    let readSize = 64*1024
    
    /* The file descriptor used to communicate with the child process */
    public private(set) var childfd: Int32 = -1
    
    /* The PID of our subprocess */
    public private(set) var shellPid: pid_t = 0
    var debugIO = false
    
    /* number of sent requests */
    var sendCount = 0
    var total = 0

    weak var delegate: LocalProcessDelegate?
    
    // Queue used to send the data received from the local process
    var dispatchQueue: DispatchQueue
    
    // The queue we use to read, it feels more interactive if we
    // read here and then post to the main thread.   Otherwise it feels
    // chunky.
    var readQueue: DispatchQueue
    
    var io: DispatchIO?

    // The write channel owns its descriptor. A separate duplicated descriptor
    // has one serial, nonblocking reader and its own cancellation lifetime.
    private final class ReaderState {
        // Accessed only by the serial read queue.
        var quiesced = false
        var reachedEnd = false
        // Reused across callbacks; an escaped ArraySlice keeps its own CoW
        // storage when the next batch mutates this array.
        var bytes: [UInt8]
        init(capacity: Int) { bytes = [UInt8](repeating:0,count:capacity) }
    }
    private struct PTYReader {
        let fd: Int32
        let source: DispatchSourceRead
        let generation: UInt64
        let state: ReaderState
    }
    private struct ObservedExit { let code: Int32? }
    private final class ChildExitObservation {
        let pid: pid_t
        let generation: UInt64
        // Only the serial delivery queue accesses this flag. Retained by all
        // callbacks for this child, including callbacks from an old launch.
        var reaped = false
        init(pid: pid_t,generation: UInt64) { self.pid = pid;self.generation = generation }
    }
    private var reader: PTYReader?
    private var lifecycleGeneration: UInt64 = 0
    private var observedExit: ObservedExit?
    private var exitNotified = false

    private func installReader(fd: Int32, generation: UInt64) -> Bool {
        let descriptorFlags = fcntl(fd,F_GETFD)
        guard descriptorFlags >= 0,fcntl(fd,F_SETFD,descriptorFlags | FD_CLOEXEC) == 0 else { return false }
        let duplicate = fcntl(fd,F_DUPFD_CLOEXEC,0)
        guard duplicate >= 0 else { return false }
        let flags = fcntl(duplicate,F_GETFL)
        guard flags >= 0,fcntl(duplicate,F_SETFL,flags | O_NONBLOCK) == 0 else {
            close(duplicate); return false
        }
        let source = DispatchSource.makeReadSource(fileDescriptor:duplicate,queue:readQueue)
        let state = ReaderState(capacity:readSize)
        reader = PTYReader(fd:duplicate,source:source,generation:generation,state:state)
        source.setEventHandler { [weak self,weak source] in
            guard let self,source != nil,!state.quiesced else { return }
            // Drain only bytes immediately available, then hand one bounded
            // batch to the delivery queue. A trickle stops at EAGAIN without
            // waiting to fill a buffer or deliberately bridging refill gaps.
            _ = self.readChunk(fd:duplicate,limit:self.readSize,generation:generation,state:state)
            if state.reachedEnd {
                state.quiesced = true
                self.dispatchQueue.async { [weak self] in self?.cancelReader(generation:generation) }
            }
        }
        source.setCancelHandler { state.quiesced = true; close(duplicate) }
        source.activate()
        return true
    }

    // Returns bytes delivered, -1 for a drained/interrupted nonblocking read,
    // or zero for EOF/permanent error. Only readQueue calls this method.
    private func readChunk(fd: Int32, limit: Int, generation: UInt64, state: ReaderState) -> Int {
        guard !state.reachedEnd else { return 0 }
        var count = 0
        // Bound both bytes and syscall work so a continuously producing child
        // cannot monopolize the serial reader or postpone an exit-tail task.
        let capacity = min(limit,state.bytes.count)
        guard capacity > 0 else { return -1 }
        state.bytes.withUnsafeMutableBufferPointer { storage in
            var calls = 0
            while count < capacity && calls < 64 {
                calls += 1
                let n = read(fd,storage.baseAddress!.advanced(by:count),capacity-count)
                if n > 0 { count += n; continue }
                if n == 0 { state.reachedEnd = true; break }
                let readError = errno
                if readError == EINTR { continue }
                if readError != EAGAIN && readError != EWOULDBLOCK { state.reachedEnd = true }
                break
            }
        }
        guard count > 0 else { return state.reachedEnd ? 0 : -1 }
        let bytes = state.bytes[..<count]
        if debugIO { totalRead += count; print("[READ] count=\(count) received from host total=\(totalRead)") }
        if let dir = loggingDir {
            do {
                try Data(bytes).write(to:URL(fileURLWithPath:dir).appendingPathComponent("log-\(logFileCounter)"))
                logFileCounter += 1
            } catch { print("Got error while logging data dump to \(dir):",error) }
        }
        dispatchQueue.sync {
            guard generation == lifecycleGeneration,!exitNotified else { return }
            delegate?.dataReceived(slice:bytes)
        }
        return count
    }

    private func cancelReader(generation: UInt64) {
        guard let current = reader,current.generation == generation else { return }
        current.source.cancel()
        reader = nil
    }

    private func recordProcessExit(_ code: Int32?, generation: UInt64) {
        guard generation == lifecycleGeneration,!exitNotified,observedExit == nil else { return }
        observedExit = ObservedExit(code:code)
        guard let current = reader,current.generation == generation else {
            notifyExit(generation:generation); return
        }
        // Do not wait for PTY EOF: a disowned descendant can keep the slave
        // open indefinitely. The serial reader has already delivered its prior
        // chunks; snapshot and drain only the bytes currently queued by the
        // exited child (and any writers which precede this boundary).
        readQueue.async { [self] in
            let snapshot = PseudoTerminalHelpers.availableBytes(fd:current.fd)
            if !current.state.quiesced,snapshot.status == 0 {
                var remaining = max(0,Int(snapshot.size))
                while remaining > 0 {
                    let count = readChunk(fd:current.fd,limit:min(readSize,remaining),generation:generation,state:current.state)
                    guard count > 0 else { break }
                    remaining -= count
                }
            }
            current.state.quiesced = true
            current.source.cancel()
            dispatchQueue.async { [self] in
                guard generation == lifecycleGeneration else { return }
                cancelReader(generation:generation)
                notifyExit(generation:generation)
            }
        }
    }

    private func notifyExit(generation: UInt64) {
        guard generation == lifecycleGeneration,let exit = observedExit,!exitNotified else { return }
        exitNotified = true
        running = false
        delegate?.processTerminated(self,exitCode:exit.code)
    }

    #if canImport(Subprocess)
    // Swift Subprocess related properties
    private var subprocessTask: Task<Void, Error>?
    private var masterFd: Int32 = -1
    private var slaveFd: Int32 = -1
    #endif
    
    /**
     * Initializes the LocalProcess runner and communication with the host happens via the provided
     * `LocalProcessDelegate` instance.
     * - Parameter delegate: the delegate that will receive events or request data from your application
     * - Parameter dispatchQueue: this is the queue that will be used to post data received from the
     * child process when calling the `send(dataReceived:)` delegate method.  If the value provided is `nil`,
     * then this will default to `DispatchQueue.main`
     */
    public init (delegate: LocalProcessDelegate, dispatchQueue: DispatchQueue? = nil)
    {
        self.delegate = delegate
        self.dispatchQueue = dispatchQueue ?? DispatchQueue.main
        self.readQueue = DispatchQueue(label: "sender",qos:.userInitiated)
    }
    
    /**
     * Sends the array slice to the local process using DispatchIO
     * - Parameter data: The range of bytes to send to the child process
     */
    public func send (data: ArraySlice<UInt8>)
    {
        guard running else {
            return
        }
        if let externalSend { externalSend(data); return }
        guard childfd >= 0 else { return }
        let copy = sendCount
        sendCount += 1
        data.withUnsafeBytes { ptr in
            let ddata = DispatchData(bytes: ptr)
            let copyCount = ddata.count
            if debugIO {
                print ("[SEND-\(copy)] Queuing data to client: \(data) ")
            }

            DispatchIO.write(toFileDescriptor: childfd, data: ddata, runningHandlerOn: DispatchQueue.global(qos: .userInitiated), handler:  { dd, errno in
                self.total += copyCount
                if self.debugIO {
                    print ("[SEND-\(copy)] completed bytes=\(self.total)")
                }
                if errno != 0 {
                    print ("Error writing data to the child, errno=\(errno)")
                }
            })
        }

    }
    
    /* Used to generate the next file name counter */
    var logFileCounter = 0
    
    #if canImport(Subprocess)
    // Create pseudo-terminal pair using openpty
    private func createPseudoTerminal() throws -> (master: Int32, slave: Int32) {
        var master: Int32 = -1
        var slave: Int32 = -1
        
        let result = openpty(&master, &slave, nil, nil, nil)
        guard result == 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
        
        PseudoTerminalHelpers.enableUTF8Erase(slave)
        return (master: master, slave: slave)
    }
    
    // Set up login tty for the slave side
    private func setupLoginTty(slaveFd: Int32) throws {
        let result = login_tty(slaveFd)
        guard result == 0 else {
            throw POSIXError(.init(rawValue: errno)!)
        }
    }
    #endif
    
    /* Total number of bytes read */
    var totalRead = 0

#if os(macOS)
    var childMonitor: DispatchSourceProcess?
#endif

    private func processTerminated(_ observation: ChildExitObservation) {
        guard !observation.reaped else { return }
        let pid = observation.pid,generation = observation.generation
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid,&status,WNOHANG) } while result == -1 && errno == EINTR
        // Reap an old child even if this object has since launched another;
        // only the matching generation may change current transport state.
        guard result == pid || (result == -1 && errno == ECHILD) else { return }
        observation.reaped = true
        guard generation == lifecycleGeneration else { return }
        #if os(macOS)
        childMonitor?.cancel()
        childMonitor = nil
        #endif
        let code: Int32? = result == pid ? ((status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)) : nil
        recordProcessExit(code,generation:generation)
    }

    /// Indicates if the child process is currently running
    public private(set) var running: Bool = false
    
    /**
     * Launches a child process inside a pseudo-terminal
     * - Parameter executable: The executable to launch inside the pseudo terminal, defaults to /bin/bash
     * - Parameter args: an array of strings that is passed as the arguments to the underlying process
     * - Parameter environment: an array of environment variables to pass to the child process, if this is null, this picks a good set of defaults from `Terminal.getEnvironmentVariables`.
     * - Parameter execName: If provided, this is used as the Unix argv[0] parameter, otherwise, the executable is used as the args [0], this is used when the intent is to set a different process name than the file that backs it.
     */
    public func startProcess(executable: String = "/bin/bash", args: [String] = [], environment: [String]? = nil, execName: String? = nil, currentDirectory: String? = nil)
     {
        if running {
            return
        }
        
        lifecycleGeneration &+= 1
        observedExit = nil
        exitNotified = false
        #if canImport(Subprocess)
        startProcessWithSubprocess(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        #else
        startProcessWithForkpty(executable: executable, args: args, environment: environment, execName: execName, currentDirectory: currentDirectory)
        #endif
    }
    
    #if canImport(Subprocess)
    private func startProcessWithSubprocess(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        do {
            var size = delegate?.getWindowSize () ?? winsize()
            
            // Create pseudo-terminal pair using openpty
            let (master, slave) = try createPseudoTerminal()
            self.masterFd = master
            self.slaveFd = slave
            self.childfd = master
            
            // Set window size on the master fd
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: master, windowSize: &size)
            
            // Prepare environment
            var env: [String: String] = [:]
            let envArray = environment ?? Terminal.getEnvironmentVariables(termName: "xterm-256color")
            for envVar in envArray {
                let components = envVar.split(separator: "=", maxSplits: 1)
                if components.count == 2 {
                    env[String(components[0])] = String(components[1])
                }
            }
            
            // Create FileDescriptor instances for swift-subprocess
            let slaveFileDescriptor = System.FileDescriptor(rawValue: slave)
            
            // Mark as running and set up I/O for reading from master fd first
            running = true
            // Capture FD values for cleanup handler to close them safely after DispatchIO is done
            let masterToClose = master
            let slaveToClose = slave
            io = DispatchIO(type: .stream, fileDescriptor: master, queue: dispatchQueue, cleanupHandler: { _ in
                // Close file descriptors after DispatchIO has finished with them
                // This prevents EV_VANISHED crash by ensuring proper cleanup order
                close(masterToClose)
                close(slaveToClose)
            })
            guard let io else {
                return
            }
            let generation = lifecycleGeneration
            guard installReader(fd:master,generation:generation) else {
                io.close(flags:.stop); running = false
                delegate?.processTerminated(self,exitCode:nil); return
            }
            
            // Start subprocess with swift-subprocess asynchronously
            subprocessTask = Task {
                do {
                    // Start subprocess with swift-subprocess, using the slave side of the pty
                    // The subprocess will automatically handle the pseudo-terminal setup when using FileDescriptor I/O
                    var options = PlatformOptions()
                    options.preSpawnProcessConfigurator = { spawnAttr, fileAttr in
                        var flags: Int16 = 0
                        posix_spawnattr_getflags(&spawnAttr, &flags)
                        posix_spawnattr_setflags(&spawnAttr, flags | Int16(POSIX_SPAWN_SETSID))
                        
                    }
                    let result = try await Subprocess.run(
                        .name(executable),
                        arguments: Arguments(executablePathOverride: execName ?? executable, remainingValues: Array(args)),
                        environment: .custom(Dictionary(uniqueKeysWithValues: env.map { (Environment.Key(stringLiteral: $0.key), $0.value) })),
                        workingDirectory: currentDirectory.map { System.FilePath($0) },
                        platformOptions: options,
                        input: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: true),
                        output: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: false),
                        error: .fileDescriptor(slaveFileDescriptor, closeAfterSpawningProcess: false)
                    )
                    
                    // Process completed
                    let exitCode: Int32?
                    switch result.terminationStatus {
                    case .exited(let code):
                        exitCode = code
                    default:
                        exitCode = nil
                    }
                    self.dispatchQueue.async { self.recordProcessExit(exitCode,generation:generation) }
                    
                } catch {
                    self.io?.close(flags:.stop)
                    self.dispatchQueue.async { self.recordProcessExit(nil,generation:generation) }
                    print("Failed to start process with swift-subprocess: \(error)")
                }
            }
            
        } catch {
            running = false
            delegate?.processTerminated(self, exitCode: nil)
            print("Failed to create pseudo-terminal: \(error)")
        }
    }
    #endif
    
    private func startProcessWithForkpty(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        var size = delegate?.getWindowSize () ?? winsize()
    
        var shellArgs = args
        if let firstArgName = execName {
            shellArgs.insert (firstArgName, at: 0)
        } else {
            shellArgs.insert(executable, at: 0)
        }
        
        var env: [String]
        if environment == nil {
            env = Terminal.getEnvironmentVariables(termName: "xterm-256color")
        } else {
            env = environment!
        }

        if let (shellPid, childfd) = PseudoTerminalHelpers.fork(andExec: executable, args: shellArgs, env: env, currentDirectory: currentDirectory, desiredWindowSize: &size) {
            running = true
            self.childfd = childfd
            self.shellPid = shellPid
            let generation = lifecycleGeneration,fdToClose = childfd
            io = DispatchIO(type:.stream,fileDescriptor:childfd,queue:dispatchQueue,cleanupHandler:{ _ in close(fdToClose) })
            guard io != nil,installReader(fd:childfd,generation:generation) else {
                io?.close(flags:.stop)
                kill(shellPid,SIGTERM)
                running = false
                delegate?.processTerminated(self,exitCode:nil)
                return
            }
#if os(macOS)
            let observation = ChildExitObservation(pid:shellPid,generation:generation)
            childMonitor = DispatchSource.makeProcessSource(identifier:shellPid,eventMask:.exit,queue:dispatchQueue)
            if let monitor = childMonitor {
                monitor.setEventHandler { [weak self] in self?.processTerminated(observation) }
                // Activation registers asynchronously. Check again after the
                // kernel subscription exists so an exit between activation
                // and registration cannot escape the initial waitpid check.
                monitor.setRegistrationHandler { [weak self] in self?.processTerminated(observation) }
                monitor.activate()
            }
            // A very short-lived child may already be a zombie before its
            // monitor is installed. Also handles a failed monitor creation.
            dispatchQueue.async { [weak self] in self?.processTerminated(observation) }
            // A child can finish while libdispatch is asynchronously arming
            // its process source. Recheck once after that setup window too;
            // this never delays output or the normal exit notification.
            dispatchQueue.asyncAfter(deadline:.now() + .milliseconds(10)) { [weak self] in self?.processTerminated(observation) }
#endif
        }
    }

    public func terminate()
    {
        if let externalTerminate {
            externalTerminate(); self.externalTerminate = nil; externalSend = nil; externalResize = nil; running = false; return
        }
        #if canImport(Subprocess)
        if let task = subprocessTask {
            task.cancel()
            subprocessTask = nil
        }

        // Set FD markers to -1 (actual FDs are closed by DispatchIO cleanup handler)
        masterFd = -1
        slaveFd = -1
        #endif

        // Close DispatchIO - this will trigger the cleanup handler which closes file descriptors
        // The cleanup handler ensures FDs are closed AFTER DispatchIO is done with them,
        // preventing "BUG IN CLIENT OF LIBDISPATCH: Unexpected EV_VANISHED" crash
        // This applies to both Subprocess and forkpty paths
        cancelReader(generation:lifecycleGeneration)
        io?.close(flags:.stop)
        io = nil
        childfd = -1

        // Once waitpid has observed/reaped this child, its numeric PID can be
        // reused while another writer still owns the PTY. Never signal it then.
        if shellPid != 0 && observedExit == nil {
            kill(shellPid, SIGTERM)
        }

        running = false
    }
    
    var loggingDir: String? = nil
    
    /**
     * Use this method to toggle the logging of data coming from the host, or pass nil to stop
     * - Parameter directory: location where the log files will be stored.
     */
    public func setHostLogging (directory: String?)
    {
        loggingDir = directory
    }
}
#endif
