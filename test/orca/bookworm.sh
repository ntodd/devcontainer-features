#!/bin/bash
# The orca feature on a slim image, as root, which has nothing the
# devcontainers base images add: Orca's server build needs none of it.
set +e
source dev-container-features-test-lib

up() {
  for _ in $(seq 1 90); do
    (exec 3<>"/dev/tcp/127.0.0.1/6768") 2>/dev/null && return 0
    sleep 1
  done
  return 1
}

(exec 3<>"/dev/tcp/127.0.0.1/6768") 2>/dev/null || orca-serve
check "serves on a slim image" up
check "without Node or an X server in it" bash -c "! command -v node && ! command -v Xvfb"
check "the image got a machine id, kept in the state volume" bash -c \
  '[ "$(readlink /etc/machine-id)" = /var/lib/orca-feature/machine-id ] && grep -Eqx "[0-9a-f]{32}" /etc/machine-id'
check "the Orca skills are installed" bash -c "[ -n \"\$(cat ~/.local/state/orca-feature/skills-version)\" ]"

reportResults
