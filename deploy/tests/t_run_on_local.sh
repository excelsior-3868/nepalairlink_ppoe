# deploy/ha/it/run-on-local.sh: how a missing test image gets to the Local server. Through the VPS registry
# (push to 127.0.0.1:5000, Local pulls 127.0.0.1:5001 over golden-link) only the changed layers travel;
# docker save | ssh | docker load is the fallback when either end of the registry does not answer.
_rol_fakes() { # <registry answers: 1|0>
  mkdir -p "$TMP/bin"
  cat > "$TMP/bin/ssh" <<EOT
#!/usr/bin/env bash
cmd="\${@: -1}"; echo "ssh \$cmd" >> "$TMP/calls.log"; cat >/dev/null
case "\$cmd" in
  *"image inspect"*) exit 1 ;;                      # the image is not on Local yet
  *"/v2/"*) [ "$1" = 1 ] ;;                          # Local -> 127.0.0.1:5001 through the tunnel
  *) exit 0 ;;
esac
EOT
  cat > "$TMP/bin/docker" <<EOT
#!/usr/bin/env bash
echo "docker \$*" >> "$TMP/calls.log"
EOT
  cat > "$TMP/bin/curl" <<EOT
#!/usr/bin/env bash
echo "curl \$*" >> "$TMP/calls.log"; [ "$1" = 1 ]
EOT
  chmod +x "$TMP/bin/"*
}
_rol() { PATH="$TMP/bin:$PATH" IT_HOST=fake bash "$REPO_ROOT/deploy/ha/it/run-on-local.sh" \
           deploy/ha/it/backend-tests.sh --image golden-ha-itest/backend-test:x1 >"$TMP/rol.out" 2>&1; }

test_run_on_local_sends_images_through_the_vps_registry() {
  _rol_fakes 1
  _rol || { cat "$TMP/rol.out"; return 1; }
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "docker tag golden-ha-itest/backend-test:x1 127.0.0.1:5000/golden-ha-itest/backend-test:x1"
  assert_contains "$c" "docker push -q 127.0.0.1:5000/golden-ha-itest/backend-test:x1"
  assert_contains "$c" "docker pull -q '127.0.0.1:5001/golden-ha-itest/backend-test:x1"
  assert_contains "$c" "docker tag '127.0.0.1:5001/golden-ha-itest/backend-test:x1' 'golden-ha-itest/backend-test:x1'"
  assert_not_contains "$c" "docker save"
}
test_run_on_local_falls_back_to_a_full_copy_without_the_registry() {
  _rol_fakes 0
  _rol || { cat "$TMP/rol.out"; return 1; }
  c="$(cat "$TMP/calls.log")"
  assert_contains "$c" "docker save golden-ha-itest/backend-test:x1"
  assert_not_contains "$c" "docker push"
}
