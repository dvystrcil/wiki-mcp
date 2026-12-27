#!/bin/sh
# No GitHub credential may appear in a process's arguments or in the clone.
#
# Command lines are readable by anything that can list processes, and runtime
# security tools log them. The sidecar used to pass the App JWT to curl in a
# -H argument and the installation token to git inside the remote URL, which
# git also saved in .git/config.
#
# Contract under test (the shipped scripts, extracted from the ConfigMap):
#   1. init.sh on an empty volume and on an existing clone, and sync.sh, work
#      against a server that REQUIRES the credentials
#   2. no argument of any curl or git process holds the JWT or the token
#   3. nothing under .git holds the token, even if an old clone stored it
#
# Offline: a local HTTP server stands in for api.github.com and github.com.
# curl and git are the real ones behind wrappers that record their arguments;
# GIT_TRACE adds the processes git starts itself (git-remote-http).
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
WORK="$(mktemp -d)"
SERVER=""
trap '[ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null; rm -rf "$WORK"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
SLUG=dvystrcil/llm-wiki
TOKEN=ghs_testtoken

python3 - "${REPO_ROOT}/base/git-sync-script.yaml" "$WORK" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))["data"]
for k, v in d.items():
    open(f"{sys.argv[2]}/{k}", "w").write(v)
assert {"get-token.sh", "init.sh", "sync.sh"} <= set(d), sorted(d)
PY

# --- fake GitHub: mints TOKEN for a JWT, serves git only with TOKEN ----------
cat > "$WORK/server.py" <<'PY'
import base64, http.server, json, os, subprocess, sys
root, token, portfile = sys.argv[1:]
basic = "Basic " + base64.b64encode(f"x-access-token:{token}".encode()).decode()

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, headers, body):
        self.send_response(code)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def do(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        auth = self.headers.get("Authorization", "")
        if self.path.startswith("/app/installations/"):
            ok = auth.startswith("Bearer ey") and auth.count(".") == 2
            return self.reply(201 if ok else 401, [], json.dumps({"token": token} if ok else {}).encode())
        if auth != basic:
            return self.reply(401, [("WWW-Authenticate", 'Basic realm="git"')], b"")
        path, _, query = self.path.partition("?")
        env = dict(os.environ, GIT_PROJECT_ROOT=root, GIT_HTTP_EXPORT_ALL="1", PATH_INFO=path,
                   QUERY_STRING=query, REQUEST_METHOD=self.command, CONTENT_LENGTH=str(len(body)),
                   CONTENT_TYPE=self.headers.get("Content-Type", ""), REMOTE_USER="app",
                   HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding", ""),
                   GIT_PROTOCOL=self.headers.get("Git-Protocol", ""))
        out = subprocess.run(["git", "http-backend"], input=body, env=env, capture_output=True).stdout
        head, _, data = out.partition(b"\r\n\r\n")
        hs = [tuple(l.split(": ", 1)) for l in head.decode().split("\r\n") if ": " in l]
        code = next((int(v.split()[0]) for k, v in hs if k == "Status"), 200)
        self.reply(code, [h for h in hs if h[0] != "Status"], data)
    do_GET = do_POST = do

s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(portfile + ".tmp", "w").write(str(s.server_port)); os.rename(portfile + ".tmp", portfile)
s.serve_forever()
PY

export HOME="$WORK/home"; mkdir -p "$HOME" "$WORK/bin" "$WORK/srv" "$WORK/data"
ORIGIN="$WORK/srv/$SLUG.git"
git init -q --bare -b main "$ORIGIN"
git init -q -b main "$WORK/seed"
commit() { ( cd "$WORK/seed" && echo "$1" > "$1.md" && git add . && git -c user.email=t@t -c user.name=t commit -qm "$1" && git push -q "$ORIGIN" main ); }
commit one
python3 "$WORK/server.py" "$WORK/srv" "$TOKEN" "$WORK/port" & SERVER=$!
i=0; until [ -f "$WORK/port" ]; do i=$((i + 1)); [ "$i" -lt 100 ] || fail "server did not start"; sleep 0.1; done
HOST="127.0.0.1:$(cat "$WORK/port")"
# Send github.com to the fake server, with and without a credential in the URL.
git config --global "url.http://$HOST/.insteadOf" https://github.com/
git config --global "url.http://x-access-token:$TOKEN@$HOST/.insteadOf" "https://x-access-token:$TOKEN@github.com/"

# --- recording wrappers around the real tools ---------------------------------
ARGS="$WORK/args.log"; : > "$ARGS"
REAL_GIT="$(command -v git)" REAL_CURL="$(command -v curl)"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/apk"
printf '#!/bin/sh\necho "git $*" >> "%s"\nexec "%s" "$@"\n' "$ARGS" "$REAL_GIT" > "$WORK/bin/git"
cat > "$WORK/bin/curl" <<SH
#!/bin/sh
echo "curl \$*" >> "$ARGS"
for a in "\$@"; do
  shift
  case "\$a" in https://api.github.com/*) a="http://$HOST/\${a#https://api.github.com/}" ;; esac
  set -- "\$@" "\$a"
done
exec "$REAL_CURL" "\$@"
SH
chmod +x "$WORK/bin/apk" "$WORK/bin/git" "$WORK/bin/curl"

openssl genrsa -out "$WORK/key" 2048 >/dev/null 2>&1
run() {   # run SCRIPT: the shipped script, with production URLs
  env PATH="$WORK/bin:$PATH" GIT_TRACE="$ARGS" SCRIPTS_DIR="$WORK" APP_PRIVATE_KEY_FILE="$WORK/key" \
    GITSYNC_APP_CLIENT_ID=Iv1.test GITSYNC_APP_INSTALLATION_ID=1 GIT_CREDENTIAL_URL="http://$HOST" \
    WIKI_ROOT="$WORK/data" SYNC_INTERVAL_SECONDS=0 SYNC_MAX_LOOPS=1 \
    sh "$WORK/$1" > "$WORK/log" 2>&1 || { cat "$WORK/log"; fail "$1 exited non-zero"; }
}
CLONE="$WORK/data"
at_origin() { [ "$(git -C "$CLONE" rev-parse HEAD)" = "$(git -C "$ORIGIN" rev-parse main)" ] || { cat "$WORK/log"; fail "$1"; }; }
LEAKS=0
no_leak() {   # no_leak STEP
  grep -q '^curl .*access_tokens' "$ARGS" && grep -q '^git ' "$ARGS" && grep -q 'remote-http' "$ARGS" \
    || fail "$1: the recorder missed curl, git or git-remote-http, so it proves nothing"
  for s in 'Bearer ey' "$TOKEN"; do
    if grep -qF "$s" "$ARGS"; then
      LEAKS=$((LEAKS + 1)); echo "LEAK: $1: \"$s\" in $(grep -cF "$s" "$ARGS") command line(s)"
    fi
  done
  if grep -rqF "$TOKEN" "$CLONE/.git"; then
    LEAKS=$((LEAKS + 1)); echo "LEAK: $1: token stored in $(cd "$CLONE" && grep -rlF "$TOKEN" .git | tr '\n' ' ')"
  fi
  : > "$ARGS"
}

run init.sh; at_origin "init.sh did not clone"; no_leak "init.sh, empty volume"

# What a volume from before this contract looks like.
git -C "$CLONE" remote set-url origin "https://x-access-token:$TOKEN@github.com/$SLUG.git"
commit two; run init.sh; at_origin "init.sh did not update"; no_leak "init.sh, existing clone"

commit three
echo local > "$CLONE/local.md"
run sync.sh; at_origin "sync.sh did not sync"; no_leak "sync.sh"
git -C "$ORIGIN" cat-file -e main:local.md || { cat "$WORK/log"; fail "the local write was not pushed"; }
[ "$LEAKS" -eq 0 ] || fail "$LEAKS credential leak(s)"
echo "PASS: clone, update and sync work, and no credential is in an argument or in .git"
