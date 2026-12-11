#!/usr/bin/env bash
set -euo pipefail

# This fixture stops the Relayer belonging to this hosted workflow attempt.
test "${GITHUB_ACTIONS:-}" = true
test -n "${GITHUB_RUN_ID:-}"
test -n "${GITHUB_RUN_ATTEMPT:-}"
test "${COMPOSE_PROJECT_NAME:-}" = "zvm-relayer-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"

relayer="$(docker compose ps --quiet relayer)"
test -n "$relayer"
inspect="$(docker inspect "$relayer")"
image="$(jq -er '.[0].Image' <<< "$inspect")"
network="$(jq -er '.[0].NetworkSettings.Networks | keys | select(length == 1) | .[0]' <<< "$inspect")"
live_volume="$(jq -er '.[0].Mounts[] | select(.Destination == "/relayer-data" and .Type == "volume" and .RW) | .Name' <<< "$inspect")"
config_volume="$(jq -er '.[0].Mounts[] | select(.Destination == "/config" and .Type == "volume" and (.RW | not)) | .Name' <<< "$inspect")"
mapfile -t relayer_args < <(jq -er '.[0].Config.Cmd[]' <<< "$inspect")
test "${relayer_args[0]}" = relayer

admission_snapshot() {
  docker exec "$1" wget -q -T 3 -O - http://127.0.0.1:8547/status |
    jq -ce '
      select(.ready and .recoveryStatus == "complete" and
        .admissionDurable and .admissionMode == "local-sync") |
      .admissionStorage |
      select(.healthy and .retainedRecords > 0 and .retainedRawBytes > 0) |
      {retainedRecords, retainedRawBytes}'
}

expected="$(admission_snapshot "$relayer")"
docker compose stop --timeout 15 relayer
test "$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$relayer")" = "exited 0"

legacy_volume=""
staged_volume=""
staged_container=""
cleanup() {
  local outcome=$?
  if [[ -n "$staged_container" ]]; then
    if (( outcome != 0 )); then
      docker logs --tail 15 "$staged_container" >&2 || true
      docker rm --force "$staged_container" >/dev/null || outcome=1
    else
      docker rm "$staged_container" >/dev/null || outcome=1
    fi
  fi
  if [[ -n "$legacy_volume" ]]; then
    docker volume rm "$legacy_volume" >/dev/null || outcome=1
  fi
  if [[ -n "$staged_volume" ]]; then
    docker volume rm "$staged_volume" >/dev/null || outcome=1
  fi
  exit "$outcome"
}
trap cleanup EXIT

legacy_volume="$(docker volume create)"
staged_volume="$(docker volume create)"

copy_store() {
  docker run --rm --pull never --network none --read-only --user 0:0 \
    --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
    --security-opt no-new-privileges \
    --mount "type=volume,source=$1,target=/source,readonly" \
    --mount "type=volume,source=$2,target=/destination" \
    --entrypoint /bin/sh "$image" -euc '
      test -f /source/admissions/owner-v1
      test -z "$(find /source/admissions ! -type d ! -type f -print)"
      test ! -e /destination/admissions
      cp -a /source/admissions /destination/admissions
      chown -R "$1" /destination
      chmod 0700 /destination
      test "$(stat -c "%u:%g:%a" /destination/admissions)" = "$1:700"
    ' copy "$3"
}

store_digest() {
  docker run --rm --pull never --network none --read-only --user 0:0 \
    --cap-drop ALL --cap-add DAC_OVERRIDE --security-opt no-new-privileges \
    --mount "type=volume,source=$1,target=/source,readonly" \
    --entrypoint /bin/sh "$image" -euc '
      set -o pipefail
      cd /source
      find admissions -type f -exec sha256sum {} \; | sort | sha256sum
    '
}

live_digest="$(store_digest "$live_volume")"
copy_store "$live_volume" "$legacy_volume" 0:0
legacy_digest="$(store_digest "$legacy_volume")"
test "$legacy_digest" = "$live_digest"

docker run --rm --pull never --network none --read-only --cap-drop ALL \
  --security-opt no-new-privileges \
  --mount "type=volume,source=$legacy_volume,target=/source,readonly" \
  --entrypoint /bin/sh "$image" -euc 'test ! -r /source/admissions/owner-v1'

copy_store "$legacy_volume" "$staged_volume" 10001:10001
test "$(store_digest "$staged_volume")" = "$legacy_digest"

staged_container="$(docker run --detach --pull never --network "$network" \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --mount "type=volume,source=$staged_volume,target=/relayer-data" \
  --mount "type=volume,source=$config_volume,target=/config,readonly" \
  "$image" "${relayer_args[@]}")"
test "$(docker exec "$staged_container" id -u)" = 10001
actual=""
for attempt in {1..30}; do
  if actual="$(admission_snapshot "$staged_container")"; then
    break
  fi
  sleep 3
done
test "$actual" = "$expected"
docker stop --time 15 "$staged_container" >/dev/null
test "$(docker inspect --format '{{.State.Status}} {{.State.ExitCode}}' "$staged_container")" = "exited 0"
test "$(store_digest "$live_volume")" = "$live_digest"
test "$(store_digest "$legacy_volume")" = "$legacy_digest"
printf 'Staged root-owned store reopened as UID 10001 %s\n' "$actual"
printf 'Original Relayer and staged copy both exited zero after SIGTERM\n'
printf 'Original store and root-owned fixture content digests matched after validation\n'
