/// Shared directory: one fixed directory on a server, reached with a token.
///
/// `serbox serve --share DIR` turns a daemon into a file service for `DIR`. It
/// refuses box commands and answers `ping`, `list`, `read` and `write`, so a
/// file request cannot reach anything outside that directory. The client side
/// is `serbox share ls|cat|get|put|info`, which uses the same socket, tunnel
/// and token as the rest of the remote layer.
///
/// The same daemon also answers `cmd`: `serbox bash` runs a command on the
/// server as the daemon's user, starting in the shared directory. That is a
/// shell on the host, not a sandbox, so the token is as strong as the account
/// the daemon runs as.
///
/// Paths are always relative to the shared directory, whether or not they start
/// with `/`. `..` is rejected instead of clamped, and the deepest existing part
/// of a path is resolved with `realpath`, so a symlink inside the share cannot
/// be used to read or write outside it.

///|
/// Where the daemon remembers the directory it shares. The file is what lets
/// `serve --restart`, `serve --ensure` and the detached daemon agree without
/// repeating the flag.
pub fn share_root_path() -> String {
  path_join(serbox_home(), "share")
}

///|
/// The shared directory configured on this machine, if any.
pub async fn share_root() -> String? {
  match read_text(share_root_path()) {
    Some(text) =>
      if text.trim().length() > 0 {
        Some(text.trim().to_owned())
      } else {
        None
      }
    None => None
  }
}

///|
/// A request path as a path on this machine, or `None` when it climbs out of
/// the shared directory. Pure, so the rule is testable without a daemon.
pub fn share_resolve(root : String, requested : String) -> String? {
  let mut path = root
  for part in requested.split("/") {
    let piece = part.to_owned()
    if piece.length() == 0 || piece == "." {
      continue
    }
    if piece == ".." {
      return None
    }
    path = path_join(path, piece)
  }
  Some(path)
}

///|
/// Whether a resolved path is the shared directory or something below it.
fn share_inside(root : String, path : String) -> Bool {
  if root == "/" {
    return path.has_prefix("/")
  }
  path == root || path.has_prefix("\{root}/")
}

///|
/// The `realpath` of the deepest part of `path` that exists. A path that is
/// about to be created has no `realpath` yet, but its parent may already be a
/// symlink, and this is what catches that.
async fn share_existing_ancestor(path : String) -> String {
  let mut probe = path
  let mut result = path
  let mut searching = true
  while searching {
    let real = @fs.realpath(probe) catch { _ => "" }
    if real.length() > 0 {
      result = real
      searching = false
    } else {
      let parent = path_dirname(probe)
      if parent == probe || parent.length() == 0 {
        searching = false
      } else {
        probe = parent
      }
    }
  }
  result
}

///|
/// Check that `requested` stays inside `root` and return the path to use.
/// `for_write` allows the last part to be missing but still checks its parent.
async fn share_target(
  root : String,
  requested : String,
  for_write : Bool,
) -> String? {
  let abs = match share_resolve(root, requested) {
    Some(path) => path
    None => return None
  }
  let exists = @fs.exists(abs) catch { _ => false }
  let probe = if for_write && !exists { path_dirname(abs) } else { abs }
  let real = share_existing_ancestor(probe) catch { _ => probe }
  if !share_inside(root, real) {
    return None
  }
  Some(abs)
}

///|
/// Byte-wise name order, so `share ls` does not print whatever order the
/// filesystem happens to return.
fn share_name_cmp(a : String, b : String) -> Int32 {
  let short = if a.length() < b.length() { a.length() } else { b.length() }
  for i in 0..<short {
    let ca = a.get_char(i).unwrap_or(' ')
    let cb = b.get_char(i).unwrap_or(' ')
    if ca < cb {
      return -1
    }
    if ca > cb {
      return 1
    }
  }
  if a.length() < b.length() {
    -1
  } else if a.length() > b.length() {
    1
  } else {
    0
  }
}

///|
/// A string field of a JSON frame, `""` when absent.
fn share_field(fields : Map[String, @json.Json], key : String) -> String {
  match fields.get(key) {
    Some(@json.Json::String(value)) => value
    _ => ""
  }
}

///|
/// A numeric field of a JSON frame, `0` when absent.
fn share_number(fields : Map[String, @json.Json], key : String) -> Int64 {
  match fields.get(key) {
    Some(@json.Json::Number(value, ..)) => value.to_int64()
    _ => 0L
  }
}

///|
/// One newline-delimited JSON frame to a client.
async fn share_send(conn : @socket.Tcp, value : @json.Json) -> Bool {
  let frame_line = value.stringify() + "\n"
  let mut sent = true
  conn.write(frame_line) catch {
    _ => sent = false
  }
  // A client that hung up stays gone; the sender decides when to stop.
  sent
}

///|
/// Tell the client why a share request failed.
async fn share_fail(conn : @socket.Tcp, message : String) -> Unit {
  let _ = share_send(
    conn,
    @json.Json::object(Map([("error", @json.Json::string(message))])),
  )
}

///|
/// The `ping` answer: the daemon's version and the directory it serves. Also
/// used by a daemon with no share, so `host add` can verify a token before
/// anyone knows what the server serves.
async fn share_ping(conn : @socket.Tcp, root : String) -> Unit {
  let _ = share_send(
    conn,
    @json.Json::object(
      Map([
        ("ok", @json.Json::boolean(true)),
        ("version", @json.Json::string(serbox_version)),
        ("share", @json.Json::string(root)),
      ]),
    ),
  )
}

///|
/// End a successful share request, the same `{"exit":0}` frame a command uses.
async fn share_ok(conn : @socket.Tcp) -> Unit {
  let _ = share_send(
    conn,
    @json.Json::object(Map([("exit", @json.Json::number(0.0))])),
  )
}

///|
/// The daemon side of one share request. Every frame is sent here; `None`
/// means success, `Some(message)` is what the client is told went wrong.
async fn share_dispatch(
  conn : @socket.Tcp,
  root : String,
  op : String,
  fields : Map[String, @json.Json],
) -> String? {
  let requested = share_field(fields, "path")
  match op {
    "ping" => {
      share_ping(conn, root)
      None
    }
    "list" => {
      let abs = match share_target(root, requested, false) {
        Some(abs) => abs
        None =>
          return Some("path '\{requested}' is outside the shared directory")
      }
      let kind = @fs.kind(abs) catch { _ => @fs.FileKind::Unknown }
      let is_dir = match kind {
        @fs.FileKind::Directory => true
        _ => false
      }
      if !is_dir {
        return Some("not a directory: '\{requested}'")
      }
      let names = @fs.readdir(abs, include_hidden=true, sort=true) catch {
        _ => return Some("cannot list '\{requested}'")
      }
      names.sort_by(share_name_cmp)
      let entries : Array[@json.Json] = []
      for name in names {
        let full = path_join(abs, name)
        let entry_kind = @fs.kind(full, follow_symlink=false) catch {
          _ => @fs.FileKind::Unknown
        }
        let label = match entry_kind {
          @fs.FileKind::Directory => "dir"
          @fs.FileKind::Regular => "file"
          @fs.FileKind::SymLink => "link"
          _ => "other"
        }
        let size = if label == "file" {
          @fs.file_size(full) catch {
            _ => 0L
          }
        } else {
          0L
        }
        let (mtime, _) = @fs.mtime(full, follow_symlink=false) catch {
          _ => (0L, 0)
        }
        entries.push(
          @json.Json::object(
            Map([
              ("name", @json.Json::string(name)),
              ("kind", @json.Json::string(label)),
              ("size", @json.Json::number(size.to_double())),
              ("mtime", @json.Json::number(mtime.to_double())),
            ]),
          ),
        )
      }
      let _ = share_send(
        conn,
        @json.Json::object(
          Map([
            ("path", @json.Json::string(requested)),
            ("entries", @json.Json::array(entries)),
          ]),
        ),
      )
      None
    }
    "read" => {
      let abs = match share_target(root, requested, false) {
        Some(abs) => abs
        None =>
          return Some("path '\{requested}' is outside the shared directory")
      }
      // Reading a directory would answer `{"exit":0}` with no bytes, which
      // looks like an empty file to the client.
      let kind = @fs.kind(abs) catch { _ => @fs.FileKind::Unknown }
      match kind {
        @fs.FileKind::Directory => return Some("not a file: '\{requested}'")
        _ => ()
      }
      let file = @fs.open(abs, mode=@fs.Mode::ReadOnly) catch {
        _ => return Some("no such file: '\{requested}'")
      }
      let reading = true
      while reading {
        let chunk = file.read_some(max_len=16384) catch { _ => None }
        match chunk {
          None => break
          Some(bytes) =>
            if bytes.length() > 0 {
              let sent = share_send(
                conn,
                @json.Json::object(
                  Map([("out", @json.Json::string(hex_encode(bytes)))]),
                ),
              )
              // `share cat big | head` closes the client's end, so keep
              // reading a file nobody wants for nobody.
              if !sent {
                break
              }
            }
        }
      }
      file.close()
      None
    }
    "write" => {
      let abs = match share_target(root, requested, true) {
        Some(abs) => abs
        None =>
          return Some("path '\{requested}' is outside the shared directory")
      }
      let parent = path_dirname(abs)
      @fs.mkdir(parent, recursive=true, allow_exist=true) catch {
        _ => return Some("cannot create '\{parent}'")
      }
      // The bytes go to a temporary name and only replace the target once the
      // client says it is done, so an upload that stops early cannot truncate a
      // file that is already there.
      let stamp = match @env.rand(4) {
        Some(bytes) => hex_encode(bytes)
        None => "part"
      }
      let temp = path_join(parent, ".\{path_basename(abs)}.serbox-\{stamp}")
      let file = @fs.create(temp) catch {
        _ => return Some("cannot write '\{requested}'")
      }
      let mut saw_eof = false
      // A frame that is not the hex the client promised means the stream is
      // damaged; renaming what arrived would truncate the target.
      let mut corrupt = false
      let receiving = true
      while receiving {
        let reply_line = serve_read_line(conn, SERVE_IDLE_TIMEOUT_MS)
        let frame = match reply_line {
          None => break
          Some(text) => @json.parse(text) catch { _ => break }
        }
        match frame {
          @json.Json::Object(frame_fields) =>
            if frame_fields.contains("eof") {
              saw_eof = true
              break
            } else {
              match frame_fields.get("in") {
                Some(@json.Json::String(hex)) =>
                  match hex_decode(hex) {
                    Some(bytes) =>
                      if bytes.length() > 0 {
                        file.write(bytes) catch {
                          _ => {
                            corrupt = true
                            break
                          }
                        }
                      }
                    None => {
                      corrupt = true
                      break
                    }
                  }
                Some(_) => {
                  corrupt = true
                  break
                }
                None => ()
              }
            }
          _ => ()
        }
      }
      file.close()
      if corrupt {
        @fs.remove(temp, allow_missing=true) catch {
          _ => ()
        }
        return Some("the upload was not valid data")
      }
      if saw_eof {
        let mut replaced = true
        @fs.rename(temp, abs, replace=true) catch {
          _ => replaced = false
        }
        if !replaced {
          @fs.remove(temp, allow_missing=true) catch {
            _ => ()
          }
          return Some("cannot replace '\{requested}'")
        }
        None
      } else {
        @fs.remove(temp, allow_missing=true) catch {
          _ => ()
        }
        Some("the upload stopped before it finished")
      }
    }
    "stat" => {
      let abs = match share_target(root, requested, false) {
        Some(abs) => abs
        None =>
          return Some("path '\{requested}' is outside the shared directory")
      }
      let kind = @fs.kind(abs, follow_symlink=false) catch {
        _ => @fs.FileKind::Unknown
      }
      let label = match kind {
        @fs.FileKind::Directory => "dir"
        @fs.FileKind::Regular => "file"
        @fs.FileKind::SymLink => "link"
        _ => "other"
      }
      // A missing path is an answer, not an error: `push` asks before it
      // decides whether the destination is a directory.
      let size = if label == "file" {
        @fs.file_size(abs) catch {
          _ => 0L
        }
      } else {
        0L
      }
      let _ = share_send(
        conn,
        @json.Json::object(
          Map([
            ("path", @json.Json::string(requested)),
            ("kind", @json.Json::string(label)),
            ("size", @json.Json::number(size.to_double())),
          ]),
        ),
      )
      None
    }
    "mkdir" => {
      let abs = match share_target(root, requested, true) {
        Some(abs) => abs
        None =>
          return Some("path '\{requested}' is outside the shared directory")
      }
      @fs.mkdir(abs, recursive=true, allow_exist=true) catch {
        _ => return Some("cannot create '\{requested}'")
      }
      None
    }
    _ => Some("unknown share request '\{op}'")
  }
}

///|
/// Answer one request on a daemon that shares a directory.
async fn share_serve_request(
  conn : @socket.Tcp,
  root : String,
  op : String,
  fields : Map[String, @json.Json],
) -> Bool {
  if op == "cmd" {
    // A command reports its own exit status, so it ends the request itself
    // instead of taking the `{"exit":0}` a file request gets.
    let failure = share_run_command(conn, root, fields) catch {
      _ => Some("the command failed")
    }
    match failure {
      Some(message) => {
        share_fail(conn, message)
        return false
      }
      None => ()
    }
    return true
  }
  let failure = share_dispatch(conn, root, op, fields) catch {
    _ => Some("the share request failed")
  }
  match failure {
    Some(message) => {
      share_fail(conn, message)
      false
    }
    None => {
      share_ok(conn)
      true
    }
  }
}

///|
/// The daemon side of `{"op":"cmd"}`: run a command on this host, starting in
/// the shared directory (or a directory inside it). Streams `out`/`err` frames
/// and ends with the command's own `{"exit":code}`.
async fn share_run_command(
  conn : @socket.Tcp,
  root : String,
  fields : Map[String, @json.Json],
) -> String? {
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
  if argv.length() == 0 {
    return Some("bash needs a command")
  }
  // The command itself can go anywhere the daemon's user can; only the starting
  // directory is resolved against the share, so a typo cannot silently land in
  // some unrelated place.
  let requested = share_field(fields, "cwd")
  let dir = match share_target(root, requested, false) {
    Some(abs) => abs
    None => return Some("path '\{requested}' is outside the shared directory")
  }
  let kind = @fs.kind(dir) catch { _ => @fs.FileKind::Unknown }
  match kind {
    @fs.FileKind::Directory => ()
    _ => return Some("not a directory: '\{requested}'")
  }
  let wants_stdin = match fields.get("stdin") {
    Some(@json.Json::True) => true
    _ => false
  }
  let args : Array[String] = []
  for i in 1..<argv.length() {
    args.push(argv[i])
  }
  serve_spawn(conn, argv[0], args, dir, wants_stdin)
  None
}

///|
/// Where downloaded bytes go.
priv enum ShareSink {
  Discard
  Stdout
  LocalFile(@fs.File)
}

///|
/// What a share request answered: the exit code, an error message, and the
/// last frame that was not command output (the `list` entries or `ping` info).
priv struct ShareResult {
  mut code : Int32
  mut message : String
  mut value : @json.Json?
  /// The local sink could not take the bytes (a closed pipe, a full disk).
  /// The transfer must not be treated as complete.
  mut write_failed : Bool
}

///|
/// How long a client waits for the next frame of a share answer. Every share
/// request is answered at once and a file streams continuously, so 60 s of
/// silence means the daemon or the tunnel is gone: giving up beats waiting
/// forever. `bash` is not covered, since a quiet command can legitimately run
/// for hours.
const SHARE_READ_TIMEOUT_MS : Int32 = 60000

///|
/// One line from the daemon: `(Some(line), false)` when one arrived,
/// `(None, false)` when the daemon closed the connection, and `(None, true)`
/// when it stayed quiet for `millis`.
async fn share_read_line(conn : @socket.Tcp, millis : Int32) -> (String?, Bool) {
  let line = @async.with_timeout_opt(millis, async fn() {
    conn.read_until("\n") catch {
      _ => None
    }
  }) catch {
    _ => None
  }
  match line {
    None => (None, true)
    Some(Some(text)) => (Some(text), false)
    Some(None) => (None, false)
  }
}

///|
/// Read frames until the daemon ends the request, passing file bytes to `sink`.
/// A silent peer is given up on after [`SHARE_READ_TIMEOUT_MS`].
async fn share_read(conn : @socket.Tcp, sink : ShareSink) -> ShareResult {
  let result : ShareResult = {
    code: 1,
    message: "",
    value: None,
    write_failed: false,
  }
  let reading = true
  while reading {
    let (reply_line, quiet) = share_read_line(conn, SHARE_READ_TIMEOUT_MS)
    if quiet {
      // A daemon that stops answering must not hold the terminal open: say
      // what happened and let the caller clean up its temporary file.
      result.message = "the daemon stopped answering for 60 s; check `serbox host ls` and the tunnel"
      break
    }
    let frame = match reply_line {
      None => break
      Some(text) => @json.parse(text) catch { _ => break }
    }
    match frame {
      @json.Json::Object(fields) => {
        match fields.get("out") {
          Some(@json.Json::String(hex)) =>
            match hex_decode(hex) {
              Some(bytes) =>
                if bytes.length() > 0 {
                  match sink {
                    Discard => ()
                    Stdout =>
                      @stdio.stdout.write(bytes) catch {
                        @os_error.OSError(errno, ..) =>
                          if errno == BROKEN_PIPE_ERRNO {
                            result.write_failed = true
                          } else {
                            result.message = "cannot write to standard output"
                            result.write_failed = true
                          }
                        _ => {
                          result.message = "cannot write to standard output"
                          result.write_failed = true
                        }
                      }
                    LocalFile(file) =>
                      file.write(bytes) catch {
                        _ => result.write_failed = true
                      }
                  }
                  if result.write_failed {
                    // Stop reading: whatever is left has nowhere to go, and a
                    // caller must not rename a half-written file.
                    break
                  }
                }
              None => ()
            }
          _ => ()
        }
        match fields.get("error") {
          Some(@json.Json::String(message)) => {
            result.message = message
            break
          }
          _ => ()
        }
        match fields.get("exit") {
          Some(@json.Json::Number(value, ..)) => {
            result.code = value.to_int()
            break
          }
          _ => ()
        }
        if !fields.contains("out") {
          result.value = Some(frame)
        }
      }
      _ => ()
    }
  }
  result
}

///|
/// Turn a daemon error into something the user can act on.
fn share_error_hint(message : String) -> String {
  // `share` reports the frame's own text, `bash` prefixes it as a remote error.
  if message == "unauthorized" || message.has_suffix("unauthorized") {
    "the daemon rejected this token; read it with `serbox serve --print-token` on the server, then `serbox host add NAME --address HOST:PORT --token T --force`"
  } else {
    message
  }
}

///|
/// Raise unless the request succeeded.
fn share_checked(result : ShareResult) -> Unit raise CliError {
  if result.message.length() > 0 {
    raise CliError::Failed(1, share_error_hint(result.message))
  }
  if result.code != 0 {
    raise CliError::Failed(
      result.code,
      "the daemon closed the connection without answering",
    )
  }
}

///|
/// The host a `share` command talks to: `-H`/the default host, never local.
async fn share_host(what : String) -> HostRecord raise CliError {
  let name = requested_host()
  if name.length() == 0 {
    raise CliError::Failed(
      2,
      "\{what} needs a host: pass `-H NAME`, or make it the default with `serbox host use NAME`",
    )
  }
  let known = load_host(name) catch { _ => None }
  match known {
    Some(host) => host
    None =>
      raise CliError::Failed(
        4,
        "no such host '\{name}'; add it with `serbox host add \{name} user@server`",
      )
  }
}

///|
/// Reach a host's daemon and authenticate. The caller owns the socket.
async fn share_connect(host : HostRecord) -> @socket.Tcp {
  ensure_tunnel(host) catch {
    CliError::Failed(_, message) => raise CliError::Failed(1, message)
    _ => raise CliError::Failed(1, "cannot reach the daemon for '\{host.name}'")
  }
  let addr = @socket.Addr::parse("127.0.0.1:\{host.local_port}") catch {
    _ => raise CliError::Failed(1, "bad address for '\{host.name}'")
  }
  let conn = @socket.Tcp::connect(addr) catch {
    _ =>
      raise CliError::Failed(
        1,
        "cannot reach the daemon for '\{host.name}'; check `serbox host ls`",
      )
  }
  let auth = @json.Json::object(
    Map([("token", @json.Json::string(host.token))]),
  )
  conn.write(auth.stringify() + "\n") catch {
    _ =>
      raise CliError::Failed(
        1,
        "the daemon for '\{host.name}' closed the connection",
      )
  }
  conn
}

///|
/// Authenticate and send one share request. The caller owns the socket.
async fn share_open(
  host : HostRecord,
  op : String,
  path : String,
) -> @socket.Tcp {
  let conn = share_connect(host)
  share_send_request(conn, op, path, host.name)
  conn
}

///|
/// Send one request on a connection that is already authenticated. A share
/// daemon answers with `{"exit":0}` or `{"error":…}` and then waits for the
/// next request, so one connection can carry a whole tree.
async fn share_send_request(
  conn : @socket.Tcp,
  op : String,
  path : String,
  host : String,
) -> Unit {
  let request = @json.Json::object(
    Map([("op", @json.Json::string(op)), ("path", @json.Json::string(path))]),
  )
  conn.write(request.stringify() + "\n") catch {
    _ =>
      raise CliError::Failed(
        1,
        "the daemon for '\{host}' closed the connection",
      )
  }
}

///|
/// Send a local file as `{"in"}` frames, then `{"eof"}`.
async fn share_send_file(conn : @socket.Tcp, file : @fs.File) -> Bool {
  let mut sending = true
  let mut complete = true
  while sending {
    let chunk = file.read_some(max_len=16384) catch {
      _ => {
        complete = false
        None
      }
    }
    match chunk {
      None => sending = false
      Some(bytes) =>
        if bytes.length() > 0 {
          let frame = @json.Json::object(
            Map([("in", @json.Json::string(hex_encode(bytes)))]),
          )
          conn.write(frame.stringify() + "\n") catch {
            _ => {
              complete = false
              sending = false
            }
          }
        }
    }
  }
  if !complete {
    // The caller closes the connection without `eof`, which tells the daemon to
    // throw its temporary file away instead of renaming a half-written one over
    // the target.
    return false
  }
  conn.write("{\"eof\":true}\n") catch {
    _ => return false
  }
  true
}

///|
/// `serbox share ls [PATH]`: list the shared directory.
async fn share_ls(host : HostRecord, path : String) -> Unit {
  let conn = share_open(host, "list", path)
  // A failed request unwinds through `defer`, so the socket goes even when the
  // command raises instead of leaving it to the process exit.
  defer conn.close()
  let result = share_read(conn, ShareSink::Discard)
  share_checked(result)
  let frame = match result.value {
    Some(value) => value
    None => @json.Json::object(Map([]))
  }
  let entries = match frame {
    @json.Json::Object(fields) =>
      match fields.get("entries") {
        Some(@json.Json::Array(items)) => items
        _ => []
      }
    _ => []
  }
  if json_only(frame) {
    return
  }
  if entries.length() == 0 {
    line("\{host.name}:\{path} is empty")
    return
  }
  let rows : Array[Array[String]] = []
  for item in entries {
    match item {
      @json.Json::Object(fields) => {
        let name = share_field(fields, "name")
        let kind = share_field(fields, "kind")
        let size = share_number(fields, "size")
        let mtime = share_number(fields, "mtime")
        rows.push([
          if kind == "dir" {
            "\{name}/"
          } else {
            name
          },
          kind,
          if kind == "file" {
            format_size(size)
          } else {
            "-"
          },
          if mtime > 0L {
            format_age(now_secs() - mtime)
          } else {
            "-"
          },
        ])
      }
      _ => ()
    }
  }
  out(render_table(["NAME", "KIND", "SIZE", "AGE"], rows))
}

///|
/// `serbox share cat PATH`: print a file from the shared directory.
async fn share_cat(host : HostRecord, path : String) -> Unit {
  let conn = share_open(host, "read", path)
  defer conn.close()
  let result = share_read(conn, ShareSink::Stdout)
  if result.write_failed {
    if result.message.length() > 0 {
      raise CliError::Failed(1, result.message)
    }
    // `serbox share cat big | head` is the reader's choice, not an error: exit
    // the way a SIGPIPE'd process would instead of downloading the rest.
    serbox_exit(141)
  }
  share_checked(result)
}

///|
/// `serbox share get REMOTE [LOCAL]`: copy a file out of the shared directory.
async fn share_get(host : HostRecord, remote : String, into : String?) -> Unit {
  let mut target = match into {
    Some(path) => path
    None => path_basename(remote)
  }
  if host_path_is_dir(target) {
    target = path_join(target, path_basename(remote))
  }
  let conn = share_connect(host)
  defer conn.close()
  share_fetch_on(conn, remote, target, host.name)
  if json_only(
      @json.Json::object(
        Map([
          ("path", @json.Json::string(remote)),
          ("local", @json.Json::string(target)),
        ]),
      ),
    ) {
    return
  }
  line("got \{host.name}:\{remote} -> \{target}")
}

///|
/// Where `put` writes: a trailing slash or a directory that is already there
/// means "into it", as with `cp`, so `put ./app.log /logs` lands in the
/// directory that `get` would also treat as a destination.
fn share_put_target(
  remote : String,
  source : String,
  remote_is_dir : Bool,
) -> String {
  if remote_is_dir || remote.clamped_view().has_suffix("/") {
    path_join(remote, path_basename(source))
  } else {
    remote
  }
}

///|
/// `serbox share put LOCAL [REMOTE]`: copy a file into the shared directory.
async fn share_put(
  host : HostRecord,
  source : String,
  remote : String?,
) -> Unit {
  let wanted = match remote {
    Some(path) => path
    None => path_basename(source)
  }
  // Ask the daemon before uploading: a directory is somewhere to put the
  // file, not a file to replace.
  let conn = share_connect(host)
  defer conn.close()
  let remote_is_dir = share_stat_on(conn, wanted, host.name) == "dir"
  let target = share_put_target(wanted, source, remote_is_dir)
  share_store_on(conn, source, target, host.name)
  if json_only(
      @json.Json::object(
        Map([
          ("path", @json.Json::string(target)),
          ("local", @json.Json::string(source)),
        ]),
      ),
    ) {
    return
  }
  line("put \{source} -> \{host.name}:\{target}")
}

///|
/// Download `remote` into the file `target`. The bytes land in a temporary
/// name beside it and are renamed at the end, so a failed transfer never
/// truncates a file that is already there.
async fn share_fetch_on(
  conn : @socket.Tcp,
  remote : String,
  target : String,
  host : String,
) -> Unit {
  let parent = path_dirname(target)
  if parent.length() > 0 {
    @fs.mkdir(parent, recursive=true, allow_exist=true) catch {
      _ => raise CliError::Failed(1, "cannot create '\{parent}'")
    }
  }
  let stamp = match @env.rand(4) {
    Some(bytes) => hex_encode(bytes)
    None => "part"
  }
  // Connect before the temporary file exists, so a dead tunnel cannot leave
  // one behind. The name is hidden, so a transfer killed outright leaves
  // clutter that does not show up next to the user's files.
  share_send_request(conn, "read", remote, host)
  let temp = path_join(parent, ".\{path_basename(target)}.serbox-\{stamp}")
  let file = @fs.create(temp) catch {
    _ => raise CliError::Failed(1, "cannot write '\{target}'")
  }
  let result = share_read(conn, ShareSink::LocalFile(file))
  file.close()
  if result.write_failed {
    // Renaming now would put a short file over a good one.
    @fs.remove(temp, allow_missing=true) catch {
      _ => ()
    }
    raise CliError::Failed(1, "cannot write '\{target}'")
  }
  if result.message.length() > 0 || result.code != 0 {
    @fs.remove(temp, allow_missing=true) catch {
      _ => ()
    }
  } else {
    @fs.rename(temp, target, replace=true) catch {
      _ => {
        // The target cannot take the bytes (a directory, a read-only parent),
        // so do not leave the hidden partial download behind.
        @fs.remove(temp, allow_missing=true) catch {
          _ => ()
        }
        raise CliError::Failed(1, "cannot replace '\{target}'")
      }
    }
  }
  share_checked(result)
}

///|
/// Upload one file, printing nothing.
async fn share_store_on(
  conn : @socket.Tcp,
  source : String,
  target : String,
  host : String,
) -> Unit {
  // Opening a directory succeeds on Linux and reads answer nothing, which would
  // upload an empty file and call it a success.
  let kind = @fs.kind(source) catch { _ => @fs.FileKind::Unknown }
  match kind {
    @fs.FileKind::Regular => ()
    @fs.FileKind::Directory =>
      raise CliError::Failed(4, "not a file: '\{source}'")
    @fs.FileKind::Unknown =>
      raise CliError::Failed(4, "no such file: '\{source}'")
    _ => raise CliError::Failed(4, "not a regular file: '\{source}'")
  }
  let file = @fs.open(source, mode=@fs.Mode::ReadOnly) catch {
    _ => raise CliError::Failed(4, "no such file: '\{source}'")
  }
  share_send_request(conn, "write", target, host)
  let sent = share_send_file(conn, file)
  file.close()
  if !sent {
    // Either the source could not be read to the end or the daemon hung up;
    // both leave an upload that must not be reported as done.
    raise CliError::Failed(1, "could not send '\{source}' to the daemon")
  }
  share_checked(share_read(conn, ShareSink::Discard))
}

///|
/// `serbox share info`: prove the token works and show what the server serves.
async fn share_info(host : HostRecord) -> Unit {
  let conn = share_open(host, "ping", "")
  defer conn.close()
  let result = share_read(conn, ShareSink::Discard)
  share_checked(result)
  let frame = match result.value {
    Some(value) => value
    None => @json.Json::object(Map([]))
  }
  let (version, root) = match frame {
    @json.Json::Object(fields) =>
      (share_field(fields, "version"), share_field(fields, "share"))
    _ => ("", "")
  }
  if root.length() == 0 {
    raise CliError::Failed(
      1, "this daemon serves no shared directory; start it with `serbox serve --share DIR`",
    )
  }
  if json_only(frame) {
    return
  }
  line("\{host.name} serves \{root} (serbox \{version})")
}

///|
/// `serbox share ls|cat|get|put|info`
pub async fn cmd_share(args : Args) -> Unit {
  let sub = args.arg(0, "share command (ls|cat|get|put|push|pull|info)")
  let host = share_host("share")
  // `--` hands the rest over verbatim, so a path may start with `-`.
  let paths : Array[String] = []
  for i in 1..<args.positional.length() {
    paths.push(args.positional[i])
  }
  for arg in args.rest {
    paths.push(arg)
  }
  match sub {
    "info" => share_info(host)
    "ls" | "list" => {
      let path = if paths.length() > 0 { paths[0] } else { "/" }
      share_ls(host, path)
    }
    "cat" => share_cat(host, share_path(paths, 0, "path"))
    "get" => {
      let remote = share_path(paths, 0, "remote path")
      let into = if paths.length() > 1 { Some(paths[1]) } else { None }
      share_get(host, remote, into)
    }
    "put" => {
      let source = share_path(paths, 0, "local path")
      let remote = if paths.length() > 1 { Some(paths[1]) } else { None }
      share_put(host, source, remote)
    }
    "push" => {
      if paths.length() < 2 {
        raise usage_error(
          "push needs a source and a destination: `serbox share push LOCAL... REMOTE`",
        )
      }
      let remote = paths[paths.length() - 1]
      let sources : Array[String] = []
      for i in 0..<(paths.length() - 1) {
        sources.push(paths[i])
      }
      share_push(host, sources, remote)
    }
    "pull" => {
      let remote = share_path(paths, 0, "remote path")
      let at = if paths.length() > 1 { paths[1] } else { path_basename(remote) }
      share_pull(host, remote, at)
    }
    other =>
      raise usage_error(
        "unknown share command '\{other}' (ls|cat|get|put|push|pull|info)",
      )
  }
}

///|
/// Positional argument `index`, or a usage error naming what is missing.
fn share_path(
  paths : Array[String],
  index : Int32,
  what : String,
) -> String raise {
  if index >= paths.length() {
    raise usage_error("missing \{what}")
  }
  paths[index]
}

///|
/// The argv a `bash` invocation runs: no command is an interactive shell, one
/// string is a shell line (`bash -lc`, so pipes and redirection work), several
/// are an exact argv with no shell in between.
pub fn bash_argv(command : Array[String]) -> Array[String] {
  if command.length() == 0 {
    ["bash", "-l"]
  } else if command.length() == 1 {
    ["bash", "-lc", command[0]]
  } else {
    command
  }
}

///|
/// The output of one `--json` command, collected instead of printed. MoonBit
/// closures cannot assign a `mut` local, so the fields live in a struct.
priv struct ShareCollected {
  mut stdout : String
  mut stderr : String
}

///|
/// Read `out`/`err` frames until the command ends, keeping the output for the
/// JSON answer instead of writing it through.
async fn share_read_collected(
  conn : @socket.Tcp,
  code : ExitBox,
  into : ShareCollected,
) -> Unit {
  let out = StringBuilder()
  let err = StringBuilder()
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
              Some(bytes) => out.write_string(@utf8.decode_lossy(bytes))
              None => ()
            }
          _ => ()
        }
        match fields.get("err") {
          Some(@json.Json::String(hex)) =>
            match hex_decode(hex) {
              Some(bytes) => err.write_string(@utf8.decode_lossy(bytes))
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
    // No `exit` frame: the daemon or the tunnel died mid-command.
    code.message = "the daemon closed the connection before the command finished"
    code.code = 1
  }
  into.stdout = out.to_string()
  into.stderr = err.to_string()
}

///|
/// `serbox bash [--cwd DIR] [--stdin] [--] CMD...`: run a command on the host
/// that serves a shared directory, starting in that directory. The command runs
/// as the daemon's user, so this is a shell on the server, not a sandbox.
pub async fn cmd_bash(args : Args) -> Unit {
  let host = share_host("bash")
  let command : Array[String] = []
  if args.rest.length() > 0 {
    for arg in args.rest {
      command.push(arg)
    }
  } else {
    for arg in args.positional {
      command.push(arg)
    }
  }
  let argv = bash_argv(command)
  let wants_stdin = command.length() == 0 || args.flag("stdin")
  let fields : Map[String, @json.Json] = Map([])
  fields.set("op", @json.Json::string("cmd"))
  fields.set(
    "argv",
    @json.Json::array(argv.map(fn(arg) { @json.Json::string(arg) })),
  )
  fields.set("stdin", @json.Json::boolean(wants_stdin))
  match args.value("cwd") {
    Some(dir) => fields.set("cwd", @json.Json::string(dir))
    None => ()
  }
  let conn = share_connect(host)
  defer conn.close()
  conn.write(@json.Json::object(fields).stringify() + "\n") catch {
    _ =>
      raise CliError::Failed(
        1,
        "the daemon for '\{host.name}' closed the connection",
      )
  } // `--json` collects the output instead of streaming it, the way `exec` does.
  let wants_json = json_requested() && command.length() > 0
  let code : ExitBox = { code: 1, message: "", }
  let collected : ShareCollected = { stdout: "", stderr: "", }
  let pump : StdinPump = { done: false, }
  @async.with_task_group(async fn(group) {
    if wants_stdin {
      group.spawn_bg(async fn() { pump_stdin_to_remote(conn, pump) })
    } else {
      // The command should never wait for input it will not get.
      conn.write("{\"eof\":true}\n") catch {
        _ => ()
      }
    }
    if wants_json {
      share_read_collected(conn, code, collected)
    } else {
      read_remote_frames(conn, code)
    }
    pump.done = true
  })
  if code.message.length() > 0 {
    raise CliError::Failed(1, share_error_hint(code.message))
  }
  if wants_json {
    let _ = json_only(
      @json.Json::object(
        Map([
          ("stdout", @json.Json::string(collected.stdout)),
          ("stderr", @json.Json::string(collected.stderr)),
          ("exitCode", @json.Json::number(code.code.to_double())),
        ]),
      ),
    )
  }
  serbox_exit(code.code)
}

///|
/// What a path is, according to the daemon: `"file"`, `"dir"`, `"link"`, or
/// `"other"` when it is not there.
async fn share_stat_on(
  conn : @socket.Tcp,
  path : String,
  host : String,
) -> String {
  share_send_request(conn, "stat", path, host)
  let result = share_read(conn, ShareSink::Discard)
  share_checked(result)
  match result.value {
    Some(@json.Json::Object(fields)) => share_field(fields, "kind")
    _ => ""
  }
}

///|
/// One directory's entries as `(name, kind)` pairs, in name order.
async fn share_entries_on(
  conn : @socket.Tcp,
  path : String,
  host : String,
) -> Array[(String, String)] {
  share_send_request(conn, "list", path, host)
  let result = share_read(conn, ShareSink::Discard)
  share_checked(result)
  let entries : Array[(String, String)] = []
  let frame = match result.value {
    Some(value) => value
    None => @json.Json::object(Map([]))
  }
  match frame {
    @json.Json::Object(fields) =>
      match fields.get("entries") {
        Some(@json.Json::Array(items)) =>
          for item in items {
            match item {
              @json.Json::Object(entry) =>
                entries.push(
                  (share_field(entry, "name"), share_field(entry, "kind")),
                )
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  entries
}

///|
/// Create a directory inside the shared directory, parents included.
async fn share_mkdir_on(
  conn : @socket.Tcp,
  path : String,
  host : String,
) -> Unit {
  share_send_request(conn, "mkdir", path, host)
  share_checked(share_read(conn, ShareSink::Discard))
}

///|
/// Files and empty directories under `root`, as paths relative to it. Links are
/// skipped: copying them would either duplicate their target or point somewhere
/// the other side cannot follow.
async fn share_local_tree(root : String) -> (Array[String], Array[String]) {
  let files : Array[String] = []
  let dirs : Array[String] = []
  share_walk_local(root, "", files, dirs)
  (files, dirs)
}

///|
async fn share_walk_local(
  base : String,
  rel : String,
  files : Array[String],
  dirs : Array[String],
) -> Unit {
  let dir = if rel.length() == 0 { base } else { path_join(base, rel) }
  let names = @fs.readdir(dir, include_hidden=true, sort=true) catch {
    _ => raise CliError::Failed(1, "cannot read '\{dir}'")
  }
  names.sort_by(share_name_cmp)
  for name in names {
    let child_rel = if rel.length() == 0 { name } else { path_join(rel, name) }
    let full = path_join(dir, name)
    let kind = @fs.kind(full, follow_symlink=false) catch {
      _ => @fs.FileKind::Unknown
    }
    match kind {
      @fs.FileKind::Directory => {
        // Parents are pushed before their contents, so creating them in order
        // is enough, and a directory with nothing copyable in it is not lost.
        dirs.push(child_rel)
        share_walk_local(base, child_rel, files, dirs)
      }
      @fs.FileKind::Regular => files.push(child_rel)
      _ => ()
    }
  }
}

///|
/// How much a tree transfer copied.
priv struct ShareCounts {
  mut files : Int32
  mut dirs : Int32
}

///|
/// Copy a local file or directory tree into the shared directory.
async fn share_upload(
  conn : @socket.Tcp,
  from : String,
  remote : String,
  host : String,
) -> ShareCounts {
  let counts : ShareCounts = { files: 0, dirs: 0, }
  let kind = @fs.kind(from, follow_symlink=true) catch {
    _ => @fs.FileKind::Unknown
  }
  match kind {
    @fs.FileKind::Regular => {
      share_store_on(conn, from, remote, host)
      counts.files = 1
    }
    @fs.FileKind::Directory => {
      let (files, dirs) = share_local_tree(from)
      share_mkdir_on(conn, remote, host)
      counts.dirs = 1
      for dir in dirs {
        share_mkdir_on(conn, path_join(remote, dir), host)
        counts.dirs = counts.dirs + 1
      }
      for file in files {
        share_store_on(
          conn,
          path_join(from, file),
          path_join(remote, file),
          host,
        )
        counts.files = counts.files + 1
      }
    }
    _ => raise CliError::Failed(4, "not a file or directory: '\{from}'")
  }
  counts
}

///|
/// Copy a remote file or directory tree into `at`.
async fn share_download(
  conn : @socket.Tcp,
  remote : String,
  at : String,
  host : String,
) -> ShareCounts {
  let counts : ShareCounts = { files: 0, dirs: 0, }
  let kind = share_stat_on(conn, remote, host)
  if kind == "file" {
    share_fetch_on(conn, remote, at, host)
    counts.files = 1
    return counts
  }
  if kind != "dir" {
    raise CliError::Failed(4, "no such file or directory: '\{remote}'")
  }
  @fs.mkdir(at, recursive=true, allow_exist=true) catch {
    _ => raise CliError::Failed(1, "cannot create '\{at}'")
  }
  counts.dirs = 1
  // Breadth first over (remote, local) pairs: a queue keeps this a loop.
  let queue : Array[(String, String)] = [(remote, at)]
  let mut i = 0
  while i < queue.length() {
    let (rem, dir_at) = queue[i]
    i = i + 1
    let entries = share_entries_on(conn, rem, host)
    for entry in entries {
      let (name, entry_kind) = entry
      let child_at = path_join(dir_at, name)
      if entry_kind == "dir" {
        @fs.mkdir(child_at, recursive=true, allow_exist=true) catch {
          _ => raise CliError::Failed(1, "cannot create '\{child_at}'")
        }
        counts.dirs = counts.dirs + 1
        queue.push((path_join(rem, name), child_at))
      } else if entry_kind == "file" {
        share_fetch_on(conn, path_join(rem, name), child_at, host)
        counts.files = counts.files + 1
      }
    }
  }
  counts
}

///|
/// `serbox share push LOCAL... REMOTE`: upload files and directory trees over
/// one connection.
async fn share_push(
  host : HostRecord,
  sources : Array[String],
  remote : String,
) -> Unit {
  let conn = share_connect(host)
  defer conn.close()
  let counts : ShareCounts = { files: 0, dirs: 0, }
  let mut into = remote
  if sources.length() == 1 {
    // `push ./dist /logs` with `/logs` already there means "into /logs", the
    // way `cp` and `scp` read it.
    into = match share_stat_on(conn, remote, host.name) {
      "dir" => path_join(remote, path_basename(sources[0]))
      _ => remote
    }
    let done = share_upload(conn, sources[0], into, host.name)
    counts.files = done.files
    counts.dirs = done.dirs
  } else {
    share_mkdir_on(conn, remote, host.name)
    counts.dirs = 1
    for source in sources {
      let target = path_join(remote, path_basename(source))
      let done = share_upload(conn, source, target, host.name)
      counts.files = counts.files + done.files
      counts.dirs = counts.dirs + done.dirs
    }
  }
  if json_only(
      @json.Json::object(
        Map([
          ("action", @json.Json::string("push")),
          ("files", @json.Json::number(counts.files.to_double())),
          ("dirs", @json.Json::number(counts.dirs.to_double())),
          ("remote", @json.Json::string(into)),
        ]),
      ),
    ) {
    return
  }
  line(
    "pushed \{counts.files} file(s) and \{counts.dirs} dir(s) -> \{host.name}:\{into}",
  )
}

///|
/// `serbox share pull REMOTE [LOCAL]`: download a file or directory tree over
/// one connection.
async fn share_pull(host : HostRecord, remote : String, at : String) -> Unit {
  // An existing directory is somewhere to put the download, as with `get`.
  let at = if host_path_is_dir(at) {
    path_join(at, path_basename(remote))
  } else {
    at
  }
  let conn = share_connect(host)
  defer conn.close()
  let counts = share_download(conn, remote, at, host.name)
  if json_only(
      @json.Json::object(
        Map([
          ("action", @json.Json::string("pull")),
          ("files", @json.Json::number(counts.files.to_double())),
          ("dirs", @json.Json::number(counts.dirs.to_double())),
          ("local", @json.Json::string(at)),
        ]),
      ),
    ) {
    return
  }
  line("pulled \{counts.files} file(s) and \{counts.dirs} dir(s) -> \{at}")
}
