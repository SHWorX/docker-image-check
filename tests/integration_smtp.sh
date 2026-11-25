#!/usr/bin/env bash
#
# Integration test of email delivery (Stage 8) against REAL curl.
#
# The unit tests use a mock curl. This script starts a throwaway SMTP server on
# 127.0.0.1 (Python standard library only; self-signed certificate) that speaks
# STARTTLS, implicit TLS and plain SMTP with AUTH PLAIN/LOGIN, and drives the
# checker's real email code against it with the real curl. Nothing leaves the
# machine. Needs: bash, curl (7.58 or newer), openssl, python3.
#
# Usage: tests/integration_smtp.sh

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$HERE/../docker-image-check.sh

for tool in curl openssl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "integration test: $tool is required" >&2; exit 2; }
done

TMP=$(mktemp -d)
SERVER_PID=""
cleanup() {
  [[ -z $SERVER_PID ]] || kill "$SERVER_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
mkdir -p "$TMP/work" "$TMP/home"

# The email code needs no jq, but sourcing the script is fine without it.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 1 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null ||
  { echo "integration test: cannot create a certificate" >&2; exit 2; }

# --- throwaway SMTP server ---------------------------------------------------------------

cat >"$TMP/server.py" <<'PYEOF'
import base64, json, socket, ssl, sys, threading, time

cert, key, logfile = sys.argv[1], sys.argv[2], sys.argv[3]
ports = json.loads(sys.argv[4])
USER, PASS = "mailer", 'S3cret:pw"x'      # a colon and a quote: the awkward cases
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
lock = threading.Lock()


def log(rec):
    with lock, open(logfile, "a") as f:
        f.write(json.dumps(rec) + "\n")


class Conn:
    def __init__(self, sock):
        self.sock, self.buf = sock, b""

    def readline(self):
        while b"\r\n" not in self.buf:
            data = self.sock.recv(4096)
            if not data:
                return None
            self.buf += data
        line, self.buf = self.buf.split(b"\r\n", 1)
        return line

    def send(self, text):
        self.sock.sendall(text.encode() + b"\r\n")

    def starttls(self):
        self.sock = ctx.wrap_socket(self.sock, server_side=True)
        self.buf = b""


def session(mode, raw):
    log({"event": "conn", "mode": mode})
    try:
        tls = mode == "tls"
        c = Conn(ctx.wrap_socket(raw, server_side=True) if tls else raw)
        require_auth = mode in ("starttls", "tls")
        auth, mail_from, rcpts = None, None, []
        c.send("220 fake.example ESMTP ready")
        while True:
            line = c.readline()
            if line is None:
                return
            cmd = line.decode("latin-1")
            up = cmd.upper()
            if up.startswith(("EHLO", "HELO")):
                caps = ["250-fake.example"]
                if mode == "starttls" and not tls:
                    caps.append("250-STARTTLS")
                if tls and require_auth:
                    caps.append("250-AUTH PLAIN LOGIN")
                caps.append("250 8BITMIME")
                c.send("\r\n".join(caps))
            elif up.startswith("STARTTLS"):
                if mode == "starttls" and not tls:
                    c.send("220 2.0.0 Ready to start TLS")
                    c.starttls()
                    tls = True
                else:
                    c.send("502 5.5.1 STARTTLS not available")
            elif up.startswith("AUTH"):
                parts = cmd.split()
                if not tls:
                    c.send("504 5.5.4 Encryption required for authentication")
                    continue
                mech = parts[1].upper() if len(parts) > 1 else ""
                try:
                    if mech == "PLAIN":
                        if len(parts) > 2:
                            blob = parts[2]
                        else:
                            c.send("334 ")
                            blob = c.readline().decode()
                        _, u, p = base64.b64decode(blob).decode().split("\0")
                    elif mech == "LOGIN":
                        c.send("334 VXNlcm5hbWU6")
                        u = base64.b64decode(c.readline()).decode()
                        c.send("334 UGFzc3dvcmQ6")
                        p = base64.b64decode(c.readline()).decode()
                    else:
                        c.send("504 5.5.4 Unrecognized authentication type")
                        continue
                except Exception:
                    c.send("501 5.5.2 Cannot decode response")
                    continue
                if (u, p) == (USER, PASS):
                    auth = "%s:%s" % (u, p)
                    c.send("235 2.7.0 Authentication successful")
                else:
                    c.send("535 5.7.8 Authentication credentials invalid")
            elif up.startswith("MAIL FROM"):
                if require_auth and not auth:
                    c.send("530 5.7.0 Authentication required")
                    continue
                mail_from = cmd[cmd.index("<") + 1:cmd.index(">")]
                rcpts = []
                c.send("250 2.1.0 Ok")
            elif up.startswith("RCPT TO"):
                rcpts.append(cmd[cmd.index("<") + 1:cmd.index(">")])
                c.send("250 2.1.5 Ok")
            elif up.startswith("DATA"):
                c.send("354 End data with <CR><LF>.<CR><LF>")
                lines = []
                while True:
                    ln = c.readline()
                    if ln is None:
                        return
                    if ln == b".":
                        break
                    if ln.startswith(b".."):
                        ln = ln[1:]
                    lines.append(ln)
                data = b"\r\n".join(lines) + b"\r\n"
                if mail_from and mail_from.startswith("slow@"):
                    time.sleep(3)
                version = c.sock.version() if tls else None
                log({"event": "msg", "mode": mode, "tls": tls, "tls_version": version, "auth": auth,
                     "mail_from": mail_from, "rcpts": rcpts, "data": data.decode("utf-8", "replace")})
                c.send("250 2.0.0 Queued")
            elif up.startswith("RSET") or up.startswith("NOOP"):
                c.send("250 2.0.0 Ok")
            elif up.startswith("QUIT"):
                c.send("221 2.0.0 Bye")
                return
            else:
                c.send("500 5.5.1 Command not recognized")
    except (ssl.SSLError, ConnectionError, OSError):
        pass
    finally:
        try:
            raw.close()
        except OSError:
            pass


def serve(mode, port):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
    s.listen(16)
    while True:
        conn, _ = s.accept()
        threading.Thread(target=session, args=(mode, conn), daemon=True).start()


for mode, port in ports.items():
    threading.Thread(target=serve, args=(mode, port), daemon=True).start()
print("ready", flush=True)
while True:
    time.sleep(3600)
PYEOF

PORTS=$(python3 - <<'PYEOF'
import json, socket
names = ["starttls", "tls", "plain", "closed"]
socks = []
for _ in names:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    socks.append(s)
ports = {n: s.getsockname()[1] for n, s in zip(names, socks)}
for s in socks:
    s.close()
print(json.dumps(ports))
PYEOF
)
P_STARTTLS=$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['starttls'])" "$PORTS")
P_TLS=$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['tls'])" "$PORTS")
P_PLAIN=$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['plain'])" "$PORTS")
P_CLOSED=$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['closed'])" "$PORTS")
# the "closed" port must stay closed: the server must not listen on it
SERVE_PORTS=$(python3 -c "import json,sys; d=json.loads(sys.argv[1]); d.pop('closed'); print(json.dumps(d))" "$PORTS")

SERVER_LOG=$TMP/server.log
: >"$SERVER_LOG"
python3 "$TMP/server.py" "$TMP/cert.pem" "$TMP/key.pem" "$SERVER_LOG" "$SERVE_PORTS" >"$TMP/server.out" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do grep -q ready "$TMP/server.out" 2>/dev/null && break; sleep 0.1; done
grep -q ready "$TMP/server.out" || { echo "integration test: server did not start"; cat "$TMP/server.out"; exit 2; }

# --- harness -----------------------------------------------------------------------------

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
FAILED_NAMES=()
bad()  { FAILED_NAMES+=("$1"); FAIL=$((FAIL + 1)); printf 'FAIL %s\n     %s\n     server log tail:\n' "$1" "$2"; tail -n 4 "$SERVER_LOG" | cut -c1-200 | sed 's/^/       /'; }
check() { if (( $2 == 0 )); then ok "$1"; else bad "$1" "${3:-}"; fi; }

# srv FIELD [INDEX]: a field of a message the server received (default: the last one)
srv() {
  python3 - "$SERVER_LOG" "$1" "${2:--1}" <<'PYEOF'
import json, sys
recs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
msgs = [r for r in recs if r["event"] == "msg"]
field, idx = sys.argv[2], int(sys.argv[3])
if field == "count":
    print(len(msgs))
elif field.startswith("conns:"):
    print(len([r for r in recs if r["event"] == "conn" and r["mode"] == field[6:]]))
else:
    v = msgs[idx][field]
    print(",".join(v) if isinstance(v, list) else v)
PYEOF
}

FROM=checker@example.com
TO=admin@example.com
BODY=$TMP/report.txt
printf 'Docker Image Update Report\n==========================\nHost: testhost\n\nUPDATE_AVAILABLE\n  Container: demo\n' >"$BODY"
USER_OK=mailer
PASS_OK='S3cret:pw"x'

# deliver SECURITY PORT [USER PASS]: run the checker's email code; print RESULT:ok or RESULT:err|text
deliver() {
  local sec=$1 port=$2 user=${3:-} pass=${4:-}
  (
    export HOME=$TMP/home LC_ALL=C TMPDIR=$TMP/work DOCKER_IMAGE_CHECK_RETRY_BASE=0
    if [[ ${NO_CA:-} != 1 ]]; then export CURL_CA_BUNDLE=$TMP/cert.pem; fi
    # shellcheck disable=SC1090
    source "$SCRIPT"
    SMTP_HOST=localhost SMTP_PORT=$port SMTP_SECURITY=$sec SMTP_USERNAME=$user SMTP_PASSWORD=$pass SMTP_TIMEOUT=10
    EMAIL_FROM=$FROM EMAIL_TO=$TO
    create_workdir
    REPORT_FILE=$BODY REPORT_SUBJECT="[docker-image-check] testhost: 1 update available"
    if send_email_report; then echo "RESULT:ok"; else echo "RESULT:err|$LAST_ERROR"; fi
    n=$(ls "$WORKDIR" | grep -c '\.cfg' || true)
    echo "CFGFILES:$n"
  ) 2>&1
}
result() { grep -o 'RESULT:.*' <<<"$1" | head -1 | sed 's/^RESULT://'; }

echo "real curl: $(curl --version | head -1 | cut -d' ' -f1-2); SMTP on 127.0.0.1 (starttls $P_STARTTLS, tls $P_TLS, plain $P_PLAIN)"

# 1. STARTTLS with AUTH
out=$(deliver starttls "$P_STARTTLS" "$USER_OK" "$PASS_OK")
[[ $(result "$out") == ok ]]; check "STARTTLS: the message is delivered" $? "$out"
[[ $(srv tls) == True && $(srv tls_version) == TLSv1.[23] ]]; check "STARTTLS: the connection was encrypted (TLS 1.2 or newer)" $? "$(srv tls) $(srv tls_version)"
[[ $(srv auth) == "$USER_OK:$PASS_OK" ]]; check "AUTH: user and password arrive intact (colon and quote included)" $? "$(srv auth)"
[[ $(srv mail_from) == "$FROM" && $(srv rcpts) == "$TO" ]]; check "envelope sender and recipient are correct" $?
python3 - "$SERVER_LOG" <<'PYEOF'
import json, sys
m = [json.loads(l) for l in open(sys.argv[1]) if '"msg"' in l][-1]["data"]
assert m.count("\r\n") == m.count("\n"), "bare LF in the message"
assert "Subject: [docker-image-check] testhost: 1 update available\r\n" in m
assert "Docker Image Update Report\r\n" in m
assert "\r\n\r\n" in m
PYEOF
check "the message arrives with CRLF line endings, intact" $?
[[ $(grep -o 'CFGFILES:[0-9]*' <<<"$out") == "CFGFILES:0" ]]; check "no curl configuration file is left behind" $?

# 2. implicit TLS
out=$(deliver tls "$P_TLS" "$USER_OK" "$PASS_OK")
[[ $(result "$out") == ok && $(srv tls) == True && $(srv auth) == "$USER_OK:$PASS_OK" ]]; check "implicit TLS (smtps): delivered and authenticated" $? "$out"

# 3. plain SMTP, only because it is explicitly configured
out=$(deliver none "$P_PLAIN")
[[ $(result "$out") == ok && $(srv tls) == False && $(srv auth) == None ]]; check "plain SMTP without credentials works when explicitly configured" $? "$out"

# 4. STARTTLS is required: a server that does not offer it must be refused
before=$(srv count)
out=$(deliver starttls "$P_PLAIN")
[[ $(result "$out") == err*"curl exit status 64"* && $(srv count) == "$before" ]]; check "a server without STARTTLS is refused (nothing is sent in clear text)" $? "$out"
[[ $out != *"gave up after"* ]]; check "...and that failure is not retried" $?

# 5. wrong password
before_conns=$(srv conns:starttls)
out=$(deliver starttls "$P_STARTTLS" "$USER_OK" "wrong-password")
[[ $(result "$out") == err*"curl exit status 67"* ]]; check "a wrong password fails with 'login denied' (exit status 67)" $? "$out"
[[ $(( $(srv conns:starttls) - before_conns )) -eq 1 ]]; check "...and is tried once only (no hammering of the server)" $?
[[ $out != *"wrong-password"* ]]; check "...and the wrong password is not shown in the error" $?

# 6. certificate verification
before=$(srv count); before_conns=$(srv conns:starttls)
out=$(NO_CA=1 deliver starttls "$P_STARTTLS" "$USER_OK" "$PASS_OK")
[[ $(result "$out") == err*"curl exit status 60"* && $(srv count) == "$before" ]]; check "an untrusted certificate is rejected (exit status 60); nothing is sent" $? "$out"
[[ $(( $(srv conns:starttls) - before_conns )) -eq 1 ]]; check "...and not retried" $?
if grep -n -i 'insecure' "$SCRIPT" | grep -q .; then r=1; else r=0; fi
check "the script never writes an 'insecure' option" $r

# 7. connection refused is retried, then reported
out=$(deliver starttls "$P_CLOSED" "$USER_OK" "$PASS_OK")
[[ $(result "$out") == err*"curl exit status 7"*"gave up after 3 attempt(s)" ]]; check "a refused connection is retried twice and then reported" $? "$out"

# 8. leading dots in the report (SMTP dot-stuffing)
printf 'normal\n.\n.hidden\n..double\nend\n' >"$BODY"
out=$(deliver starttls "$P_STARTTLS" "$USER_OK" "$PASS_OK")
python3 - "$SERVER_LOG" <<'PYEOF'
import json, sys
m = [json.loads(l) for l in open(sys.argv[1]) if '"msg"' in l][-1]["data"]
body = m.split("\r\n\r\n", 1)[1].split("\r\n")
assert body[:5] == ["normal", ".", ".hidden", "..double", "end"], body
PYEOF
check "lines starting with a dot survive SMTP transparency (dot-stuffing)" $? "$out"

# 9. several recipients
printf 'Docker Image Update Report\n' >"$BODY"
TO="a@x.org, b@y.org c@z.org"
out=$(deliver starttls "$P_STARTTLS" "$USER_OK" "$PASS_OK")
[[ $(srv rcpts) == "a@x.org,b@y.org,c@z.org" ]]; check "all recipients are accepted" $? "$(srv rcpts)"
TO=admin@example.com

# 10. non-ASCII report
printf 'Docker Image Update Report\nProject: caf\xc3\xa9\n' >"$BODY"
out=$(deliver starttls "$P_STARTTLS" "$USER_OK" "$PASS_OK")
python3 - "$SERVER_LOG" <<'PYEOF'
import base64, json, sys
m = [json.loads(l) for l in open(sys.argv[1]) if '"msg"' in l][-1]["data"]
head, body = m.split("\r\n\r\n", 1)
assert "Content-Transfer-Encoding: base64" in head, head
assert base64.b64decode(body.replace("\r\n", "")).decode() == "Docker Image Update Report\nProject: caf\u00e9\n"
PYEOF
check "a non-ASCII report is sent as base64 and decodes to the original" $? "$out"
printf 'Docker Image Update Report\n' >"$BODY"

# 11. nothing sensitive in the process list while a message is being sent
FROM=slow@example.com
( deliver starttls "$P_STARTTLS" "$USER_OK" "$PASS_OK" >"$TMP/slow.out" ) &
slow_pid=$!
seen=0; leak=""
while kill -0 "$slow_pid" 2>/dev/null; do
  while IFS= read -r line; do
    [[ $line == *"curl -q -K"* ]] || continue
    seen=$((seen + 1))
    [[ $line =~ ^curl\ -q\ -K\ /[^\ ]+$ ]] || leak="unexpected argument list: $line"
    for needle in mailer 'S3cret' 'pw"x' localhost 127.0.0.1 "$P_STARTTLS" example.com admin@; do
      [[ $line != *"$needle"* ]] || leak="$needle in: $line"
    done
  done < <(ps -eo args 2>/dev/null)
  sleep 0.05
done
wait "$slow_pid"
FROM=checker@example.com
[[ $seen -gt 0 ]]; check "a curl process was observed while the message was being sent" $? "no curl process seen"
[[ -z $leak ]]; check "process list shows only 'curl -q -K <file>': no password, user, host, port or address" $? "$leak"
[[ $(result "$(<"$TMP/slow.out")") == ok ]]; check "the slow delivery still succeeded" $? "$(<"$TMP/slow.out")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  printf 'Failed checks:\n'
  printf '  - %s\n' "${FAILED_NAMES[@]}"
fi
(( FAIL == 0 ))
