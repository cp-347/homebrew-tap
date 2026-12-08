#!/bin/bash
# vpn-proxy.sh — keep CLI tools (Claude Code, npm, curl, git…) online whether the VPN is on or off.
#
# Problem: a process reads HTTP(S)_PROXY once, at launch. Started with the VPN on, it keeps the corporate
# proxy and loses the network when the VPN goes off; started with the VPN off, it goes direct and is blocked
# once the VPN comes up. Re-sourcing a file never fixes an already running process.
#
# Fix: a tiny local proxy on 127.0.0.1:3128 that decides per connection — through the corporate proxy when
# it answers, direct otherwise. Every shell points at 127.0.0.1:3128 for good, so the environment never
# has to change again.
#
# Usage:
#   ./vpn-proxy.sh install     install + start (LaunchAgent, runs at login), add the block to ~/.zshrc
#                              and save the settings; rerun it to apply new settings
#   ./vpn-proxy.sh status      is it running, which route is used right now
#   ./vpn-proxy.sh test        call the test URL through the local proxy
#   ./vpn-proxy.sh uninstall   stop, remove the LaunchAgent and the ~/.zshrc block
#   ./vpn-proxy.sh on | off    start | stop the proxy and add | remove the ~/.zshrc block
#   ./vpn-proxy.sh vpn on      connect Cisco Secure Client through its window (SSO stays interactive)
#   ./vpn-proxy.sh vpn off     disconnect it (CLI)
#   ./vpn-proxy.sh vpn status  Cisco state (also: vpn stats, vpn hosts)
#   ./vpn-proxy.sh help        show this help (also -h, --help)
#
# Settings: saved by install in ~/.config/vpn-proxy/settings; an environment variable overrides the saved value.
#   VPN_PROXY_UPSTREAM   corporate proxy host:port   (required on first install)
#   VPN_PROXY_PORT       local port                  (default 3128)
#   VPN_PROXY_NO_PROXY   hosts that bypass the proxy (default localhost,127.0.0.1,::1,0.0.0.0,.local)
#   VPN_PROXY_TEST_URL   URL used by `test`          (default https://www.apple.com)
#
# Requirements: macOS, zsh, /usr/bin/python3 (Xcode Command Line Tools). No other dependency.
# After install: open a new terminal and restart the CLI tools that were already running.

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
  echo 'Do not run with sudo: everything is installed for your own user (LaunchAgent, ~/.zshrc).' >&2
  exit 1
fi

SETTINGS_FILE="$HOME/.config/vpn-proxy/settings"
UPSTREAM='' PORT='' NO_PROXY_LIST='' TEST_URL=''
# shellcheck source=/dev/null
[ -f "$SETTINGS_FILE" ] && . "$SETTINGS_FILE"
# Environment first, then the saved settings, then neutral defaults
UPSTREAM="${VPN_PROXY_UPSTREAM:-$UPSTREAM}"
PORT="${VPN_PROXY_PORT:-${PORT:-3128}}"
NO_PROXY_LIST="${VPN_PROXY_NO_PROXY:-${NO_PROXY_LIST:-localhost,127.0.0.1,::1,0.0.0.0,.local}}"
TEST_URL="${VPN_PROXY_TEST_URL:-${TEST_URL:-https://www.apple.com}}"

LABEL='local.vpn-proxy'
APP_DIR="$HOME/.local/share/vpn-proxy"
PY_FILE="$APP_DIR/vpn_proxy.py"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG_FILE="$HOME/Library/Logs/vpn-proxy.log"
RC_FILE="$HOME/.zshrc"
MARK_BEGIN='# >>> vpn-proxy >>>'
MARK_END='# <<< vpn-proxy <<<'
PYTHON='/usr/bin/python3'
CISCO_VPN="${CISCO_VPN_BIN:-/opt/cisco/secureclient/bin/vpn}"
CISCO_APP='/Applications/Cisco/Cisco Secure Client.app'
CISCO_BUNDLE='com.cisco.secureclient.gui'
CISCO_GUI_PATTERN='^/Applications/Cisco/Cisco Secure Client\.app/Contents/MacOS/Cisco Secure Client($| )'

write_python() {
  mkdir -p "$APP_DIR"
  cat > "$PY_FILE" << 'PYEOF'
# Local HTTP proxy: forwards through the corporate proxy when reachable, goes direct otherwise.
import os
import resource
import selectors
import shutil
import socket
import socketserver
import threading
import time
from urllib.parse import urlsplit

LISTEN_PORT = int(os.environ['VPN_PROXY_PORT'])
UP_HOST, UP_PORT = os.environ['VPN_PROXY_UPSTREAM'].rsplit(':', 1)
UP_PORT = int(UP_PORT)
UPSTREAM_TIMEOUT = 2.0
DIRECT_TIMEOUT = 10.0
HEADER_TIMEOUT = 30.0
IDLE_TIMEOUT = 300.0
RETRY_UPSTREAM_AFTER = 5.0
LOG_SAME_FAILURE_EVERY = 60.0
MAX_HEADER = 65536
BUFSIZE = 65536
BAD_GATEWAY = b'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
LOG_FILE = os.environ.get('VPN_PROXY_LOG')
LOG_ROTATE_EVERY = 7 * 86400
LOG_CHECK_EVERY = 3600.0

state_lock = threading.Lock()
log_lock = threading.Lock()
next_log_check = 0.0
upstream_down_until = 0.0
current_route = None
last_failure_log = {}
tunnels = {}  # remote socket -> route it was opened on


def rotate_log_weekly():
    # launchd holds the log open in append mode: copy it to .1, then empty it in place. The previous week
    # stays readable in .1, and the log never holds more than a week. The .1 date marks the last rotation.
    global next_log_check
    now = time.monotonic()
    if not LOG_FILE or now < next_log_check:
        return
    next_log_check = now + LOG_CHECK_EVERY
    try:
        last = os.stat(LOG_FILE + '.1').st_mtime if os.path.exists(LOG_FILE + '.1') else os.stat(LOG_FILE).st_birthtime
        if time.time() - last < LOG_ROTATE_EVERY:
            return
        shutil.copyfile(LOG_FILE, LOG_FILE + '.1')
        os.truncate(LOG_FILE, 0)
    except OSError:
        return
    if current_route:  # the plugin reads the route from the log: keep it there
        print(time.strftime('%Y-%m-%d %H:%M:%S'), 'route -> ' + current_route, flush=True)


def log(msg):
    with log_lock:
        rotate_log_weekly()
        print(time.strftime('%Y-%m-%d %H:%M:%S'), msg, flush=True)


def set_route(route):
    global current_route
    with state_lock:
        if route == current_route:
            return
        current_route = route
        stale = [s for s, r in tunnels.items() if r != route]
    log('route -> ' + route)
    # A VPN switch silently kills the tunnels of the old route: the client would wait minutes for an answer.
    # Cutting them gives it an immediate end of stream, and it reconnects through the new route.
    for s in stale:
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def log_failure(target, err):
    # One line per host per minute: a dead route otherwise writes thousands of identical lines.
    host = target.rsplit(':', 1)[0] if '//' not in target else (urlsplit(target).hostname or target)
    now = time.monotonic()
    with state_lock:
        if now - last_failure_log.get(host, -LOG_SAME_FAILURE_EVERY) < LOG_SAME_FAILURE_EVERY:
            return
        last_failure_log[host] = now
    log('direct connect failed: %s (%s)' % (target, err))


def open_upstream(force=False):
    # Socket to the corporate proxy, or None when it is unreachable (VPN off, or still coming up).
    global upstream_down_until
    with state_lock:
        if not force and time.monotonic() < upstream_down_until:
            return None
    try:
        sock = socket.create_connection((UP_HOST, UP_PORT), timeout=UPSTREAM_TIMEOUT)
    except OSError:
        with state_lock:
            upstream_down_until = time.monotonic() + RETRY_UPSTREAM_AFTER
        # No set_route('direct') here: a slow corporate proxy is not a VPN switch. The route only becomes
        # direct once a direct connection succeeds, otherwise healthy upstream tunnels would be cut.
        return None
    sock.settimeout(None)
    set_route('upstream %s:%d' % (UP_HOST, UP_PORT))
    return sock


def close_quietly(*socks):
    for s in socks:
        try:
            s.close()
        except OSError:
            pass


def send_quietly(sock, data):
    # The client may already be gone: nothing left to tell it.
    try:
        sock.sendall(data)
    except OSError:
        pass


def pipe(a, b, route):
    # selectors (kqueue) rather than select(): select() fails on descriptors above 1024.
    peer = {a: b, b: a}
    with state_lock:
        tunnels[b] = route
    with selectors.DefaultSelector() as sel:
        sel.register(a, selectors.EVENT_READ)
        sel.register(b, selectors.EVENT_READ)
        try:
            while True:
                events = sel.select(IDLE_TIMEOUT)
                if not events:
                    return
                for key, _ in events:
                    data = key.fileobj.recv(BUFSIZE)
                    if not data:
                        return
                    peer[key.fileobj].sendall(data)
        except OSError:
            return
        finally:
            with state_lock:
                tunnels.pop(b, None)
            close_quietly(a, b)


def rewrite_for_direct(head, path):
    # Absolute-form request line -> origin-form, and no keep-alive (next request may target another host).
    lines = head.split(b'\r\n')
    method, _, version = lines[0].split(b' ', 2)
    kept = [l for l in lines[1:] if l and not l.lower().startswith((b'proxy-connection:', b'connection:'))]
    out = [method + b' ' + path.encode() + b' ' + version] + kept + [b'Connection: close', b'', b'']
    return b'\r\n'.join(out)


def read_head(client):
    # Request head and whatever body bytes came with it, or None on a malformed or silent client.
    client.settimeout(HEADER_TIMEOUT)
    buf = b''
    try:
        while b'\r\n\r\n' not in buf:
            chunk = client.recv(8192)
            if not chunk or len(buf) > MAX_HEADER:
                return None
            buf += chunk
    except OSError:
        return None
    client.settimeout(None)
    return buf


def open_direct(method, target, head, rest, client):
    # Connects to the origin server itself; returns the socket, ready to pipe.
    if method == 'CONNECT':
        url = urlsplit('//' + target)
        remote = socket.create_connection((url.hostname, url.port or 443), timeout=DIRECT_TIMEOUT)
        remote.settimeout(None)
        client.sendall(b'HTTP/1.1 200 Connection established\r\n\r\n')
        if rest:
            remote.sendall(rest)
        return remote
    url = urlsplit(target)
    path = (url.path or '/') + ('?' + url.query if url.query else '')
    remote = socket.create_connection((url.hostname, url.port or 80), timeout=DIRECT_TIMEOUT)
    remote.settimeout(None)
    remote.sendall(rewrite_for_direct(head, path) + rest)
    return remote


def forward_upstream(upstream, buf, client):
    try:
        upstream.sendall(buf)
    except OSError:
        close_quietly(upstream)
        send_quietly(client, BAD_GATEWAY)
        close_quietly(client)
        return
    pipe(client, upstream, 'upstream %s:%d' % (UP_HOST, UP_PORT))


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        buf = read_head(client)
        if buf is None:
            close_quietly(client)
            return
        head, _, rest = buf.partition(b'\r\n\r\n')
        try:
            method, target, _ = head.split(b'\r\n', 1)[0].decode('latin-1').split(' ', 2)
        except ValueError:
            close_quietly(client)
            return
        method = method.upper()

        upstream = open_upstream()
        if upstream is not None:
            forward_upstream(upstream, buf, client)
            return

        try:
            remote = open_direct(method, target, head + b'\r\n\r\n', rest, client)
        except OSError as err:
            # A public name that no longer resolves means the VPN just came up: the corporate
            # proxy may answer now, no need to wait for the retry delay.
            upstream = open_upstream(force=isinstance(err, socket.gaierror))
            if upstream is not None:
                forward_upstream(upstream, buf, client)
                return
            log_failure(target, err)
            send_quietly(client, BAD_GATEWAY)
            close_quietly(client)
            return
        set_route('direct')
        pipe(client, remote, 'direct')


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == '__main__':
    # launchd starts agents with 256 open files: two sockets per connection run out under load (Errno 24).
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (max(soft, min(hard, 8192)), hard))
    log('listening on 127.0.0.1:%d, upstream %s:%d' % (LISTEN_PORT, UP_HOST, UP_PORT))
    Server(('127.0.0.1', LISTEN_PORT), Handler).serve_forever()
PYEOF
}

write_plist() {
  mkdir -p "$(dirname "$PLIST")" "$(dirname "$LOG_FILE")"
  cat > "$PLIST" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$PYTHON</string><string>-u</string><string>$PY_FILE</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>VPN_PROXY_UPSTREAM</key><string>$UPSTREAM</string>
    <key>VPN_PROXY_PORT</key><string>$PORT</string>
    <key>VPN_PROXY_LOG</key><string>$LOG_FILE</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$LOG_FILE</string>
  <key>StandardErrorPath</key><string>$LOG_FILE</string>
</dict>
</plist>
EOF
}

remove_rc_block() {
  [ -f "$RC_FILE" ] && sed -i '' "/^$MARK_BEGIN\$/,/^$MARK_END\$/d" "$RC_FILE"
  return 0
}

add_rc_block() {
  # Always appended last, so it wins over any proxy exported earlier in ~/.zshrc.
  remove_rc_block
  cat >> "$RC_FILE" << EOF
$MARK_BEGIN
# Local proxy that follows the VPN state — managed by vpn-proxy.sh, do not edit by hand
export HTTP_PROXY='http://127.0.0.1:$PORT'
export HTTPS_PROXY="\$HTTP_PROXY" http_proxy="\$HTTP_PROXY" https_proxy="\$HTTP_PROXY"
export NO_PROXY='$NO_PROXY_LIST'
export no_proxy="\$NO_PROXY"
$MARK_END
EOF
}

stop_agent() {
  launchctl bootout "gui/$(id -u)/$LABEL" 2> /dev/null || true
}

cmd_test() {
  local code
  code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -x "http://127.0.0.1:$PORT" "$TEST_URL" || true)
  # Any HTTP status (405/401…) means the site was reached; 000 means it was not.
  if [ "$code" != '000' ] && [ -n "$code" ]; then
    echo "OK   $TEST_URL reached through 127.0.0.1:$PORT (HTTP $code)"
  else
    echo "FAIL $TEST_URL unreachable through 127.0.0.1:$PORT — see $LOG_FILE"
    return 1
  fi
}

cmd_status() {
  if launchctl print "gui/$(id -u)/$LABEL" > /dev/null 2>&1; then
    echo "agent   : loaded ($LABEL)"
  else
    echo "agent   : not loaded"
  fi
  # Same rule as the proxy: corporate proxy when it answers, direct otherwise
  if nc -z -G 2 "${UPSTREAM%:*}" "${UPSTREAM##*:}" > /dev/null 2>&1; then
    echo "route   : upstream $UPSTREAM (VPN on)"
  else
    echo 'route   : direct (VPN off)'
  fi
  echo "shell   : HTTPS_PROXY=${HTTPS_PROXY:-<unset>}"
  cmd_test || true
}

python_ready() {
  # Check the tools first: without them /usr/bin/python3 is a stub that pops an install dialog on each call
  xcode-select -p > /dev/null 2>&1 && "$PYTHON" -c 'import sys' > /dev/null 2>&1
}

ensure_python() {
  python_ready && return 0
  echo "python3 is not available: it comes with Apple's Command Line Tools (free, ~1 GB, also provides git)."
  if [ ! -t 0 ]; then
    echo 'Install them with `xcode-select --install`, then rerun this command.'
    exit 1
  fi
  local answer
  read -r -p 'Install them now? [Y/n] ' answer
  case "$answer" in
    '' | [yYoO]*) ;;
    *)
      echo 'Cancelled. Install them later with `xcode-select --install`, then rerun this command.'
      exit 1
      ;;
  esac
  xcode-select --install > /dev/null 2>&1 || true
  echo 'Follow the macOS installer window. Waiting for the installation to finish (Ctrl-C to stop)…'
  local waited=0
  until python_ready; do
    sleep 10
    waited=$((waited + 10))
    if [ "$waited" -ge 3600 ]; then
      echo 'Still not installed after 1 hour — rerun this command once the installer is done.'
      exit 1
    fi
  done
  echo 'python3 ready.'
}

write_settings() {
  mkdir -p "$(dirname "$SETTINGS_FILE")"
  printf "UPSTREAM='%s'\nPORT='%s'\nNO_PROXY_LIST='%s'\nTEST_URL='%s'\n" \
    "$UPSTREAM" "$PORT" "$NO_PROXY_LIST" "$TEST_URL" > "$SETTINGS_FILE"
}

cmd_install() {
  if ! [[ "$UPSTREAM" =~ ^[A-Za-z0-9.-]+:[0-9]+$ ]]; then
    echo 'Set the corporate proxy first (host:port): VPN_PROXY_UPSTREAM=proxy.example.com:8080 vpn-proxy.sh install'
    exit 1
  fi
  if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [[ "$NO_PROXY_LIST$TEST_URL" == *"'"* ]]; then
    echo 'Invalid settings: the port must be a number, and no value may contain a single quote.'
    exit 1
  fi
  ensure_python
  if lsof -iTCP:"$PORT" -sTCP:LISTEN > /dev/null 2>&1 && ! launchctl print "gui/$(id -u)/$LABEL" > /dev/null 2>&1; then
    echo "Port $PORT already used by another program — rerun with VPN_PROXY_PORT=<free port>"
    exit 1
  fi
  stop_agent
  write_python
  write_plist
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  add_rc_block
  write_settings
  sleep 1
  echo "Installed. Upstream: $UPSTREAM · local: 127.0.0.1:$PORT · log: $LOG_FILE"
  cmd_test || true
  echo
  echo 'Next: open a new terminal (or `source ~/.zshrc`) and restart CLI tools already running (claude, IDE…).'
}

# The plugin switch: the ~/.zshrc block follows the proxy, so new shells never point at a stopped port
cmd_on() {
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2> /dev/null || true
  add_rc_block
}

cmd_off() {
  stop_agent
  remove_rc_block
}

cmd_uninstall() {
  stop_agent
  rm -f "$PLIST"
  rm -rf "$APP_DIR"
  remove_rc_block
  echo 'Uninstalled. Open a new terminal to drop the proxy variables.'
}

cisco_connected() {
  local state
  state=$("$CISCO_VPN" state 2>&1 || true)
  [[ "$state" == *'state: Connecté'* || "$state" == *'state: Connected'* ]]
}

cisco_gui_running() {
  pgrep -f "$CISCO_GUI_PATTERN" > /dev/null 2>&1
}

cisco_restart_gui() {
  # A window opened while the CLI owned the VPN stays half-working: restarting it renegotiates with vpnagentd.
  cisco_gui_running || return 0
  osascript -e "tell application id \"$CISCO_BUNDLE\" to quit" > /dev/null 2>&1 || true
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    cisco_gui_running || { sleep 0.5; return 0; }
    sleep 0.2
  done
  pkill -TERM -f "$CISCO_GUI_PATTERN" > /dev/null 2>&1 || true
  for i in 1 2 3 4 5 6 7 8 9 10; do
    cisco_gui_running || { sleep 0.5; return 0; }
    sleep 0.2
  done
  echo 'Could not restart the Cisco Secure Client window.' >&2
  return 1
}

cisco_connect() {
  # The CLI cannot connect: it is refused while the window is open, and the profile needs a SAML/SSO login it
  # cannot show. So the window's own button is clicked (needs Accessibility for the calling app).
  [ -d "$CISCO_APP" ] || { echo "Cisco Secure Client not found: $CISCO_APP" >&2; return 127; }
  # Without Accessibility the click is refused anyway: fail before restarting Cisco's window for nothing
  if [ "$(osascript -e 'tell application "System Events" to UI elements enabled' 2> /dev/null)" != 'true' ]; then
    echo 'Accessibility not allowed: add the calling app (Mac Control, Terminal…) in' >&2
    echo 'System Settings > Privacy & Security > Accessibility' >&2
    return 1
  fi
  cisco_restart_gui || return $?
  open "$CISCO_APP"
  osascript - "$CISCO_BUNDLE" 'Se connecter' 'Connect' 'Reconnecter' 'Reconnect' << 'APPLESCRIPT' || {
on run argv
  set bundleId to item 1 of argv
  set buttonTitles to items 2 thru -1 of argv
  tell application id bundleId to activate
  tell application "System Events"
    if UI elements enabled is false then error "ACCESSIBILITY_DISABLED"
    repeat 30 times
      if exists process "Cisco Secure Client" then exit repeat
      delay 0.2
    end repeat
    tell process "Cisco Secure Client"
      set frontmost to true
      repeat 30 times
        if exists front window then exit repeat
        delay 0.2
      end repeat
      if not (exists front window) then error "CISCO_WINDOW_NOT_FOUND"
      -- By index: `repeat with x in` yields references whose properties cannot be read. The restarted window
      -- draws its buttons a moment after it appears, so look again for a few seconds.
      repeat 30 times
        set uiItems to entire contents of front window
        repeat with i from 1 to count of uiItems
          set uiItem to item i of uiItems
          try
            if (role of uiItem as text) is "AXButton" and (name of uiItem as text) is in buttonTitles then
              set clicked to name of uiItem as text
              click uiItem
              -- Hide the main window once clicked; the SSO page opens in Cisco's separate browser process
              delay 0.5
              set visible to false
              return "Cisco: " & clicked
            end if
          end try
        end repeat
        delay 0.2
      end repeat
    end tell
  end tell
  error "CISCO_BUTTON_NOT_FOUND"
end run
APPLESCRIPT
    echo "Could not click Cisco's Connect button (Accessibility was checked above)" >&2
    return 1
  }
}

cmd_vpn() {
  [ -x "$CISCO_VPN" ] || { echo "Cisco Secure Client CLI not found: $CISCO_VPN" >&2; exit 127; }
  case "${1:-status}" in
    on | connect)
      if cisco_connected; then echo 'VPN already connected.'; else cisco_connect; fi
      ;;
    off | disconnect) "$CISCO_VPN" disconnect ;;
    status) "$CISCO_VPN" state ;;
    stats | hosts) "$CISCO_VPN" "$1" ;;
    *)
      echo "Unknown vpn command: $1 (on, off, status, stats, hosts)" >&2
      exit 1
      ;;
  esac
}

usage() {
  # The header comment, up to the first line of code
  sed -n '2,/^[^#]/p' "$0" | sed '$d' | cut -c3-
}

case "${1:-}" in
  install) cmd_install ;;
  uninstall) cmd_uninstall ;;
  on) cmd_on ;;
  off) cmd_off ;;
  status) cmd_status ;;
  test) cmd_test ;;
  vpn) cmd_vpn "${2:-status}" ;;
  help | -h | --help) usage ;;
  *)
    [ -n "${1:-}" ] && echo "Unknown command: $1" >&2
    usage >&2
    exit 1
    ;;
esac
