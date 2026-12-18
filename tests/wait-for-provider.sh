# Shared by the Swift provider tests and packaged executable checks.
wait_for_provider() {
    local pid="$1" port_file="$2" deadline=$((SECONDS + 60))
    while [[ ! -s "$port_file" ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "Local provider exited before reporting its port" >&2
            return 1
        fi
        if (( SECONDS >= deadline )); then
            echo "Timed out waiting for the local provider to bind" >&2
            return 1
        fi
        sleep 0.1
    done
}
