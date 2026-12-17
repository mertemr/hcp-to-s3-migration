# Shared by scripts/path-a.sh and scripts/state-rollback.sh (source it, do not run it).
# Reads the S3 location of an environment from the same envs/<target>/<env>.s3.tfbackend file that
# scripts/tf.sh passes to `terraform init`, and runs the AWS CLI against it.
#
#   backend_load <root> <target> <env>   sets bucket, kms, region, endpoint; returns 1 with a message
#                                        on stderr when the file or bucket/kms_key_id is missing
#   backend_aws <aws args...>            aws CLI for that backend: on TARGET=local dummy credentials and
#                                        the Floci endpoint (as tf.sh), always JSON output
backend_load() {
  local root="$1" target="$2" env_name="$3" file
  file="$root/envs/$target/$env_name.s3.tfbackend"
  [ -f "$file" ] || { echo "missing $file" >&2; return 1; }
  _backend_target="$target"
  _backend_field() { sed -n "s/^ *$1 *= *\"\(.*\)\"/\1/p" "$file" | head -n1; }
  bucket="$(_backend_field bucket)" kms="$(_backend_field kms_key_id)"
  region="$(_backend_field region)" endpoint="$(_backend_field s3)"
  [ -n "$bucket" ] && [ -n "$kms" ] || { echo "$file must set bucket and kms_key_id" >&2; return 1; }
}

backend_aws() {
  (
    if [ "$_backend_target" = local ]; then # Floci only, as in tf.sh
      unset AWS_PROFILE AWS_SESSION_TOKEN
      export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_ENDPOINT_URL="$endpoint"
    fi
    export AWS_DEFAULT_REGION="${region:-${AWS_DEFAULT_REGION:-}}" AWS_DEFAULT_OUTPUT=json AWS_PAGER=""
    aws "$@"
  )
}
