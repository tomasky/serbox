/// Remote servers: `serbox serve` runs a small daemon on a server, and `-H`
/// drives it over an ssh tunnel.
///
/// The wire protocol is deliberately boring: newline-delimited JSON over TCP,
/// authenticated with a token the daemon owns, and every byte of command
/// output travels as hex. A request is one line `{"argv":[…],"stdin":bool}`;
/// the daemon spawns `serbox` with that argv and streams `{"out"}`/`{"err"}`
/// frames back, ending with `{"exit":code}`. Nothing is parsed twice, so a
/// remote command behaves exactly like the same command run locally.
///
/// A daemon started with `--share DIR` instead answers file requests
/// (`{"op":"list|read|write|stat|mkdir|ping","path":…}`) for that one
/// directory and `{"op":"cmd","argv":…}` to run a command there; box commands
/// are refused, so the token never touches a box. See `cmd_share.mbt` for that
/// half of the protocol.

///|
pub const DEFAULT_SERVE_PORT : Int32 = 7373

///|
pub fn serve_token_path() -> String {
  path_join(serbox_home(), "serve-token")
}

///|
pub fn serve_log_path() -> String {
  path_join(serbox_home(), "serve.log")
}

///|
/// The daemon's token. `create=true` generates and stores one on first use;
/// the file is `0600` because the token is as powerful as an ssh key.
pub async fn serve_token(create : Bool) -> String {
  match read_text(serve_token_path()) {
    Some(text) => if text.trim().length() > 0 { return text.trim().to_owned() }
    None => ()
  }
  if !create {
    raise CliError::Failed(4, "this server has no serbox token yet")
  }
  let token = match @env.rand(16) {
    Some(bytes) => hex_encode(bytes)
    None => raise CliError::Failed(1, "cannot read random bytes for the token")
  }
  ensure_dir(serbox_home())
  write_secret(serve_token_path(), token)
  token
}

///|
/// Whether something accepts connections on `127.0.0.1:port`.
pub async fn local_port_open(port : Int32) -> Bool {
  let addr = @socket.Addr::parse("127.0.0.1:\{port}") catch {
    _ => return false
  }
  let conn = @socket.Tcp::connect(addr) catch { _ => return false }
  conn.close()
  true
}

///|
async fn wait_for_port(port : Int32, checks : Int32) -> Bool {
  let mut i = 0
  while i < checks {
    if local_port_open(port) {
      return true
    }
    @async.sleep(100)
    i = i + 1
  }
  false
}

///|
/// JSON for `host add` and `serve --ensure`: where the daemon listens and the
/// token to use.
async fn serve_info(port : Int32, token : String) -> @json.Json {
  let share = match share_root() {
    Some(root) => root
    None => ""
  }
  let advertise = serve_advertise()
  @json.Json::object(
    Map([
      ("port", @json.Json::number(port.to_double())),
      ("token", @json.Json::string(token)),
      ("version", @json.Json::string(serbox_version)),
      ("share", @json.Json::string(share)),
      ("advertise", @json.Json::string(advertise)),
      ("grant", @json.Json::string(grant_string(advertise, port, token))),
    ]),
  )
}

///|
/// How long a client has to send its token and its first request before the
/// daemon drops the connection.
const SERVE_HANDSHAKE_TIMEOUT_MS : Int32 = 10000

///|
/// How long the daemon waits for the next request on an open connection, or for
/// the next upload frame, before giving up. A stalled peer must not pin a task.
const SERVE_IDLE_TIMEOUT_MS : Int32 = 60000

///|
/// One connection: authenticate, then answer requests until the client is done.
/// A box command ends the connection; a share daemon keeps it open, so `push`
/// and `pull` can copy a whole tree over one socket.
async fn serve_connection(conn : @socket.Tcp) -> Unit {
  let token = serve_token(false) catch { _ => return }
  let auth = serve_read_line(conn, SERVE_HANDSHAKE_TIMEOUT_MS)
  let auth_json = match auth {
    Some(text) => @json.parse(text) catch { _ => return }
    None => return
  }
  let presented = match auth_json {
    @json.Json::Object(fields) =>
      match fields.get("token") {
        Some(@json.Json::String(value)) => value
        _ => ""
      }
    _ => ""
  }
  if presented != token {
    let _ = conn.write(
      @json.Json::object(Map([("error", @json.Json::string("unauthorized"))])).stringify() +
      "\n",
    ) catch {
      _ => ()
    }
    conn.close()
    return
  }
  let request_line = serve_read_line(conn, SERVE_HANDSHAKE_TIMEOUT_MS)
  let request = match request_line {
    Some(text) => @json.parse(text) catch { _ => return }
    None => return
  }
  match share_root() {
    Some(root) => serve_shared(conn, root, request)
    None => serve_box(conn, request)
  }
  conn.close()
}

///|
/// One line from the peer, or `None` when it closed or stayed quiet for longer
/// than `millis`. Without the timeout a client that connects and says nothing
/// would keep a daemon task alive forever.
async fn serve_read_line(conn : @socket.Tcp, millis : Int32) -> String? {
  @async.with_timeout(millis, async fn() { conn.read_until("\n") }) catch {
    _ => None
  }
}

///|
/// A share daemon answers requests for as long as the client keeps sending
/// them. `cmd` is a stream and ends the connection; every other request ends
/// with `{"exit":0}` or `{"error":…}`, so the next request can follow.
async fn serve_shared(
  conn : @socket.Tcp,
  root : String,
  first : @json.Json,
) -> Unit {
  let mut request = first
  let looping = true
  while looping {
    let fields = match request {
      @json.Json::Object(fields) => fields
      _ => return
    }
    let op = share_field(fields, "op")
    if op.length() == 0 {
      // A share daemon is a file service, not a box control plane: one token
      // must not be able to do both.
      share_fail(
        conn,
        "this daemon serves only \{root}; use `serbox share ls|cat|get|put` or `serbox bash`",
      )
      return
    }
    let ok = share_serve_request(conn, root, op, fields)
    // `cmd` streams until its command ends, so it owns the connection; a
    // failed request ends it too, since the client stops on the first error.
    if op == "cmd" || ok == false {
      return
    }
    request = match serve_read_line(conn, SERVE_IDLE_TIMEOUT_MS) {
      Some(text) => @json.parse(text) catch { _ => return }
      None => return
    }
  }
}

///|
/// The box path: one command per connection, as before.
async fn serve_box(conn : @socket.Tcp, request : @json.Json) -> Unit {
  match request {
    @json.Json::Object(fields) => {
      let op = share_field(fields, "op")
      if op == "ping" {
        // Every daemon answers ping, so a client can check the token before it
        // knows whether this is a share daemon at all.
        share_ping(conn, "")
        share_ok(conn)
        return
      }
      if op.length() > 0 {
        share_fail(
          conn, "this daemon serves no shared directory; start it with `serbox serve --share DIR`",
        )
        return
      }
    }
    _ => ()
  }
  let (argv, wants_stdin) = match request {
    @json.Json::Object(fields) => {
      let argv : Array[String] = []
      match fields.get("argv") {
        Some(@json.Json::Array(items)) =>
          for item in items {
            match item {
              @json.Json::String(text) => argv.push(text)
              _ => ()
            }
          }
        _ => ()
      }
      let wants_stdin = match fields.get("stdin") {
        Some(@json.Json::True) => true
        _ => false
      }
      (argv, wants_stdin)
    }
    _ => (Array(capacity=0), false)
  }
  if argv.length() == 0 {
    let _ = conn.write(
      @json.Json::object(Map([("error", @json.Json::string("empty argv"))])).stringify() +
      "\n",
    ) catch {
      _ => ()
    }
    return
  }

  // A daemon started before an upgrade runs a deleted file. The inode is still
  // executable through /proc/self/exe, so children keep working until the
  // daemon is restarted.
  let installed = self_exe()
  let installed_exists = @fs.exists(installed) catch { _ => false }
  let exe = if installed_exists { installed } else { "/proc/self/exe" }
  // The daemon never changes directory, so its own cwd is the one a child
  // would have inherited anyway.
  serve_spawn(conn, exe, argv, @env.current_dir().unwrap_or("/"), wants_stdin)
}

///|
/// Run `program` on this machine with the connection as its stdio, forwarding
/// output as `{"out"}`/`{"err"}` frames and ending with `{"exit":code}`. The
/// box path runs `serbox` through this; a share daemon's `cmd` request runs the
/// user's own command at the shared directory.
async fn serve_spawn(
  conn : @socket.Tcp,
  program : String,
  args : Array[String],
  cwd : String,
  wants_stdin : Bool,
) -> Unit {
  let (child_in, child_in_w) = @process.write_to_process() catch { _ => return }
  let (out_r, out_w) = @process.read_from_process() catch { _ => return }
  let (err_r, err_w) = @process.read_from_process() catch { _ => return }
  let write_lock = @async.Mutex()
  let exit_box : ExitBox = { code: 1, message: "", }
  @async.with_task_group(async fn(group) {
    group.spawn_bg(async fn() {
      let process = @process.spawn(
        group,
        program,
        args,
        stdin=child_in,
        stdout=out_w,
        stderr=err_w,
        cwd~,
      ) catch {
        _ => {
          exit_box.code = 127
          return
        }
      }
      let status = process.wait()
      // A child that died from a signal comes back negative; shells and scripts
      // expect 128 + signal (137 for SIGKILL, 143 for SIGTERM).
      exit_box.code = if status < 0 { 128 - status } else { status }
      out_w.close()
      err_w.close()
    })
    let out_task = group.spawn(async fn() {
      pump_child_to_client(conn, out_r, "out", write_lock)
    })
    let err_task = group.spawn(async fn() {
      pump_child_to_client(conn, err_r, "err", write_lock)
    })
    // The command exiting is what ends the request, so the stdin pump must not
    // keep the group alive when the client still holds its own stdin open (a
    // terminal, a pipe nobody closes).
    group.spawn_bg(
      async fn() { pump_client_to_child(conn, child_in_w, wants_stdin) },
      no_wait=true,
      allow_failure=true,
    )
    out_task.wait()
    err_task.wait()
  })
  // The client may already be gone (it hung up on a closed pipe); the exit
  // frame is best effort like every other frame.
  let _ = send_frame(
    conn,
    write_lock,
    @json.Json::object(
      Map([("exit", @json.Json::number(exit_box.code.to_double()))]),
    ),
  )
}

///|
/// Mutable exit status shared between the task that waits for the child and
/// the code that reports it. MoonBit closures cannot close over a `mut` local.
priv struct ExitBox {
  mut code : Int32
  mut message : String
}

///|
async fn send_frame(
  conn : @socket.Tcp,
  lock : @async.Mutex,
  value : @json.Json,
) -> Bool {
  lock.acquire()
  let line = value.stringify() + "\n"
  let mut sent = true
  conn.write(line) catch {
    _ => sent = false
  }
  lock.release()
  // A client that is gone stays gone; the caller decides what to do with it.
  sent
}

///|
/// Read the child's output and forward it as hex frames until EOF.
async fn pump_child_to_client(
  conn : @socket.Tcp,
  reader : @process.ReadFromProcess,
  field : String,
  lock : @async.Mutex,
) -> Unit {
  while true {
    let chunk = reader.read_some(max_len=16384) catch { _ => None }
    match chunk {
      None => return
      Some(bytes) =>
        if bytes.length() > 0 {
          let sent = send_frame(
            conn,
            lock,
            @json.Json::object(
              Map([(field, @json.Json::string(hex_encode(bytes)))]),
            ),
          )
          // Nobody is listening any more: stop pulling the child's output, so
          // an endless command (`yes | head`) dies of SIGPIPE instead of
          // filling a pipe for a client that left.
          if !sent {
            reader.close()
            return
          }
        }
    }
  }
}

///|
/// Forward `{"in"}` frames into the child's stdin, and close it on `{"eof"}`.
/// A client that does not want stdin sends `{"eof":true}` immediately, so a
/// command never waits for input it will not get.
async fn pump_client_to_child(
  conn : @socket.Tcp,
  child_in : @process.WriteToProcess,
  wants_stdin : Bool,
) -> Unit {
  if !wants_stdin {
    child_in.close()
    return
  }
  while true {
    let line = conn.read_until("\n") catch { _ => None }
    let frame = match line {
      None => break
      Some(text) => @json.parse(text) catch { _ => break }
    }
    match frame {
      @json.Json::Object(fields) => {
        if fields.contains("eof") {
          break
        }
        match fields.get("in") {
          Some(@json.Json::String(text)) =>
            match hex_decode(text) {
              Some(bytes) =>
                if bytes.length() > 0 {
                  child_in.write(bytes) catch {
                    _ => break
                  }
                }
              None => ()
            }
          _ => ()
        }
      }
      _ => ()
    }
  }
  child_in.close()
}

///|
/// Check that the daemon on `port` accepts this token, before trusting an
/// existing listener. Two `SERBOX_HOME`s on one port would otherwise silently
/// talk past each other.
async fn serve_auth_probe(
  addr_host : String,
  port : Int32,
  token : String,
) -> Bool {
  let addr = @socket.Addr::parse("\{addr_host}:\{port}")
  let conn = @socket.Tcp::connect(addr)
  let auth = @json.Json::object(Map([("token", @json.Json::string(token))]))
  conn.write(auth.stringify() + "\n")
  // `ping` works on a share daemon and a box daemon alike, so one probe can
  // verify the token and the protocol version of either.
  conn.write("{\"op\":\"ping\"}\n")
  let mut ok = false
  while true {
    let line = conn.read_until("\n") catch { _ => break }
    let text = match line {
      None => break
      Some(text) => text
    }
    if text.contains("unauthorized") || text.contains("\"error\"") {
      ok = false
      break
    }
    if text.contains("\"version\"") {
      ok = true
    }
    if text.contains("\"exit\"") {
      break
    }
  }
  conn.close()
  ok
}

///|
/// A listener that accepts but never answers must not hang `host add` or
/// `serve --restart` forever.
async fn serve_auth_ok_at(
  addr_host : String,
  port : Int32,
  token : String,
) -> Bool {
  let result = @async.with_timeout_opt(3000, () => {
    serve_auth_probe(addr_host, port, token)
  }) catch {
    _ => None
  }
  match result {
    Some(ok) => ok
    None => false
  }
}

///|
async fn serve_auth_ok(port : Int32, token : String) -> Bool {
  serve_auth_ok_at("127.0.0.1", port, token)
}

///|
/// The daemon loop. Binds loopback by default: the client reaches it through
/// an ssh tunnel, so there is no reason to expose the port to the network.
pub async fn serve_loop(bind : String, port : Int32) -> Unit {
  let addr = @socket.Addr::parse("\{bind}:\{port}") catch {
    _ => raise CliError::Failed(2, "bad bind address '\{bind}:\{port}'")
  }
  let server = @socket.TcpServer(addr, reuse_addr=true)
  @core_signal.set_global_cancellation_signals([
    @core_signal.SIGTERM,
    @core_signal.SIGINT,
  ])
  server.run_forever(async fn(conn, _peer) {
    serve_connection(conn) catch {
      _ => ()
    }
  }) catch {
    _ => ()
  }
}

///|
/// The share suffix of the daemon's status lines, empty when it serves boxes.
async fn serve_share_note() -> String {
  match share_root() {
    Some(root) => " sharing \{root}"
    None => ""
  }
}

///|
/// `serbox serve [--port N] [--bind ADDR] [--share DIR] [--ensure] [--daemon]`
/// `[--print-token]`
///
/// `--share DIR` is remembered in `~/.serbox/share`: the detached daemon, a
/// later `--restart` and `--ensure` all read it from there, so the flag is
/// given once and not on every start.
pub async fn cmd_serve(args : Args) -> Unit {
  let port = match args.value("port") {
    Some(text) => {
      let port = @string.parse_int(text) catch {
        _ => raise usage_error("bad --port '\{text}'")
      }
      if port <= 0 || port > 65535 {
        raise usage_error("bad --port '\{text}' (1-65535)")
      }
      port
    }
    None => DEFAULT_SERVE_PORT
  }
  let bind = match args.value("bind") {
    Some(text) => text
    None => "127.0.0.1"
  }
  let mut share_changed = false
  match args.value("share") {
    Some(dir) => {
      let text = dir.trim().to_owned()
      if text.length() == 0 {
        raise usage_error("--share needs a directory")
      }
      let real = @fs.realpath(text) catch {
        _ => raise CliError::Failed(4, "no such directory '\{text}'")
      }
      let kind = @fs.kind(real) catch { _ => @fs.FileKind::Unknown }
      let is_dir = match kind {
        @fs.FileKind::Directory => true
        _ => false
      }
      if !is_dir {
        raise CliError::Failed(4, "'\{text}' is not a directory")
      }
      let current = match read_text(share_root_path()) {
        Some(text) => text.trim().to_owned()
        None => ""
      }
      if current != real {
        share_changed = true
      }
      ensure_dir(serbox_home()) catch {
        _ => ()
      }
      write_text(share_root_path(), real)
    }
    None => ()
  }
  if args.flag("no-share") {
    let existed = @fs.exists(share_root_path()) catch { _ => false }
    if existed {
      share_changed = true
    }
    @fs.remove(share_root_path(), allow_missing=true) catch {
      _ => ()
    }
  }
  match args.value("advertise") {
    Some(addr) => {
      let text = addr.trim().to_owned()
      if text.length() == 0 {
        raise usage_error("--advertise needs an address")
      }
      if text.contains(":") || text.contains("#") || text.contains("/") {
        raise usage_error(
          "bad --advertise '\{text}' (give a host name or IPv4 address, not a URL)",
        )
      }
      ensure_dir(serbox_home()) catch {
        _ => ()
      }
      write_text(serve_advertise_path(), text)
    }
    None => ()
  }
  if args.flag("no-advertise") {
    @fs.remove(serve_advertise_path(), allow_missing=true) catch {
      _ => ()
    }
  }
  if args.flag("rotate-token") {
    let bytes = match @env.rand(16) {
      Some(bytes) => bytes
      None => raise CliError::Failed(1, "cannot read random bytes")
    }
    let fresh = hex_encode(bytes)
    ensure_dir(serbox_home())
    write_secret(serve_token_path(), fresh)
    if json_only(serve_info(port, fresh)) {
      return
    }
    line(fresh)
    return
  }
  let token = serve_token(true)
  if args.flag("print-token") {
    line(token)
    return
  }
  // A new share root only reaches a running daemon through a restart, and a
  // `--share` that is silently ignored would be worse than a short blip.
  let mut restart = args.flag("restart")
  if share_changed && !restart && (local_port_open(port) catch { _ => false }) {
    restart = true
  }
  if restart {
    let mut pid = read_serve_pid(port)
    if pid <= 0 && local_port_open(port) {
      pid = find_daemon_pid(port)
    }
    if pid <= 0 && local_port_open(port) {
      let ours = serve_auth_ok(port, token) catch { _ => false }
      if !ours {
        raise CliError::Failed(
          1,
          "port \{bind}:\{port} is used by another process, not a serbox daemon with this token",
        )
      }
      raise CliError::Failed(
        1,
        "a serbox daemon is already running on \{bind}:\{port}, but its pid could not be found; stop it and run the restart again",
      )
    }
    if pid_alive(pid) {
      // A stale pid file can point at a recycled pid; never kill an unrelated
      // process just because it wears the daemon's old number.
      if is_serve_pid(pid, port) {
        let _ = @process.run("kill", ["-TERM", "\{pid}"]) catch { _ => 0 }
      } else {
        pid = 0
      }
    }
    // Wait for the listener to go away so the new daemon can bind.
    let mut waited = 0
    while local_port_open(port) && waited < 50 {
      @async.sleep(100)
      waited = waited + 1
    }
    start_daemon(bind, port)
    if !wait_for_port(port, 100) {
      raise CliError::Failed(
        1,
        "the serbox daemon did not restart on \{bind}:\{port}; see \{serve_log_path()}",
      )
    }
    if !(serve_auth_ok(port, token) catch { _ => false }) {
      raise CliError::Failed(
        1,
        "the listener on \{bind}:\{port} does not accept the serbox token; see \{serve_log_path()}",
      )
    }
    if json_only(serve_info(port, token)) {
      return
    }
    line("restarted the serbox daemon on \{bind}:\{port}\{serve_share_note()}")
    print_grant(port, token)
    return
  }
  if args.flag("ensure") {
    if local_port_open(port) {
      let ok = serve_auth_ok(port, token) catch { _ => false }
      if !ok {
        raise CliError::Failed(
          1,
          "port \{bind}:\{port} is already used by a serbox daemon with another token; stop it or run `serbox serve --restart --port \{port}`",
        )
      }
    }
    if !local_port_open(port) {
      start_daemon(bind, port)
      if !wait_for_port(port, 100) {
        raise CliError::Failed(
          1,
          "the serbox daemon did not start on \{bind}:\{port}; see \{serve_log_path()}",
        )
      }
      if !(serve_auth_ok(port, token) catch { _ => false }) {
        raise CliError::Failed(
          1,
          "the listener on \{bind}:\{port} does not accept the serbox token; see \{serve_log_path()}",
        )
      }
    }
    if json_only(serve_info(port, token)) {
      return
    }
    line("serving on \{bind}:\{port}\{serve_share_note()}")
    print_grant(port, token)
    return
  }
  if args.flag("daemon") {
    write_serve_pid(port)
    serve_loop(bind, port)
    return
  }
  line(
    "serbox daemon on \{bind}:\{port}\{serve_share_note()} (token in \{serve_token_path()})",
  )
  print_grant(port, token)
  serve_loop(bind, port)
}

///|
/// The line that lets another machine use this daemon without ssh. Printed
/// only when an address was advertised, because a grant naming 127.0.0.1 is
/// useless elsewhere and misleading wherever it is pasted.
async fn print_grant(port : Int32, token : String) -> Unit {
  let advertise = serve_advertise()
  if advertise.length() == 0 {
    line(
      "another machine can use this daemon: serbox serve --advertise <this-host>",
    )
    return
  }
  line("grant: \{grant_string(advertise, port, token)}")
  line("  on the client: serbox host add NAME --grant '<that line>'")
  line(
    "  this is plaintext TCP: use it on a private network, WireGuard/Tailscale, or behind a TLS terminator",
  )
}

///|
pub fn serve_pid_path(port : Int32) -> String {
  path_join(serbox_home(), "serve-\{port}.pid")
}

///|
async fn write_serve_pid(port : Int32) -> Unit {
  ensure_dir(serbox_home()) catch {
    _ => ()
  }
  write_text(serve_pid_path(port), serbox_getpid().to_string()) catch {
    _ => ()
  }
}

///|
async fn read_serve_pid(port : Int32) -> Int32 {
  match read_text(serve_pid_path(port)) {
    None => 0
    Some(text) => @string.parse_int(text.trim().to_owned()) catch { _ => 0 }
  }
}

///|
/// Find a daemon by scanning `/proc`, for daemons started before pid files
/// existed (or by an older build). Linux-only, like the rest of serbox.
async fn find_daemon_pid(port : Int32) -> Int32 {
  let want = "\{port}"
  for entry in list_dir("/proc") {
    let pid = @string.parse_int(entry) catch { _ => continue }
    let cmdline = match read_text("/proc/\{pid}/cmdline") {
      Some(text) => text
      None => continue
    }
    let args : Array[String] = []
    for part in cmdline.split("\u{0}") {
      args.push(part.to_owned())
    }
    let mut daemon = false
    let mut port_arg = false
    for i in 0..<args.length() {
      if args[i] == "--daemon" {
        daemon = true
      }
      if args[i] == "serve" {
        daemon = true
      }
      if args[i] == "--port" && i + 1 < args.length() && args[i + 1] == want {
        port_arg = true
      }
    }
    if daemon && port_arg {
      return pid
    }
  }
  0
}

///|
/// Whether `pid` is the serbox daemon for `port` (and not a recycled pid).
async fn is_serve_pid(pid : Int32, port : Int32) -> Bool {
  if !pid_alive(pid) {
    return false
  }
  let cmdline = match read_text("/proc/\{pid}/cmdline") {
    Some(text) => text
    None => return false
  }
  let args : Array[String] = []
  for part in cmdline.split("\u{0}") {
    args.push(part.to_owned())
  }
  let want = "\{port}"
  let mut daemon = false
  let mut port_arg = false
  for i in 0..<args.length() {
    if args[i] == "--daemon" || args[i] == "serve" {
      daemon = true
    }
    if args[i] == "--port" && i + 1 < args.length() && args[i + 1] == want {
      port_arg = true
    }
  }
  daemon && port_arg
}

///|
/// Start the daemon detached, with a log file, so `host add` can leave a
/// server running it without keeping an ssh session open.
async fn start_daemon(bind : String, port : Int32) -> Unit {
  let exe = self_exe()
  ensure_dir(serbox_home()) catch {
    _ => ()
  }
  let log = @process.redirect_to_file(
    serve_log_path(),
    append=true,
    create_mode=@fs.OpenOrCreate,
  ) catch {
    _ => return
  }
  // A daemon started from a deleted file (an upgrade) is replaced on restart.
  let exe_exists = @fs.exists(exe) catch { _ => false }
  let runnable = if exe_exists { exe } else { "/proc/self/exe" }
  // The daemon writes its own pid file once it is up; writing the launcher's
  // pid here would make `--restart` kill the wrong process.
  let _ = @process.spawn_orphan(
    runnable,
    ["serve", "--daemon", "--port", "\{port}", "--bind", bind],
    stdout=log,
    stderr=log,
  ) catch {
    _ => 0
  }
}

///|
/// A finished command: status plus captured output.
priv struct Captured {
  code : Int32
  out : String
  err : String
}

///|
async fn capture_command(exe : String, argv : Array[String]) -> Captured {
  let (code, out, err) = @process.collect_output(exe, argv) catch {
    _ => return { code: 127, out: "", err: "\{exe} could not be started", }
  }
  let out_text = out.text() catch { _ => "" }
  let err_text = err.text() catch { _ => "" }
  { code, out: out_text, err: err_text, }
}

///|
/// Is `pid` still running? Used to decide whether a tunnel needs restarting.
async fn pid_alive(pid : Int32) -> Bool {
  if pid <= 0 {
    return false
  }
  // A killed-but-unreaped tunnel is a zombie: /proc/<pid> exists but the
  // process is gone, and calling it alive would skip restarting the tunnel.
  let exists = @fs.exists("/proc/\{pid}") catch { _ => false }
  if !exists {
    return false
  }
  match read_text("/proc/\{pid}/stat") {
    Some(text) => {
      let view = text.clamped_view()
      match view.rev_find(")") {
        Some(i) =>
          if i + 2 < view.length() {
            let state = view.get_char(i + 2).unwrap_or(' ')
            state != 'Z'
          } else {
            true
          }
        None => true
      }
    }
    None => true
  }
}

///|
/// Pick a free loopback port for a tunnel. Binding port 0 and reading back the
/// assigned port avoids guessing and racing another process.
async fn free_local_port() -> Int32 {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0")) catch {
    _ => raise CliError::Failed(1, "could not find a free local port")
  }
  let port = server.addr.port()
  server.close()
  port
}

///|
/// The command that runs `argv` on the remote host's daemon. The binary path is
/// quoted because `host add` may find it outside PATH.
fn remote_command(host : HostRecord, argv : Array[String]) -> String {
  let bin = if host.remote_bin.trim().length() > 0 {
    shell_quote(host.remote_bin.trim().to_owned())
  } else {
    "serbox"
  }
  "\{bin} \{shell_join(argv)}"
}

///|
async fn ssh_capture(host : String, command : String) -> Captured {
  capture_command("ssh", [
    "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", host, command,
  ])
}

///|
/// The remote shell line that finds `serbox`: `command -v` for an install on
/// PATH, then the directories an install actually lands in. `install.sh`
/// defaults to `~/.local/bin`, which non-interactive ssh never has on PATH
/// (bash reads only `$BASH_ENV` there, not `~/.bashrc`), so `command -v`
/// alone fails on a perfectly good install.
const REMOTE_FIND_BIN : String = "command -v serbox || for p in \"$HOME/.local/bin/serbox\" /usr/local/bin/serbox /snap/bin/serbox /usr/bin/serbox \"$HOME/.cargo/bin/serbox\"; do [ -x \"$p\" ] && echo \"$p\" && break; done; exit 0"

///|
/// Where `serbox` lives on a remote host, as an absolute path, or "" when it
/// is nowhere we know about.
async fn remote_find_bin(target : String) -> String {
  ssh_capture(target, REMOTE_FIND_BIN).out.trim().to_owned()
}

///|
/// Whether a host's daemon is reached over the network instead of through an
/// ssh tunnel: what a `--grant` import records, and what a `--address` entry
/// means once it names a real address.
fn host_is_direct(host : HostRecord) -> Bool {
  let addr = host.remote_host.trim().to_owned()
  addr.length() > 0 &&
  addr != "127.0.0.1" &&
  addr != "localhost" &&
  addr != "::1"
}

///|
/// The `host:port` a client dials for this host: the local end of the tunnel,
/// or the advertised address when there is no tunnel at all.
fn host_dial(host : HostRecord) -> String {
  if host_is_direct(host) {
    "\{host.remote_host.trim()}:\{host.remote_port}"
  } else {
    "127.0.0.1:\{host.local_port}"
  }
}

///|
/// Where `serve --advertise` remembers the address clients should dial.
pub fn serve_advertise_path() -> String {
  path_join(serbox_home(), "serve-advertise")
}

///|
/// The address this daemon tells clients to dial, or "" when it only listens
/// on loopback and no address was advertised.
pub async fn serve_advertise() -> String {
  match read_text(serve_advertise_path()) {
    Some(text) => text.trim().to_owned()
    None => ""
  }
}

///|
/// The one line another machine imports to reach this daemon without ssh:
/// address, port and token in a single string. Nothing authenticates the
/// transport, so it is only as private as the network it travels over.
fn grant_string(host : String, port : Int32, token : String) -> String {
  if host.length() == 0 {
    return ""
  }
  "serbox://\{host}:\{port}#\{token}"
}

///|
/// Split `serbox://HOST:PORT#TOKEN` into its parts.
fn parse_grant(blob : String) -> (String, Int32, String) raise CliError {
  let text = blob.trim().to_owned()
  let body = if text.has_prefix("serbox://") {
    text[9:].to_owned()
  } else {
    text
  }
  let (endpoint, token) = match body.rev_find("#") {
    Some(at) => (body[0:at].to_owned(), body[at + 1:].to_owned())
    None => raise usage_error("bad --grant: expected serbox://HOST:PORT#TOKEN")
  }
  if token.length() == 0 {
    raise usage_error("bad --grant: no token after '#'")
  }
  let (host, port_text) = match endpoint.rev_find(":") {
    Some(at) => (endpoint[0:at].to_owned(), endpoint[at + 1:].to_owned())
    None => raise usage_error("bad --grant: expected serbox://HOST:PORT#TOKEN")
  }
  if host.length() == 0 {
    raise usage_error("bad --grant: no host before ':'")
  }
  let port = @string.parse_int(port_text) catch {
    _ => raise usage_error("bad --grant: bad port '\{port_text}'")
  }
  if port <= 0 || port > 65535 {
    raise usage_error("bad --grant: bad port '\{port_text}' (1-65535)")
  }
  (host, port, token)
}

///|
/// Start (or restart) the ssh tunnel that exposes the remote daemon on
/// `127.0.0.1:<local_port>`. The daemon itself only listens on the server's
/// loopback, so the tunnel is the only way in and no port is exposed publicly.
async fn start_tunnel(host : HostRecord) -> Unit {
  if host.target.trim().length() == 0 {
    raise CliError::Failed(
      4,
      "host '\{host.name}' has no ssh target; add it again with `serbox host add`",
    )
  }
  if pid_alive(host.tunnel_pid) &&
    (is_tunnel_pid(host.tunnel_pid, host) catch { _ => false }) {
    let _ = @process.run("kill", ["-TERM", "\{host.tunnel_pid}"]) catch {
      _ => 0
    }
  }
  let log_path = path_join(serbox_home(), "tunnel-\{host.name}.log")
  ensure_dir(serbox_home()) catch {
    _ => ()
  }
  let log = @process.redirect_to_file(
    log_path,
    append=true,
    create_mode=@fs.OpenOrCreate,
  ) catch {
    _ => raise CliError::Failed(1, "could not open \{log_path}")
  }
  let forward = "127.0.0.1:\{host.local_port}:127.0.0.1:\{host.remote_port}"
  let argv = [
    "-N",
    "-o",
    "BatchMode=yes",
    "-o",
    "ExitOnForwardFailure=yes",
    "-o",
    "ServerAliveInterval=30",
    "-o",
    "StrictHostKeyChecking=accept-new",
    "-L",
    forward,
    host.target,
  ]
  // The old tunnel may still hold the local port; give it a moment before the
  // new one tries to bind, or ssh exits with "Address already in use".
  let mut waited = 0
  while local_port_open(host.local_port) && waited < 50 {
    @async.sleep(100)
    waited = waited + 1
  }
  let pid = @process.spawn_orphan("ssh", argv, stdout=log, stderr=log) catch {
    _ => raise CliError::Failed(1, "could not start ssh to \{host.target}")
  }
  if !wait_for_port(host.local_port, 100) || !pid_alive(pid) {
    // A failed ssh that is still running would hold the local port and block
    // the next attempt.
    let _ = @process.run("kill", ["-TERM", "\{pid}"]) catch { _ => 0 }
    raise CliError::Failed(
      1,
      "ssh tunnel to \{host.target} did not come up; see \{log_path}",
    )
  }
  let updated : HostRecord = {
    name: host.name,
    target: host.target,
    remote_bin: host.remote_bin,
    remote_port: host.remote_port,
    local_port: host.local_port,
    token: host.token,
    tunnel_pid: pid,
    created_at: host.created_at,
    remote_host: host.remote_host,
  }
  upsert_host(updated)
}

///|
async fn ensure_tunnel(host : HostRecord) -> Unit {
  if host_is_direct(host) {
    // No tunnel to keep alive: the daemon answers on the network, and a dead
    // one shows up as a connect error with its address in the message.
    return
  }
  if local_port_open(host.local_port) {
    // A tunnel that died leaves the port free, but another process may have
    // taken it. Only trust the port when our tunnel process is still ours.
    if host.tunnel_pid <= 0 || pid_alive(host.tunnel_pid) {
      return
    }
  }
  if host.target.trim().length() == 0 {
    // A `--address` host has no tunnel to restart: the daemon is simply down.
    // Saying so beats `start_tunnel`'s "add it again with host add".
    raise CliError::Failed(
      1,
      "cannot reach the daemon for '\{host.name}' at 127.0.0.1:\{host.local_port}; start it on that machine with `serbox serve --port \{host.remote_port}`",
    )
  }
  start_tunnel(host)
}

///|
/// Send one request to a host's daemon and stream the result. Returns the exit
/// code, so a remote `exec` exits exactly like a local one.
pub async fn remote_run(host_name : String, argv : Array[String]) -> Int32 {
  let host = match load_host(host_name) {
    Some(host) => host
    None =>
      raise CliError::Failed(
        4,
        "no such host '\{host_name}'; add it with `serbox host add \{host_name} user@server`",
      )
  }
  // A shell must have a terminal. The daemon has none, so interactive shells
  // go through ssh -t and the binary already installed on the server; that is
  // the same path instabox takes for `ssh`.
  let command = command_index(argv)
  if stdout_is_tty() &&
    command < argv.length() &&
    is_interactive_command(argv[command]) {
    return ssh_interactive(host, argv)
  }
  match remote_files(host, argv) {
    Some(code) => return code
    None => ()
  }
  remote_exec(host, argv)
}

///|
/// `push` and `pull` move files between *this* machine and a box. A daemon
/// cannot see the client's disk, so those two commands travel over ssh: the
/// file is scp'd to a temp path on the server, the remote command runs there,
/// and the temp path is removed.
async fn remote_files(host : HostRecord, argv : Array[String]) -> Int32? {
  let index = command_index(argv)
  let command = if index < argv.length() { argv[index] } else { "" }
  // Keep client-side globals such as `--json` in the forwarded command: the
  // daemon strips the value flags, but the remote binary must still know to
  // print JSON.
  let prefix : Array[String] = []
  for i in 0..<index {
    prefix.push(argv[i])
  }
  if command == "cp" && argv.length() >= index + 3 {
    // A remote `cp` touches a path on *this* machine, which the daemon cannot
    // see. Translate it into the push/pull path that already goes over ssh.
    let src = argv[index + 1]
    let dst = argv[index + 2]
    match (remote_ref(src), remote_ref(dst)) {
      (Some((box, path)), None) => {
        let mapped : Array[String] = []
        for arg in prefix {
          mapped.push(arg)
        }
        mapped.push("pull")
        mapped.push(box)
        mapped.push(path)
        mapped.push(dst)
        return remote_files(host, mapped)
      }
      (None, Some((box, path))) => {
        let mapped : Array[String] = []
        for arg in prefix {
          mapped.push(arg)
        }
        mapped.push("push")
        mapped.push(box)
        mapped.push(src)
        mapped.push(path)
        return remote_files(host, mapped)
      }
      (Some(_), Some(_)) =>
        raise CliError::Failed(2, "cp copies between the host and one box")
      (None, None) =>
        raise CliError::Failed(2, "cp needs one side as BOX:/path")
    }
  }
  if command != "push" && command != "pull" {
    return None
  }
  if host.target.trim().length() == 0 {
    raise CliError::Failed(
      4,
      "host '\{host.name}' was added with --grant or --address, so push/pull cannot see its files; add it with ssh instead",
    )
  }
  let stamp = match @env.rand(8) {
    Some(bytes) => hex_encode(bytes)
    None => raise CliError::Failed(1, "cannot read random bytes")
  }
  if command == "push" {
    if argv.length() < index + 3 {
      return None
    }
    let source = argv[index + 2]
    if !(@fs.exists(source) catch { _ => false }) {
      return None
    }
    // Keep the basename: the remote `push` would otherwise create a file
    // named after the temp path instead of the file the user asked for.
    let temp = "/tmp/serbox-push-\{stamp}-\{safe_basename(source)}"
    let uploaded = scp_to(host.target, source, temp)
    if uploaded.code != 0 {
      cleanup_remote(host.target, temp)
      raise CliError::Failed(
        1,
        "scp to \{host.target} failed: \{uploaded.err.trim()}",
      )
    }
    let forwarded : Array[String] = []
    for arg in prefix {
      forwarded.push(arg)
    }
    forwarded.push("push")
    forwarded.push(argv[index + 1])
    forwarded.push(temp)
    for i in (index + 3)..<argv.length() {
      forwarded.push(argv[i])
    }
    let code = remote_exec(host, forwarded) catch {
      CliError::Failed(code, message) => {
        cleanup_remote(host.target, temp)
        raise CliError::Failed(code, message)
      }
      _ => {
        cleanup_remote(host.target, temp)
        raise CliError::Failed(1, "the remote push failed")
      }
    }
    cleanup_remote(host.target, temp)
    Some(code)
  } else {
    if argv.length() < index + 3 {
      return None
    }
    let remote_path = argv[index + 2]
    let destination = if argv.length() >= index + 4 {
      argv[index + 3]
    } else {
      path_basename(remote_path)
    }
    let temp = "/tmp/serbox-pull-\{stamp}"
    let forwarded : Array[String] = []
    for arg in prefix {
      forwarded.push(arg)
    }
    forwarded.push("pull")
    forwarded.push(argv[index + 1])
    forwarded.push(remote_path)
    forwarded.push(temp)
    let code = remote_exec(host, forwarded) catch {
      CliError::Failed(code, message) => {
        cleanup_remote(host.target, temp)
        raise CliError::Failed(code, message)
      }
      _ => {
        cleanup_remote(host.target, temp)
        raise CliError::Failed(1, "the remote pull failed")
      }
    }
    if code == 0 {
      let downloaded = scp_from(host.target, temp, destination)
      if downloaded.code != 0 {
        cleanup_remote(host.target, temp)
        raise CliError::Failed(
          1,
          "scp from \{host.target} failed: \{downloaded.err.trim()}",
        )
      }
    }
    cleanup_remote(host.target, temp)
    Some(code)
  }
}

///|
/// Split `BOX:/path`. `None` when the argument is a plain local path.
fn remote_ref(text : String) -> (String, String)? {
  match text.clamped_view().find(":") {
    Some(i) =>
      if i > 0 && i + 1 < text.length() {
        Some(
          (
            text.clamped_view().exact_view(start=0, end=i).to_owned(),
            text
            .clamped_view()
            .exact_view(start=i + 1, end=text.length())
            .to_owned(),
          ),
        )
      } else {
        None
      }
    None => None
  }
}

///|
/// Keep a basename safe for an scp remote path (old scp runs it through the
/// remote shell, where spaces and metacharacters would split).
fn safe_basename(path : String) -> String {
  let base = path_basename(path)
  let buf = StringBuilder()
  for i in 0..<base.length() {
    let c = base.get_char(i).unwrap_or(' ')
    let ok = (c >= 'A' && c <= 'Z') ||
      (c >= 'a' && c <= 'z') ||
      (c >= '0' && c <= '9') ||
      c == '.' ||
      c == '_' ||
      c == '-'
    if ok {
      buf.write_char(c)
    } else {
      buf.write_char('_')
    }
  }
  let safe = buf.to_string()
  if safe.length() == 0 || safe == "." || safe == ".." {
    "file"
  } else {
    safe
  }
}

///|
async fn scp_to(
  target : String,
  source : String,
  destination : String,
) -> Captured {
  capture_command("scp", [
    "-q",
    "-r",
    "-o",
    "BatchMode=yes",
    "-o",
    "ConnectTimeout=10",
    "-o",
    "StrictHostKeyChecking=accept-new",
    source,
    "\{target}:\{destination}",
  ])
}

///|
async fn scp_from(
  target : String,
  source : String,
  destination : String,
) -> Captured {
  capture_command("scp", [
    "-q",
    "-r",
    "-o",
    "BatchMode=yes",
    "-o",
    "ConnectTimeout=10",
    "-o",
    "StrictHostKeyChecking=accept-new",
    "\{target}:\{source}",
    destination,
  ])
}

///|
async fn cleanup_remote(target : String, path : String) -> Unit {
  let _ = @process.run("ssh", [
    "-o",
    "BatchMode=yes",
    target,
    "rm -rf \{shell_quote(path)}",
  ]) catch {
    _ => 0
  }
}

///|
/// The transport itself: open the tunnel, authenticate, run one argv and
/// stream its output back.
async fn remote_exec(host : HostRecord, argv : Array[String]) -> Int32 {
  ensure_tunnel(host)
  let addr = @socket.Addr::parse(host_dial(host)) catch {
    _ =>
      raise CliError::Failed(
        1,
        "bad address for '\{host.name}'; add it again with `serbox host add`",
      )
  }
  let dial = host_dial(host)
  let conn = @socket.Tcp::connect(addr) catch {
    _ =>
      raise CliError::Failed(
        1,
        "cannot reach the daemon for '\{host.name}' at \{dial}",
      )
  }
  let wants_stdin = command_needs_stdin(argv)
  let auth = @json.Json::object(
    Map([("token", @json.Json::string(host.token))]),
  )
  conn.write(auth.stringify() + "\n") catch {
    _ => raise CliError::Failed(1, "the remote daemon closed the connection")
  }
  let request = @json.Json::object(
    Map([
      ("argv", @json.Json::array(argv.map(fn(arg) { @json.Json::string(arg) }))),
      ("stdin", @json.Json::boolean(wants_stdin)),
    ]),
  )
  conn.write(request.stringify() + "\n") catch {
    _ => raise CliError::Failed(1, "the remote daemon closed the connection")
  }
  let code : ExitBox = { code: 1, message: "", }
  let pump : StdinPump = { done: false, }
  @async.with_task_group(async fn(group) {
    if wants_stdin {
      group.spawn_bg(async fn() { pump_stdin_to_remote(conn, pump) })
    } else {
      conn.write("{\"eof\":true}\n") catch {
        _ => ()
      }
    }
    read_remote_frames(conn, code)
    pump.done = true
  })
  conn.close()
  if code.message.length() > 0 {
    raise CliError::Failed(1, code.message)
  }
  code.code
}

///|
/// The first non-global token: client-side `--json`/`--no-color` may precede
/// the subcommand after remote routing.
fn command_index(argv : Array[String]) -> Int32 {
  let mut i = 0
  while i < argv.length() {
    let arg = argv[i]
    if arg == "--json" || arg == "--no-color" {
      i = i + 1
      continue
    }
    return i
  }
  i
}

///|
fn is_interactive_command(command : String) -> Bool {
  command == "ssh" || command == "shell" || command == "mosh"
}

///|
fn command_needs_stdin(argv : Array[String]) -> Bool {
  for arg in argv {
    if arg == "--stdin" {
      return true
    }
  }
  // `ssh` can run a command without a tty, and `secrets set` reads its value
  // from stdin. Both have to get the client's stdin through the tunnel.
  let mut first = ""
  let mut second = ""
  for arg in argv {
    if !arg.clamped_view().has_prefix("-") {
      if first.length() == 0 {
        first = arg
      } else if second.length() == 0 {
        second = arg
        break
      }
    }
  }
  if first == "ssh" || first == "shell" {
    return true
  }
  first == "secrets" && second == "set"
}

///|
/// Local stdin → `{"in"}` frames, then `{"eof"}`. A closed stdin is normal
/// (scripts run without one), so it is not an error.
async fn pump_stdin_to_remote(conn : @socket.Tcp, pump : StdinPump) -> Unit {
  while pump.done == false {
    // A read on a terminal or on a pipe nobody closes never returns, so it is
    // bounded: a quiet stdin just means the command is still running. Reading
    // again after a timeout does not lose input.
    let chunk = @async.with_timeout_opt(200, async fn() {
      @stdio.stdin.read_some(max_len=8192)
    })
    match chunk {
      None => ()
      Some(None) => break
      Some(Some(bytes)) =>
        if bytes.length() > 0 {
          let frame = @json.Json::object(
            Map([("in", @json.Json::string(hex_encode(bytes)))]),
          )
          conn.write(frame.stringify() + "\n") catch {
            _ => break
          }
        }
    }
  }
  conn.write("{\"eof\":true}\n") catch {
    _ => ()
  }
}

///|
/// Set when the client has seen the end of the command, so the stdin pump stops
/// waiting for input nobody will read. MoonBit closures cannot close over a
/// `mut` local, but they can share a struct.
priv struct StdinPump {
  mut done : Bool
}

///|
/// Read `out`/`err`/`exit` frames until the remote command ends.
async fn read_remote_frames(conn : @socket.Tcp, code : ExitBox) -> Unit {
  let mut done = false
  while done == false {
    let line = conn.read_until("\n") catch { _ => break }
    let text = match line {
      None => break
      Some(text) => text
    }
    let frame = @json.parse(text) catch { _ => break }
    match frame {
      @json.Json::Object(fields) => {
        match fields.get("out") {
          Some(@json.Json::String(hex)) =>
            match hex_decode(hex) {
              Some(bytes) =>
                if bytes.length() > 0 {
                  @stdio.stdout.write(bytes) catch {
                    @os_error.OSError(errno, ..) =>
                      if errno == BROKEN_PIPE_ERRNO {
                        // `serbox bash -- yes | head -1`: the reader is gone,
                        // so stop pulling frames and exit the way a shell
                        // reports SIGPIPE instead of draining an endless
                        // stream.
                        code.code = 141
                        return
                      } else {
                        code.message = "cannot write to standard output"
                        code.code = 1
                        return
                      }
                    _ => {
                      code.message = "cannot write to standard output"
                      code.code = 1
                      return
                    }
                  }
                }
              None => ()
            }
          _ => ()
        }
        match fields.get("err") {
          Some(@json.Json::String(hex)) =>
            match hex_decode(hex) {
              Some(bytes) =>
                if bytes.length() > 0 {
                  @stdio.stderr.write(bytes) catch {
                    _ => ()
                  }
                }
              None => ()
            }
          _ => ()
        }
        match fields.get("exit") {
          Some(@json.Json::Number(value, ..)) => {
            code.code = value.to_int()
            done = true
          }
          _ => ()
        }
        if done == false {
          match fields.get("error") {
            Some(@json.Json::String(message)) => {
              // Let main report this in the client's chosen format (JSON
              // included) instead of printing a bare human line.
              code.message = "remote error: \{message}"
              code.code = 1
              done = true
            }
            _ => ()
          }
        }
      }
      _ => ()
    }
  }
  if done == false && code.message.length() == 0 {
    // The stream ended without `exit` or `error`, so the daemon or the tunnel
    // died while the command was still running. Exiting 1 in silence would
    // read as the command's own status.
    code.message = "the daemon closed the connection before the command finished"
    code.code = 1
  }
}

///|
/// An interactive shell on the server: `ssh -t target 'serbox ssh box'`. This
/// is the only command that does not go through the daemon, because a terminal
/// has to be allocated by ssh itself.
async fn ssh_interactive(host : HostRecord, argv : Array[String]) -> Int32 {
  if host.target.trim().length() == 0 {
    // A terminal has to be allocated by ssh, and a grant host has no ssh
    // target to allocate it on.
    raise CliError::Failed(
      4,
      "host '\{host.name}' was added with --grant or --address, so it has no ssh target for an interactive shell; use `serbox -H \{host.name} exec BOX -- CMD`, or add the host with ssh",
    )
  }
  let command = remote_command(host, argv)
  @process.run("ssh", [
    "-t",
    "-o",
    "ConnectTimeout=10",
    "-o",
    "ServerAliveInterval=30",
    "-o",
    "StrictHostKeyChecking=accept-new",
    host.target,
    command,
  ])
}

///|
/// Reject a target that ssh would read as an option, and characters that
/// cannot belong in USER@HOST.
fn valid_ssh_target(target : String) -> Bool {
  if target.length() == 0 || target.length() > 255 || target.has_prefix("-") {
    return false
  }
  for i in 0..<target.length() {
    let c = target.get_char(i).unwrap_or(' ')
    if c <= ' ' || c == '\u{7f}' {
      return false
    }
  }
  true
}

///|
/// Whether `pid` is the ssh tunnel recorded for `host`, so a recycled pid
/// never gets killed by a stale host record.
async fn is_tunnel_pid(pid : Int32, host : HostRecord) -> Bool {
  if !pid_alive(pid) {
    return false
  }
  let cmdline = match read_text("/proc/\{pid}/cmdline") {
    Some(text) => text
    None => return false
  }
  let args : Array[String] = []
  for part in cmdline.split("\u{0}") {
    args.push(part.to_owned())
  }
  let want = "127.0.0.1:\{host.local_port}:127.0.0.1:\{host.remote_port}"
  let mut forward = false
  let mut target = false
  for i in 0..<args.length() {
    if args[i] == "-L" && i + 1 < args.length() && args[i + 1] == want {
      forward = true
    }
    if args[i] == host.target {
      target = true
    }
  }
  forward && target
}

///|
/// `serbox host add NAME USER@HOST [--port N] [--install]`
pub async fn cmd_host_add(args : Args) -> Unit {
  let name = args.arg(0, "host name")
  if name == "local" {
    raise usage_error(
      "'local' is reserved for this machine; pick another host name",
    )
  }
  if !valid_box_name(name) {
    raise usage_error(
      "bad host name '\{name}' (lowercase letters, digits, _ and -)",
    )
  }
  if args.value("grant") is Some(_) {
    if args.value("address") is Some(_) ||
      args.value("token") is Some(_) ||
      args.value("port") is Some(_) ||
      args.flag("install") ||
      args.arg_opt(1) is Some(_) {
      raise usage_error(
        "--grant takes nothing else: give the host name and the grant line from `serbox serve`",
      )
    }
  } else if args.value("address") is Some(_) {
    if args.value("token") is None {
      raise usage_error("--address needs --token")
    }
    if args.value("port") is Some(_) ||
      args.flag("install") ||
      args.arg_opt(1) is Some(_) {
      raise usage_error(
        "--address takes no USER@HOST, --port or --install; give only --address and --token",
      )
    }
  } else if args.value("token") is Some(_) {
    raise usage_error("--token is only used with --address")
  }
  match load_host(name) {
    Some(existing) =>
      if !args.flag("force") {
        raise CliError::Failed(
          1,
          "host '\{name}' already exists; pass --force to replace it",
        )
      } else if pid_alive(existing.tunnel_pid) &&
        (is_tunnel_pid(existing.tunnel_pid, existing) catch { _ => false }) {
        let _ = @process.run("kill", ["-TERM", "\{existing.tunnel_pid}"]) catch {
          _ => 0
        }
      }
    None => ()
  }
  let record = match args.value("grant") {
    // The whole point of a grant: nothing about this host is discovered by
    // ssh. Another machine's `serve` printed address, port and token, and this
    // record is all the client needs to talk to it.
    Some(blob) => {
      let (addr, port, token) = parse_grant(blob)
      let host : HostRecord = {
        name,
        target: "",
        remote_bin: "",
        remote_port: port,
        local_port: port,
        token,
        tunnel_pid: 0,
        created_at: now_secs(),
        remote_host: addr,
      }
      host
    }
    None =>
      match args.value("address") {
        // A pre-made tunnel (or a local daemon) is useful in tests and in setups
        // where ssh is handled by something else.
        Some(address) => {
          let (host_part, port) = parse_address(address)
          if host_part != "127.0.0.1" && host_part != "localhost" {
            raise usage_error("--address must be 127.0.0.1:PORT")
          }
          let token = match args.value("token") {
            Some(token) if token.trim().length() > 0 => token
            _ => raise usage_error("--address needs a non-empty --token")
          }
          let host : HostRecord = {
            name,
            target: "",
            remote_bin: "",
            remote_port: port,
            local_port: port,
            token,
            tunnel_pid: 0,
            created_at: now_secs(),
            remote_host: "127.0.0.1",
          }
          host
        }
        None => {
          let target = args.arg(1, "user@host")
          if !valid_ssh_target(target) {
            raise usage_error(
              "bad ssh target '\{target}' (expected USER@HOST, not starting with '-')",
            )
          }
          let remote_port = match args.value("port") {
            Some(text) => {
              let port = @string.parse_int(text) catch {
                _ => raise usage_error("bad --port '\{text}' (1-65535)")
              }
              if port <= 0 || port > 65535 {
                raise usage_error("bad --port '\{text}' (1-65535)")
              }
              port
            }
            None => DEFAULT_SERVE_PORT
          }
          let mut bin = remote_find_bin(target)
          if bin.length() == 0 {
            if !args.flag("install") {
              raise CliError::Failed(
                4,
                "serbox is not installed on \{target}; rerun with --install, or install it there first",
              )
            }
            line("installing serbox on \{target}")
            let installed = ssh_capture(
              target, "curl -LsSf https://raw.githubusercontent.com/tomasky/serbox/main/install.sh | bash",
            )
            if installed.code != 0 {
              raise CliError::Failed(
                1,
                "install failed: \{installed.err.trim()}",
              )
            }
            bin = remote_find_bin(target)
            if bin.length() == 0 {
              raise CliError::Failed(
                1,
                "serbox was installed on \{target} but cannot be found: looked in " +
                "PATH, ~/.local/bin, /usr/local/bin, /snap/bin and /usr/bin. " +
                "Put it where ssh finds it, for example " +
                "`curl -LsSf https://raw.githubusercontent.com/tomasky/serbox/main/install.sh | sudo bash -s -- --install-dir /usr/local/bin`",
              )
            }
          }
          let started = ssh_capture(
            target,
            "\{shell_quote(bin)} serve --ensure --json --port \{remote_port}",
          )
          if started.code != 0 {
            raise CliError::Failed(
              1,
              "could not start the daemon on \{target}: \{started.err.trim()}",
            )
          }
          let info = @json.parse(started.out.trim().to_owned()) catch {
            _ =>
              raise CliError::Failed(
                1,
                "unexpected answer from \{target}: \{started.out.trim()}",
              )
          }
          let (port, token, version) = match info {
            @json.Json::Object(fields) => {
              let port = match fields.get("port") {
                Some(@json.Json::Number(value, ..)) => value.to_int()
                _ => remote_port
              }
              let token = match fields.get("token") {
                Some(@json.Json::String(value)) => value
                _ => ""
              }
              let version = match fields.get("version") {
                Some(@json.Json::String(value)) => value
                _ => ""
              }
              (port, token, version)
            }
            _ => (remote_port, "", "")
          }
          if token.length() == 0 {
            raise CliError::Failed(
              1,
              "the daemon on \{target} returned no token",
            )
          }
          if version != serbox_version {
            raise CliError::Failed(
              1,
              "serbox on \{target} is \{version}, this CLI is \{serbox_version}; update the server with `serbox update`",
            )
          }
          let host : HostRecord = {
            name,
            target,
            remote_bin: bin,
            remote_port: port,
            local_port: free_local_port(),
            token,
            tunnel_pid: 0,
            created_at: now_secs(),
            remote_host: "127.0.0.1",
          }
          host
        }
      }
  }
  if record.target.trim().length() == 0 {
    // A host with no tunnel to verify: what a `--grant` line or `--address`
    // produced. Check the daemon directly, so a wrong token fails now instead
    // of on first use.
    let (dial_addr, dial_port) = if host_is_direct(record) {
      (record.remote_host.trim().to_owned(), record.remote_port)
    } else {
      ("127.0.0.1", record.local_port)
    }
    let ok = serve_auth_ok_at(dial_addr, dial_port, record.token) catch {
      _ => false
    }
    if !ok {
      raise CliError::Failed(
        1,
        "the daemon at \{host_dial(record)} rejected this token; check the grant line or `serbox host ls`",
      )
    }
  }
  upsert_host(record)
  // Bring the tunnel up now, so `host add` either succeeds fully or fails with
  // a message while the user is still looking.
  if record.target.trim().length() > 0 {
    start_tunnel(record) catch {
      CliError::Failed(code, message) => {
        let _ = delete_host(name)
        raise CliError::Failed(code, message)
      }
      _ => {
        let _ = delete_host(name)
        raise CliError::Failed(1, "could not open the tunnel")
      }
    }
  }
  let saved = match load_host(name) {
    Some(host) => host
    None => record
  }
  if json_only(@json.to_json(saved)) {
    return
  }
  let addr = "127.0.0.1:\{saved.local_port}"
  if host_is_direct(saved) {
    line("host \{name} added (grant for \{host_dial(saved)})")
    line("  no ssh, no tunnel: commands connect to that address directly")
  } else if saved.target.trim().length() > 0 {
    line("host \{name} added (\{saved.target})")
    line("  daemon   \{addr} -> \{saved.target}:127.0.0.1:\{saved.remote_port}")
  } else {
    line("host \{name} added (existing daemon at \{addr})")
  }
  line(
    "next: serbox -H \{name} ls, or `serbox -H \{name} share info` for a shared directory",
  )
}

///|
fn parse_address(text : String) -> (String, Int32) raise {
  let parts : Array[String] = []
  for part in text.split(":") {
    parts.push(part.to_owned())
  }
  if parts.length() != 2 {
    raise usage_error("--address expects HOST:PORT")
  }
  let port = @string.parse_int(parts[1]) catch {
    _ => raise usage_error("bad port in --address '\{text}'")
  }
  if port <= 0 || port > 65535 {
    raise usage_error("bad port in --address '\{text}' (1-65535)")
  }
  if parts[0].length() == 0 {
    raise usage_error("--address expects HOST:PORT")
  }
  (parts[0], port)
}

///|
/// `serbox host ls`
pub async fn cmd_host_ls(_args : Args) -> Unit {
  let hosts = all_hosts()
  let rows : Array[Array[String]] = []
  let items : Array[@json.Json] = []
  for host in hosts {
    let open = local_port_open(host.local_port)
    let tunnel_ours = if host.tunnel_pid > 0 && open {
      is_tunnel_pid(host.tunnel_pid, host) catch {
        _ => false
      }
    } else {
      false
    }
    let state = if host_is_direct(host) {
      // No tunnel and no cheap probe: the address is what it will dial.
      "grant"
    } else if host.target.trim().length() == 0 {
      if open {
        "external"
      } else {
        "down"
      }
    } else if open && tunnel_ours {
      "connected"
    } else {
      "down"
    }
    let current = current_host()
    let marker = if current.length() > 0 && current == host.name {
      "*"
    } else {
      " "
    }
    rows.push([
      "\{marker}\{host.name}",
      if host.target.trim().length() > 0 {
        host.target
      } else {
        "-"
      },
      state,
      host_dial(host),
    ])
    items.push(
      @json.Json::object(
        Map([
          ("name", @json.Json::string(host.name)),
          ("target", @json.Json::string(host.target)),
          ("state", @json.Json::string(state)),
          ("port", @json.Json::number(host.local_port.to_double())),
          ("address", @json.Json::string(host_dial(host))),
          (
            "current",
            @json.Json::boolean(current.length() > 0 && current == host.name),
          ),
        ]),
      ),
    )
  }
  if json_only(@json.Json::array(items)) {
    return
  }
  if hosts.length() == 0 {
    line("no remote hosts; add one with `serbox host add prod user@server`")
    return
  }
  out(render_table(["NAME", "TARGET", "STATE", "ADDRESS"], rows))
}

///|
/// `serbox host rm NAME`
pub async fn cmd_host_rm(args : Args) -> Unit {
  let name = args.arg(0, "host name")
  let host = match load_host(name) {
    Some(host) => host
    None => raise CliError::Failed(4, "no such host '\{name}'")
  }
  if pid_alive(host.tunnel_pid) &&
    (is_tunnel_pid(host.tunnel_pid, host) catch { _ => false }) {
    let _ = @process.run("kill", ["-TERM", "\{host.tunnel_pid}"]) catch {
      _ => 0
    }
  }
  let was_current = current_host() == name
  let _ = delete_host(name)
  if was_current {
    set_current_host("local")
  }
  if json_only(@json.Json::object(Map([("removed", @json.Json::string(name))]))) {
    return
  }
  line("removed host \{name}")
}

///|
pub fn current_host_path() -> String {
  path_join(serbox_home(), "current-host")
}

///|
/// The host `-H` falls back to. `""` means local: commands run on this
/// machine, exactly as before a host was added.
pub async fn current_host() -> String {
  match read_text(current_host_path()) {
    None => ""
    Some(text) =>
      if text.trim() == "local" {
        ""
      } else {
        text.trim().to_owned()
      }
  }
}

///|
async fn set_current_host(name : String) -> Unit {
  ensure_dir(serbox_home())
  write_text(current_host_path(), if name == "local" { "local" } else { name })
}

///|
/// `serbox host use NAME|local`
pub async fn cmd_host_use(args : Args) -> Unit {
  let name = args.arg(0, "host name or 'local'")
  if name != "local" && load_host(name) is None {
    raise CliError::Failed(4, "no such host '\{name}'")
  }
  set_current_host(name)
  if json_only(@json.Json::object(Map([("current", @json.Json::string(name))]))) {
    return
  }
  if name == "local" {
    line("now using this machine")
  } else {
    line("now using host \{name}; `serbox host use local` goes back")
  }
}

///|
/// `serbox host current`
pub async fn cmd_host_current(_args : Args) -> Unit {
  let name = current_host()
  let label = if name.length() == 0 { "local" } else { name }
  if json_only(
      @json.Json::object(
        Map([
          ("current", @json.Json::string(label)),
          ("local", @json.Json::boolean(name.length() == 0)),
        ]),
      ),
    ) {
    return
  }
  line(label)
}
