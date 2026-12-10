#!/bin/bash
# Throwaway user-level sshd on 127.0.0.1:2222 for the SSH integration tests.
#   eval "$(scripts/test_sshd.sh start)"   # exports DCMD_TEST_SSH_PORT + SSH_AUTH_SOCK
#   swift test
#   scripts/test_sshd.sh stop
set -euo pipefail
DIR=/tmp/dcmd-test-sshd
PORT=2222

case "${1:-}" in
start)
    "$0" stop >/dev/null 2>&1 || true
    mkdir -p "$DIR" && chmod 700 "$DIR"
    ssh-keygen -q -t ed25519 -N '' -f "$DIR/host_key"
    ssh-keygen -q -t ed25519 -N '' -f "$DIR/user_key"
    cp "$DIR/user_key.pub" "$DIR/authorized_keys"
    cat > "$DIR/sshd_config" <<CFG
Port $PORT
ListenAddress 127.0.0.1
HostKey $DIR/host_key
PidFile $DIR/sshd.pid
AuthorizedKeysFile $DIR/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
Subsystem sftp /usr/libexec/sftp-server
CFG
    /usr/sbin/sshd -f "$DIR/sshd_config" -E "$DIR/sshd.log"
    eval "$(ssh-agent -a "$DIR/agent.sock" -s)" >/dev/null
    echo "$SSH_AGENT_PID" > "$DIR/agent.pid"
    SSH_AUTH_SOCK="$DIR/agent.sock" ssh-add -q "$DIR/user_key"
    echo "export DCMD_TEST_SSH_PORT=$PORT SSH_AUTH_SOCK=$DIR/agent.sock"
    ;;
stop)
    [ -f "$DIR/sshd.pid" ] && kill "$(cat "$DIR/sshd.pid")" 2>/dev/null || true
    [ -f "$DIR/agent.pid" ] && kill "$(cat "$DIR/agent.pid")" 2>/dev/null || true
    rm -rf "$DIR"
    ssh-keygen -R "[127.0.0.1]:$PORT" >/dev/null 2>&1 || true
    rm -f ~/.ssh/known_hosts.old
    ;;
*) echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
