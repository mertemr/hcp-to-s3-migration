#!/usr/bin/env bash
# state-migration: "No token" (Path A against real HCP is opt-in).
#   1. without TF_TOKEN_app_terraform_io, HCP_ORG or HCP_WORKSPACE, scripts/path-a-hcp.sh exits
#      non-zero, names the missing variable, and makes no network call: a curl shim first on PATH
#      records every invocation (log must stay empty) and HTTPS_PROXY points at a closed port.
#   2. happy path against a local mock of the three HCP endpoints (HCP_API_BASE, test only) that
#      serves .hcp-sim/network-hcpsim.tfstate: Path A completes, only GET requests were made, the
#      downloaded temp file is gone; a serial mismatch between API and file is refused before S3.
# Part 2 uses environment hcpsim like tests/50_path_a.sh (network/dev and app/dev untouched, ETags
# compared) and needs Floci and `make bootstrap`; part 1 needs neither.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "FAIL: $*" >&2; exit 1; }
work="$(mktemp -d)"
mock_pid=""
# --- No token ------------------------------------------------------------------------------------
mkdir "$work/shim"
cat >"$work/shim/curl" <<SHIM
#!/usr/bin/env bash
echo "curl \$*" >>"$work/curl.log"
exit 97
SHIM
chmod +x "$work/shim/curl"
: >"$work/curl.log"

refuse() { # <expected missing name> <env assignments...>; everything else unset
  local want="$1" rc=0 out; shift
  out="$(env -u TF_TOKEN_app_terraform_io -u HCP_ORG -u HCP_WORKSPACE -u HCP_HOSTNAME -u HCP_API_BASE \
    PATH="$work/shim:$PATH" HTTPS_PROXY=http://127.0.0.1:9 HTTP_PROXY=http://127.0.0.1:9 "$@" \
    bash scripts/path-a-hcp.sh network hcpsim </dev/null 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || fail "path-a-hcp.sh succeeded without $want"
  grep -q "$want" <<<"$out" || { echo "$out" >&2; fail "message does not name $want"; }
  [ ! -s "$work/curl.log" ] || { cat "$work/curl.log" >&2; fail "curl was invoked although $want is missing"; }
  echo "PASS: No token ($want missing -> exit $rc, message names it, no curl call)"
}
refuse TF_TOKEN_app_terraform_io HCP_ORG=o HCP_WORKSPACE=w
refuse HCP_ORG TF_TOKEN_app_terraform_io=dummy HCP_WORKSPACE=w
refuse HCP_WORKSPACE TF_TOKEN_app_terraform_io=dummy HCP_ORG=o
refuse TF_TOKEN_hcp_example_com HCP_ORG=o HCP_WORKSPACE=w HCP_HOSTNAME=hcp.example.com TF_TOKEN_app_terraform_io=dummy
refuse TF_TOKEN_app_terraform_io # all three named at once
rm -rf "$work/shim"

# --- Happy path against a mock HCP ---------------------------------------------------------------
export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:4576}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=eu-central-1
export AWS_DEFAULT_OUTPUT=json AWS_PAGER="" AWS_EC2_METADATA_DISABLED=true
unset AWS_SESSION_TOKEN AWS_PROFILE EXPECTED_LINEAGE

aws sts get-caller-identity >/dev/null 2>&1 || fail "cannot reach Floci at $AWS_ENDPOINT_URL (run 'make up')"
if [ -x "$PWD/.bin/terraform" ]; then tf="$PWD/.bin/terraform"; else tf=terraform; fi
bucket="$(sed -n 's/^bucket *= *"\(.*\)"/\1/p' envs/local/hcpsim.s3.tfbackend)"
aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || fail "bucket $bucket missing (run 'make bootstrap')"
bg_arn="$("$tf" -chdir=bootstrap output -raw break_glass_role_arn)" || fail "no break_glass_role_arn output (run 'make bootstrap')"

stack=network env_name=hcpsim
prefix="$stack/$env_name/"
key="${prefix}terraform.tfstate"
sim_state=".hcp-sim/$stack-$env_name.tfstate"
etag() { aws s3api head-object --bucket "$bucket" --key "$1" --query ETag --output text 2>/dev/null || echo absent; }
versions() { aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json | jq '[.Versions[]?, .DeleteMarkers[]?] | length'; }

purge() { # every version and delete marker under network/hcpsim/, as break-glass (state deletes need it)
  local ak sk st k v
  read -r ak sk st < <(aws sts assume-role --role-arn "$bg_arn" --role-session-name t52 \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) || return 1
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] || continue
    AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st" \
      aws s3api delete-object --bucket "$bucket" --key "$k" --version-id "$v" >/dev/null || return 1
  done < <(aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json \
    | jq -r '[.Versions[]?, .DeleteMarkers[]?] | .[] | [.Key, .VersionId] | @tsv')
  [ "$(versions)" = 0 ]
}
reset_hcpsim() {
  if [ "$(etag "$key")" != absent ]; then
    bash scripts/tf.sh "$stack" "$env_name" init -reconfigure >/dev/null && \
      bash scripts/tf.sh "$stack" "$env_name" destroy -auto-approve >/dev/null || return 1
  elif [ -f "$sim_state" ]; then
    bash scripts/simulate-hcp.sh "$stack" "$env_name" destroy >/dev/null || return 1
  fi
  purge || return 1
  rm -rf .hcp-sim/"$stack-$env_name".*
  bash scripts/tf.sh "$stack" dev init -reconfigure >/dev/null
}
cleanup() {
  local rc=$?
  [ -z "$mock_pid" ] || kill "$mock_pid" 2>/dev/null || true
  reset_hcpsim || echo "WARN: could not fully clean up $stack/$env_name (state under s3://$bucket/$prefix or .hcp-sim/)" >&2
  rm -rf "$work"
  exit "$rc"
}
dev_before="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
reset_hcpsim || fail "could not clean up a previous run's $stack/$env_name"
trap cleanup EXIT

bash scripts/simulate-hcp.sh "$stack" "$env_name" >/dev/null || fail "simulate-hcp.sh failed"
src_lineage="$(jq -r .lineage "$sim_state")" src_serial="$(jq -r .serial "$sim_state")"

# Mock of: workspace by name, current-state-version, state download. Workspace "badserial" reports a
# serial that differs from the file's. Logs "METHOD path auth" per request.
cat >"$work/mock.py" <<'PY'
import http.server, json, sys
state_path, log_path, port_path = sys.argv[1:4]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, code, body, ctype="application/vnd.api+json"):
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        auth = "bearer" if self.headers.get("Authorization") == "Bearer dummy-token" else "none"
        open(log_path, "a").write(f"GET {self.path} {auth}\n")
        base = f"http://127.0.0.1:{self.server.server_port}"
        p = self.path.strip("/").split("/")
        state = open(state_path, "rb").read()
        serial = json.loads(state)["serial"]
        if p[:3] == ["api", "v2", "organizations"] and len(p) == 6 and p[4] == "workspaces":
            wid = "ws-bad" if p[5] == "badserial" else "ws-mock"
            return self.reply(200, json.dumps({"data": {"id": wid, "type": "workspaces"}}).encode())
        if p[:3] == ["api", "v2", "workspaces"] and p[4:] == ["current-state-version"]:
            s = serial + 5 if p[3] == "ws-bad" else serial
            return self.reply(200, json.dumps({"data": {"attributes": {
                "serial": s, "hosted-state-download-url": base + "/state-download"}}}).encode())
        if p == ["state-download"]:
            return self.reply(200, state, "application/json")
        self.reply(404, b"{}")
    def do_POST(self): open(log_path, "a").write(f"POST {self.path} x\n"); self.reply(405, b"{}")
    do_PUT = do_PATCH = do_DELETE = do_POST
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(port_path, "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 -I "$work/mock.py" "$PWD/$sim_state" "$work/mock.log" "$work/port" &
mock_pid=$!
for _ in $(seq 50); do [ -s "$work/port" ] && break; sleep 0.1; done
[ -s "$work/port" ] || fail "mock HCP did not start"
mkdir "$work/tmp"
hcp() { # <workspace>; runs with a private TMPDIR so leftover temp files are visible
  TMPDIR="$work/tmp" TF_TOKEN_app_terraform_io=dummy-token HCP_ORG=mockorg HCP_WORKSPACE="$1" \
    HCP_API_BASE="http://127.0.0.1:$(cat "$work/port")" EXPECTED_LINEAGE="$src_lineage" \
    bash scripts/path-a-hcp.sh "$stack" "$env_name" </dev/null 2>&1
}

rc=0; out="$(hcp badserial)" || rc=$?
[ "$rc" -ne 0 ] && grep -q 'serial mismatch' <<<"$out" || { echo "$out" >&2; fail "serial mismatch between API and file was not refused"; }
[ "$(versions)" = 0 ] || fail "S3 was written despite the serial mismatch"
[ -z "$(ls -A "$work/tmp")" ] || fail "temp file left behind after a refusal"
echo "PASS: serial mismatch refused before touching S3"

out="$(hcp mockws)" || { echo "$out" >&2; fail "path-a-hcp.sh failed against the mock HCP"; }
grep -q "downloaded state lineage $src_lineage, serial $src_serial" <<<"$out" || { echo "$out" >&2; fail "lineage/serial not printed"; }
grep -q 'actions/lock' <<<"$out" && grep -q 'Nothing was changed in HCP' <<<"$out" || { echo "$out" >&2; fail "lock instructions not printed"; }
got="$(aws s3 cp "s3://$bucket/$key" - | jq -c '[.lineage, .serial]')"
[ "$got" = "[\"$src_lineage\",$src_serial]" ] || fail "S3 state has [lineage,serial] $got, expected [$src_lineage,$src_serial]"
[ -z "$(ls -A "$work/tmp")" ] || fail "downloaded state left in TMPDIR"
grep -vq '^GET ' "$work/mock.log" && fail "a non-GET request reached HCP: $(grep -v '^GET ' "$work/mock.log")"
! grep -q ' none$' "$work/mock.log" || { cat "$work/mock.log" >&2; fail "a request to the API host went without the token"; }
# (The download URL is on the API's own host here, so it gets the token; a URL on another host would not.)
echo "PASS: path-a-hcp.sh migrated through a mock HCP (GET only, temp file removed, lock step printed not run)"

# --- Cleanup and the real stacks ---------------------------------------------------------------
trap - EXIT
kill "$mock_pid" 2>/dev/null || true
reset_hcpsim || fail "cleanup of $stack/$env_name failed"
rm -rf "$work"
[ "$(versions)" = 0 ] || fail "objects left under s3://$bucket/$prefix"
dev_after="$(etag network/dev/terraform.tfstate) $(etag app/dev/terraform.tfstate)"
[ "$dev_after" = "$dev_before" ] || fail "network/dev or app/dev state changed: $dev_before -> $dev_after"
echo "OK: hcpsim cleaned up; network/dev and app/dev state unchanged ($dev_after)"
