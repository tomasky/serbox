// Whitebox tests: helpers that are private on purpose, checked where they live.

///|
test "a timed-out command is reported as 124" {
  // `timeout` sends TERM (143) or KILL (137); everything that scripts check
  // against should see instabox's 124.
  assert_eq(normalize_timeout_code(143, Some(5L)), 124)
  assert_eq(normalize_timeout_code(137, Some(5L)), 124)
  assert_eq(normalize_timeout_code(124, Some(5L)), 124)
  // Without --timeout those codes are the command's own exit status.
  assert_eq(normalize_timeout_code(143, None), 143)
  assert_eq(normalize_timeout_code(7, Some(5L)), 7)
  assert_eq(normalize_timeout_code(0, None), 0)
}

///|
test "container and snapshot names are namespaced" {
  assert_eq(container_name("dev"), "serbox-dev")
  assert_eq(snapshot_image("ready"), "serbox-snap-ready:latest")
  // A box called `box-x` must not collide with instabox's own naming.
  assert_eq(container_name("box-x"), "serbox-box-x")
}

///|
test "box templates are pinned to a digest-free tag" {
  for name in template_names {
    let image = template_image(name).unwrap()
    assert_true(image.contains(":"))
    assert_true(!image.contains(":latest"))
  }
  assert_eq(template_image("agent"), Some("docker.io/library/node:22-bookworm"))
}

///|
test "default box config is inert until setup runs" {
  let config = new_box_config("dev", "default", "debian:bookworm-slim")
  assert_eq(config.auto_suspend_secs, 1800L)
  assert_eq(config.max_run_secs, 0L)
  assert_eq(config.delete_at, 0L)
  assert_eq(config.setup_exit, -1)
  assert_eq(config.shell, "bash")
  assert_true(config.env.length() == 0)
}

///|
test "copy rules follow cp" {
  // `box:/dir` and `box:/dir/.` differ: the first copies the directory,
  // the second copies its contents.
  assert_true(copies_contents("/data/x/."))
  assert_true(!copies_contents("/data/x"))
  assert_eq(trim_trailing_slash("/data/x/"), "/data/x")
  assert_eq(trim_trailing_slash("/"), "/")
  assert_eq(trim_trailing_slash("/data/x"), "/data/x")
}

///|
test "a paused box is not usable without waking" {
  // The rule itself is checked through the pure display state; this keeps the
  // pairing between `paused_by` and the two visible states honest.
  assert_eq(display_state("paused", "auto"), "auto-paused")
  assert_eq(display_state("paused", ""), "paused")
}

///|
test "remote routing skips client-side global flags" {
  let argv : Array[String] = ["--json", "--no-color", "push", "dev", "./x"]
  assert_eq(command_index(argv), 2)
  let plain : Array[String] = ["ls"]
  assert_eq(command_index(plain), 0)
}

///|
test "secret values containing a line break are rejected" {
  assert_true(secret_value_has_newline("a\nb"))
  assert_true(secret_value_has_newline("a\rb"))
  assert_false(secret_value_has_newline("a b"))
  assert_false(secret_value_has_newline(""))
}

///|
test "short image names are distinguished from registry references" {
  assert_false(image_has_registry("alpine"))
  assert_false(image_has_registry("alpine:3.20"))
  assert_false(image_has_registry("library/alpine"))
  assert_true(image_has_registry("docker.io/library/alpine"))
  assert_true(image_has_registry("ghcr.io/owner/image:tag"))
  assert_true(image_has_registry("localhost:5000/image"))
}

///|
test "ssh targets cannot be mistaken for ssh options" {
  assert_true(valid_ssh_target("me@server.example.com"))
  assert_true(valid_ssh_target("root@10.0.0.2"))
  assert_false(valid_ssh_target(""))
  assert_false(valid_ssh_target("-"))
  assert_false(valid_ssh_target("-oProxyCommand=sh"))
  assert_false(valid_ssh_target("me@host with space"))
  assert_false(valid_ssh_target("me@host\n-oProxyCommand=sh"))
}

///|
test "put treats an existing directory as a destination" {
  // `put ./app.log /logs` with /logs already a directory must not try to
  // replace the directory; `get` has always read the target the same way.
  assert_eq(share_put_target("/logs", "./app.log", true), "/logs/app.log")
  assert_eq(share_put_target("/logs/", "./app.log", false), "/logs/app.log")
  assert_eq(
    share_put_target("/logs/app.log", "./app.log", false),
    "/logs/app.log",
  )
}

///|
async test "a daemon that stays quiet is not waited on forever" {
  let addr = @socket.Addr::parse("127.0.0.1:0") catch {
    _ => abort("cannot build a loopback address")
  }
  // Nothing accepts, so the connection sits in the backlog and no byte ever
  // arrives: the read must give up and report the silence, not hang.
  let server = @socket.TcpServer(addr, reuse_addr=true)
  let conn = @socket.Tcp::connect(server.addr)
  let (line, quiet) = share_read_line(conn, 100)
  assert_true(quiet)
  assert_eq(line, None)
  conn.close()
  server.close()
}

///|
test "shell single quoting keeps values literal" {
  assert_eq(shell_single_quote("plain"), "'plain'")
  assert_eq(shell_single_quote("a b"), "'a b'")
  assert_eq(shell_single_quote("it's"), "'it'\\''s'")
  assert_eq(shell_single_quote("$HOME `id`"), "'$HOME `id`'")
}
