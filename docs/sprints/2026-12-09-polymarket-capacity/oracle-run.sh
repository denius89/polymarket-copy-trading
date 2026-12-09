set -eu
stage=$(mktemp -d /home/ubuntu/cct-pm-synthetic-1209.XXXXXX)
suffix=${stage##*.}
name="cct-pm-synthetic-1209-$suffix"
node_name="$name-node"
label="com.cct.synthetic=$suffix"
cleanup() {
 for candidate in "$name" "$node_name"; do
  actual=$(sudo -n docker inspect -f '{{index .Config.Labels "com.cct.synthetic"}}' "$candidate" 2>/dev/null || true)
  if [ "$actual" = "$suffix" ]; then sudo -n docker rm -f "$candidate" >/dev/null 2>&1 || true; fi
 done
 case "$stage" in /home/ubuntu/cct-pm-synthetic-1209.*) rm -rf -- "$stage" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$stage/fixture"
cat > "$stage/fixture.tar.gz"
sha256sum "$stage/fixture.tar.gz" | cut -d' ' -f1
tar --no-same-owner -xzf "$stage/fixture.tar.gz" -C "$stage/fixture"
chmod 0755 "$stage" "$stage/fixture"
node_image=sha256:be979e5523c76fa4d5ca4ebd3099078f220aa47ec39c48ad5b5df9314debd6eb
pg_image=sha256:839fbb5a4942a7758dd93e18b42ea5649807491a0545b5eeeb8f0b8bb11857a5
sudo -n docker image inspect -f '{{.Id}}' "$node_image" "$pg_image"
sudo -n docker run --pull=never --rm --name "$node_name" --label "$label" --network none \
 --read-only --entrypoint /bin/cat "$node_image" /usr/local/bin/node > "$stage/fixture/node"
chmod 0555 "$stage/fixture/node"
timeout 600 sudo -n docker run --pull=never --rm --name "$name" --label "$label" \
 --network none --read-only --cpus=2 --cpu-shares=128 --memory=1g --pids-limit=96 --shm-size=256m \
 --cap-drop=ALL --security-opt no-new-privileges \
 --user 999:999 --mount "type=bind,source=$stage/fixture,target=/fixture,readonly" \
 --tmpfs /tmp:rw,exec,nosuid,nodev,size=512m,mode=1777 -e TMPDIR=/tmp \
 --entrypoint /bin/sh "$pg_image" -eu -c '
/fixture/node --version
/usr/lib/postgresql/17/bin/postgres --version
for cohort in 100 1000; do
 for mode in base fused; do
  case "$mode" in base) fused=0 ;; fused) fused=1 ;; esac
  printf "BEGIN_RESULT %s %s\n" "$cohort" "$mode"
  CCT_PM_PORTFOLIO_TWO_MARKETS=1 CCT_PM_PORTFOLIO_PROFILE_FUNCTIONS=0 CCT_PM_SINGLE_ROUNDTRIP="$fused" \
    /fixture/node /fixture/tools/demo-signal-delivery/polygon-retained-paired-roundtrip.mjs \
    /usr/lib/postgresql/17/bin "$cohort" 2 rational 8 least-served ladder 8
  printf "END_RESULT %s %s\n" "$cohort" "$mode"
 done
done
'
